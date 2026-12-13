// Prices and sizes as Hyperliquid's wire wants them, in the program's unit: value * 1e8 as a
// bigint. Every number is a string on the wire and the string is hashed before it is signed, so
// "1.50" and "1.5" are different orders. Integer arithmetic keeps float noise out of signatures.

export const E8 = 100_000_000n;

/** "91234.5" -> 9123450000000n. Throws on more than 8 decimals or non-numbers. */
export function toE8(text: string): bigint {
  const m = /^(\d+)(?:\.(\d{1,8}))?$/.exec(text.trim());
  if (!m) throw new Error(`not a non-negative decimal with at most 8 places: ${text}`);
  return BigInt(m[1]) * E8 + BigInt((m[2] ?? "").padEnd(8, "0"));
}

/** Loose parse for venue numbers that may carry more than 8 decimals: truncates past 8. */
export function parseE8(text: string): bigint {
  const [i, f = ""] = text.trim().split(".");
  return toE8(f ? `${i}.${f.slice(0, 8)}` : i);
}

/** Plain decimal text: no exponent, no trailing zeros, "0" for zero. */
export function wire(v: bigint): string {
  if (v < 0n) throw new Error("negative wire value");
  const i = v / E8;
  const f = (v % E8).toString().padStart(8, "0").replace(/0+$/, "");
  return f ? `${i}.${f}` : `${i}`;
}

const pow10 = (n: number) => 10n ** BigInt(n);

function roundTo(v: bigint, decimals: number, mode: "down" | "up"): bigint {
  const unit = pow10(8 - decimals);
  const rem = v % unit;
  if (rem === 0n) return v;
  return mode === "down" ? v - rem : v - rem + unit;
}

/**
 * A valid perp price near `px`: at most 5 significant figures and at most `6 - szDecimals`
 * decimals; an integer is always valid. A buy limit is the most it may pay, so it rounds down; a
 * sell limit is the least it may take, so it rounds up. Same rule as ios HLWire.validPrice.
 */
export function validPrice(px: bigint, szDecimals: number, isBuy: boolean): bigint {
  if (px <= 0n) throw new Error("price must be positive");
  const whole = px / E8;
  let bySig: number;
  if (whole > 0n) bySig = 5 - whole.toString().length;
  else {
    const frac = (px % E8).toString().padStart(8, "0");
    bySig = 5 + (frac.length - frac.replace(/^0+/, "").length);
  }
  const scale = Math.max(0, Math.min(Math.max(0, 6 - szDecimals), bySig));
  return roundTo(px, scale, isBuy ? "down" : "up");
}

/** Size floored to the coin's lot: rounding toward zero can only make a position smaller. */
export function floorSize(sz: bigint, szDecimals: number): bigint {
  const floored = roundTo(sz, szDecimals, "down");
  if (floored <= 0n) throw new Error(`size rounds to zero at ${szDecimals} decimals`);
  return floored;
}

/** price * (1 +/- bps / 10000), on the grid, rounded in the safe direction for the side. */
export function slipped(px: bigint, isBuy: boolean, bps: number, szDecimals: number): bigint {
  const raw = isBuy ? (px * BigInt(10_000 + bps)) / 10_000n : (px * BigInt(10_000 - bps) + 9_999n) / 10_000n;
  return validPrice(raw, szDecimals, isBuy);
}
