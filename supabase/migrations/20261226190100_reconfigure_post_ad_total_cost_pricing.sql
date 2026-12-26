BEGIN;

CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE IF NOT EXISTS private.post_ad_financial_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE RESTRICT,
  entry_type text NOT NULL,
  amount_usd numeric(20,8) NOT NULL CHECK (amount_usd > 0),
  reference_id uuid,
  idempotency_key text NOT NULL UNIQUE,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  submission_key uuid
);
ALTER TABLE private.post_ad_financial_ledger
  ADD COLUMN IF NOT EXISTS submission_key uuid;
ALTER TABLE private.post_ad_financial_ledger
  DROP CONSTRAINT IF EXISTS post_ad_financial_ledger_entry_type_check,
  ADD CONSTRAINT post_ad_financial_ledger_entry_type_check
    CHECK (entry_type IN ('reservation', 'view_reward', 'platform_charge', 'refund'));
CREATE UNIQUE INDEX IF NOT EXISTS post_ad_financial_ledger_submission_key_idx
  ON private.post_ad_financial_ledger(submission_key)
  WHERE submission_key IS NOT NULL AND entry_type = 'reservation';
ALTER TABLE private.post_ad_financial_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.post_ad_financial_ledger FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.post_ad_financial_ledger TO service_role;

ALTER TABLE public.campaigns
  ADD COLUMN IF NOT EXISTS post_ad_platform_charge_usd numeric(20,8);

DROP FUNCTION IF EXISTS public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer
);
ALTER FUNCTION public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer, uuid
) RENAME TO create_post_ad_campaign_reward_fcx_legacy;
REVOKE ALL ON FUNCTION public.create_post_ad_campaign_reward_fcx_legacy(
  text, text, text, text, numeric, numeric, integer, uuid
) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.create_post_ad_campaign(
  p_title text,
  p_description text,
  p_original_post_url text,
  p_post_image_url text,
  p_cost_per_view_usd numeric,
  p_budget_usd numeric,
  p_duration_days integer,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, storage, pg_temp
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_advertiser public.advertisers%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_campaign_id uuid;
  v_task_id uuid;
  v_cost_per_view numeric(20,8);
  v_user_reward_usd numeric(20,8);
  v_reward_fcx numeric(20,4);
  v_max_view_count numeric;
  v_max_views integer;
  v_reserved numeric(20,4);
  v_fingerprint text;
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
  IF p_cost_per_view_usd IS NULL OR p_cost_per_view_usd <= 0
     OR p_cost_per_view_usd > 1000000000
     OR p_cost_per_view_usd <> round(p_cost_per_view_usd, 4)
     OR p_budget_usd IS NULL OR p_budget_usd <= 0
     OR p_budget_usd > 1000000000
     OR p_budget_usd <> round(p_budget_usd, 4)
     OR p_duration_days IS NULL OR p_duration_days NOT BETWEEN 1 AND 90 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values',
      'error', 'Cost per view, budget, or duration is invalid');
  END IF;

  SELECT * INTO v_advertiser
  FROM public.advertisers
  WHERE user_id = v_user_id AND status = 'active'
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'advertiser_unavailable',
      'error', 'Active advertiser account not found');
  END IF;

  v_fingerprint := md5(jsonb_build_object(
    'title', v_title, 'description', v_description,
    'post_url', v_post_url, 'image_url', v_image_url,
    'cost_per_view_usd', p_cost_per_view_usd::numeric(20,8),
    'budget_usd', p_budget_usd, 'duration_days', p_duration_days
  )::text);
  IF p_idempotency_key IS NOT NULL THEN
    SELECT l.campaign_id, l.task_id, l.amount_usd,
           COALESCE(l.metadata->>'max_views', c.post_ad_max_views::text) AS max_views,
           COALESCE(l.metadata->>'cost_per_view_usd', c.post_ad_view_cost_usd::text) AS cost_per_view_usd,
           COALESCE(l.metadata->>'user_reward_usd',
             CASE WHEN c.post_ad_platform_charge_usd IS NOT NULL
               THEN (c.post_ad_view_cost_usd - c.post_ad_platform_charge_usd)::text
             END) AS user_reward_usd,
           COALESCE(l.metadata->>'platform_charge_usd',
             c.post_ad_platform_charge_usd::text) AS platform_charge_usd,
           l.metadata->>'input_fingerprint' AS input_fingerprint
    INTO v_existing
    FROM private.post_ad_financial_ledger l
    JOIN public.campaigns c ON c.id = l.campaign_id
    WHERE l.submission_key = p_idempotency_key
      AND l.advertiser_id = v_advertiser.id
      AND l.entry_type = 'reservation'
    FOR UPDATE;
    IF FOUND THEN
      IF v_existing.input_fingerprint IS NOT NULL
         AND v_existing.input_fingerprint <> v_fingerprint THEN
        RETURN jsonb_build_object('success', false, 'error_code', 'idempotency_conflict',
          'error', 'This submission key was already used for different campaign details');
      END IF;
      RETURN jsonb_build_object(
        'success', true, 'duplicate', true,
        'campaign_id', v_existing.campaign_id, 'task_id', v_existing.task_id,
        'reserved_usd', v_existing.amount_usd,
        'max_views', v_existing.max_views::integer,
        'cost_per_view_usd', v_existing.cost_per_view_usd::numeric,
        'user_reward_usd', v_existing.user_reward_usd::numeric,
        'platform_charge_per_view_usd', v_existing.platform_charge_usd::numeric
      );
    END IF;
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1
  FOR SHARE;
  IF NOT FOUND
     OR v_settings.exchange_rate_fcx_usd IS NULL
     OR v_settings.exchange_rate_fcx_usd <= 0
     OR v_settings.post_ad_minimum_cost_per_view_usd IS NULL
     OR v_settings.post_ad_minimum_cost_per_view_usd <= 0
     OR v_settings.post_ad_platform_charge_per_view_usd IS NULL
     OR v_settings.post_ad_platform_charge_per_view_usd < 0
     OR v_settings.post_ad_platform_charge_per_view_usd
        >= v_settings.post_ad_minimum_cost_per_view_usd THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'pricing_unavailable',
      'error', 'Post Ad pricing is unavailable or invalid');
  END IF;
  IF p_cost_per_view_usd < v_settings.post_ad_minimum_cost_per_view_usd THEN
    RETURN jsonb_build_object(
      'success', false, 'error_code', 'post_ad_cost_below_minimum',
      'minimum_cost_per_view_usd', v_settings.post_ad_minimum_cost_per_view_usd,
      'error', 'Total advertiser cost is below the configured minimum per verified view'
    );
  END IF;
  IF v_settings.post_ad_platform_charge_per_view_usd >= p_cost_per_view_usd THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values',
      'error', 'Platform charge must be less than the total cost per view');
  END IF;
  IF p_budget_usd < v_settings.post_ad_minimum_campaign_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false, 'error_code', 'minimum_campaign_budget_not_met',
      'minimum_budget_usd', v_settings.post_ad_minimum_campaign_budget_usd,
      'error', 'Campaign budget is below the configured Post Ad minimum'
    );
  END IF;

  v_cost_per_view := p_cost_per_view_usd::numeric(20,8);
  v_user_reward_usd :=
    v_cost_per_view - v_settings.post_ad_platform_charge_per_view_usd;
  v_reward_fcx := round(v_user_reward_usd / v_settings.exchange_rate_fcx_usd, 4);
  IF v_user_reward_usd <= 0 OR v_reward_fcx <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values',
      'error', 'The configured conversion does not produce a positive FCX reward');
  END IF;
  v_max_view_count := floor(p_budget_usd / v_cost_per_view);
  IF v_max_view_count < 1 OR v_max_view_count > 2147483647 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'budget_below_view_cost',
      'error', 'Budget must cover at least one supported number of completed views');
  END IF;
  v_max_views := v_max_view_count::integer;
  IF v_advertiser.wallet_balance < p_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false, 'error_code', 'insufficient_advertising_balance',
      'available_advertising_balance_usd', v_advertiser.wallet_balance,
      'shortfall_usd', p_budget_usd - v_advertiser.wallet_balance,
      'error', 'Advertising balance is insufficient'
    );
  END IF;

  v_reserved := p_budget_usd::numeric(20,4);
  UPDATE public.advertisers
  SET wallet_balance = wallet_balance - v_reserved, updated_at = now()
  WHERE id = v_advertiser.id AND wallet_balance >= v_reserved;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'insufficient_advertising_balance',
      'error', 'Advertising balance changed before reservation');
  END IF;

  INSERT INTO public.campaigns (
    advertiser_id, name, description, budget, spent, reward_per_action, action_type,
    target_url, status, starts_at, ends_at, post_image_url, post_ad_reward_fcx,
    post_ad_view_seconds, post_ad_duration_days, post_ad_max_views,
    post_ad_view_cost_usd, post_ad_platform_charge_usd
  ) VALUES (
    v_advertiser.id, v_title, v_description, v_reserved, 0, v_reward_fcx,
    'complete', v_post_url, 'pending_approval', now(), NULL, v_image_url, v_reward_fcx,
    30, p_duration_days, v_max_views, v_cost_per_view, v_settings.post_ad_platform_charge_per_view_usd
  ) RETURNING id INTO v_campaign_id;

  INSERT INTO public.sponsored_tasks (
    advertiser_id, campaign_id, title, description, category, url, banner_image,
    reward_amount, task_type, target_count, max_participants, completed_count,
    budget, spent, status, verification_method, instructions, task_config,
    starts_at, expires_at
  ) VALUES (
    v_advertiser.id, v_campaign_id, v_title, v_description, 'website_visit',
    v_post_url, v_image_url, v_reward_fcx, 'visit', v_max_views,
    v_max_views, 0, v_reward_fcx * v_max_views, 0, 'pending_approval',
    'automatic', 'Open the original post and view it for at least 30 seconds.',
    jsonb_build_object(
      'version', 1, 'experience', 'watch_earn', 'platform', 'post_ad', 'subcategory', 'post',
      'post_ad', jsonb_build_object(
        'version', 1, 'original_post_url', v_post_url,
        'post_image_url', v_image_url, 'view_seconds', 30,
        'advertiser_cost_per_view_usd', v_cost_per_view,
        'user_reward_usd', v_user_reward_usd,
        'platform_charge_usd', v_settings.post_ad_platform_charge_per_view_usd,
        'exchange_rate_fcx_usd', v_settings.exchange_rate_fcx_usd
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
      'budget_usd', v_reserved, 'max_views', v_max_views,
      'cost_per_view_usd', v_cost_per_view,
      'user_reward_usd', v_user_reward_usd,
      'platform_charge_usd', v_settings.post_ad_platform_charge_per_view_usd,
      'exchange_rate_fcx_usd', v_settings.exchange_rate_fcx_usd,
      'input_fingerprint', v_fingerprint
    ),
    p_idempotency_key
  );
  RETURN jsonb_build_object(
    'success', true, 'campaign_id', v_campaign_id, 'task_id', v_task_id,
    'max_views', v_max_views, 'reward_cost_fcx', v_reward_fcx * v_max_views,
    'cost_per_view_usd', v_cost_per_view,
    'user_reward_usd', v_user_reward_usd,
    'reward_fcx', v_reward_fcx,
    'platform_charge_per_view_usd', v_settings.post_ad_platform_charge_per_view_usd,
    'expected_end_at', now() + make_interval(days => p_duration_days)
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.post_ad_campaign_payload(
  p_task public.sponsored_tasks,
  p_campaign public.campaigns
)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, public, private
AS $$
BEGIN
  RETURN jsonb_build_object(
    'campaign_id', p_campaign.id,
    'task_id', p_task.id,
    'title', p_task.title,
    'description', COALESCE(p_task.description, ''),
    'original_post_url', p_campaign.target_url,
    'post_image_url', p_campaign.post_image_url,
    'reward_fcx', p_campaign.post_ad_reward_fcx,
    'user_reward_usd', CASE
      WHEN p_campaign.post_ad_platform_charge_usd IS NOT NULL
        THEN p_campaign.post_ad_view_cost_usd - p_campaign.post_ad_platform_charge_usd
      ELSE NULL
    END,
    'advertiser_cost_per_view_usd', p_campaign.post_ad_view_cost_usd,
    'platform_charge_per_view_usd', p_campaign.post_ad_platform_charge_usd,
    'budget_usd', p_campaign.budget,
    'completed_views', p_task.completed_count,
    'max_views', p_campaign.post_ad_max_views,
    'remaining_views', GREATEST(0, p_campaign.post_ad_max_views - p_task.completed_count),
    'view_seconds', p_campaign.post_ad_view_seconds,
    'ends_at', p_campaign.ends_at
  );
END;
$$;

ALTER FUNCTION public.submit_telegram_post_ad_wizard(uuid, bigint, uuid, integer)
  RENAME TO submit_telegram_post_ad_wizard_reward_fcx_legacy;
REVOKE ALL ON FUNCTION public.submit_telegram_post_ad_wizard_reward_fcx_legacy(
  uuid, bigint, uuid, integer
) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.submit_telegram_post_ad_wizard(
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
     OR jsonb_typeof(v_wizard.draft->'cost_per_view_usd') IS DISTINCT FROM 'number'
     OR jsonb_typeof(v_wizard.draft->'view_seconds') IS DISTINCT FROM 'number'
     OR jsonb_typeof(v_wizard.draft->'budget_usd') IS DISTINCT FROM 'number'
     OR jsonb_typeof(v_wizard.draft->'duration_days') IS DISTINCT FROM 'number' THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values',
      'error', 'Complete all required Post Ad fields before submission');
  END IF;
  IF (v_wizard.draft->>'cost_per_view_usd')::numeric <= 0
     OR (v_wizard.draft->>'cost_per_view_usd')::numeric <> round((v_wizard.draft->>'cost_per_view_usd')::numeric, 4)
     OR (v_wizard.draft->>'view_seconds') !~ '^[0-9]+$'
     OR (v_wizard.draft->>'view_seconds')::integer NOT BETWEEN 5 AND 3600
     OR (v_wizard.draft->>'budget_usd')::numeric <= 0
     OR (v_wizard.draft->>'budget_usd')::numeric <> round((v_wizard.draft->>'budget_usd')::numeric, 4)
     OR (v_wizard.draft->>'duration_days') !~ '^[0-9]+$'
     OR (v_wizard.draft->>'duration_days')::integer NOT BETWEEN 1 AND 90
     OR (v_wizard.draft->>'original_post_url') !~ '^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}([/?#][^[:space:]]*)?$'
     OR (v_wizard.draft->>'original_post_url') ~* '^https://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values',
      'error', 'Post Ad fields are invalid');
  END IF;
  v_view_seconds := (v_wizard.draft->>'view_seconds')::integer;
  PERFORM set_config('request.jwt.claim.sub', p_profile_id::text, true);
  v_result := public.create_post_ad_campaign(
    v_wizard.draft->>'title',
    v_wizard.draft->>'description',
    v_wizard.draft->>'original_post_url',
    nullif(v_wizard.draft->>'post_image_url', ''),
    (v_wizard.draft->>'cost_per_view_usd')::numeric,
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

ALTER FUNCTION public.claim_post_ad_view_reward(uuid)
  RENAME TO claim_post_ad_view_reward_reward_fcx_legacy;
REVOKE ALL ON FUNCTION public.claim_post_ad_view_reward_reward_fcx_legacy(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.claim_post_ad_view_reward(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_result jsonb;
  v_user_id uuid := auth.uid();
  v_completion_id uuid;
  v_task_id uuid;
  v_campaign_id uuid;
  v_campaign public.campaigns%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_reward_usd numeric(20,8);
  v_exchange_rate numeric(20,8);
BEGIN
  v_result := public.claim_post_ad_view_reward_reward_fcx_legacy(p_session_id);
  IF v_result->>'success' IS DISTINCT FROM 'true' THEN
    RETURN v_result;
  END IF;

  SELECT s.completion_id, s.task_id
  INTO v_completion_id, v_task_id
  FROM public.task_sessions s
  WHERE s.id = p_session_id AND s.user_id = v_user_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post Ad settlement campaign could not be resolved';
  END IF;
  SELECT * INTO v_task
  FROM public.sponsored_tasks
  WHERE id = v_task_id;
  SELECT * INTO v_campaign
  FROM public.campaigns
  WHERE id = v_task.campaign_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post Ad settlement campaign could not be resolved';
  END IF;
  IF v_campaign.post_ad_platform_charge_usd IS NULL THEN
    RETURN v_result;
  END IF;

  v_reward_usd := v_campaign.post_ad_view_cost_usd
    - v_campaign.post_ad_platform_charge_usd;
  SELECT COALESCE(
    (v_task.task_config->'post_ad'->>'exchange_rate_fcx_usd')::numeric,
    s.exchange_rate_fcx_usd
  ) INTO v_exchange_rate
  FROM public.platform_settings s
  WHERE s.id = 1;
  UPDATE private.post_ad_financial_ledger
  SET amount_usd = v_reward_usd,
      metadata = metadata || jsonb_build_object(
        'reward_fcx', v_campaign.post_ad_reward_fcx,
        'user_reward_usd', v_reward_usd,
        'advertiser_cost_per_view_usd', v_campaign.post_ad_view_cost_usd,
        'platform_charge_usd', v_campaign.post_ad_platform_charge_usd,
        'exchange_rate_fcx_usd', v_exchange_rate
      )
  WHERE reference_id = v_completion_id
    AND campaign_id = v_campaign.id
    AND entry_type = 'view_reward';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Post Ad user reward ledger entry was not created';
  END IF;

  IF v_campaign.post_ad_platform_charge_usd > 0 THEN
    INSERT INTO private.post_ad_financial_ledger (
      campaign_id, task_id, advertiser_id, entry_type, amount_usd,
      reference_id, idempotency_key, metadata
    ) VALUES (
      v_campaign.id, v_task.id, v_campaign.advertiser_id, 'platform_charge',
      v_campaign.post_ad_platform_charge_usd, v_completion_id,
      'post-ad-platform-charge:' || v_completion_id::text,
      jsonb_build_object(
        'user_id', v_user_id,
        'user_reward_usd', v_reward_usd,
        'advertiser_cost_per_view_usd', v_campaign.post_ad_view_cost_usd,
        'platform_charge_usd', v_campaign.post_ad_platform_charge_usd
      )
    );
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer, uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_post_ad_campaign(
  text, text, text, text, numeric, numeric, integer, uuid
) TO authenticated;
REVOKE ALL ON FUNCTION public.claim_post_ad_view_reward(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_post_ad_view_reward(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.submit_telegram_post_ad_wizard(uuid, bigint, uuid, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_telegram_post_ad_wizard(uuid, bigint, uuid, integer)
  TO service_role;
REVOKE ALL ON FUNCTION private.post_ad_campaign_payload(
  public.sponsored_tasks, public.campaigns
) FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;