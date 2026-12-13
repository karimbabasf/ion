// Hyperliquid TESTNET only. Show the balances of Ion's two test wallets, and with
// --send <amount> move USDC from wallet 1 to wallet 2 with a signed usdSend.
//
//   node hyperliquid/usd-send.mjs              # balances only
//   node hyperliquid/usd-send.mjs --send 10    # usdSend 10 USDC, 1 -> 2
//   node hyperliquid/usd-send.mjs --send 50 --to 0xabc...   # 1 -> any testnet address
//
// A first transfer to a brand-new address costs 1 USDC (activation): it arrives 1 short.
// Keys: Keychain ion-hl-testnet-wallet-1 and -2 (account "ion").
// The EIP-712 digest is built by hand because the type name contains a colon.
import { execFileSync } from "child_process";
import { AbiCoder, Wallet, concat, keccak256, toUtf8Bytes } from "ethers";

const API = "https://api.hyperliquid-testnet.xyz";
const key = (n) =>
  execFileSync("security", ["find-generic-password", "-s", `ion-hl-testnet-wallet-${n}`, "-a", "ion", "-w"])
    .toString()
    .trim();
const w1 = new Wallet(key(1));
const w2 = new Wallet(key(2));

const post = async (path, body) => {
  const res = await fetch(API + path, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  return res.json();
};
const usdc = async (user) => {
  const s = await post("/info", { type: "clearinghouseState", user });
  return Number(s.withdrawable ?? 0);
};
const show = async (label) => {
  const [a, b] = await Promise.all([usdc(w1.address), usdc(w2.address)]);
  console.log(`${label}: wallet1 ${w1.address} = ${a} USDC, wallet2 ${w2.address} = ${b} USDC`);
  return [a, b];
};

// EIP-712 for Hyperliquid user-signed actions (signatureChainId 0x66eee = 421614).
const abi = AbiCoder.defaultAbiCoder();
const h = (s) => keccak256(toUtf8Bytes(s));
const DOMAIN = keccak256(
  abi.encode(
    ["bytes32", "bytes32", "bytes32", "uint256", "address"],
    [
      h("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
      h("HyperliquidSignTransaction"),
      h("1"),
      421614,
      "0x0000000000000000000000000000000000000000",
    ],
  ),
);
const USD_SEND_TYPE = h(
  "HyperliquidTransaction:UsdSend(string hyperliquidChain,string destination,string amount,uint64 time)",
);

async function usdSend(from, destination, amount) {
  const time = Date.now();
  const action = {
    type: "usdSend",
    signatureChainId: "0x66eee",
    hyperliquidChain: "Testnet",
    destination,
    amount,
    time,
  };
  const struct = keccak256(
    abi.encode(
      ["bytes32", "bytes32", "bytes32", "bytes32", "uint64"],
      [USD_SEND_TYPE, h(action.hyperliquidChain), h(destination), h(amount), time],
    ),
  );
  const sig = from.signingKey.sign(keccak256(concat(["0x1901", DOMAIN, struct])));
  return post("/exchange", {
    action,
    nonce: time,
    signature: { r: sig.r, s: sig.s, v: sig.v },
  });
}

const before = await show("before");
const i = process.argv.indexOf("--send");
if (i > 0) {
  const amount = process.argv[i + 1];
  if (!/^\d+(\.\d+)?$/.test(amount ?? "")) throw new Error("--send needs an amount, e.g. --send 10");
  const t0 = Date.now();
  const j = process.argv.indexOf("--to");
  const to = j > 0 ? process.argv[j + 1] : w2.address;
  if (!/^0x[0-9a-fA-F]{40}$/.test(to ?? "")) throw new Error("--to needs a 0x address");
  const res = await usdSend(w1, to.toLowerCase(), amount);
  if (j > 0) console.log(`sent to ${to}: ${await usdc(to)} USDC now`);
  console.log(`usdSend ${amount} USDC -> ${JSON.stringify(res)} in ${Date.now() - t0} ms`);
  const after = await show("after");
  console.log(`wallet2 change: ${(after[1] - before[1]).toFixed(6)} USDC, wallet1 change: ${(after[0] - before[0]).toFixed(6)} USDC`);
}
