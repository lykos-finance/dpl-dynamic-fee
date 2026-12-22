# Dynamic Fee-LF (HK-01) — Uniswap v4 Hook by lykos.finance

**Official Links:** [Website](https://lykos.finance/) | [Formula & Protocol Docs (HK-01)](https://lykos.finance/docs/part-ii-the-protocol/05-dynamic-fee-hook-hk-01/) | [Live On-Chain Stats](https://lykos.finance/stats) | [Telegram](https://t.me/LykosFinance) | [X](https://x.com/LykosFinance)

**Dynamic Fee-LF** (`HK-01`) is a self-contained, immutable Uniswap v4 dynamic-fee hook developed by [lykos.finance](https://lykos.finance/).

The swap fee follows the market. When the price trades near its recent average, swaps pay **0.01%**. When the price moves sharply, the fee rises to as much as **2.00%**. Sharp moves are when arbitrageurs trade against the pool and liquidity providers (LPs) carry the most risk.

**Dynamic Fee-LF is already live on Ethereum Mainnet** (`0xC971D348357BDD36FC444045bA96e9494A3970Cc`), with verified source code on Etherscan and approved routing on the **Uniswap Labs Routing Allowlist**, and is prepared for multi-chain deployment across **Robinhood Chain**, **Base**, and **Arbitrum One** with unified on-chain telemetry via `DynamicFeeLens` aggregated on [lykos.finance/stats](https://lykos.finance/stats).

---

## Live Deployments

| Network | Chain ID | `Dynamic Fee-LF` Hook (`0x30CC`) | `DynamicFeeLens` | Status / Verification | Active Pool |
|---|---:|---|---|---|---|
| **Ethereum Mainnet** | `1` | [`0xC971D348357BDD36FC444045bA96e9494A3970Cc`](https://etherscan.io/address/0xC971D348357BDD36FC444045bA96e9494A3970Cc#code) | — | Live · Etherscan verified · Uniswap Allowlist approved | `ETH/USDC`: `0x95c7db212f8f1ff83671a1c8bd4a931abf419184cd9591c196c4e9d217b8259b` |
| **Robinhood Chain** | `4663` | [`0x91a21514909bDeB6c44145bA52bf84F7DD62b0cc`](https://robinhoodchain.blockscout.com/address/0x91a21514909bDeB6c44145bA52bf84F7DD62b0cc?tab=contract) | [`0x27dDF8Eb658a35870c8171de8A53ea3bbd79c9d1`](https://robinhoodchain.blockscout.com/address/0x27dDF8Eb658a35870c8171de8A53ea3bbd79c9d1?tab=contract) | Live · [Sourcify exact match](https://repo.sourcify.dev/4663/0x91a21514909bDeB6c44145bA52bf84F7DD62b0cc) & Blockscout verified | — |
| **Base** | `8453` | *Pending deployment* | *Pending deployment* | Ready (`deployments/base.json`) | — |
| **Arbitrum One** | `42161` | *Pending deployment* | *Pending deployment* | Ready (`deployments/arbitrum.json`) | — |

Full deployment registry (automatically updated after each deployment): [deployments/SUMMARY.md](deployments/SUMMARY.md).

## Documentation

- [docs/SECURITY.md](docs/SECURITY.md): architecture, per-blockchain compatibility matrix, verified security guarantees, test results, and operational trade-offs.
- [docs/ALLOWLIST.md](docs/ALLOWLIST.md): reviewer specification for Uniswap Routing Allowlist and `Uniswap/hooklist` verification.

---

## How the Fee Is Set

- **The reference price.** The hook keeps an anchor: a time-weighted reference for the pool price. The anchor moves toward the current price in proportion to elapsed time and catches up fully within five minutes (`ANCHOR_PERIOD = 300` seconds). It moves with time only, so splitting a large trade into many small ones, or sending dust swaps, cannot move the anchor faster or hold the fee elevated.
- **The fee schedule.** The hook measures the distance `d` between the current price and the anchor in ticks (one tick is approximately `0.01%` of price):
  - Up to `20` ticks (~`0.2%`): the swap fee is **`0.01%`** (`100` pips).
  - `200` ticks or more (~`2.0%`): the swap fee is **`2.00%`** (`20,000` pips).
  - In between (`20 < d < 200`), the fee rises linearly:

$$f(d) = 0.01\% + 1.99\% \cdot \frac{d - 20}{180}, \quad 20 < d < 200$$

| Distance from 5-Minute Anchor | Tick Deviation (`d`) | Total Swap Fee | LP Share (`90%`) | Treasury Share in ETH (`10%`) |
|---|---:|---:|---:|---:|
| `0.2%` or less | `<= 20` | `0.01%` | `0.009%` | `0.001%` |
| `0.5%` | `~50` | `~0.34%` | `~0.307%` | `~0.034%` |
| `1.0%` | `~100` | `~0.89%` | `~0.805%` | `~0.089%` |
| `1.5%` | `~150` | `~1.45%` | `~1.303%` | `~0.145%` |
| `2.0%` or more | `>= 200` | `2.00%` | `1.800%` | `0.200%` |

Past a move of roughly `0.5%`, the pool charges more than a static `0.30%` pool.

- **A large trade pays for its own price impact.** Before the swap, the hook charges the fee for the current price. After the swap, it checks where the trade itself moved the price. If that post-swap point carries a higher fee, the hook charges the difference. When a swap specifies an exact amount of ETH, that top-up is charged in the other token and donated to LPs in full.

---

## Where the Fee Goes

- **90% to LPs.** Accrues directly in LP positions like a standard Uniswap v4 fee, split pro rata to in-range liquidity at the time of each swap, and is collected automatically when liquidity is decreased or closed.
- **10% to the Lykos treasury in native ETH.** The hook accrues the treasury share across all pools as ERC-6909 claims in `PoolManager` and pays it out automatically once it exceeds `$100` worth of ETH, priced by the Chainlink `ETH/USD` feed (`1 wei` remains to keep the storage slot warm).

---

## Rules Fixed at Deployment

- **No owner, no admin.** Fee parameters, `PoolManager`, `ethUsdFeed`, and the `treasury` address (`0xE31CaA17A5cc711E2f800c536B52bcd789b46717`) are immutable. Nobody can change fees, pause swaps, or touch liquidity. If the treasury ever stops accepting ETH, swaps keep executing normally and the treasury share continues accruing in the hook.
- **Supported pools.** Works with any Uniswap v4 dynamic-fee pool that has native ETH (`currency0 = address(0)`) paired against a standard ERC-20 token (such as `ETH/USDC`, `ETH/USDG`, `ETH/USDT`, or `ETH/token`). Pairs with WETH or without native ETH are rejected at initialization. If Uniswap governance enables its protocol fee (up to `0.1%`), it is charged on top.
- **Liquidity depth matters.** Because the fee includes a swap's own price impact, a thin pool charges a high fee on almost every trade. Size the initial liquidity and tick range appropriately before launch.
- **On-chain telemetry (`DynamicFeeLens`).** `DynamicFeeLens` is a stateless, ownerless read-only helper contract that exposes real-time time-decayed fees (`effectiveFeePips`), anchor state, active liquidity, global fee growth, treasury accrual, and unclaimed position fees via `poolSummary(hook, poolKey)` (`0x0c9b9747`), feeding unified multi-chain protocol metrics into [lykos.finance/stats](https://lykos.finance/stats).

---

## Supported Networks & Infrastructure

| Network | Chain ID | `PoolManager` | Chainlink `ETH/USD` (`8` dec) | Canonical Stablecoin |
|---|---:|---|---|---|
| **Ethereum Mainnet** | `1` | `0x000000000004444c5dc75cB358380D2e3dE08A90` | `0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419` | `USDC` `0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48` |
| **Robinhood Chain** | `4663` | `0x8366a39CC670B4001A1121B8F6A443A643e40951` | `0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9` | `USDG` `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` |
| **Base** | `8453` | `0x498581fF718922c3f8e6A244956aF099B2652b2b` | `0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70` | `USDC` `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |
| **Arbitrum One** | `42161` | `0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32` | `0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612` | `USDC` `0xaf88d065e77c8cC2239327C5EDb3A432268e5831` |
| **Base Sepolia** *(Testnet)* | `84532` | `0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408` | `0x4aDC67696bA383F43DD60A9e78F2C97Fbbfc7cb1` | `USDC` `0x036CbD53842c5426634e7929541eC2318f3dCF7e` |
| **Robinhood Testnet** *(Testnet)* | `46630` | `0x8366a39CC670B4001A1121B8F6A443A643e40951` | Auto-deployed `TestnetEthUsdFeed` | `USDC` `0xbf4479C07Dc6fdc6dAa764A0ccA06969e894275F` |

---

## Repository Structure

```
src/
  dynamic-fee(slv-V8).sol       Core Dynamic Fee-LF hook (permission mask 0x30CC)
  DynamicFeeLens.sol            Stateless read-only telemetry helper for lykos.finance/stats and LP UIs
  PoolPriceAligner.sol          Stateless helper to align an empty pool to market price
script/
  DynamicFeeLFConfig.sol        Verified multi-chain addresses and keystore/private-key broadcast helpers
  DeployDynamicFeeLF.s.sol      Deploys CREATE2 factory, Dynamic Fee-LF hook, and DynamicFeeLens
  DeployDynamicFeeLens.s.sol    Standalone DynamicFeeLens deployer (e.g. for Ethereum Mainnet)
  TestnetE2EDynamicFeeLF.s.sol  End-to-end testnet validator (hook + test token + pool + swaps + burn)
  InitPoolDynamicFeeLF.s.sol    Multi-chain pool initialization and initial LP position minting
  SwapDynamicFeeLF.s.sol        Multi-chain exact-in swaps via V4 Quoter and Universal Router
  AlignPriceDynamicFeeLF.s.sol  Multi-chain empty-pool price alignment
scripts/
  deploy-testnet.sh             Interactive testnet deploy + on-chain E2E validation + verification
  deploy-mainnet.sh             Interactive automated mainnet deploy + explorer verification
  verify-deployments.sh         Standalone Blockscout / Basescan / Arbiscan / Sourcify verifier
deployments/                    Recorded per-network deployment manifests and SUMMARY.md
test/                           Unit, fuzz, lens, and live 6-network fork integration tests
```

---

## Building and Testing

```bash
forge build

# Unit and fuzz tests (hook + DynamicFeeLens)
forge test --match-contract "DynamicFeeLensTest"
forge test --no-match-contract "Fork"

# Live multi-chain fork lifecycle tests (Ethereum, Robinhood, Base, Arbitrum, Base Sepolia, Robinhood Testnet)
forge test -j 1 --match-contract DynamicFeeLFMultiChainForkTest -vv
```

---

## Deployment

All deployment scripts authenticate interactively in your terminal using either your Foundry keystore (`lf-dplr`, default) or a hidden terminal private-key prompt (never written to disk, `.env`, or shell history), verifying that the signer matches `0xdAbD0DD280b1f43F9C633169938B9d1b9183D319`.

### 1. Testnet Deployment & Full E2E Test (`Base Sepolia` / `Robinhood Chain Testnet`)

```bash
./scripts/deploy-testnet.sh
```

Deploys `Dynamic Fee-LF` and `DynamicFeeLens`, mints an isolated test token, initializes a pool via `PositionManager`, executes `Buy` and `Sell` swaps via `V4Quoter` and `UniversalRouter`, verifies dynamic fees and treasury claim accrual, withdraws the test LP position back to your wallet, and verifies the contracts on the block explorer.

### 2. Automated Mainnet Deployment (`Robinhood Chain`, `Base`, `Arbitrum One`)

```bash
./scripts/deploy-mainnet.sh
```

Runs pre-flight simulations across all funded target mainnets, deploys `Dynamic Fee-LF` (`0x30CC`) and `DynamicFeeLens`, records manifests in `deployments/<network>.json` (including `hook`, `lens`, and `startBlock` for [lykos.finance/stats](https://lykos.finance/stats)), verifies contracts on **Robinhood Blockscout**, **Basescan**, **Arbiscan**, and **Sourcify**, and updates [deployments/SUMMARY.md](deployments/SUMMARY.md).

To deploy `DynamicFeeLens` standalone on Ethereum Mainnet for the live hook `0xC971D348357BDD36FC444045bA96e9494A3970Cc`:

```bash
./scripts/deploy-mainnet.sh ethereum-lens
```

---

## License

`Dynamic Fee-LF` multi-chain deployments, `DynamicFeeLens`, deployment scripts, and test suites are licensed under the **Business Source License 1.1 (`BUSL-1.1`)** — see [LICENSE](LICENSE).

- **Additional Use Grant:** Production use is expressly permitted for interacting with, routing through, quoting, indexing, auditing, or creating Uniswap v4 pools against official `Dynamic Fee-LF` smart contracts deployed by [lykos.finance](https://lykos.finance/). Unauthorized production or mainnet deployment of this code or derivative works is not permitted prior to the Change Date (`2030-12-22`, converts to the **MIT License**).
- **Ethereum Mainnet Note:** The original Ethereum Mainnet deployment at [`0xC971D348357BDD36FC444045bA96e9494A3970Cc`](https://etherscan.io/address/0xC971D348357BDD36FC444045bA96e9494A3970Cc#code) was published and verified on Etherscan under the MIT License and retains that license; new Lykos Finance deployments and telemetry contracts use `BUSL-1.1`. Vendored libraries under `lib/` retain their respective upstream licenses.
