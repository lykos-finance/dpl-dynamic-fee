# Security & Multi-Chain Verification Report — Dynamic Fee-LF (`HK-01`)

This document defines the architecture, trust model, per-network compatibility verification, security invariants, and test results for **Dynamic Fee-LF** (`HK-01`), developed by [lykos.finance](https://lykos.finance/) ([Formula & Docs](https://lykos.finance/docs/part-ii-the-protocol/05-dynamic-fee-hook-hk-01/) | [Live Stats](https://lykos.finance/stats) | [Telegram](https://t.me/LykosFinance) | [X](https://x.com/LykosFinance)).

---

## 1. Architecture and Custody Model

| Component | File | Runtime Size | Custody / State |
|---|---|---:|---|
| **Dynamic Fee-LF Hook** (`0x30CC`) | `src/dynamic-fee(slv-V8).sol` | `11,392 B` (`13,184 B` below EIP-170) | ERC-6909 native ETH claims in `PoolManager` awaiting automatic `$100` payout to `immutable treasury`; per-pool `(anchorTick, lastAnchorUpdate)` |
| **`DynamicFeeLens`** | `src/DynamicFeeLens.sol` | `10,424 B` (`14,152 B` below EIP-170) | Stateless, ownerless read-only telemetry helper (`0` storage, `0` funds) |
| **`PoolPriceAligner`** | `src/PoolPriceAligner.sol` | `< 3,500 B` | Stateless pass-through helper for empty-pool price alignment (`0` storage, `0` retained funds) |

### Immutable Parameters & Zero-Admin Design

- **`poolManager`**: Canonical Uniswap v4 singleton `PoolManager` for each network.
- **`treasury`**: `0xE31CaA17A5cc711E2f800c536B52bcd789b46717` — fixed at deployment and immutable. Receives `10%` of swap fees in native ETH once accrued ERC-6909 claims exceed `$100`.
- **`ethUsdFeed`**: Canonical 8-decimal Chainlink `ETH/USD` aggregator proxy on each network, used solely to refresh `payoutThreshold` (`$100` in wei) on payout.
- **No Owner or Admin**: There is no `owner`, multisig, pause switch, blacklist, fee-override admin function, or proxy upgrade mechanism. Liquidity withdrawals (`beforeRemoveLiquidity`, `afterRemoveLiquidity`) are completely unhooked (`false`), guaranteeing that LPs can always exit positions and collect fees unconditionally.

---

## 2. Per-Blockchain Architectural Verification

Executable bytecode parity was verified byte-for-byte against the live Ethereum Mainnet deployment [`0xC971D348357BDD36FC444045bA96e9494A3970Cc`](https://etherscan.io/address/0xC971D348357BDD36FC444045bA96e9494A3970Cc#code) (`11,339` executable EVM bytes identical across all networks; only the chain-specific `poolManager` and `ethUsdFeed` immutable slots differ).

| Check | Ethereum (`1`) | Robinhood Chain (`4663`) | Base (`8453`) | Arbitrum One (`42161`) | Base Sepolia (`84532`) | Robinhood Testnet (`46630`) |
|---|---|---|---|---|---|---|
| **EVM Cancun (`TSTORE`/`TLOAD`)** | Verified live | Verified on live fork | Verified on live fork | Verified on live fork | Verified on live fork | Verified on live fork |
| **Uniswap v4 `PoolManager`** | `0x0000...8A90` | `0x8366...0951` | `0x4985...2b2b` | `0x360E...FB32` | `0x05E7...3408` | `0x8366...0951` |
| **`PositionManager.poolManager()`** | Matches singleton | Matches singleton | Matches singleton | Matches singleton | Matches singleton | Matches singleton |
| **`V4Quoter` + `UniversalRouter`** | Verified (`UR v2.0`) | Verified (`0x8876...0904`) | Verified (`0x6fF5...9b43`) | Verified (`0xA51a...81a3`) | Verified (`0x492E...4104`) | Verified (`0x8876...0904`) |
| **Chainlink `ETH/USD` (`8` dec)** | `0x5f4e...8419` (`1h` hb) | `0x78F3...d3A9` (`24h` hb) | `0x7104...Bb70` (`20m` hb) | `0x639F...a612` (`~29m` hb) | `0x4aDC...7cb1` (`8` dec) | `TestnetEthUsdFeed` (`8` dec) |
| **Time Anchor on L2 Block Cadence** | `12s` blocks — exact | `~0.12s` Orbit blocks — rounding guard verified | `2s` OP Stack blocks — exact | `~0.25s` Nitro blocks — rounding guard verified | `2s` OP Stack blocks — exact | `~0.12s` Orbit blocks — rounding guard verified |
| **Indexer `startBlock` Source** | `block.number` (`26390706`) | `ArbSys(0x64).arbBlockNumber()` | `block.number` (L2 native) | `ArbSys(0x64).arbBlockNumber()` | `block.number` (L2 native) | `ArbSys(0x64).arbBlockNumber()` |
| **Treasury `$100` Native ETH Payout** | Verified live | Verified on fork (`$102` paid) | Verified on fork (`$102` paid) | Verified on fork (`$102` paid) | Verified in unit/fork suite | Verified in unit/fork suite |

### Key L2 Architectural Findings Addressed

1. **Arbitrum & Robinhood Chain (`ArbSys` `0x64`) L2 Block Numbering:** On Arbitrum One and Arbitrum Orbit chains (Robinhood Chain), Solidity `block.number` returns the underlying L1 block height rather than the L2 block height queried by `eth_getLogs`. The hook itself relies exclusively on `block.timestamp` (Unix seconds) and is completely unaffected by L1/L2 block numbering. Deployment scripts query `ArbSys(0x64).arbBlockNumber()` when recording `startBlock` in `deployments/<network>.json` so [lykos.finance/stats](https://lykos.finance/stats) indexes from the exact L2 deployment block.
2. **Sub-Second L2 Block Cadence & Dust-Swap Rounding Protection:** In `_updateAnchor`, `lastAnchorUpdate` is updated only when `step != 0 || gap == 0`. On sub-second chains (`~0.12s` on Robinhood Chain, `~0.25s` on Arbitrum), multiple swaps within the same second (`elapsed == 0`) or sub-step intervals (`|gap * elapsed| < 300`) accumulate elapsed time without resetting the clock, preventing high-frequency bots from freezing the anchor.
3. **Real-Time Time-Decayed Telemetry (`DynamicFeeLens`):** Because the hook's view `currentFee(PoolId)` inspects the stored `anchorTick` prior to the next swap's time catch-up, `DynamicFeeLens.poolSummary(hook, poolKey)` (`0x0c9b9747`) computes `effectiveAnchorTick` and `effectiveFeePips` at `block.timestamp`, guaranteeing accurate live fee reporting on [lykos.finance/stats](https://lykos.finance/stats) even during idle intervals.
4. **Constant-Memory CREATE2 Salt Mining:** `HookMiner` computes `CREATE2` hashes in fixed 96-byte scratch memory (`memory-safe` assembly), eliminating quadratic memory expansion gas when `optimizer = false` even for salts exceeding `50,000` iterations.

---

## 3. Verified Security Guarantees & Test Coverage

| Security Guarantee | Enforcement Mechanism | Verification Tests |
|---|---|---|
|Swapper total fee never exceeds `2.00%` (`20,000` pips) and never drops below `0.01%` (`100` pips) | `feeForDeviation` clamps to `[100, 20_000]`; `afterSwap` charges only `max(postFee, preFee) - preFee` | `testFuzz_feeCurve_alwaysInRange`, `testFuzz_traderNeverPaysMoreThan2Percent_exactIn`, `testFuzz_traderNeverPaysMoreThan2Percent_exactOut` |
| Exact `90%` LP / `10%` Treasury split; treasury accrues strictly in native ETH | `_share(fee, 9_000)` override flag + `donate` top-up; `poolManager.mint(hook, ETH_ID, t)` | `test_lpGets90Percent`, `test_ethIn_exactIn_takesTreasuryFromInput`, `test_ethOut_exactIn_takesTreasuryFromOutput`, `test_ethOut_exactOut_swapperGetsExactAmount`, `test_tokenSideNeverAccrues` |
| Trade-splitting and high-frequency L2 dust swaps cannot game or freeze the 5-minute anchor | Time-only `_updateAnchor` with non-zero step threshold | `test_splittingInOneBlock_doesNotAvoidFee`, `test_dustSwaps_cannotHoldFeeUp`, `test_l2RapidSubSecondAndOneSecondDustSwapsCannotFreezeAnchor` |
| Multi-hop / multi-pool swaps in a single `PoolManager.unlock` never cross-contaminate `PRE_FEE_SLOT` | `tstore` in `beforeSwap` is consumed in `afterSwap` before the next pool's `beforeSwap` executes | `test_multiHopTransientSlotIsolationInSingleUnlock` |
| Reverting, malicious, or reentrant `treasury` or broken Chainlink feed never blocks swaps | `try poolManager.take(...)` and `try ethUsdFeed.latestRoundData()` isolate external failures; `onlyPoolManager` blocks callback reentrancy | `test_treasuryRejectingETH_doesNotBlockSwaps`, `test_reentrantTreasuryCannotReenterHookAndPayoutSucceeds`, `test_feedDown_payoutStillHappens_thresholdKept` |
| Unconditional LP exit freedom | `beforeRemoveLiquidity` and `afterRemoveLiquidity` permissions are disabled (`false`); no admin roles exist | `test_noAdmin`, `test_hookEntryPoints_onlyPoolManager`, live `PositionManager` burn tests across all networks |
| `1:1` `DynamicFeeLens` fee parity with actual next-swap execution | `_effectiveAnchor` mirrors `_updateAnchor` rounding identically; `HookMismatch` rejects wrong `PoolKey` | `testFuzz_lensEffectiveFeeMatchesActualNextSwapPreFee`, `test_lensHookMismatchReverts`, `test_ethereumMainnet_liveHookWithLens` |

### Executed Test Suites

- Core hook unit & fuzz suite (`26 / 26 PASS`): fee curve bounds, fuzz caps, gas overhead, anchor decay, payout refresh, and failure isolation.
- `test/DynamicFeeLens.t.sol`: **3 / 3 PASS** (selector `0x0c9b9747` compatibility, time-decayed `effectiveFeePips`, LP `positionFees`, broken-feed resilience).
- `test/DynamicFeeLFSecurityAudit.t.sol`: **8 / 8 PASS** (EIP-170 bytecode margins, constructor guards, multi-hop transient storage isolation, non-stop sub-second L2 dust-swap resilience, reentrant treasury defense, `HookMismatch` guard, fuzz parity between `DynamicFeeLens` and live swap charges, `ArbSys` L2 block resolution).
- `test/DynamicFeeLFMultiChainFork.t.sol`: **6 / 6 PASS** against live RPC forks of **Ethereum Mainnet (`1`)**, **Robinhood Chain (`4663`)**, **Base (`8453`)**, **Arbitrum One (`42161`)**, **Base Sepolia (`84532`)**, and **Robinhood Chain Testnet (`46630`)**.
- Full multi-transaction `--broadcast` rehearsals (`DeployDynamicFeeLF` + `TestnetE2EDynamicFeeLF`) executed cleanly on **Base Sepolia (`84532`)** and **Robinhood Chain Testnet (`46630`)** (`43 / 43` total automated checks passing).

---

## 4. Known Operational Trade-Offs

1. **Pool Liquidity Depth:** Because `afterSwap` prices a trade's own tick displacement into its fee, pools with very thin liquidity experience large tick moves even on modest trades and therefore charge close to `2.00%`. Initial liquidity and tick range should be sized appropriately for expected swap sizes.
2. **Exact-ETH Swaps with Large Price Impact:** When ETH (`currency0`) is the specified swap currency (`exactIn` buying token, or `exactOut` selling token for exact ETH), Uniswap v4 allows `afterSwapReturnDelta` only in the unspecified token (`currency1`). The `10%` ETH treasury share is fixed at the pre-swap fee in `beforeSwap`, and the additional own-impact top-up in `afterSwap` is donated `100%` to LPs in `currency1`.
3. **Chainlink Feed Outages Post-Deployment:** `ethUsdFeed` is consulted only when refreshing `payoutThreshold` after a `$100` treasury payout. If the feed reverts or returns a non-positive value, swaps and payouts continue uninterrupted using the previous `payoutThreshold`.
