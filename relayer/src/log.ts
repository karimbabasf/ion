// Relayer storage and logs. Rule: ids, transaction signatures, counts and timings only. Never a
// price, a size, a ciphertext or a key. Storage is one JSONL file; logs go to stdout (the systemd
// journal on the host).
import { appendFileSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";

export type Field = string | number | boolean | null | undefined | Array<string | number>;
export type Row = Record<string, Field>;

let storePath: string | undefined;

export function openStore(path: string): void {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  storePath = path;
}

/** Append one row to storage and echo it to the log. */
export function record(kind: string, row: Row = {}): void {
  const line = JSON.stringify({ ts: Date.now(), kind, ...row });
  if (storePath) appendFileSync(storePath, line + "\n", { mode: 0o600 });
  console.log(line);
}

/** Log only (not stored). */
export function log(kind: string, row: Row = {}): void {
  console.log(JSON.stringify({ ts: Date.now(), kind, ...row }));
}

/** Error text from venues and RPCs can echo inputs; keep a short, single-line form. */
export function errText(e: unknown): string {
  const s = e instanceof Error ? e.message : String(e);
  return s.replace(/\s+/g, " ").slice(0, 300);
}
