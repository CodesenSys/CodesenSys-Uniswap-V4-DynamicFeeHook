// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DynamicFeeHookBaseTest} from "./BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {VolatilityState} from "../../src/core/Types.sol";

/// @notice Tests for _afterSwap: EWMA volatility state updates.
///
///         Key behaviors under test:
///         - Before any swap: all state fields are zero.
///         - After the first swap: price and timestamp are stored; EWMA stays zero
///           (no previous price to diff against).
///         - After the second swap: EWMA becomes non-zero when price has moved.
///         - Larger price moves produce higher EWMA than smaller ones.
///         - Each pool maintains fully independent state.
contract AfterSwapTest is DynamicFeeHookBaseTest {
    using PoolIdLibrary for PoolKey;

    // ─────────────────────────────────────────────────────────────────────────
    //  Initial state
    // ─────────────────────────────────────────────────────────────────────────

    function test_AfterSwap_InitialStateIsZero() public view {
        VolatilityState memory state = hook.getVolatilityState(poolId);
        assertEq(state.lastSqrtPriceX96, 0);
        assertEq(state.ewmaVolatility, 0);
        assertEq(state.lastTimestamp, 0);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  First swap — price recorded, EWMA stays zero
    // ─────────────────────────────────────────────────────────────────────────

    function test_AfterSwap_FirstSwap_StoresPrice() public {
        _doSwap(1e18, true);
        assertGt(hook.getVolatilityState(poolId).lastSqrtPriceX96, 0, "price not stored after first swap");
    }

    function test_AfterSwap_FirstSwap_StoresTimestamp() public {
        _doSwap(1e18, true);
        assertEq(hook.getVolatilityState(poolId).lastTimestamp, uint32(block.timestamp));
    }

    function test_AfterSwap_FirstSwap_EwmaRemainsZero() public {
        _doSwap(1e18, true);
        assertEq(hook.getVolatilityState(poolId).ewmaVolatility, 0, "ewma should be 0 - no prior price to diff against");
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Second swap — EWMA updated on price movement
    // ─────────────────────────────────────────────────────────────────────────

    function test_AfterSwap_SecondSwap_ProducesNonZeroEwma() public {
        _doSwap(1e18, true);
        _doSwap(1e18, false);
        assertGt(hook.getVolatilityState(poolId).ewmaVolatility, 0, "ewma should be non-zero after price movement");
    }

    function test_AfterSwap_SecondSwap_UpdatesPrice() public {
        _doSwap(1e18, true);
        uint128 priceAfterFirst = hook.getVolatilityState(poolId).lastSqrtPriceX96;

        _doSwap(1e18, false);
        uint128 priceAfterSecond = hook.getVolatilityState(poolId).lastSqrtPriceX96;

        assertTrue(priceAfterFirst != priceAfterSecond, "price should differ after second swap");
    }

    function test_AfterSwap_SecondSwap_UpdatesTimestamp() public {
        _doSwap(1e18, true);
        vm.warp(block.timestamp + 12);

        _doSwap(1e18, false);
        assertEq(hook.getVolatilityState(poolId).lastTimestamp, uint32(block.timestamp));
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  EWMA magnitude reflects price impact
    // ─────────────────────────────────────────────────────────────────────────

    function test_AfterSwap_LargerPriceMove_ProducesHigherEwma() public {
        // Small move on default pool
        _doSwap(1e18, true);
        _doSwap(1e17, false);
        uint96 ewmaSmall = hook.getVolatilityState(poolId).ewmaVolatility;

        // Large move on a separate pool
        PoolKey memory key2 = _newPool();
        hook.setPoolConfig(key2, defaultConfig);
        _addLiquidity(key2);

        _doSwap(key2, 1e18, true);
        _doSwap(key2, 50e18, false);
        uint96 ewmaLarge = hook.getVolatilityState(key2.toId()).ewmaVolatility;

        assertGt(ewmaLarge, ewmaSmall, "larger price move should produce higher ewma");
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Pool isolation
    // ─────────────────────────────────────────────────────────────────────────

    function test_AfterSwap_PoolsHaveIndependentState() public {
        PoolKey memory key2 = _newPool();
        hook.setPoolConfig(key2, defaultConfig);
        _addLiquidity(key2);

        // Swap only in pool2
        _doSwap(key2, 1e18, true);
        _doSwap(key2, 1e18, false);

        // Pool1 state must be untouched
        VolatilityState memory state1 = hook.getVolatilityState(poolId);
        assertEq(state1.lastSqrtPriceX96, 0, "pool1 price should be unaffected by pool2 swaps");
        assertEq(state1.ewmaVolatility, 0, "pool1 ewma should be unaffected by pool2 swaps");

        // Pool2 state must be populated
        VolatilityState memory state2 = hook.getVolatilityState(key2.toId());
        assertGt(state2.lastSqrtPriceX96, 0);
        assertGt(state2.ewmaVolatility, 0);
    }
}
