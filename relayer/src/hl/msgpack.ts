// Minimal msgpack encoder, byte-identical to msgpack-python (what Hyperliquid hashes) for the
// shapes Hyperliquid actions use: maps with string keys in insertion order, arrays, strings,
// bools, null and integers. Strings of 32 to 255 bytes use str8 (0xd9), as msgpack-python does
// since 1.0. Numbers that carry a decimal travel as strings, so there is no float case.

export type MsgValue = null | boolean | number | bigint | string | MsgValue[] | { [k: string]: MsgValue };

export function msgpack(value: MsgValue): Uint8Array {
  const out: number[] = [];
  pack(value, out);
  return Uint8Array.from(out);
}

function be(n: bigint, bytes: number, out: number[]): void {
  for (let i = bytes - 1; i >= 0; i--) out.push(Number((n >> BigInt(8 * i)) & 0xffn));
}

function header(count: number, fix: number, tag16: number, tag32: number, out: number[]): void {
  if (count < 16) out.push(fix | count);
  else if (count <= 0xffff) { out.push(tag16); be(BigInt(count), 2, out); }
  else { out.push(tag32); be(BigInt(count), 4, out); }
}

function packInt(v: bigint, out: number[]): void {
  if (v >= 0n) {
    if (v < 0x80n) out.push(Number(v));
    else if (v <= 0xffn) { out.push(0xcc); be(v, 1, out); }
    else if (v <= 0xffffn) { out.push(0xcd); be(v, 2, out); }
    else if (v <= 0xffffffffn) { out.push(0xce); be(v, 4, out); }
    else if (v <= 0xffffffffffffffffn) { out.push(0xcf); be(v, 8, out); }
    else throw new Error("msgpack: integer above u64");
  } else {
    const u = (bits: number) => (v + (1n << BigInt(bits))) & ((1n << BigInt(bits)) - 1n);
    if (v >= -32n) out.push(Number(u(8)));
    else if (v >= -0x80n) { out.push(0xd0); be(u(8), 1, out); }
    else if (v >= -0x8000n) { out.push(0xd1); be(u(16), 2, out); }
    else if (v >= -0x80000000n) { out.push(0xd2); be(u(32), 4, out); }
    else if (v >= -(1n << 63n)) { out.push(0xd3); be(u(64), 8, out); }
    else throw new Error("msgpack: integer below i64");
  }
}

function pack(value: MsgValue, out: number[]): void {
  if (value === null) { out.push(0xc0); return; }
  if (typeof value === "boolean") { out.push(value ? 0xc3 : 0xc2); return; }
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value)) throw new Error(`msgpack: ${value} is not a safe integer; send decimals as strings`);
    packInt(BigInt(value), out);
    return;
  }
  if (typeof value === "bigint") { packInt(value, out); return; }
  if (typeof value === "string") {
    const bytes = new TextEncoder().encode(value);
    const n = bytes.length;
    if (n < 32) out.push(0xa0 | n);
    else if (n <= 0xff) { out.push(0xd9, n); }
    else if (n <= 0xffff) { out.push(0xda); be(BigInt(n), 2, out); }
    else { out.push(0xdb); be(BigInt(n), 4, out); }
    for (const b of bytes) out.push(b);
    return;
  }
  if (Array.isArray(value)) {
    header(value.length, 0x90, 0xdc, 0xdd, out);
    for (const item of value) pack(item, out);
    return;
  }
  const entries = Object.entries(value);
  header(entries.length, 0x80, 0xde, 0xdf, out);
  for (const [k, v] of entries) { pack(k, out); pack(v, out); }
}
