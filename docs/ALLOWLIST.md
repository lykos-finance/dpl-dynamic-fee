# Uniswap Routing Allowlist & Hooklist Specification — Dynamic Fee-LF (`HK-01`)

Reviewer notes for **Dynamic Fee-LF** (`HK-01`) by [lykos.finance](https://lykos.finance/).

---

## Summary Metadata

- **Hook Name:** `Dynamic Fee-LF` (`HK-01`)
- **Repository:** `https://github.com/lykos-finance/dpl-dynamic-fee`
- **Documentation & Formula:** `https://lykos.finance/docs/part-ii-the-protocol/05-dynamic-fee-hook-hk-01/`
- **Live On-Chain Telemetry:** `https://lykos.finance/stats`
- **Permissions Bitmask:** `0x30CC` (`beforeInitialize`, `afterInitialize`, `beforeSwap`, `afterSwap`, `beforeSwapReturnDelta`, `afterSwapReturnDelta`)
- **Upgradeable / Admin Keys:** No (`0` admin functions, `0` owner roles, `0` pause mechanisms, `immutable` parameters)
- **Liquidity Withdrawal Hooks:** None (`beforeRemoveLiquidity = false`, `afterRemoveLiquidity = false`, `beforeAddLiquidity = false`, `afterAddLiquidity = false`)
- **Dynamic LP Fees:** Yes (`LPFeeLibrary.OVERRIDE_FEE_FLAG`, bounded strictly within `0.01%..2.00%`, i.e., `100..20,000` pips total fee)
- **Custom `hookData` Required:** No (standard empty `bytes("")` supported across `UniversalRouter` and `V4Quoter`)
- **Compiler Settings:** `solc 0.8.26`, `evm_version = "cancun"`, `optimizer = false`

---

## Live Verified Deployments

| Network | Chain ID | `Dynamic Fee-LF` Hook (`0x30CC`) | `DynamicFeeLens` | Explorer & Sourcify Verification |
|---|---:|---|---|---|
| **Ethereum Mainnet** | `1` | `0xC971D348357BDD36FC444045bA96e9494A3970Cc` | — | [Etherscan verified](https://etherscan.io/address/0xC971D348357BDD36FC444045bA96e9494A3970Cc#code) · Uniswap Routing Allowlist approved |
| **Robinhood Chain** | `4663` | `0x91a21514909bDeB6c44145bA52bf84F7DD62b0cc` | `0x27dDF8Eb658a35870c8171de8A53ea3bbd79c9d1` | [Blockscout](https://robinhoodchain.blockscout.com/address/0x91a21514909bDeB6c44145bA52bf84F7DD62b0cc?tab=contract) · [Sourcify exact match (`62998776`)](https://repo.sourcify.dev/4663/0x91a21514909bDeB6c44145bA52bf84F7DD62b0cc) |

---

## Verification for Routers and Quoters

1. **1:1 `V4Quoter` & `UniversalRouter` Compatibility:**
   - The hook does not inspect `msg.sender` (beyond `onlyPoolManager`), `tx.origin`, `tx.gasprice`, `block.coinbase`, or off-chain signatures.
   - `beforeSwap` and `afterSwap` depend exclusively on deterministic pool `slot0.tick`, stored `(anchorTick, lastAnchorUpdate)`, `block.timestamp`, and swap `BalanceDelta`.
   - Standard `V4Quoter.quoteExactInputSingle` / `quoteExactOutputSingle` and `UniversalRouter` (`V4_SWAP = 0x10`) execute identically without custom `hookData`.
2. **Bytecode Equivalence Across Networks:**
   - Already reviewed, verified on Etherscan, and approved for routing on **Ethereum Mainnet** at [`0xC971D348357BDD36FC444045bA96e9494A3970Cc`](https://etherscan.io/address/0xC971D348357BDD36FC444045bA96e9494A3970Cc#code).
   - Deployments on **Robinhood Chain (`4663`)**, **Base (`8453`)**, and **Arbitrum One (`42161`)** compile from the identical Solidity logic (`11,339` identical executable EVM bytes), differing only in the chain-specific `immutable poolManager` and `immutable ethUsdFeed` addresses (`immutable treasury` is `0xE31CaA17A5cc711E2f800c536B52bcd789b46717` on every chain).
3. **External Call Safety during `afterSwap`:**
   - External calls in `_maybePayout` (`poolManager.take` to `treasury` when accrued ETH exceeds `$100`, and `ethUsdFeed.latestRoundData()` to refresh the threshold) are wrapped in `try/catch` blocks at the end of `afterSwap` and can never cause a swap to revert.
