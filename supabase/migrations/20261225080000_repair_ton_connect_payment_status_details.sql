BEGIN;

CREATE OR REPLACE FUNCTION public.get_telegram_ton_connect_deposit(
  p_user_id uuid,
  p_deposit_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_deposit public.advertiser_deposits%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_quote private.ton_connect_payment_quotes%ROWTYPE;
  v_attempt private.ton_connect_payment_attempts%ROWTYPE;
  v_transaction private.ton_connect_payment_transactions%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required' USING ERRCODE = '42501';
  END IF;
  SELECT d.* INTO v_deposit
  FROM public.advertiser_deposits AS d
  JOIN private.ton_connect_deposit_orders AS orders
    ON orders.deposit_id = d.id AND orders.user_id = p_user_id
   AND orders.advertiser_id = d.advertiser_id
  WHERE d.id = p_deposit_id AND d.payment_method = 'ton_connect';
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'code', 'deposit_not_found'); END IF;
  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'code', 'settings_unavailable'); END IF;
  SELECT * INTO v_quote FROM private.ton_connect_payment_quotes
  WHERE deposit_id = p_deposit_id
  ORDER BY created_at DESC LIMIT 1;
  SELECT * INTO v_attempt FROM private.ton_connect_payment_attempts
  WHERE deposit_id = p_deposit_id
  ORDER BY created_at DESC LIMIT 1;
  SELECT * INTO v_transaction FROM private.ton_connect_payment_transactions
  WHERE deposit_id = p_deposit_id
  ORDER BY created_at DESC LIMIT 1;
  RETURN jsonb_build_object(
    'success', true,
    'deposit_id', v_deposit.id,
    'amount_usd', v_deposit.amount_usd,
    'numeric_reference', v_deposit.numeric_order_reference,
    'status', v_deposit.status,
    'minimum_usd', v_settings.ton_connect_min_deposit_usd,
    'maximum_usd', v_settings.ton_connect_max_deposit_usd,
    'pending_expiry_minutes', v_settings.ton_connect_pending_expiry_minutes,
    'quote_validity_minutes', v_settings.ton_connect_quote_validity_minutes,
    'ton_connect_enabled', v_settings.ton_connect_enabled,
    'usdt_enabled', v_settings.ton_usdt_enabled,
    'ton_enabled', v_settings.ton_native_enabled,
    'usdt_usd_rate', v_settings.ton_connect_usdt_usd_rate::text,
    'treasury_address', v_settings.ton_connect_treasury_address,
    'quote_id', v_quote.id,
    'quote_asset', v_quote.asset,
    'quote_amount_usd', v_quote.amount_usd,
    'quote_crypto_amount_units', v_quote.crypto_amount_units::text,
    'quote_crypto_decimals', v_quote.crypto_decimals,
    'quote_usd_per_coin', v_quote.usd_per_coin::text,
    'quote_treasury_address', v_quote.treasury_address,
    'quote_price_provider', v_quote.price_provider,
    'quote_jetton_master', v_quote.jetton_master,
    'quote_memo', v_quote.memo,
    'quote_status', v_quote.status,
    'quote_expires_at', v_quote.expires_at,
    'attempt_id', v_attempt.id,
    'attempt_status', v_attempt.status,
    'attempt_submitted_at', v_attempt.submitted_at,
    'attempt_sender_wallet', v_attempt.sender_wallet,
    'attempt_transaction_id', v_attempt.transaction_id,
    'payment_asset', v_transaction.asset,
    'payment_amount_units', v_transaction.amount_units::text,
    'payment_decimals', v_transaction.crypto_decimals,
    'payment_usd_credited', v_transaction.usd_credited,
    'payment_sender_wallet', v_transaction.sender_wallet,
    'payment_transaction_id', v_transaction.chain_transaction_id,
    'payment_status', v_transaction.payment_status,
    'created_at', v_deposit.created_at,
    'confirmed_at', v_deposit.confirmed_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_telegram_ton_connect_deposit(uuid, uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_telegram_ton_connect_deposit(uuid, uuid)
  TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
