// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";

interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

interface IERC20Common {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
    function symbol() external view returns (string memory);
}

/// @notice Minimal Chainlink-compatible ETH/USD feed used ONLY on testnets that lack an official
///         Chainlink AggregatorV3 push feed (e.g. Robinhood Chain Testnet 46630).
contract TestnetEthUsdFeed is IAggregatorV3 {
    uint8 public constant override decimals = 8;
    int256 public immutable priceAnswer;

    constructor(int256 _priceAnswer) {
        require(_priceAnswer > 0, "bad answer");
        priceAnswer = _priceAnswer;
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        return (1, priceAnswer, block.timestamp, block.timestamp, 1);
    }
}

/// @notice Verified multi-chain configuration and keystore/env broadcast helpers for Dynamic Fee-LF.
abstract contract DynamicFeeLFConfig is Script {
    string internal constant PROJECT_NAME = "Dynamic Fee-LF";

    address internal constant EXPECTED_DEPLOYER = 0xdAbD0DD280b1f43F9C633169938B9d1b9183D319;
    address internal constant DEFAULT_TREASURY  = 0xE31CaA17A5cc711E2f800c536B52bcd789b46717;
    address internal constant PERMIT2           = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant FOUNDRY_DEFAULT_SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;

    int24 internal constant TICK_SPACING = 60;
    address internal constant ARB_SYS = address(0x64);
    bytes4 internal constant ARB_BLOCK_NUMBER_SELECTOR = 0xa3b1b31d;

    uint160 internal constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    struct ChainConfig {
        uint256 chainId;
        string name;
        string slug;
        bool isTestnet;
        address poolManager;
        address positionManager;
        address universalRouter;
        address quoter;
        address ethUsdFeed;
        address defaultStable;
        uint256 feedMaxStaleness;
        bool urHasMinHopPrice;
    }

    function getChainConfig(uint256 chainId) public pure returns (ChainConfig memory c) {
        if (chainId == 1) {
            // Ethereum Mainnet (reference deployment: 0xC971D348357BDD36FC444045bA96e9494A3970Cc)
            c = ChainConfig({
                chainId: 1,
                name: "Ethereum Mainnet",
                slug: "ethereum",
                isTestnet: false,
                poolManager: 0x000000000004444c5dc75cB358380D2e3dE08A90,
                positionManager: 0xbD216513d74C8cf14cf4747E6AaA6420FF64ee9e,
                universalRouter: 0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af,
                quoter: 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203,
                ethUsdFeed: 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419,
                defaultStable: 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48, // USDC
                feedMaxStaleness: 3600,
                urHasMinHopPrice: false
            });
        } else if (chainId == 4663) {
            // Robinhood Chain Mainnet
            c = ChainConfig({
                chainId: 4663,
                name: "Robinhood Chain",
                slug: "robinhood",
                isTestnet: false,
                poolManager: 0x8366a39CC670B4001A1121B8F6A443A643e40951,
                positionManager: 0x58daec3116aae6D93017bAAea7749052E8a04fA7,
                universalRouter: 0x8876789976dEcBfCbBbe364623C63652db8C0904,
                quoter: 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94,
                ethUsdFeed: 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9, // Chainlink ETH/USD (24h heartbeat)
                defaultStable: 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168, // USDG (6 decimals)
                feedMaxStaleness: 90_000, // 25h (official heartbeat = 86,400s)
                urHasMinHopPrice: false
            });
        } else if (chainId == 8453) {
            // Base Mainnet
            c = ChainConfig({
                chainId: 8453,
                name: "Base",
                slug: "base",
                isTestnet: false,
                poolManager: 0x498581fF718922c3f8e6A244956aF099B2652b2b,
                positionManager: 0x7C5f5A4bBd8fD63184577525326123B519429bDc,
                universalRouter: 0x6fF5693b99212Da76ad316178A184AB56D299b43,
                quoter: 0xE1A6C5803e3c44368b171BD680c7D32dfc92CA47,
                ethUsdFeed: 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70, // Chainlink ETH/USD (20m heartbeat)
                defaultStable: 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913, // USDC
                feedMaxStaleness: 3600,
                urHasMinHopPrice: false
            });
        } else if (chainId == 42161) {
            // Arbitrum One Mainnet
            c = ChainConfig({
                chainId: 42161,
                name: "Arbitrum One",
                slug: "arbitrum",
                isTestnet: false,
                poolManager: 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32,
                positionManager: 0xd88F38F930b7952f2DB2432Cb002E7abbF3dD869,
                universalRouter: 0xA51afAFe0263b40EdaEf0Df8781eA9aa03E381a3,
                quoter: 0x8928074CA1b241D8Ec02815881c1Af11E8bC5219,
                ethUsdFeed: 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612, // Chainlink ETH/USD (~29m heartbeat)
                defaultStable: 0xaf88d065e77c8cC2239327C5EDb3A432268e5831, // USDC
                feedMaxStaleness: 3600,
                urHasMinHopPrice: false
            });
        } else if (chainId == 46630) {
            // Robinhood Chain Testnet
            c = ChainConfig({
                chainId: 46630,
                name: "Robinhood Chain Testnet",
                slug: "robinhood-testnet",
                isTestnet: true,
                poolManager: 0x8366a39CC670B4001A1121B8F6A443A643e40951,
                positionManager: 0x58daec3116aae6D93017bAAea7749052E8a04fA7,
                universalRouter: 0x8876789976dEcBfCbBbe364623C63652db8C0904,
                quoter: 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94,
                ethUsdFeed: address(0), // Auto-deploys TestnetEthUsdFeed unless ETH_USD_FEED env is set
                defaultStable: 0xbf4479C07Dc6fdc6dAa764A0ccA06969e894275F,
                feedMaxStaleness: 90_000,
                urHasMinHopPrice: false
            });
        } else if (chainId == 84532) {
            // Base Sepolia Testnet
            c = ChainConfig({
                chainId: 84532,
                name: "Base Sepolia",
                slug: "base-sepolia",
                isTestnet: true,
                poolManager: 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408,
                positionManager: 0x4B2C77d209D3405F41a037Ec6c77F7F5b8e2ca80,
                universalRouter: 0x492E6456D9528771018DeB9E87ef7750EF184104,
                quoter: 0x5e6B8B8AFA7e5CEF6C09dd2A67aBA9FB12C75623,
                ethUsdFeed: 0x4aDC67696bA383F43DD60A9e78F2C97Fbbfc7cb1, // Official Chainlink ETH/USD
                defaultStable: 0x036CbD53842c5426634e7929541eC2318f3dCF7e, // USDC
                feedMaxStaleness: 7200,
                urHasMinHopPrice: false
            });
        } else if (chainId == 421614) {
            // Arbitrum Sepolia Testnet
            c = ChainConfig({
                chainId: 421614,
                name: "Arbitrum Sepolia",
                slug: "arbitrum-sepolia",
                isTestnet: true,
                poolManager: 0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317,
                positionManager: 0xAc631556d3d4019C95769033B5E719dD77124BAc,
                universalRouter: 0xeFd1D4bD4cf1e86Da286BB4CB1B8BcED9C10BA47,
                quoter: 0x421A00F1d80D41a8904Ba6079A92A848696f331E,
                ethUsdFeed: address(0),
                defaultStable: address(0),
                feedMaxStaleness: 7200,
                urHasMinHopPrice: false
            });
        } else {
            revert("DynamicFeeLFConfig: unsupported chainId");
        }
    }

    /// @dev Resolves deployer and optional raw private key.
    ///      - If PRIVATE_KEY env var is set (e.g. fork tests), uses it.
    ///      - Otherwise supports Foundry keystore (`--account lf-dplr`) and dry-run simulation.
    function _resolveBroadcaster(bool isTestnet) internal view returns (address deployer, uint256 pk) {
        pk = vm.envOr("PRIVATE_KEY", uint256(0));
        if (pk != 0) {
            deployer = vm.addr(pk);
        } else if (msg.sender != FOUNDRY_DEFAULT_SENDER) {
            deployer = msg.sender;
        } else {
            deployer = vm.envOr("DEPLOYER", EXPECTED_DEPLOYER);
        }

        if (!isTestnet && !vm.envOr("ALLOW_TEST_DEPLOYER", false)) {
            require(deployer == EXPECTED_DEPLOYER, "Wrong deployer wallet for mainnet");
        }
    }

    function _startBroadcastWith(address deployer, uint256 pk) internal {
        if (pk != 0) {
            vm.startBroadcast(pk);
        } else {
            vm.startBroadcast(deployer);
        }
    }

    /// @dev resolves HOOK_ADDRESS (or legacy HOOK_ADDRESS_V8), falling back to deployments/<slug>.json
    function _resolveHookAddress(string memory slug) internal view returns (address hook) {
        hook = vm.envOr("HOOK_ADDRESS", vm.envOr("HOOK_ADDRESS_V8", address(0)));
        if (hook == address(0)) {
            string memory path = string.concat(vm.projectRoot(), "/deployments/", slug, ".json");
            if (vm.exists(path)) {
                string memory json = vm.readFile(path);
                hook = vm.parseJsonAddress(json, ".hook");
            }
        }
        require(hook != address(0), "HOOK_ADDRESS not set and not found in deployments/<chain>.json");
    }

    /// @dev Safe ERC-20 approve (handles USDT-style tokens with missing return value or non-zero reset)
    function _safeApprove(address token, address owner, address spender, uint256 amount) internal {
        uint256 current = IERC20Common(token).allowance(owner, spender);
        if (current >= amount) return;
        if (current != 0) _rawApprove(token, spender, 0);
        _rawApprove(token, spender, amount);
    }

    function _rawApprove(address token, address spender, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "ERC20 approve failed");
    }

    /// @dev Returns true L2 block number on Arbitrum / Arbitrum Orbit chains (Robinhood Chain),
    ///      where Solidity `block.number` returns the L1 block number.
    function _currentChainBlockNumber(uint256 chainId) internal view returns (uint256 n) {
        if (chainId == 4663 || chainId == 46630 || chainId == 42161 || chainId == 421614) {
            (bool ok, bytes memory ret) = ARB_SYS.staticcall(abi.encodeWithSelector(ARB_BLOCK_NUMBER_SELECTOR));
            if (ok && ret.length >= 32) {
                n = abi.decode(ret, (uint256));
                if (n != 0) return n;
            }
        }
        return block.number;
    }

    function _approvePermit2(address token, address owner, address spender, uint160 amount, uint48 expiration)
        internal
    {
        _safeApprove(token, owner, PERMIT2, type(uint256).max);
        IAllowanceTransfer(PERMIT2).approve(token, spender, amount, expiration);
    }
}
