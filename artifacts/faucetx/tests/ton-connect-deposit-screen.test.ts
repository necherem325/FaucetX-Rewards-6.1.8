import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

const screenSource = await readFile(
  new URL("../src/screens/TonConnectDepositScreen.tsx", import.meta.url),
  "utf8",
);
const appSource = await readFile(
  new URL("../src/App.tsx", import.meta.url),
  "utf8",
);
const addressHelperSource = await readFile(
  new URL("../src/lib/tonWalletAddress.ts", import.meta.url),
  "utf8",
);
const depositStatusMigration = await readFile(
  new URL("../../../supabase/migrations/20261225080000_repair_ton_connect_payment_status_details.sql", import.meta.url),
  "utf8",
);

test("TON deposit details keeps the reference copy action without the explanatory paragraph", () => {
  assert.doesNotMatch(
    screenSource,
    /Send only the selected asset to the FaucetX Mainnet treasury/,
  );
  assert.match(screenSource, /onClick=\{\(\) => void copyReference\(\)\}/);
  assert.match(screenSource, /aria-label="Copy deposit reference"/);
  assert.match(screenSource, /Payment instructions · TON Mainnet/);
  assert.match(screenSource, /Memo: \{quote\.memo\}/);
});

test("TON Connect deposit UI puts TON first and consolidates quote expiry with live conversion", () => {
  assert.ok(screenSource.indexOf("['ton', 'TON Coin'") < screenSource.indexOf("['usdt_ton', 'USDT'"));
  assert.match(screenSource, /const logo = value === 'ton' \? '\/coin-ton\.png' : '\/coin-usdt\.png'/);
  assert.doesNotMatch(screenSource, /Separate payments|Verified payment quote/);
  assert.equal((screenSource.match(/Quote expires/g) ?? []).length, 1);
  assert.match(
    screenSource,
    /Live conversion estimate[\s\S]*Source: \{deposit\.ton_price\.provider[\s\S]*Quote expires \{new Date\(quote\.expires_at\)/,
  );
  assert.match(screenSource, /Verified payment amount: \{quote\.crypto_amount\}/);
  assert.match(screenSource, /Treasury: \{deposit\.quote_treasury_address/);
  assert.match(screenSource, /Memo: \{quote\.memo\}/);
  assert.match(screenSource, /Payment instructions · TON Mainnet/);
});

test("TON Connect deposit status reflects finality, verification availability, review, and credit", () => {
  assert.match(screenSource, /attempt_submitted_at: string \| null/);
  assert.match(screenSource, /Awaiting blockchain finality/);
  assert.match(screenSource, /Verification in progress/);
  assert.match(screenSource, /Verification temporarily unavailable/);
  assert.match(screenSource, /Underpaid — awaiting review/);
  assert.match(screenSource, /Excess payment — awaiting review/);
  assert.match(screenSource, /Advertising Balance credited/);
});

test("TON Connect deposit details include the latest underpayment transaction status", () => {
  assert.match(
    depositStatusMigration,
    /FROM private\.ton_connect_payment_transactions\s+WHERE deposit_id = p_deposit_id\s+ORDER BY created_at DESC LIMIT 1;/,
  );
  assert.match(depositStatusMigration, /'attempt_submitted_at', v_attempt\.submitted_at/);
});

test("connected wallet displays and copies the friendly address while retaining the raw wallet address", () => {
  assert.match(screenSource, /formatTonWalletAddress\(walletAddress\)/);
  assert.match(screenSource, /writeText\(friendlyWalletAddress\)/);
  assert.match(screenSource, /aria-label="Copy connected wallet address"/);
  assert.match(screenSource, /wallet_address: walletAddress/);
});

test("TON address dependencies are polyfilled before loading and isolated from app startup", () => {
  assert.ok(
    screenSource.indexOf("import '../lib/tonBufferPolyfill'") <
      screenSource.indexOf("import { formatTonWalletAddress }"),
  );
  assert.match(addressHelperSource, /from '@ton\/core'/);
  assert.match(appSource, /lazy\(\(\) =>[\s\S]*import\('\.\/screens\/TonConnectDepositScreen'\)/);
  assert.doesNotMatch(
    appSource,
    /import\s+\{\s*TonConnectDepositScreen\s*\}\s+from/,
  );
  assert.match(appSource, /TON Connect deposit unavailable/);
});
