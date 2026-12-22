#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Dynamic Fee-LF — Interactive Testnet Deploy + E2E Pool/Swap Test + Verification
# Networks: Base Sepolia (84532) and Robinhood Chain Testnet (46630)
# Deployer: 0xdAbD0DD280b1f43F9C633169938B9d1b9183D319
# ==============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
export PATH="$HOME/.foundry/bin:$PATH"

EXPECTED_DEPLOYER="0xdAbD0DD280b1f43F9C633169938B9d1b9183D319"
KEYSTORE_ACCOUNT="${KEYSTORE_ACCOUNT:-lf-dplr}"
PASS_FILE=""
AUTH_MODE=""

cleanup() {
  if [[ -n "$PASS_FILE" && -f "$PASS_FILE" ]]; then
    rm -f "$PASS_FILE"
  fi
  unset SECRET_INPUT KS_PASS RAW_PK PRIVATE_KEY || true
}
trap cleanup EXIT INT TERM

TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  TARGETS=("base-sepolia" "robinhood-testnet")
fi

rpc_for_slug() {
  case "$1" in
    base-sepolia)      echo "${BASE_SEPOLIA_RPC_URL:-https://base-sepolia-rpc.publicnode.com}" ;;
    robinhood-testnet) echo "${ROBINHOOD_TESTNET_RPC_URL:-https://rpc.testnet.chain.robinhood.com}" ;;
    arbitrum-sepolia)  echo "${ARBITRUM_SEPOLIA_RPC_URL:-https://arbitrum-sepolia-rpc.publicnode.com}" ;;
    *) echo "Unsupported testnet slug: $1 (use base-sepolia or robinhood-testnet)" >&2; exit 1 ;;
  esac
}

echo "=============================================================="
echo "  Dynamic Fee-LF — Testnet Deployment & Full E2E Validation"
echo "  Expected Deployer: ${EXPECTED_DEPLOYER}"
echo "  Target Testnets:   ${TARGETS[*]}"
echo "=============================================================="
echo ""
echo "Checking testnet balances for ${EXPECTED_DEPLOYER}:"
FUNDED_TARGETS=()
NEEDS_ETHERSCAN="false"
for slug in "${TARGETS[@]}"; do
  rpc="$(rpc_for_slug "$slug")"
  bal_wei="$(cast balance "$EXPECTED_DEPLOYER" --rpc-url "$rpc" 2>/dev/null || echo "0")"
  bal_eth="$(cast from-wei "$bal_wei" 2>/dev/null || echo "0")"
  echo "  - ${slug}: ${bal_eth} ETH"
  if [[ "$bal_wei" != "0" ]]; then
    FUNDED_TARGETS+=("$slug")
    [[ "$slug" != "robinhood-testnet" ]] && NEEDS_ETHERSCAN="true"
  fi
done

if [[ ${#FUNDED_TARGETS[@]} -eq 0 ]]; then
  echo ""
  echo "[!] Wallet ${EXPECTED_DEPLOYER} currently has 0 testnet ETH on: ${TARGETS[*]}"
  echo "    Fund ${EXPECTED_DEPLOYER} with >= 0.001 testnet ETH and re-run:"
  echo "      ./scripts/deploy-testnet.sh"
  exit 1
fi

echo ""
read -rsp "Enter keystore '${KEYSTORE_ACCOUNT}' password (or raw 0x... private key) for ${EXPECTED_DEPLOYER}: " SECRET_INPUT
echo ""

if [[ "$SECRET_INPUT" =~ ^(0x)?[0-9a-fA-F]{64}$ ]]; then
  RAW_PK="$SECRET_INPUT"
  [[ "$RAW_PK" != 0x* ]] && RAW_PK="0x${RAW_PK}"
  PASS_FILE="$(mktemp /tmp/dflf_ks.XXXXXX)"
  chmod 600 "$PASS_FILE"
  printf '%s' "$SECRET_INPUT" > "$PASS_FILE"
  KS_ADDR="$(cast wallet address --account "$KEYSTORE_ACCOUNT" --password-file "$PASS_FILE" 2>/dev/null || true)"
  if [[ -n "$KS_ADDR" && "$(echo "$KS_ADDR" | tr '[:upper:]' '[:lower:]')" == "$(echo "$EXPECTED_DEPLOYER" | tr '[:upper:]' '[:lower:]')" ]]; then
    AUTH_MODE="keystore"
    echo "  [OK] Unlocked Foundry keystore '${KEYSTORE_ACCOUNT}' -> ${KS_ADDR}"
  else
    rm -f "$PASS_FILE"
    PASS_FILE=""
    AUTH_MODE="raw"
    export PRIVATE_KEY="$RAW_PK"
    echo "  [OK] Loaded raw private key in memory"
  fi
  unset RAW_PK
else
  AUTH_MODE="keystore"
  PASS_FILE="$(mktemp /tmp/dflf_ks.XXXXXX)"
  chmod 600 "$PASS_FILE"
  printf '%s' "$SECRET_INPUT" > "$PASS_FILE"
  UNLOCKED="$(cast wallet address --account "$KEYSTORE_ACCOUNT" --password-file "$PASS_FILE")"
  if [[ "$(echo "$UNLOCKED" | tr '[:upper:]' '[:lower:]')" != "$(echo "$EXPECTED_DEPLOYER" | tr '[:upper:]' '[:lower:]')" ]]; then
    echo "[ERROR] Keystore '${KEYSTORE_ACCOUNT}' unlocked ${UNLOCKED}, expected ${EXPECTED_DEPLOYER}" >&2
    exit 1
  fi
  echo "  [OK] Unlocked Foundry keystore '${KEYSTORE_ACCOUNT}' -> ${UNLOCKED}"
fi
unset SECRET_INPUT

if [[ "$NEEDS_ETHERSCAN" == "true" && -z "${ETHERSCAN_API_KEY:-}" ]]; then
  read -rsp "Optional: enter ETHERSCAN_API_KEY for Base Sepolia verification (or press Enter to skip): " ES_KEY
  echo ""
  if [[ -n "$ES_KEY" ]]; then
    export ETHERSCAN_API_KEY="$ES_KEY"
  fi
  unset ES_KEY
fi

run_forge_script() {
  local script_target="$1"
  local rpc="$2"
  local do_broadcast="$3"

  local args=("script" "$script_target" "--rpc-url" "$rpc" "--sender" "$EXPECTED_DEPLOYER")
  if [[ "$AUTH_MODE" == "keystore" ]]; then
    args+=("--account" "$KEYSTORE_ACCOUNT" "--password-file" "$PASS_FILE")
  fi
  if [[ "$do_broadcast" == "true" ]]; then
    args+=("--broadcast")
  fi
  forge "${args[@]}"
}

mkdir -p "$ROOT_DIR/deployments"

for slug in "${FUNDED_TARGETS[@]}"; do
  rpc="$(rpc_for_slug "$slug")"
  echo ""
  echo "--------------------------------------------------------------"
  echo "  [${slug}] Step 1/3: Simulating Hook Deployment..."
  echo "--------------------------------------------------------------"
  run_forge_script "script/DeployDynamicFeeLF.s.sol:DeployDynamicFeeLF" "$rpc" "false"

  echo "--------------------------------------------------------------"
  echo "  [${slug}] Step 2/3: Broadcasting Hook Deployment..."
  echo "--------------------------------------------------------------"
  run_forge_script "script/DeployDynamicFeeLF.s.sol:DeployDynamicFeeLF" "$rpc" "true"

  echo "--------------------------------------------------------------"
  echo "  [${slug}] Step 3/3: Running Live On-Chain Pool + Swap + Withdraw E2E Test..."
  echo "--------------------------------------------------------------"
  run_forge_script "script/TestnetE2EDynamicFeeLF.s.sol:TestnetE2EDynamicFeeLF" "$rpc" "true"

  "$ROOT_DIR/scripts/verify-deployments.sh" "$slug"
done

echo ""
echo "=============================================================="
echo "  Testnet deploy + E2E validation complete!"
echo "  See deployments/SUMMARY.md for deployed addresses & links."
echo "=============================================================="
