// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {CurrencyLibrary, Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {BaseScript} from "./base/BaseScript.sol";
import {LiquidityHelpers} from "./base/LiquidityHelpers.sol";
import {DynamicFeeHook} from "../src/DynamicFeeHook.sol";
import {PoolConfig} from "../src/core/Types.sol";

/// @notice End-to-end deployment script for Sepolia testnet.
///
///         Execution order:
///           1. Mine hook address (CREATE2 salt) and deploy DynamicFeeHook
///           2. Initialize the pool with DYNAMIC_FEE_FLAG
///           3. Register pool config via setPoolConfig
///           4. Add full-range liquidity
///           5. Execute a test swap to verify the hook is live
///
/// @dev Prerequisites:
///      - Set SEPOLIA_RPC_URL and PRIVATE_KEY in your .env
///      - token0 and token1 in BaseScript must point to valid Sepolia ERC-20s
///        (e.g. from the Uniswap Sepolia faucet, or deploy your own test tokens first)
///
/// @dev Run with:
///      forge script script/DeploySepolia.s.sol \
///        --rpc-url $SEPOLIA_RPC_URL \
///        --broadcast \
///        --verify \
///        --etherscan-api-key $ETHERSCAN_API_KEY
contract DeploySepoliaScript is BaseScript, LiquidityHelpers {
    using CurrencyLibrary for Currency;

    // ─────────────────────────────────────────────────────────────────────────
    //  Pool configuration
    // ─────────────────────────────────────────────────────────────────────────

    /// @dev Dynamic fee pools must use LPFeeLibrary.DYNAMIC_FEE_FLAG as the fee field.
    uint24 constant DYNAMIC_FEE = LPFeeLibrary.DYNAMIC_FEE_FLAG;
    int24 constant TICK_SPACING = 60;
    uint160 constant STARTING_PRICE = 2 ** 96; // sqrt(1) * 2^96 — 1:1 ratio

    // ─────────────────────────────────────────────────────────────────────────
    //  Hook config (DynamicFeeHook-specific)
    // ─────────────────────────────────────────────────────────────────────────

    PoolConfig poolConfig = PoolConfig({
        minFee: 500,        // 0.05% — minimum fee even at zero volatility
        maxFee: 10_000,     // 1.00% — maximum fee at peak volatility
        decayFactor: 900,   // 0.9 — EWMA decays slowly (long memory)
        useSigmoid: false   // linear interpolation between minFee and maxFee
    });

    // ─────────────────────────────────────────────────────────────────────────
    //  Liquidity parameters
    // ─────────────────────────────────────────────────────────────────────────

    uint256 constant TOKEN0_AMOUNT = 10e18;
    uint256 constant TOKEN1_AMOUNT = 10e18;

    function run() external {
        // ── Step 1: Mine salt and deploy hook ─────────────────────────────────
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        );

        // HookMiner runs off-chain — no broadcast needed.
        (address hookAddress, bytes32 salt) = HookMiner.find(
            CREATE2_FACTORY,
            flags,
            type(DynamicFeeHook).creationCode,
            abi.encode(address(poolManager))
        );

        vm.startBroadcast();

        DynamicFeeHook hook = new DynamicFeeHook{salt: salt}(poolManager);
        require(address(hook) == hookAddress, "DeploySepolia: hook address mismatch");

        // ── Step 2: Build pool key ─────────────────────────────────────────────
        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: DYNAMIC_FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(hook))
        });

        // ── Step 3: Initialize pool + register config ─────────────────────────
        // initializePool must be called before setPoolConfig so the pool exists.
        positionManager.initializePool(key, STARTING_PRICE);

        // Register fee config — immutable after this call.
        hook.setPoolConfig(key, poolConfig);

        // ── Step 4: Add liquidity ──────────────────────────────────────────────
        int24 currentTick = TickMath.getTickAtSqrtPrice(STARTING_PRICE);
        int24 tickLower = _truncate((currentTick - 750 * TICK_SPACING), TICK_SPACING);
        int24 tickUpper = _truncate((currentTick + 750 * TICK_SPACING), TICK_SPACING);

        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            STARTING_PRICE,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            TOKEN0_AMOUNT,
            TOKEN1_AMOUNT
        );

        (bytes memory actions, bytes[] memory mintParams) = _mintLiquidityParams(
            key,
            tickLower,
            tickUpper,
            liquidity,
            TOKEN0_AMOUNT + 1,
            TOKEN1_AMOUNT + 1,
            deployerAddress,
            new bytes(0)
        );

        tokenApprovals();

        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeWithSelector(
            positionManager.modifyLiquidities.selector,
            abi.encode(actions, mintParams),
            block.timestamp + 3600
        );
        positionManager.multicall(calls);

        // ── Step 5: Test swap to verify the hook is live ──────────────────────
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);

        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: key,
            hookData: new bytes(0),
            receiver: deployerAddress,
            deadline: block.timestamp + 3600
        });

        vm.stopBroadcast();
    }

    function _truncate(int24 tick, int24 spacing) internal pure returns (int24) {
        /// forge-lint: disable-next-line(divide-before-multiply)
        return (tick / spacing) * spacing;
    }
}
