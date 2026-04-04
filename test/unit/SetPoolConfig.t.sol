// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DynamicFeeHookBaseTest} from "./BaseTest.t.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {PoolConfig} from "../../src/core/Types.sol";
import {MAX_FEE, DECAY_PRECISION} from "../../src/core/Constants.sol";
import {InvalidFeeRange, MaxFeeExceeded, MinFeeTooLow, InvalidDecayFactor, PoolAlreadyInitialized} from "../../src/core/Errors.sol";

contract SetPoolConfigTest is DynamicFeeHookBaseTest {
    using PoolIdLibrary for PoolKey;

    // ─────────────────────────────────────────────────────────────────────────
    //  Happy path
    // ─────────────────────────────────────────────────────────────────────────

    function test_SetPoolConfig_StoresConfigCorrectly() public view {
        PoolConfig memory stored = hook.getPoolConfig(poolId);
        assertEq(stored.minFee, defaultConfig.minFee);
        assertEq(stored.maxFee, defaultConfig.maxFee);
        assertEq(stored.decayFactor, defaultConfig.decayFactor);
        assertEq(stored.useSigmoid, defaultConfig.useSigmoid);
    }

    function test_SetPoolConfig_AcceptsMinimumDecayFactor() public {
        PoolKey memory key = _newPool();
        hook.setPoolConfig(key, PoolConfig({minFee: 100, maxFee: 1000, decayFactor: 1, useSigmoid: false}));
        assertEq(hook.getPoolConfig(key.toId()).decayFactor, 1);
    }

    function test_SetPoolConfig_AcceptsMaximumDecayFactor() public {
        PoolKey memory key = _newPool();
        hook.setPoolConfig(key, PoolConfig({minFee: 100, maxFee: 1000, decayFactor: 999, useSigmoid: false}));
        assertEq(hook.getPoolConfig(key.toId()).decayFactor, 999);
    }

    function test_SetPoolConfig_AcceptsMaxAllowedFee() public {
        PoolKey memory key = _newPool();
        hook.setPoolConfig(key, PoolConfig({minFee: 1, maxFee: MAX_FEE, decayFactor: 900, useSigmoid: false}));
        assertEq(hook.getPoolConfig(key.toId()).maxFee, MAX_FEE);
    }

    function test_SetPoolConfig_AcceptsSigmoidCurve() public {
        PoolKey memory key = _newPool();
        hook.setPoolConfig(key, PoolConfig({minFee: 100, maxFee: 1000, decayFactor: 900, useSigmoid: true}));
        assertTrue(hook.getPoolConfig(key.toId()).useSigmoid);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Immutability
    // ─────────────────────────────────────────────────────────────────────────

    function test_SetPoolConfig_RevertsOnDoubleInit() public {
        vm.expectRevert(PoolAlreadyInitialized.selector);
        hook.setPoolConfig(poolKey, defaultConfig);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Fee range validation
    // ─────────────────────────────────────────────────────────────────────────

    function test_SetPoolConfig_RevertsWhenMinFeeIsZero() public {
        PoolKey memory key = _newPool();
        vm.expectRevert(MinFeeTooLow.selector);
        hook.setPoolConfig(key, PoolConfig({minFee: 0, maxFee: 1000, decayFactor: 900, useSigmoid: false}));
    }

    function test_SetPoolConfig_RevertsWhenMaxFeeExceedsLimit() public {
        PoolKey memory key = _newPool();
        uint24 bad = MAX_FEE + 1;
        vm.expectRevert(abi.encodeWithSelector(MaxFeeExceeded.selector, bad));
        hook.setPoolConfig(key, PoolConfig({minFee: 100, maxFee: bad, decayFactor: 900, useSigmoid: false}));
    }

    function test_SetPoolConfig_RevertsWhenMinFeeEqualsMaxFee() public {
        PoolKey memory key = _newPool();
        vm.expectRevert(abi.encodeWithSelector(InvalidFeeRange.selector, 1000, 1000));
        hook.setPoolConfig(key, PoolConfig({minFee: 1000, maxFee: 1000, decayFactor: 900, useSigmoid: false}));
    }

    function test_SetPoolConfig_RevertsWhenMinFeeExceedsMaxFee() public {
        PoolKey memory key = _newPool();
        vm.expectRevert(abi.encodeWithSelector(InvalidFeeRange.selector, 5000, 1000));
        hook.setPoolConfig(key, PoolConfig({minFee: 5000, maxFee: 1000, decayFactor: 900, useSigmoid: false}));
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Decay factor validation
    // ─────────────────────────────────────────────────────────────────────────

    function test_SetPoolConfig_RevertsWhenDecayFactorIsZero() public {
        PoolKey memory key = _newPool();
        vm.expectRevert(abi.encodeWithSelector(InvalidDecayFactor.selector, 0));
        hook.setPoolConfig(key, PoolConfig({minFee: 100, maxFee: 1000, decayFactor: 0, useSigmoid: false}));
    }

    function test_SetPoolConfig_RevertsWhenDecayFactorAtPrecisionBoundary() public {
        PoolKey memory key = _newPool();
        vm.expectRevert(abi.encodeWithSelector(InvalidDecayFactor.selector, DECAY_PRECISION));
        hook.setPoolConfig(
            key, PoolConfig({minFee: 100, maxFee: 1000, decayFactor: DECAY_PRECISION, useSigmoid: false})
        );
    }
}
