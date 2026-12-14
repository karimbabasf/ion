"""Mainnet user-signed vectors with signatureChainId 0xa4b1 (config/networks.json mainnet), computed
by the SDK's own EIP-712 path: sign_inner(wallet, user_signed_payload(...)). sign_user_signed_action
hardcodes 0x66eee, so this calls the two functions it wraps with the same type tables."""
import json
import eth_account
from hyperliquid.utils.signing import USD_SEND_SIGN_TYPES, sign_inner, user_signed_payload

w = eth_account.Account.from_key("0x0123456789012345678901234567890123456789012345678901234567890123")
AGENT_TYPES = [{"name": "hyperliquidChain", "type": "string"}, {"name": "agentAddress", "type": "address"},
               {"name": "agentName", "type": "string"}, {"name": "nonce", "type": "uint64"}]
out = {}
def sign(types, primary, action):
    return sign_inner(w, user_signed_payload(primary, types, action))
# Self-check: with 0x66eee this path reproduces the SDK's testnet usdSend vector.
t = sign(USD_SEND_SIGN_TYPES, "HyperliquidTransaction:UsdSend", {"destination": "0x5e9ee1089755c3435139848e47e6635505d5a13a", "amount": "1", "time": 1687816341423, "signatureChainId": "0x66eee", "hyperliquidChain": "Testnet"})
assert t["r"] == "0x637b37dd731507cdd24f46532ca8ba6eec616952c56218baeff04144e4a77073", t
for name in ("ion", ""):
    a = {"type": "approveAgent", "agentAddress": "0x5e9ee1089755c3435139848e47e6635505d5a13a", "agentName": name, "nonce": 1700000000000, "signatureChainId": "0xa4b1", "hyperliquidChain": "Mainnet"}
    out["approve_agent_" + (name or "empty")] = sign(AGENT_TYPES, "HyperliquidTransaction:ApproveAgent", a)
u = {"destination": "0x5e9ee1089755c3435139848e47e6635505d5a13a", "amount": "1", "time": 1687816341423, "signatureChainId": "0xa4b1", "hyperliquidChain": "Mainnet"}
out["usd_send"] = sign(USD_SEND_SIGN_TYPES, "HyperliquidTransaction:UsdSend", u)
print(json.dumps(out))
