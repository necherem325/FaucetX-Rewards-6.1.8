BEGIN;

ALTER TABLE public.telegram_advertiser_wizards
  ADD COLUMN IF NOT EXISTS setup_prompt_message_id bigint;

ALTER TABLE public.telegram_advertiser_wizards
  DROP CONSTRAINT IF EXISTS telegram_advertiser_wizards_setup_prompt_message_id_check,
  ADD CONSTRAINT telegram_advertiser_wizards_setup_prompt_message_id_check
    CHECK (setup_prompt_message_id IS NULL OR setup_prompt_message_id > 0);

COMMIT;
