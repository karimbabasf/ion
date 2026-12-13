#!/usr/bin/env bash
# Read-only check: Bridge2.batchedDepositWithPermit exists in the deployed bytecode
# on Arbitrum One (mainnet bridge) and Arbitrum Sepolia (testnet bridge).
# Needs: cast (Foundry). No keys, no transactions.
# Usage: ./bridge2_selector.sh > bridge2_selector.out.txt
set -u

SIG='batchedDepositWithPermit((address,uint64,uint64,(uint256,uint256,uint8))[])'
SEL=$(cast sig "$SIG")
echo "signature: $SIG"
echo "selector:  $SEL (computed locally with cast sig)"
echo "keccak256: $(cast keccak "$SIG")"
echo

check() { # name rpc address
  local name=$1 rpc=$2 addr=$3
  local code
  code=$(cast code --rpc-url "$rpc" "$addr")
  local bytes=$(( (${#code} - 2) / 2 ))
  echo "## $name $addr via $rpc"
  echo "chainId: $(cast chain-id --rpc-url "$rpc")  code bytes: $bytes"
  # A dispatcher compares calldata against the selector with PUSH4 (0x63) <selector>.
  if [[ "$code" == *"63${SEL#0x}"* ]]; then
    echo "PUSH4 $SEL found in runtime bytecode: YES"
  elif [[ "$code" == *"${SEL#0x}"* ]]; then
    echo "selector bytes found (not after PUSH4): PARTIAL"
  else
    echo "selector found: NO"
  fi
  # EIP-1967 implementation slot, to rule out a proxy hiding the real code.
  echo "eip1967 impl slot: $(cast storage --rpc-url "$rpc" "$addr" 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)"
  echo
}

check "Arbitrum One mainnet Bridge2" https://arb1.arbitrum.io/rpc 0x2Df1c51E09aECF9cacB7bc98cB1742757f163dF7
check "Arbitrum Sepolia testnet Bridge2" https://sepolia-rollup.arbitrum.io/rpc 0x08cfc1B6b2dCF36A1480b99353A354AA8AC56f89
