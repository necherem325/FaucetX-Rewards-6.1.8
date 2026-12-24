import assert from 'node:assert/strict';
import test from 'node:test';
import { Address } from '@ton/core';
import { formatTonWalletAddress } from '../src/lib/tonWalletAddress.ts';

test('friendly non-bounceable wallet addresses decode to their original Mainnet raw address', () => {
  for (const fill of [0, 1, 127, 255]) {
    const rawAddress = new Address(0, Buffer.alloc(32, fill));
    const friendlyAddress = formatTonWalletAddress(rawAddress.toRawString());

    assert.match(friendlyAddress, /^UQ/);
    assert.equal(
      Address.parse(friendlyAddress).toRawString(),
      rawAddress.toRawString(),
    );
  }
});

test('a valid mainnet raw wallet address converts to a reversible UQ address', () => {
  const rawAddress = '0:e55fc4d8c1772e28501ce2c14f83917dff98339bd0ba94cee71baae6ebee3be6';
  const friendlyAddress = formatTonWalletAddress(rawAddress);

  assert.ok(friendlyAddress);
  assert.match(friendlyAddress, /^UQ/);
  assert.equal(Address.parse(friendlyAddress).toRawString(), rawAddress);
});

test('invalid wallet addresses do not throw during presentation formatting', () => {
  const loggedErrors: unknown[][] = [];
  const originalError = console.error;
  console.error = (...args: unknown[]) => loggedErrors.push(args);

  try {
    assert.equal(formatTonWalletAddress('not-a-ton-address'), null);
    assert.equal(loggedErrors.length, 1);
    assert.equal(loggedErrors[0].includes('not-a-ton-address'), false);
  } finally {
    console.error = originalError;
  }
});
