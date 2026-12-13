// Deposit screening hook. The relayer calls it before it co-signs a deposit; the program also
// refuses any depositor with a Denied account (set with `deny`). A sanctions API (TRM,
// Chainalysis) plugs in behind the same function; today the list is a local JSON file.
import fs from "node:fs";
import path from "node:path";

export type Verdict = { allowed: boolean; reason?: string };

const LIST = path.resolve(path.dirname(new URL(import.meta.url).pathname), "../denylist.json");

export function loadDenylist(file = LIST): Set<string> {
  if (!fs.existsSync(file)) return new Set();
  const j = JSON.parse(fs.readFileSync(file, "utf8")) as { addresses: string[] };
  return new Set(j.addresses.map((a) => a.trim()));
}

export function screenDeposit(address: string, list = loadDenylist()): Verdict {
  return list.has(address) ? { allowed: false, reason: "address is on the denylist" } : { allowed: true };
}
