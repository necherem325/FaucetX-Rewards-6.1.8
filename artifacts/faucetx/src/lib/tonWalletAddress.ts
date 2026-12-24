import { Address } from '@ton/core';

export function formatTonWalletAddress(rawAddress: string): string | null {
  try {
    return Address.parse(rawAddress).toString({
      urlSafe: true,
      bounceable: false,
    });
  } catch (error) {
    const message = error instanceof Error
      ? error.message.replaceAll(rawAddress, '[redacted address]')
      : 'Unknown address parsing error';
    console.error('Unable to format connected TON wallet address:', message);
    return null;
  }
}
