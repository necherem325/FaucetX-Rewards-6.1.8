const PUBLIC_HTTPS_HOST = /^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$/;

export function parsePostAdUrl(value: string): string | null {
  try {
    const url = new URL(value.trim());
    if (
      url.protocol !== 'https:' ||
      url.port ||
      !PUBLIC_HTTPS_HOST.test(url.hostname) ||
      url.username ||
      url.password
    ) return null;
    return url.toString();
  } catch {
    return null;
  }
}

export const POST_AD_IMAGE_MAX_BYTES = 5 * 1024 * 1024;

export function detectPostAdImageContentType(
  bytes: Uint8Array,
): 'image/png' | 'image/jpeg' | 'image/webp' | null {
  if (
    bytes.length >= 8 &&
    bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47 &&
    bytes[4] === 0x0d && bytes[5] === 0x0a && bytes[6] === 0x1a && bytes[7] === 0x0a
  ) return 'image/png';
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return 'image/jpeg';
  }
  if (
    bytes.length >= 12 &&
    String.fromCharCode(...bytes.slice(0, 4)) === 'RIFF' &&
    String.fromCharCode(...bytes.slice(8, 12)) === 'WEBP'
  ) return 'image/webp';
  return null;
}

function toUnits(value: number, decimals: number): bigint | null {
  if (!Number.isFinite(value)) return null;
  const match = String(value).match(/^([+-]?)(\d*)(?:\.(\d*))?(?:e([+-]?\d+))?$/i);
  if (!match) return null;
  const sign = match[1] === '-' ? -1n : 1n;
  const digits = `${match[2] || '0'}${match[3] || ''}`;
  const exponent = Number(match[4] ?? 0);
  const decimalPlaces = (match[3] || '').length - exponent;
  const shift = decimals - decimalPlaces;
  let units = BigInt(digits || '0');
  if (shift >= 0) {
    units *= 10n ** BigInt(shift);
  } else {
    const divisor = 10n ** BigInt(-shift);
    units = (units + divisor / 2n) / divisor;
  }
  return sign * units;
}

export type PostAdCostAllocation = {
  totalCostPerViewUsd: number;
  platformChargeUsd: number;
  userRewardUsd: number;
  userRewardFcx: number;
};

export function calculatePostAdCostAllocation(
  totalCostPerViewUsd: number,
  minimumTotalCostUsd: number,
  platformChargeUsd: number,
  usdPerFcx: number,
): PostAdCostAllocation | null {
  if (
    totalCostPerViewUsd <= 0 ||
    minimumTotalCostUsd <= 0 ||
    platformChargeUsd < 0 ||
    platformChargeUsd >= minimumTotalCostUsd ||
    totalCostPerViewUsd < minimumTotalCostUsd ||
    totalCostPerViewUsd <= platformChargeUsd ||
    usdPerFcx <= 0
  ) return null;
  const costUnits = toUnits(totalCostPerViewUsd, 4);
  const minimumUnits = toUnits(minimumTotalCostUsd, 4);
  const chargeUnits = toUnits(platformChargeUsd, 4);
  const rateUnits = toUnits(usdPerFcx, 8);
  if (
    costUnits === null || minimumUnits === null || chargeUnits === null ||
    rateUnits === null || costUnits < minimumUnits || rateUnits <= 0
  ) return null;
  const rewardUsdUnits = costUnits - chargeUnits;
  const rewardFcxUnits = (rewardUsdUnits * 100_000_000n + rateUnits / 2n) / rateUnits;
  if (rewardFcxUnits <= 0n) return null;
  return {
    totalCostPerViewUsd: Number(costUnits) / 10_000,
    platformChargeUsd: Number(chargeUnits) / 10_000,
    userRewardUsd: Number(rewardUsdUnits) / 10_000,
    userRewardFcx: Number(rewardFcxUnits) / 10_000,
  };
}

export function estimatePostAdViewsFromCost(
  budgetUsd: number,
  totalCostPerViewUsd: number,
  minimumTotalCostUsd: number,
  platformChargeUsd: number,
  usdPerFcx: number,
) {
  const empty = {
    maxViews: 0,
    rewardCostFcx: 0,
    estimatedCostUsd: 0,
    rewardUsdPerView: 0,
    rewardFcxPerView: 0,
    totalCostPerViewUsd: 0,
    platformChargeUsd: 0,
  };
  if (budgetUsd <= 0) return empty;
  const budgetUnits = toUnits(budgetUsd, 4);
  const allocation = calculatePostAdCostAllocation(
    totalCostPerViewUsd,
    minimumTotalCostUsd,
    platformChargeUsd,
    usdPerFcx,
  );
  const totalCostUnits = toUnits(totalCostPerViewUsd, 4);
  const rewardUnits = allocation ? toUnits(allocation.userRewardFcx, 4) : null;
  if (!allocation || budgetUnits === null || totalCostUnits === null || rewardUnits === null) return empty;
  if (totalCostUnits <= 0n) return empty;
  const maxViews = budgetUnits / totalCostUnits;
  if (maxViews > BigInt(Number.MAX_SAFE_INTEGER)) return empty;
  const views = Number(maxViews);
  return {
    maxViews: views,
    rewardCostFcx: Number(rewardUnits * maxViews) / 10_000,
    estimatedCostUsd: Number(totalCostUnits * maxViews) / 10_000,
    rewardUsdPerView: allocation.userRewardUsd,
    rewardFcxPerView: allocation.userRewardFcx,
    totalCostPerViewUsd: allocation.totalCostPerViewUsd,
    platformChargeUsd: allocation.platformChargeUsd,
  };
}
