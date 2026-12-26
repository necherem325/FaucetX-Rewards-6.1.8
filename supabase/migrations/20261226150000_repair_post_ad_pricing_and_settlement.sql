BEGIN;

CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE IF NOT EXISTS private.post_ad_financial_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE RESTRICT,
  entry_type text NOT NULL CHECK (entry_type IN ('reservation', 'view_reward', 'refund')),
  amount_usd numeric(20,8) NOT NULL CHECK (amount_usd > 0),
  reference_id uuid,
  idempotency_key text NOT NULL UNIQUE,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.post_ad_financial_ledger
  ADD COLUMN IF NOT EXISTS submission_key uuid;
CREATE UNIQUE INDEX IF NOT EXISTS post_ad_financial_ledger_submission_key_idx
  ON private.post_ad_financial_ledger(submission_key)
  WHERE submission_key IS NOT NULL AND entry_type = 'reservation';
ALTER TABLE private.post_ad_financial_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.post_ad_financial_ledger FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.post_ad_financial_ledger TO service_role;

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS post_ad_minimum_cost_per_view_usd numeric(12,4) NOT NULL DEFAULT 0.0050,
  ADD COLUMN IF NOT EXISTS post_ad_platform_charge_per_view_usd numeric(12,4) NOT NULL DEFAULT 0.0019,
  ADD COLUMN IF NOT EXISTS post_ad_minimum_campaign_budget_usd numeric(20,4) NOT NULL DEFAULT 0.1000;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.platform_settings'::regclass
      AND conname = 'platform_settings_post_ad_pricing_check'
  ) THEN
    ALTER TABLE public.platform_settings
      ADD CONSTRAINT platform_settings_post_ad_pricing_check
      CHECK (
        post_ad_minimum_cost_per_view_usd > 0
        AND post_ad_platform_charge_per_view_usd >= 0
        AND post_ad_platform_charge_per_view_usd < post_ad_minimum_cost_per_view_usd
        AND post_ad_minimum_campaign_budget_usd > 0
      );
  END IF;
END;
$$;

GRANT SELECT (
  post_ad_minimum_cost_per_view_usd,
  post_ad_platform_charge_per_view_usd,
  post_ad_minimum_campaign_budget_usd
) ON public.platform_settings TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.create_post_ad_campaign(
  p_title text,
  p_description text,
  p_original_post_url text,
  p_post_image_url text,
  p_reward_fcx numeric,
  p_budget_usd numeric,
  p_duration_days integer,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_advertiser public.advertisers%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_campaign_id uuid;
  v_task_id uuid;
  v_reward_usd numeric(20,4);
  v_minimum_reward_usd numeric(12,4);
  v_view_cost numeric(20,8);
  v_max_views numeric;
  v_reserved numeric(20,4);
  v_existing record;
  v_image_path text;
  v_image_metadata jsonb;
  v_image_size bigint;
  v_title text := btrim(COALESCE(p_title, ''));
  v_description text := btrim(COALESCE(p_description, ''));
  v_post_url text := btrim(COALESCE(p_original_post_url, ''));
  v_image_url text := nullif(btrim(COALESCE(p_post_image_url, '')), '');
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'unauthorized',
      'error', 'Authentication required');
  END IF;
  IF length(v_title) NOT BETWEEN 3 AND 100
     OR length(v_description) NOT BETWEEN 10 AND 2000 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_fields',
      'error', 'Title and description are required');
  END IF;
  IF v_post_url !~ '^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}([/?#][^[:space:]]*)?$'
     OR v_post_url ~* '^https://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_url',
      'error', 'Enter a supported public HTTPS post URL');
  END IF;
  IF v_image_url IS NOT NULL AND (
       v_image_url !~ '^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}([/?#][^[:space:]]*)?$'
       OR v_image_url ~* '^https://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'
       OR v_image_url !~* '\.(png|jpe?g|webp)([?#][^[:space:]]*)?$'
     ) THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_image_url',
      'error', 'Post image must be uploaded as a public HTTPS PNG, JPEG, or WebP file');
  ELSIF v_image_url IS NOT NULL THEN
    v_image_path := substring(
      v_image_url FROM '^https://[^/]+/storage/v1/object/public/task-banners/([^?#]+)'
    );
    IF v_image_path IS NULL
       OR (
         v_image_path !~ '^[0-9a-f-]{36}/post-ads/[0-9a-f-]{36}\.(png|jpe?g|webp)$'
         AND v_image_path !~ '^[0-9a-f-]{36}/post-ad/[0-9a-f-]{36}\.(png|jpe?g|webp)$'
       ) THEN
      RETURN jsonb_build_object('success', false, 'error_code', 'invalid_image_url',
        'error', 'Post image must be uploaded through the Post Ad image uploader');
    END IF;
    SELECT metadata INTO v_image_metadata
    FROM storage.objects
    WHERE bucket_id = 'task-banners' AND name = v_image_path;
    v_image_size := CASE
      WHEN COALESCE(v_image_metadata->>'size', '') ~ '^[0-9]{1,7}$'
        THEN (v_image_metadata->>'size')::bigint
      ELSE NULL
    END;
    IF NOT FOUND
       OR v_image_metadata->>'mimetype' NOT IN ('image/png', 'image/jpeg', 'image/webp')
       OR v_image_size IS NULL
       OR v_image_size NOT BETWEEN 1 AND 5242880 THEN
      RETURN jsonb_build_object('success', false, 'error_code', 'invalid_image_format',
        'error', 'Post image must be a PNG, JPEG, or WebP file no larger than 5 MB');
    END IF;
  END IF;
  IF p_reward_fcx IS NULL OR p_reward_fcx <= 0
     OR p_reward_fcx > 1000000000000
     OR p_reward_fcx <> round(p_reward_fcx, 4)
     OR p_budget_usd IS NULL OR p_budget_usd <= 0
     OR p_budget_usd > 1000000000
     OR p_budget_usd <> round(p_budget_usd, 4)
     OR p_duration_days IS NULL OR p_duration_days NOT BETWEEN 1 AND 90 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values',
      'error', 'Reward, budget, or duration is invalid');
  END IF;

  SELECT * INTO v_advertiser
  FROM public.advertisers
  WHERE user_id = v_user_id AND status = 'active'
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'advertiser_unavailable',
      'error', 'Active advertiser account not found');
  END IF;
  IF p_idempotency_key IS NOT NULL THEN
    SELECT l.campaign_id, l.task_id, l.amount_usd,
           l.metadata->>'max_views' AS max_views,
           l.metadata->>'cost_per_view_usd' AS cost_per_view_usd
    INTO v_existing
    FROM private.post_ad_financial_ledger l
    WHERE l.submission_key = p_idempotency_key
      AND l.advertiser_id = v_advertiser.id
      AND l.entry_type = 'reservation';
    IF FOUND THEN
      RETURN jsonb_build_object(
        'success', true, 'duplicate', true,
        'campaign_id', v_existing.campaign_id, 'task_id', v_existing.task_id,
        'reserved_usd', v_existing.amount_usd,
        'max_views', v_existing.max_views::integer,
        'cost_per_view_usd', v_existing.cost_per_view_usd::numeric
      );
    END IF;
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1
  FOR SHARE;
  IF NOT FOUND
     OR v_settings.exchange_rate_fcx_usd <= 0
     OR v_settings.post_ad_minimum_cost_per_view_usd <= 0
     OR v_settings.post_ad_platform_charge_per_view_usd < 0
     OR v_settings.post_ad_platform_charge_per_view_usd
        >= v_settings.post_ad_minimum_cost_per_view_usd THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'pricing_unavailable',
      'error', 'Post Ad pricing is unavailable or invalid');
  END IF;
  IF p_budget_usd < v_settings.post_ad_minimum_campaign_budget_usd THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'minimum_campaign_budget_not_met',
      'minimum_budget_usd', v_settings.post_ad_minimum_campaign_budget_usd,
      'error', 'Campaign budget is below the configured Post Ad minimum');
  END IF;

  v_reward_usd := round(p_reward_fcx * v_settings.exchange_rate_fcx_usd, 4);
  v_minimum_reward_usd :=
    v_settings.post_ad_minimum_cost_per_view_usd
      - v_settings.post_ad_platform_charge_per_view_usd;
  IF v_reward_usd < v_minimum_reward_usd THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'post_ad_reward_below_minimum',
      'minimum_reward_usd', v_minimum_reward_usd,
      'reward_usd', v_reward_usd,
      'error', 'Advertiser reward is below the configured minimum per verified view'
    );
  END IF;
  v_view_cost := v_reward_usd + v_settings.post_ad_platform_charge_per_view_usd;
  IF v_view_cost < v_settings.post_ad_minimum_cost_per_view_usd THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'post_ad_cost_below_minimum',
      'error', 'Total Post Ad cost is below the configured minimum per view');
  END IF;
  v_max_views := floor(p_budget_usd / v_view_cost);
  IF v_max_views < 1 OR v_max_views > 2147483647 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'budget_below_view_cost',
      'error', 'Budget must cover at least one supported completed view');
  END IF;
  IF v_advertiser.wallet_balance < p_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'insufficient_advertising_balance',
      'available_advertising_balance_usd', v_advertiser.wallet_balance,
      'shortfall_usd', p_budget_usd - v_advertiser.wallet_balance,
      'error', 'Advertising balance is insufficient'
    );
  END IF;
  v_reserved := p_budget_usd::numeric(20,4);

  UPDATE public.advertisers
  SET wallet_balance = wallet_balance - v_reserved, updated_at = now()
  WHERE id = v_advertiser.id
    AND wallet_balance >= v_reserved;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'insufficient_advertising_balance',
      'error', 'Advertising balance changed before reservation');
  END IF;

  INSERT INTO public.campaigns (
    advertiser_id, name, description, budget, spent, reward_per_action, action_type,
    target_url, status, starts_at, ends_at, post_image_url, post_ad_reward_fcx,
    post_ad_view_seconds, post_ad_duration_days, post_ad_max_views, post_ad_view_cost_usd
  ) VALUES (
    v_advertiser.id, v_title, v_description, v_reserved, 0, p_reward_fcx,
    'complete', v_post_url, 'pending_approval', now(), NULL, v_image_url, p_reward_fcx,
    30, p_duration_days, v_max_views::integer, v_view_cost
  ) RETURNING id INTO v_campaign_id;

  INSERT INTO public.sponsored_tasks (
    advertiser_id, campaign_id, title, description, category, url, banner_image,
    reward_amount, task_type, target_count, max_participants, completed_count,
    budget, spent, status, verification_method, instructions, task_config,
    starts_at, expires_at
  ) VALUES (
    v_advertiser.id, v_campaign_id, v_title, v_description, 'website_visit',
    v_post_url, v_image_url, p_reward_fcx, 'visit', v_max_views::integer,
    v_max_views::integer, 0, p_reward_fcx * v_max_views, 0, 'pending_approval',
    'automatic', 'Open the original post and view it for at least 30 seconds.',
    jsonb_build_object(
      'version', 1, 'experience', 'watch_earn', 'platform', 'post_ad', 'subcategory', 'post',
      'post_ad', jsonb_build_object(
        'version', 1, 'original_post_url', v_post_url,
        'post_image_url', v_image_url, 'view_seconds', 30
      ),
      'verification', jsonb_build_object('method', 'post_ad_server_only'),
      'reward', jsonb_build_object('allow_repeats', false)
    ),
    now(), NULL
  ) RETURNING id INTO v_task_id;

  INSERT INTO private.post_ad_financial_ledger (
    campaign_id, task_id, advertiser_id, entry_type, amount_usd,
    idempotency_key, metadata, submission_key
  ) VALUES (
    v_campaign_id, v_task_id, v_advertiser.id, 'reservation', v_reserved,
    'post-ad-reservation:' || v_campaign_id::text,
    jsonb_build_object(
      'budget_usd', v_reserved,
      'max_views', v_max_views,
      'cost_per_view_usd', v_view_cost,
      'user_reward_usd', v_reward_usd,
      'platform_charge_usd', v_settings.post_ad_platform_charge_per_view_usd
    ),
    p_idempotency_key
  );
  RETURN jsonb_build_object(
    'success', true, 'campaign_id', v_campaign_id, 'task_id', v_task_id,
    'max_views', v_max_views, 'reward_cost_fcx', p_reward_fcx * v_max_views,
    'cost_per_view_usd', v_view_cost,
    'platform_charge_per_view_usd', v_settings.post_ad_platform_charge_per_view_usd,
    'expected_end_at', now() + make_interval(days => p_duration_days)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.create_post_ad_campaign(
  p_title text,
  p_description text,
  p_original_post_url text,
  p_post_image_url text,
  p_reward_fcx numeric,
  p_budget_usd numeric,
  p_duration_days integer
)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
  SELECT public.create_post_ad_campaign(
    p_title, p_description, p_original_post_url, p_post_image_url,
    p_reward_fcx, p_budget_usd, p_duration_days, NULL::uuid
  );
$$;

CREATE OR REPLACE FUNCTION public.submit_telegram_post_ad_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_expected_version integer
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_wizard public.telegram_advertiser_wizards%ROWTYPE;
  v_result jsonb;
  v_campaign_id uuid;
  v_task_id uuid;
  v_status text;
  v_view_seconds integer;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
  ) OR NOT EXISTS (
    SELECT 1 FROM public.advertisers
    WHERE user_id = p_profile_id AND status = 'active'
  ) THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'advertiser_unavailable',
      'error', 'A linked Telegram identity and active advertiser account are required');
  END IF;

  SELECT * INTO v_wizard
  FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id AND campaign_type = 'post_ad'
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'wizard_unavailable',
      'error', 'Post Ad setup is unavailable');
  END IF;
  IF v_wizard.status = 'submitted' THEN
    SELECT c.id, c.status INTO v_campaign_id, v_status
    FROM public.sponsored_tasks t
    JOIN public.campaigns c ON c.id = t.campaign_id
    WHERE t.id = v_wizard.campaign_task_id
      AND t.advertiser_id = (
        SELECT a.id FROM public.advertisers a WHERE a.user_id = p_profile_id
      );
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Submitted Post Ad campaign record is unavailable';
    END IF;
    RETURN jsonb_build_object('success', true, 'duplicate', true,
      'campaign_id', v_campaign_id, 'task_id', v_wizard.campaign_task_id,
      'status', v_status);
  END IF;
  IF v_wizard.status <> 'collecting' OR v_wizard.expires_at <= now()
     OR v_wizard.step <> 'review' OR v_wizard.version <> p_expected_version THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'wizard_stale',
      'error', 'Post Ad review changed or expired; reopen the latest review');
  END IF;
  IF jsonb_typeof(v_wizard.draft->'title') IS DISTINCT FROM 'string'
     OR length(btrim(v_wizard.draft->>'title')) NOT BETWEEN 3 AND 100
     OR jsonb_typeof(v_wizard.draft->'description') IS DISTINCT FROM 'string'
     OR length(btrim(v_wizard.draft->>'description')) NOT BETWEEN 10 AND 2000
     OR jsonb_typeof(v_wizard.draft->'original_post_url') IS DISTINCT FROM 'string'
     OR jsonb_typeof(v_wizard.draft->'reward_fcx') IS DISTINCT FROM 'number'
     OR jsonb_typeof(v_wizard.draft->'view_seconds') IS DISTINCT FROM 'number'
     OR jsonb_typeof(v_wizard.draft->'budget_usd') IS DISTINCT FROM 'number'
     OR jsonb_typeof(v_wizard.draft->'duration_days') IS DISTINCT FROM 'number' THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values',
      'error', 'Complete all required Post Ad fields before submission');
  END IF;
  v_view_seconds := (v_wizard.draft->>'view_seconds')::integer;
  PERFORM set_config('request.jwt.claim.sub', p_profile_id::text, true);
  v_result := public.create_post_ad_campaign(
    v_wizard.draft->>'title',
    v_wizard.draft->>'description',
    v_wizard.draft->>'original_post_url',
    nullif(v_wizard.draft->>'post_image_url', ''),
    (v_wizard.draft->>'reward_fcx')::numeric,
    (v_wizard.draft->>'budget_usd')::numeric,
    (v_wizard.draft->>'duration_days')::integer,
    v_wizard.id
  );
  IF v_result->>'success' IS DISTINCT FROM 'true' THEN
    RETURN v_result;
  END IF;

  v_campaign_id := (v_result->>'campaign_id')::uuid;
  v_task_id := (v_result->>'task_id')::uuid;
  UPDATE public.campaigns
  SET post_ad_view_seconds = v_view_seconds, updated_at = now()
  WHERE id = v_campaign_id AND advertiser_id = (
    SELECT id FROM public.advertisers WHERE user_id = p_profile_id
  );
  UPDATE public.sponsored_tasks
  SET instructions = format(
        'Open the original post and view it for at least %s seconds.', v_view_seconds
      ),
      task_config = jsonb_set(
        task_config, '{post_ad,view_seconds}', to_jsonb(v_view_seconds), false
      ),
      updated_at = now()
  WHERE id = v_task_id AND advertiser_id = (
    SELECT id FROM public.advertisers WHERE user_id = p_profile_id
  );
  SELECT status INTO v_status FROM public.campaigns WHERE id = v_campaign_id;
  UPDATE public.telegram_advertiser_wizards
  SET status = 'submitted', campaign_task_id = v_task_id,
      version = version + 1, updated_at = now()
  WHERE id = v_wizard.id;

  RETURN v_result || jsonb_build_object(
    'status', v_status, 'campaign_id', v_campaign_id, 'task_id', v_task_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_post_ad_view_reward(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_completion_id uuid;
  v_transaction_id uuid;
  v_earned_balance numeric(20,4);
  v_reward numeric(20,4);
  v_view_cost numeric(20,8);
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Authentication required');
  END IF;
  SELECT * INTO v_session
  FROM public.task_sessions
  WHERE id = p_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'View session not found');
  END IF;
  IF v_session.status = 'rewarded' THEN
    RETURN jsonb_build_object('success', false, 'error', 'This view has already been rewarded',
      'already_claimed', true);
  END IF;
  IF v_session.status <> 'in_progress' OR v_session.action_opened_at IS NULL
     OR v_session.expires_at <= now()
     OR now() < v_session.action_opened_at + interval '1 second' THEN
    RETURN jsonb_build_object('success', false, 'error', 'View session is not eligible');
  END IF;

  SELECT * INTO v_task
  FROM public.sponsored_tasks
  WHERE id = v_session.task_id
  FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is unavailable');
  END IF;
  SELECT * INTO v_campaign
  FROM public.campaigns
  WHERE id = v_task.campaign_id
  FOR UPDATE;
  IF NOT FOUND OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is no longer available');
  END IF;
  IF now() < v_session.action_opened_at
      + make_interval(secs => v_campaign.post_ad_view_seconds) THEN
    RETURN jsonb_build_object('success', false, 'error',
      'Required viewing duration has not elapsed',
      'remaining_seconds', ceil(GREATEST(0, v_campaign.post_ad_view_seconds
        - extract(epoch FROM (now() - v_session.action_opened_at)))));
  END IF;
  v_reward := v_campaign.post_ad_reward_fcx;
  v_view_cost := v_campaign.post_ad_view_cost_usd;
  IF v_task.completed_count >= v_campaign.post_ad_max_views
     OR v_campaign.budget - v_campaign.spent < v_view_cost THEN
    PERFORM private.finish_post_ad_campaign(v_task.id);
    RETURN jsonb_build_object('success', false, 'error',
      'Post Ad budget or view target is exhausted');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.task_completions
    WHERE task_id = v_task.id AND user_id = v_user_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'error',
      'You have already claimed this Post Ad');
  END IF;
  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile is unavailable');
  END IF;

  INSERT INTO public.task_completions (
    user_id, task_id, reward_amount, verified, verification_data, repeat_number
  ) VALUES (
    v_user_id, v_task.id, v_reward, true,
    COALESCE(v_session.verification_data, '{}'::jsonb)
      || jsonb_build_object('post_ad_view_seconds', v_campaign.post_ad_view_seconds),
    1
  )
  ON CONFLICT (user_id, task_id, repeat_number) DO NOTHING
  RETURNING id INTO v_completion_id;
  IF v_completion_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error',
      'This Post Ad view was already completed');
  END IF;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_reward,
      total_earned = COALESCE(total_earned, 0) + v_reward,
      total_tasks_done = COALESCE(total_tasks_done, 0) + 1,
      updated_at = now()
  WHERE id = v_user_id
  RETURNING earned_balance INTO v_earned_balance;
  UPDATE public.sponsored_tasks
  SET spent = spent + v_reward,
      completed_count = completed_count + 1,
      updated_at = now()
  WHERE id = v_task.id;
  UPDATE public.campaigns
  SET spent = spent + v_view_cost,
      completions = completions + 1,
      updated_at = now()
  WHERE id = v_campaign.id;
  UPDATE public.advertisers
  SET total_spent = total_spent + v_view_cost,
      updated_at = now()
  WHERE id = v_campaign.advertiser_id;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description,
    reference_id, metadata
  ) VALUES (
    v_user_id, 'task', v_reward, v_earned_balance, 'earned',
    'Post Ad view reward: ' || v_task.title, v_completion_id,
    jsonb_build_object(
      'task_id', v_task.id, 'session_id', v_session.id,
      'campaign_id', v_campaign.id, 'balance_type', 'earned'
    )
  )
  RETURNING id INTO v_transaction_id;
  UPDATE public.task_sessions
  SET status = 'rewarded', verified_at = now(), rewarded_at = now(),
      completion_id = v_completion_id,
      verification_data = COALESCE(verification_data, '{}'::jsonb)
        || jsonb_build_object('post_ad_view_seconds', v_campaign.post_ad_view_seconds),
      updated_at = now()
  WHERE id = v_session.id;
  INSERT INTO private.post_ad_financial_ledger (
    campaign_id, task_id, advertiser_id, entry_type, amount_usd,
    reference_id, idempotency_key, metadata
  ) VALUES (
    v_campaign.id, v_task.id, v_campaign.advertiser_id, 'view_reward',
    v_view_cost, v_completion_id, 'post-ad-view:' || v_completion_id::text,
    jsonb_build_object(
      'user_id', v_user_id, 'reward_fcx', v_reward,
      'platform_charge_usd', v_view_cost
        - round(v_reward * (
          SELECT exchange_rate_fcx_usd FROM public.platform_settings WHERE id = 1
        ), 4)
    )
  );
  IF v_task.completed_count + 1 >= v_campaign.post_ad_max_views
     OR v_campaign.budget - (v_campaign.spent + v_view_cost) < v_view_cost THEN
    PERFORM private.finish_post_ad_campaign(v_task.id);
  END IF;
  RETURN jsonb_build_object(
    'success', true, 'reward_fcx', v_reward,
    'earned_balance', v_earned_balance,
    'settlement_reference', v_transaction_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer, uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer, uuid
) TO authenticated;
REVOKE ALL ON FUNCTION public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer
) TO authenticated;
REVOKE ALL ON FUNCTION public.claim_post_ad_view_reward(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_post_ad_view_reward(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.submit_telegram_post_ad_wizard(uuid, bigint, uuid, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_telegram_post_ad_wizard(uuid, bigint, uuid, integer)
  TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
