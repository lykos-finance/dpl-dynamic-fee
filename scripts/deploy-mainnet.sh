#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Dynamic Fee-LF — Automated Production Mainnet Deployment & Verification
# Target Mainnets: Robinhood Chain (4663), Base (8453), Arbitrum One (42161)
#                  + optional `ethereum-lens` (DynamicFeeLens for live Ethereum hook)
# Deployer:        0xdAbD0DD280b1f43F9C633169938B9d1b9183D319
# Treasury:        0xE31CaA17A5cc711E2f800c536B52bcd789b46717
# ==============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
export PATH="$HOME/.foundry/bin:$PATH"

EXPECTED_DEPLOYER="0xdAbD0DD280b1f43F9C633169938B9d1b9183D319"
EXPECTED_TREASURY="0xE31CaA17A5cc711E2f800c536B52bcd789b46717"
KEYSTORE_ACCOUNT="${KEYSTORE_ACCOUNT:-lf-dplr}"
PASS_FILE=""
AUTH_MODE=""

cleanup() {
  if [[ -n "$PASS_FILE" && -f "$PASS_FILE" ]]; then
    rm -f "$PASS_FILE"
  fi
  unset KS_PASS RAW_PK PRIVATE_KEY || true
}
trap cleanup EXIT INT TERM

TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  TARGETS=("robinhood" "base" "arbitrum")
fi

rpc_for_slug() {
  case "$1" in
    robinhood)     echo "${ROBINHOOD_RPC_URL:-https://rpc.mainnet.chain.robinhood.com}" ;;
    base)          echo "${BASE_RPC_URL:-https://base-rpc.publicnode.com}" ;;
    arbitrum)      echo "${ARBITRUM_RPC_URL:-https://arbitrum-one-rpc.publicnode.com}" ;;
    ethereum-lens) echo "${MAINNET_RPC_URL:-https://ethereum-rpc.publicnode.com}" ;;
    *) echo "Unsupported target: $1 (use robinhood, base, arbitrum, or ethereum-lens)" >&2; exit 1 ;;
  esac
}

json_slug_for() {
  case "$1" in
    ethereum-lens) echo "ethereum" ;;
    *)             echo "$1" ;;
  esac
}

script_for_target() {
  case "$1" in
    ethereum-lens) echo "script/DeployDynamicFeeLens.s.sol:DeployDynamicFeeLens" ;;
    *)             echo "script/DeployDynamicFeeLF.s.sol:DeployDynamicFeeLF" ;;
  esac
}

echo "=============================================================="
echo "  Dynamic Fee-LF — Production Mainnet Automated Deploy"
echo "  Deployer: ${EXPECTED_DEPLOYER}"
echo "  Treasury: ${EXPECTED_TREASURY} (immutable 10% share)"
echo "  Targets:  ${TARGETS[*]}"
echo "=============================================================="
echo ""

READY_TARGETS=()
for slug in "${TARGETS[@]}"; do
  rpc="$(rpc_for_slug "$slug")"
  jslug="$(json_slug_for "$slug")"
  json_file="$ROOT_DIR/deployments/${jslug}.json"

  if [[ -f "$json_file" && "${FORCE_REDEPLOY:-false}" != "true" ]]; then
    field="hook"
    [[ "$slug" == "ethereum-lens" ]] && field="lens"
    existing_addr="$(python3 -c "import json; print(json.load(open('$json_file')).get('$field', ''))")"
    if [[ -n "$existing_addr" && "$existing_addr" != "0x0000000000000000000000000000000000000000" ]]; then
      code="$(cast code "$existing_addr" --rpc-url "$rpc" 2>/dev/null || echo "0x")"
      if [[ "$code" != "0x" && ${#code} -gt 10 ]]; then
        echo "  - ${slug}: ALREADY DEPLOYED at ${existing_addr} (skipping; set FORCE_REDEPLOY=true to force)"
        continue
      fi
    fi
  fi

  bal_wei="$(cast balance "$EXPECTED_DEPLOYER" --rpc-url "$rpc" 2>/dev/null || echo "0")"
  bal_eth="$(cast from-wei "$bal_wei" 2>/dev/null || echo "0")"
  echo "  - ${slug}: deployer balance = ${bal_eth} ETH"
  if [[ "$bal_wei" == "0" ]]; then
    echo "    [WARN] 0 ETH on ${slug} — skipping until funded."
  else
    READY_TARGETS+=("$slug")
  fi
done

if [[ ${#READY_TARGETS[@]} -eq 0 ]]; then
  echo ""
  echo "[!] No target mainnet is pending & funded right now."
  exit 0
fi

echo ""
echo "Will deploy to: ${READY_TARGETS[*]}"
echo "Select authentication method for ${EXPECTED_DEPLOYER}:"
echo "  [1] Foundry keystore '${KEYSTORE_ACCOUNT}' (default — press Enter)"
echo "  [2] Enter raw private key in terminal (hidden, memory-only)"
read -rp "Choice [1/2]: " choice
choice="${choice:-1}"

if [[ "$choice" == "1" ]]; then
  AUTH_MODE="keystore"
  read -rsp "Enter password for Foundry keystore '${KEYSTORE_ACCOUNT}': " KS_PASS
  echo ""
  PASS_FILE="$(mktemp /tmp/dflf_ks.XXXXXX)"
  chmod 600 "$PASS_FILE"
  printf '%s' "$KS_PASS" > "$PASS_FILE"
  unset KS_PASS

  UNLOCKED="$(cast wallet address --account "$KEYSTORE_ACCOUNT" --password-file "$PASS_FILE")"
  if [[ "$(echo "$UNLOCKED" | tr '[:upper:]' '[:lower:]')" != "$(echo "$EXPECTED_DEPLOYER" | tr '[:upper:]' '[:lower:]')" ]]; then
    echo "[ERROR] Keystore '${KEYSTORE_ACCOUNT}' unlocked ${UNLOCKED}, expected ${EXPECTED_DEPLOYER}" >&2
    exit 1
  fi
  echo "  [OK] Unlocked keystore '${KEYSTORE_ACCOUNT}' -> ${UNLOCKED}"
elif [[ "$choice" == "2" ]]; then
  AUTH_MODE="raw"
  read -rsp "Enter deployer private key (hidden): " RAW_PK
  echo ""
  if [[ "$RAW_PK" != 0x* ]]; then
    RAW_PK="0x${RAW_PK}"
  fi
  export PRIVATE_KEY="$RAW_PK"
  unset RAW_PK
else
  echo "Invalid choice: $choice" >&2
  exit 1
fi

if [[ -z "${ETHERSCAN_API_KEY:-}" ]]; then
  read -rsp "Optional: enter ETHERSCAN_API_KEY for Etherscan/Basescan/Arbiscan verification (or press Enter to skip): " ES_KEY
  echo ""
  if [[ -n "$ES_KEY" ]]; then
    export ETHERSCAN_API_KEY="$ES_KEY"
  fi
  unset ES_KEY
fi

echo ""
read -rp "Confirm MAINNET broadcast to [${READY_TARGETS[*]}] with treasury ${EXPECTED_TREASURY}? [y/N]: " confirm
if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
  echo "Aborted by user."
  exit 0
fi

run_forge_deploy() {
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

# Phase 1: Simulate ALL funded target mainnets before broadcasting a single tx
for slug in "${READY_TARGETS[@]}"; do
  rpc="$(rpc_for_slug "$slug")"
  starget="$(script_for_target "$slug")"
  echo ""
  echo "--------------------------------------------------------------"
  echo "  [${slug}] Pre-flight Simulation..."
  echo "--------------------------------------------------------------"
  run_forge_deploy "$starget" "$rpc" "false"
done

# Phase 2: Broadcast & Verify on each target mainnet
for slug in "${READY_TARGETS[@]}"; do
  rpc="$(rpc_for_slug "$slug")"
  starget="$(script_for_target "$slug")"
  jslug="$(json_slug_for "$slug")"
  echo ""
  echo "--------------------------------------------------------------"
  echo "  [${slug}] Broadcasting Mainnet Deployment..."
  echo "--------------------------------------------------------------"
  run_forge_deploy "$starget" "$rpc" "true"
  "$ROOT_DIR/scripts/verify-deployments.sh" "$jslug"
done

echo ""
echo "=============================================================="
echo "  Mainnet deployment & verification finished!"
echo "  Deployment records saved in deployments/*.json & deployments/SUMMARY.md"
echo "=============================================================="
