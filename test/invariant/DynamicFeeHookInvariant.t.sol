// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {StdInvariant} from "forge-std/StdInvariant.sol";

import {DynamicFeeHookBaseTest} from "../unit/BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {Handler} from "./Handler.sol";
import {PoolConfig, VolatilityState} from "../../src/core/Types.sol";

/// @notice Invariant test suite for DynamicFeeHook.
///
/// @dev The fuzzer calls Handler's public functions in random sequences to drive
///      state transitions. After each call sequence, the invariant functions below
///      are executed to verify that core protocol properties still hold.
///
///      Invariants verified:
///
///        1. FEE BOUNDS
///           Every fee returned by beforeSwap is within [minFee, maxFee].
///           This is the contract's primary safety guarantee for LPs.
///
///        2. CONFIG IMMUTABILITY
///           Once a pool's config is registered via setPoolConfig, it never changes.
///           No sequence of Handler calls — including trySetConfigOnConfiguredPool —
///           should be able to alter the stored config.
///
///        3. EWMA OVERFLOW SAFETY
///           ewmaVolatility never exceeds type(uint96).max regardless of price
///           movements, even with extreme swap sizes or adversarial sequences.
///
///        4. PRICE RECORDED AFTER FIRST SWAP
///           Once a pool has had at least one swap, lastSqrtPriceX96 is always > 0.
///           A zero price after a swap would indicate a storage corruption bug.
contract DynamicFeeHookInvariantTest is DynamicFeeHookBaseTest {
    using PoolIdLibrary for PoolKey;

    Handler public handler;

    // ─────────────────────────────────────────────────────────────────────────
    //  Setup
    // ─────────────────────────────────────────────────────────────────────────

    function setUp() public override {
        super.setUp();

        // The invariant test contract (address(this)) owns all tokens and approvals
        // from deployCurrencyPair(). It is passed to Handler as the `actor` so that
        // swaps execute in its context.
        handler = new Handler(hook, swapRouter, address(this));

        // Register the default pool (already initialized + configured + has liquidity).
        handler.registerPool(poolKey, defaultConfig);

        // Pool 2: sigmoid curve, wider fee band.
        PoolKey memory pool2 = _newPool();
        PoolConfig memory config2 =
            PoolConfig({minFee: 500, maxFee: 50_000, decayFactor: 950, useSigmoid: true});
        hook.setPoolConfig(pool2, config2);
        _addLiquidity(pool2);
        handler.registerPool(pool2, config2);

        // Pool 3: linear curve, very wide fee band, slow-moving EWMA.
        PoolKey memory pool3 = _newPool();
        PoolConfig memory config3 =
            PoolConfig({minFee: 10, maxFee: 100_000, decayFactor: 500, useSigmoid: false});
        hook.setPoolConfig(pool3, config3);
        _addLiquidity(pool3);
        handler.registerPool(pool3, config3);

        // Whitelist only the two operations the fuzzer should call.
        // registerPool is intentionally excluded — it is a setUp helper, not a fuzzable operation.
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = handler.swap.selector;
        selectors[1] = handler.trySetConfigOnConfiguredPool.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Invariant 1: Fee bounds
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Every fee emitted by FeeUpdated is within [minFee, maxFee] for its pool.
    function invariant_FeeAlwaysWithinConfigBounds() external view {
        uint256 len = handler.recordedFeesLength();
        for (uint256 i; i < len; i++) {
            (PoolId id, uint24 fee) = handler.recordedFee(i);
            PoolConfig memory config = handler.ghostConfig(id);
            assertGe(fee, config.minFee, "fee below minFee");
            assertLe(fee, config.maxFee, "fee above maxFee");
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Invariant 2: Config immutability
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice The live config stored in the hook always matches the ghost config
    ///         captured at registration time, for every registered pool.
    function invariant_ConfigIsImmutableAfterRegistration() external view {
        PoolKey[] memory pools = handler.pools();
        for (uint256 i; i < pools.length; i++) {
            PoolId id = pools[i].toId();
            PoolConfig memory stored = hook.getPoolConfig(id);
            PoolConfig memory ghost = handler.ghostConfig(id);

            assertEq(stored.minFee, ghost.minFee, "minFee changed after registration");
            assertEq(stored.maxFee, ghost.maxFee, "maxFee changed after registration");
            assertEq(stored.decayFactor, ghost.decayFactor, "decayFactor changed after registration");
            assertEq(stored.useSigmoid, ghost.useSigmoid, "useSigmoid changed after registration");
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Invariant 3: EWMA overflow safety
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice ewmaVolatility never overflows uint96, regardless of swap magnitude or sequence.
    function invariant_EwmaDoesNotExceedUint96Max() external view {
        PoolKey[] memory pools = handler.pools();
        for (uint256 i; i < pools.length; i++) {
            VolatilityState memory state = hook.getVolatilityState(pools[i].toId());
            assertLe(uint256(state.ewmaVolatility), uint256(type(uint96).max), "ewma overflowed uint96");
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Invariant 4: Price recorded after first swap
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Once a pool has had at least one swap, lastSqrtPriceX96 is always > 0.
    function invariant_PriceIsNonZeroAfterFirstSwap() external view {
        PoolKey[] memory pools = handler.pools();
        for (uint256 i; i < pools.length; i++) {
            PoolId id = pools[i].toId();
            if (handler.hasSwapped(id)) {
                VolatilityState memory state = hook.getVolatilityState(id);
                assertGt(state.lastSqrtPriceX96, 0, "price is zero after swap");
            }
        }
    }
}
