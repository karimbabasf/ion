// A stand-in for the relayer's control listener, for watcher tests only (the real relayer is
// relayer/). Listens on 127.0.0.1:7000, logs every line the enclave sends with the gap between
// heartbeats, and on --attest asks for an attestation document after hello and saves it.
//
//   node stub-relayer.mjs [--attest out.json] [--refresh-every 60]
//
// out.json gets {x25519, nonce, doc_b64} for verify/attestation.ts.
import { createServer } from "node:net";
import { randomBytes } from "node:crypto";
import { writeFileSync } from "node:fs";

const args = process.argv.slice(2);
const opt = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const attestOut = opt("--attest");
const refreshEvery = Number(opt("--refresh-every") ?? 0);
const stamp = () => new Date().toISOString();

createServer((sock) => {
  console.log(`${stamp()} enclave connected`);
  let buf = "";
  let lastHb = 0;
  let hello = null;
  let nonce = null;
  let timer = null;
  const send = (m) => sock.write(JSON.stringify(m) + "\n");
  if (refreshEvery > 0) timer = setInterval(() => send({ type: "refresh", rid: `r${Date.now()}` }), refreshEvery * 1000);
  sock.on("data", (d) => {
    buf += d.toString();
    let i;
    while ((i = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, i);
      buf = buf.slice(i + 1);
      let m;
      try {
        m = JSON.parse(line);
      } catch {
        console.log(`${stamp()} non-JSON line (${line.length} bytes)`);
        continue;
      }
      if (m.type === "hb") {
        const now = Date.now();
        const gap = lastHb ? `${now - lastHb} ms` : "first";
        lastHb = now;
        console.log(`${stamp()} hb seq=${m.seq} gap=${gap} stops=${m.stops} ids=${JSON.stringify(m.ids ?? null)} secret=${m.secret_state} mark_age_ms=${JSON.stringify(m.mark_age_ms)}`);
      } else if (m.type === "hello") {
        hello = m;
        console.log(`${stamp()} hello x25519=${m.x25519} secret_state=${m.secret_state} store_secret=${m.store_secret ? `offered nonce=${m.store_secret.nonce}` : "none"}`);
        if (attestOut) {
          nonce = randomBytes(32).toString("hex");
          send({ type: "attest", rid: "attest-1", nonce });
        }
      } else if (m.type === "resp" && m.rid === "attest-1" && attestOut) {
        if (m.doc) {
          writeFileSync(attestOut, JSON.stringify({ x25519: hello.x25519, nonce, doc_b64: m.doc }, null, 1) + "\n");
          console.log(`${stamp()} attestation doc ${Buffer.from(m.doc, "base64").length} bytes saved to ${attestOut}`);
        } else {
          console.log(`${stamp()} attest failed: ${m.err}`);
        }
      } else {
        console.log(`${stamp()} ${line.slice(0, 300)}`);
      }
    }
  });
  sock.on("close", () => {
    if (timer) clearInterval(timer);
    console.log(`${stamp()} enclave disconnected`);
  });
  sock.on("error", (e) => console.log(`${stamp()} socket error ${e.message}`));
}).listen(7000, "127.0.0.1", () => console.log(`${stamp()} stub relayer on 127.0.0.1:7000`));
