#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

export PATH="$HOME/.foundry/bin:$PATH"

verify_one() {
  local slug="$1"
  local json_file="$ROOT_DIR/deployments/${slug}.json"
  if [[ ! -f "$json_file" ]]; then
    echo "  [skip] No deployment record at deployments/${slug}.json"
    return 0
  fi

  local chain_id hook lens factory args network
  chain_id="$(python3 -c "import json; print(json.load(open('$json_file'))['chainId'])")"
  hook="$(python3 -c "import json; print(json.load(open('$json_file')).get('hook', ''))")"
  lens="$(python3 -c "import json; print(json.load(open('$json_file')).get('lens', ''))")"
  factory="$(python3 -c "import json; print(json.load(open('$json_file')).get('factory', ''))")"
  args="$(python3 -c "import json; print(json.load(open('$json_file')).get('constructorArgs', ''))")"
  network="$(python3 -c "import json; print(json.load(open('$json_file'))['network'])")"

  echo ""
  echo "============================================================"
  echo "  Verifying Dynamic Fee-LF on ${network} (chainId ${chain_id})"
  echo "  Hook:    ${hook:-none}"
  echo "  Lens:    ${lens:-none}"
  echo "  Factory: ${factory:-none}"
  echo "============================================================"

  sleep 3

  case "$chain_id" in
    4663)
      # Clear ETHERSCAN_API_KEY when calling Sourcify so it is never forwarded to third-party verifiers.
      # Blockscout on Robinhood Chain mirrors Sourcify exact-match verifications automatically.
      echo "-> Sourcify verification (Robinhood Chain — surfaced on Blockscout)..."
      if [[ -n "$factory" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$factory" "script/DeployV8(slv).s.sol:HookFactoryV8" \
          --chain-id 4663 --verifier sourcify --retries 10 --delay 5 --watch || true
      fi
      if [[ -n "$hook" && -n "$args" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$hook" "src/dynamic-fee(slv-V8).sol:VolatilityGuardHookV8" \
          --chain-id 4663 --constructor-args "$args" --verifier sourcify --retries 10 --delay 5 --watch || true
      fi
      if [[ -n "$lens" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$lens" "src/DynamicFeeLens.sol:DynamicFeeLens" \
          --chain-id 4663 --verifier sourcify --retries 10 --delay 5 --watch || true
      fi
      ;;
    46630)
      echo "-> Blockscout & Sourcify verification (Robinhood Chain Testnet)..."
      if [[ -n "$factory" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$factory" "script/DeployV8(slv).s.sol:HookFactoryV8" \
          --chain-id 46630 --verifier blockscout \
          --verifier-url "https://explorer.testnet.chain.robinhood.com/api/" --retries 10 --delay 5 --watch || true
      fi
      if [[ -n "$hook" && -n "$args" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$hook" "src/dynamic-fee(slv-V8).sol:VolatilityGuardHookV8" \
          --chain-id 46630 --constructor-args "$args" --verifier blockscout \
          --verifier-url "https://explorer.testnet.chain.robinhood.com/api/" --retries 10 --delay 5 --watch || true
        ETHERSCAN_API_KEY="" forge verify-contract "$hook" "src/dynamic-fee(slv-V8).sol:VolatilityGuardHookV8" \
          --chain-id 46630 --constructor-args "$args" --verifier sourcify --retries 5 --delay 5 --watch || true
      fi
      if [[ -n "$lens" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$lens" "src/DynamicFeeLens.sol:DynamicFeeLens" \
          --chain-id 46630 --verifier blockscout \
          --verifier-url "https://explorer.testnet.chain.robinhood.com/api/" --retries 10 --delay 5 --watch || true
        ETHERSCAN_API_KEY="" forge verify-contract "$lens" "src/DynamicFeeLens.sol:DynamicFeeLens" \
          --chain-id 46630 --verifier sourcify --retries 5 --delay 5 --watch || true
      fi
      ;;
    8453|42161|84532|421614|1)
      echo "-> Sourcify verification..."
      if [[ -n "$hook" && -n "$args" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$hook" "src/dynamic-fee(slv-V8).sol:VolatilityGuardHookV8" \
          --chain-id "$chain_id" --constructor-args "$args" --verifier sourcify --retries 10 --delay 5 --watch || true
      fi
      if [[ -n "$lens" ]]; then
        ETHERSCAN_API_KEY="" forge verify-contract "$lens" "src/DynamicFeeLens.sol:DynamicFeeLens" \
          --chain-id "$chain_id" --verifier sourcify --retries 10 --delay 5 --watch || true
      fi
      if [[ -n "${ETHERSCAN_API_KEY:-}" ]]; then
        echo "-> Etherscan v2 explorer verification (--retries 15 --delay 10)..."
        if [[ -n "$factory" ]]; then
          forge verify-contract "$factory" "script/DeployV8(slv).s.sol:HookFactoryV8" \
            --chain-id "$chain_id" --verifier etherscan \
            --etherscan-api-key "$ETHERSCAN_API_KEY" --retries 15 --delay 10 --watch || true
        fi
        if [[ -n "$hook" && -n "$args" ]]; then
          forge verify-contract "$hook" "src/dynamic-fee(slv-V8).sol:VolatilityGuardHookV8" \
            --chain-id "$chain_id" --constructor-args "$args" --verifier etherscan \
            --etherscan-api-key "$ETHERSCAN_API_KEY" --retries 15 --delay 10 --watch || true
        fi
        if [[ -n "$lens" ]]; then
          forge verify-contract "$lens" "src/DynamicFeeLens.sol:DynamicFeeLens" \
            --chain-id "$chain_id" --verifier etherscan \
            --etherscan-api-key "$ETHERSCAN_API_KEY" --retries 15 --delay 10 --watch || true
        fi
      else
        echo "  [note] ETHERSCAN_API_KEY not set; skipped Etherscan v2 (Sourcify attempted above)."
      fi
      ;;
    *)
      echo "  [warn] Unknown chainId ${chain_id}"
      ;;
  esac
}

update_summary() {
  python3 - <<'PY'
import glob, json, os

EXPLORERS = {
    1: ("https://etherscan.io/address/", "#code"),
    4663: ("https://robinhoodchain.blockscout.com/address/", "?tab=contract"),
    8453: ("https://basescan.org/address/", "#code"),
    42161: ("https://arbiscan.io/address/", "#code"),
    46630: ("https://explorer.testnet.chain.robinhood.com/address/", "?tab=contract"),
    84532: ("https://sepolia.basescan.org/address/", "#code"),
    421614: ("https://sepolia.arbiscan.io/address/", "#code"),
}

def fmt_addr(cid, addr):
    if not addr or addr == "0x0000000000000000000000000000000000000000":
        return "—"
    exp, suffix = EXPLORERS.get(cid, ("", ""))
    return f"[`{addr}`]({exp}{addr}{suffix})" if exp else f"`{addr}`"

files = sorted(glob.glob("deployments/*.json"))
by_cid = {}
for fp in files:
    if os.path.basename(fp).startswith("rehearsal-"):
        continue
    d = json.load(open(fp))
    by_cid[d["chainId"]] = d

eth_lens = by_cid.get(1, {}).get("lens", "")
lines = [
    "# Dynamic Fee-LF — Deployments",
    "",
    "| Network | Chain ID | Type | `Dynamic Fee-LF` Hook (`0x30CC`) | `DynamicFeeLens` | Treasury | ETH/USD Feed |",
    "|---|---:|---|---|---|---|---|",
    f"| Ethereum Mainnet | 1 | Mainnet | {fmt_addr(1, '0xC971D348357BDD36FC444045bA96e9494A3970Cc')} | {fmt_addr(1, eth_lens)} | `0xE31CaA17A5cc711E2f800c536B52bcd789b46717` | `0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419` |",
]

for cid in sorted(by_cid.keys()):
    if cid == 1:
        continue
    d = by_cid[cid]
    kind = "Testnet" if d.get("isTestnet") else "Mainnet"
    lines.append(
        f"| {d['network']} | {cid} | {kind} | {fmt_addr(cid, d.get('hook'))} | {fmt_addr(cid, d.get('lens'))} | `{d['treasury']}` | `{d['ethUsdFeed']}` |"
    )

os.makedirs("deployments", exist_ok=True)
with open("deployments/SUMMARY.md", "w") as f:
    f.write("\n".join(lines) + "\n")
print("Updated deployments/SUMMARY.md")
PY
}

TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  TARGETS=("ethereum" "robinhood-testnet" "base-sepolia" "robinhood" "base" "arbitrum")
fi

for t in "${TARGETS[@]}"; do
  verify_one "$t"
done

update_summary
