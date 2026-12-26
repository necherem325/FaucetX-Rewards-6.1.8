BEGIN;

ALTER TABLE public.campaigns
  ADD COLUMN IF NOT EXISTS post_image_url text,
  ADD COLUMN IF NOT EXISTS post_ad_reward_fcx numeric(20,4),
  ADD COLUMN IF NOT EXISTS post_ad_view_seconds integer,
  ADD COLUMN IF NOT EXISTS post_ad_duration_days integer,
  ADD COLUMN IF NOT EXISTS post_ad_max_views integer,
  ADD COLUMN IF NOT EXISTS post_ad_view_cost_usd numeric(20,8),
  ADD COLUMN IF NOT EXISTS post_ad_refunded_usd numeric(20,4) NOT NULL DEFAULT 0;

DO $$
DECLARE
  v_invalid_count bigint;
  v_invalid_ids text;
  v_invalid_status_count bigint;
BEGIN
  SELECT count(*),
         string_agg(id::text, ', ' ORDER BY created_at DESC)
           FILTER (WHERE sample_rank <= 10)
  INTO v_invalid_count, v_invalid_ids
  FROM (
    SELECT c.id, c.created_at,
           row_number() OVER (ORDER BY c.created_at DESC) AS sample_rank
    FROM public.campaigns AS c
    WHERE NOT (
      (c.post_ad_reward_fcx IS NULL AND c.post_ad_view_seconds IS NULL
        AND c.post_ad_duration_days IS NULL AND c.post_ad_max_views IS NULL
        AND c.post_ad_view_cost_usd IS NULL)
      OR (c.post_ad_reward_fcx > 0 AND c.budget > 0
        AND c.spent >= 0 AND c.spent <= c.budget
        AND c.completions >= 0 AND c.completions <= c.post_ad_max_views
        AND c.post_ad_refunded_usd BETWEEN 0 AND c.budget - c.spent
        AND c.post_ad_view_seconds BETWEEN 5 AND 3600
        AND c.post_ad_duration_days BETWEEN 1 AND 90
        AND c.post_ad_max_views > 0 AND c.post_ad_view_cost_usd > 0)
    )
  ) AS invalid_campaigns;

  IF v_invalid_count > 0 THEN
    RAISE EXCEPTION
      'Cannot add campaigns_post_ad_fields_check: % existing campaign row(s) violate it. Sample IDs: %',
      v_invalid_count, COALESCE(v_invalid_ids, '(unavailable)');
  END IF;

  SELECT count(*) INTO v_invalid_status_count
  FROM public.campaigns
  WHERE status NOT IN (
    'draft', 'pending_approval', 'active', 'paused', 'completed', 'rejected'
  );
  IF v_invalid_status_count > 0 THEN
    RAISE EXCEPTION
      'Cannot reconcile campaigns_status_check: % existing campaign row(s) use unsupported statuses',
      v_invalid_status_count;
  END IF;
END;
$$;

ALTER TABLE public.campaigns
  DROP CONSTRAINT IF EXISTS campaigns_status_check,
  ADD CONSTRAINT campaigns_status_check CHECK (status IN (
    'draft', 'pending_approval', 'active', 'paused', 'completed', 'rejected'
  ));

ALTER TABLE public.campaigns
  DROP CONSTRAINT IF EXISTS campaigns_post_ad_fields_check,
  ADD CONSTRAINT campaigns_post_ad_fields_check CHECK (
    (post_ad_reward_fcx IS NULL AND post_ad_view_seconds IS NULL
      AND post_ad_duration_days IS NULL AND post_ad_max_views IS NULL AND post_ad_view_cost_usd IS NULL)
    OR (post_ad_reward_fcx > 0 AND budget > 0
      AND spent >= 0 AND spent <= budget
      AND completions >= 0 AND completions <= post_ad_max_views
      AND post_ad_refunded_usd BETWEEN 0 AND budget - spent
      AND post_ad_view_seconds BETWEEN 5 AND 3600
      AND post_ad_duration_days BETWEEN 1 AND 90
      AND post_ad_max_views > 0 AND post_ad_view_cost_usd > 0
    )
  );

COMMIT;