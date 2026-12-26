import assert from 'node:assert/strict';
import test from 'node:test';
import { detectPostAdImageContentType, estimatePostAdViews, estimatePostAdViewsWithCharge, POST_AD_IMAGE_MAX_BYTES, parsePostAdUrl } from '../src/lib/postAdValidation.ts';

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

test('Post Ad view estimates use the four-decimal USD reward cost and cap to budget', () => {
  assert.deepEqual(estimatePostAdViews(1.01, 25, 0.001), {
    maxViews: 40,
    rewardCostFcx: 1000,
    estimatedCostUsd: 1,
  });

  test('Post Ad maximum views include the platform charge using decimal arithmetic', () => {
    assert.deepEqual(estimatePostAdViewsWithCharge(0.1, 3.1, 0.001, 0.0019), {
      maxViews: 20,
      rewardCostFcx: 62,
      estimatedCostUsd: 0.1,
      rewardUsdPerView: 0.0031,
      totalCostPerViewUsd: 0.005,
    });
    assert.equal(estimatePostAdViewsWithCharge(0.1, 25, 0.001, 0.0019).maxViews, 3);
  });
  assert.deepEqual(estimatePostAdViews(0.01, 25, 0.001), {
    maxViews: 0,
    rewardCostFcx: 0,
    estimatedCostUsd: 0,
  });
});
