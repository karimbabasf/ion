#!/usr/bin/env bash
# Writes src/config.rs from the program agent's deploy.json, so the image (and PCR0) commits to the
# program id and the MXE key.   scripts/bake-config.sh ../../ion-g2/program/deploy.json
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - "$1" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
pid, mxe, off = d["program_id"], d["mxe_x25519"], int(d["cluster_offset"])
assert re.fullmatch(r"[1-9A-HJ-NP-Za-km-z]{32,44}", pid), pid
assert re.fullmatch(r"[0-9a-f]{64}", mxe), mxe
mxe_bytes = ", ".join("0x" + mxe[i:i + 2] for i in range(0, 64, 2))
open("src/config.rs", "w").write(f'''//! Values baked into the enclave image, so PCR0 commits to them (docs/g2-design.md, Watcher).
//! Generated from program/deploy.json by `scripts/bake-config.sh`; do not edit by hand.

/// False: these are the deployed program's values.
pub const PLACEHOLDER: bool = false;
/// The `ion` program on Solana devnet.
pub const PROGRAM_ID: &str = "{pid}";
/// The MXE's X25519 public key (cluster offset {off}).
pub const MXE_X25519: [u8; 32] = [{mxe_bytes}];
pub const CLUSTER_OFFSET: u32 = {off};
''')
print(f"baked program {pid}, mxe {mxe}")
PY
