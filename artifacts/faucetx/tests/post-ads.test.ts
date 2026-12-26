import assert from 'node:assert/strict';
import test from 'node:test';
import { calculatePostAdCostAllocation, detectPostAdImageContentType, estimatePostAdViewsFromCost, POST_AD_IMAGE_MAX_BYTES, parsePostAdUrl } from '../src/lib/postAdValidation.ts';

test('Post Ad URLs accept public HTTPS domains and reject unsafe or unsupported formats', () => {
  assert.equal(parsePostAdUrl(' https://example.com/posts/123?source=faucetx '), 'https://example.com/posts/123?source=faucetx');
  for (const url of [
    'http://example.com/post',
    'https://localhost/post',
    'https://192.168.1.2/post',
    'https://user:pass@example.com/post',
    'https://example.com:8443/post',
    'javascript:alert(1)',
    'not a URL',
  ]) {
    assert.equal(parsePostAdUrl(url), null, url);
  }
});

test('Post Ad images require supported byte signatures and are limited to 5 MB', () => {
  assert.equal(POST_AD_IMAGE_MAX_BYTES, 5_242_880);
  assert.equal(detectPostAdImageContentType(
    new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
  ), 'image/png');
  assert.equal(detectPostAdImageContentType(
    new Uint8Array([0xff, 0xd8, 0xff]),
  ), 'image/jpeg');
  assert.equal(detectPostAdImageContentType(
    new TextEncoder().encode('RIFFxxxxWEBP'),
  ), 'image/webp');
  assert.equal(detectPostAdImageContentType(new TextEncoder().encode('not an image')), null);
});

test('total advertiser cost is divided into user reward and platform charge', () => {
  assert.deepEqual(calculatePostAdCostAllocation(0.005, 0.005, 0.0019, 0.001), {
    totalCostPerViewUsd: 0.005,
    platformChargeUsd: 0.0019,
    userRewardUsd: 0.0031,
    userRewardFcx: 3.1,
  });
  assert.deepEqual(calculatePostAdCostAllocation(0.01, 0.005, 0.0019, 0.001), {
    totalCostPerViewUsd: 0.01,
    platformChargeUsd: 0.0019,
    userRewardUsd: 0.0081,
    userRewardFcx: 8.1,
  });
});

test('minimum cost, positive reward, budget reservation, and maximum views use exact decimal amounts', () => {
  assert.equal(calculatePostAdCostAllocation(0.0049, 0.005, 0.0019, 0.001), null);
  assert.equal(calculatePostAdCostAllocation(0.005, 0.005, 0.005, 0.001), null);
  assert.deepEqual(estimatePostAdViewsFromCost(0.1, 0.005, 0.005, 0.0019, 0.001), {
    maxViews: 20,
    rewardCostFcx: 62,
    estimatedCostUsd: 0.1,
    rewardUsdPerView: 0.0031,
    rewardFcxPerView: 3.1,
    totalCostPerViewUsd: 0.005,
    platformChargeUsd: 0.0019,
  });
  assert.equal(
    estimatePostAdViewsFromCost(0.1, 0.01, 0.005, 0.0019, 0.001).maxViews,
    10,
  );
});
