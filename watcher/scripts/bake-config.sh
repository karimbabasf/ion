#!/usr/bin/env bash
# Writes src/config.rs from config/networks.json (G6's shared network config), so each image (and
# its PCR0) commits to its profile's program id, MXE key, coins and control port.
#   scripts/bake-config.sh [path/to/networks.json]     default: ../config/networks.json
# A profile whose mxe_x25519 is null (not deployed) is baked as a placeholder: an image built for it
# can be measured but refuses to run. Hyperliquid hosts and Solana hosts come from src/network.rs;
# the file's values must agree with them or this script stops.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - "${1:-../config/networks.json}" <<'PY'
import json, re, sys

d = json.load(open(sys.argv[1]))
HL = {"testnet": ("Testnet", "https://api.hyperliquid-testnet.xyz", "Testnet"),
      "mainnet": ("Mainnet", "https://api.hyperliquid.xyz", "Mainnet")}
SOL = {"devnet": ("Devnet", "api.devnet.solana.com"), "mainnet-beta": ("Mainnet", "api.mainnet-beta.solana.com")}
FEATURE = {"devnet": None, "staging": "staging", "mainnet": "mainnet"}
B58 = r"[1-9A-HJ-NP-Za-km-z]{32,44}"


def profile(name):
    p = d[name]
    hl_variant, hl_api, hl_chain = HL[p["hl_network"]]
    assert p["hl_api"] == hl_api and p["hl_chain"] == hl_chain, (name, p["hl_api"], p["hl_chain"])
    sol_variant, sol_host = SOL[p["solana_cluster"]]
    assert p["solana_rpc_host"] == sol_host, (name, p["solana_rpc_host"])
    assert p["cargo_feature"] == FEATURE[name], (name, p["cargo_feature"])
    assert re.fullmatch(B58, p["program_id"]), p["program_id"]
    mxe = p["mxe_x25519"]
    placeholder = mxe is None
    if placeholder:
        mxe = "00" * 32
    assert re.fullmatch(r"[0-9a-f]{64}", mxe), mxe
    coins = sorted(p["coins"], key=lambda c: c["index"])
    assert [c["index"] for c in coins] == list(range(len(coins))) and 0 < len(coins) <= 4, coins
    for c in coins:
        assert re.fullmatch(r"[A-Z0-9]{1,8}", c["name"]) and 0 <= int(c["hl_asset"]) < 2**32, c
    control = int(p["relayer"]["control_port"])
    assert 1024 <= control < 65536, control
    mxe_bytes = ", ".join("0x" + mxe[i:i + 2] for i in range(0, 64, 2))
    coin_lines = "\n".join(f'        CoinPin {{ index: {c["index"]}, name: "{c["name"]}", hl_asset: {int(c["hl_asset"])} }},' for c in coins)
    return f'''pub const {name.upper()}: Profile = Profile {{
    name: "{name}",
    hl: Hl::{hl_variant},
    solana: Solana::{sol_variant},
    program_id: "{p["program_id"]}",
    mxe_x25519: [{mxe_bytes}],
    cluster_offset: {int(p["cluster_offset"])},
    control_port: {control},
    coins: &[
{coin_lines}
    ],
    placeholder: {"true" if placeholder else "false"},
}};
'''


body = "\n".join(profile(n) for n in ("devnet", "staging", "mainnet"))
open("src/config.rs", "w").write(f'''//! Values baked into the enclave image, so PCR0 commits to them (docs/g2-design.md, Watcher).
//! Generated from config/networks.json by `scripts/bake-config.sh`; do not edit by hand.
//! One cargo feature selects the profile an image serves: none for devnet, `staging`, `mainnet`.

use crate::network::{{CoinPin, Hl, Profile, Solana}};

{body}
#[cfg(all(feature = "staging", feature = "mainnet"))]
compile_error!("one network per image: features `staging` and `mainnet` exclude each other");

#[cfg(feature = "mainnet")]
pub const ACTIVE: &Profile = &MAINNET;
#[cfg(all(feature = "staging", not(feature = "mainnet")))]
pub const ACTIVE: &Profile = &STAGING;
#[cfg(not(any(feature = "staging", feature = "mainnet")))]
pub const ACTIVE: &Profile = &DEVNET;

// A profile that pairs a Hyperliquid venue with the wrong Solana cluster does not compile.
const _: () = assert!(DEVNET.pairing_ok() && STAGING.pairing_ok() && MAINNET.pairing_ok());

pub const PLACEHOLDER: bool = ACTIVE.placeholder;
pub const PROGRAM_ID: &str = ACTIVE.program_id;
pub const MXE_X25519: [u8; 32] = ACTIVE.mxe_x25519;
pub const CLUSTER_OFFSET: u32 = ACTIVE.cluster_offset;
''')
for n in ("devnet", "staging", "mainnet"):
    print(f"baked {n}: program {d[n]['program_id']}, mxe {d[n]['mxe_x25519'] or 'none (placeholder)'}")
PY
