import assert from 'node:assert/strict';
import test from 'node:test';
import { promiseWithTimeout } from '../src/lib/promiseWithTimeout.ts';

test('promiseWithTimeout returns a completed startup operation', async () => {
  assert.equal(await promiseWithTimeout(Promise.resolve('ready'), 100, 'timed out'), 'ready');
});

test('promiseWithTimeout rejects when startup does not complete in time', async () => {
  const pending = new Promise<never>(() => {});
  await assert.rejects(
    promiseWithTimeout(pending, 5, 'startup timed out'),
    /startup timed out/,
  );
});
