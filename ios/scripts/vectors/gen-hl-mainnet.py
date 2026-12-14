"""Mainnet signing vectors from hyperliquid-python-sdk 0.24.1 (is_mainnet=True), for the actions
Ion signs. The throwaway key is the one in the SDK's tests/signing_test.py. Prints JSON."""
import json
from decimal import Decimal

import eth_account
from eth_utils import to_hex
from hyperliquid.utils.signing import (
    action_hash, float_to_wire, order_wires_to_order_action, sign_agent, sign_l1_action,
    sign_usd_transfer_action,
)

KEY = "0x0123456789012345678901234567890123456789012345678901234567890123"
w = eth_account.Account.from_key(KEY)
out = {"sdk": "hyperliquid-python-sdk 0.24.1", "key_address": w.address.lower()}

# Self-check first: the SDK's own mainnet vector for test_l1_action_signing_matches.
s = sign_l1_action(w, {"type": "dummy", "num": 100000000000}, None, 0, None, True)
assert s["r"] == "0x53749d5b30552aeb2fca34b530185976545bb22d0b3ce6f62e31be961a59298", s
assert s["v"] == 27


def order(a, b, p, sz, r, tif):
    return order_wires_to_order_action([{"a": a, "b": b, "p": p, "s": sz, "r": r, "t": {"limit": {"tif": tif}}}])


def l1(name, action, nonce):
    sig = sign_l1_action(w, action, None, nonce, None, True)
    out[name] = {"action": action, "nonce": nonce, "hash": to_hex(action_hash(action, None, nonce, None)), "sig": sig}


# The watcher's fire on mainnet BTC (asset 0): reduce-only IOC sell at the 5% bound.
l1("mainnet_btc_ioc_close", order(0, False, float_to_wire(85500.0), float_to_wire(0.00123), True, "Ioc"), 1733000000000)
# The same close shape as the testnet vectors (asset 3), mainnet column.
l1("mainnet_ioc_close_asset3", order(3, False, float_to_wire(91234.0), float_to_wire(0.00123), True, "Ioc"), 1733000000000)
l1("mainnet_cancel", {"type": "cancel", "cancels": [{"a": 3, "o": 123456789}]}, 1733000000001)
l1("mainnet_update_leverage", {"type": "updateLeverage", "asset": 3, "isCross": True, "leverage": 10}, 1700000000123)

agent = "0x5e9ee1089755c3435139848e47e6635505d5a13a"
for label, name in (("mainnet_approve_agent_named", "ion"), ("mainnet_approve_agent_empty", "")):
    a = {"type": "approveAgent", "agentAddress": agent, "agentName": name, "nonce": 1700000000000}
    sig = sign_agent(w, a, True)
    out[label] = {"action": a, "sig": sig}

u = {"destination": "0x5e9ee1089755c3435139848e47e6635505d5a13a", "amount": "1", "time": 1687816341423}
out["mainnet_usd_send"] = {"action": u, "sig": sign_usd_transfer_action(w, dict(u), True)}
# The SDK's own testnet usdSend vector, re-run: proves this environment matches the vendor's.
t = sign_usd_transfer_action(w, dict(u), False)
assert t["r"] == "0x637b37dd731507cdd24f46532ca8ba6eec616952c56218baeff04144e4a77073", t
print(json.dumps(out, indent=1))
