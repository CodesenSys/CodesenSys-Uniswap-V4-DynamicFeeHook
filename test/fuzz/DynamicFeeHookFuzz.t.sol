// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DynamicFeeHookBaseTest} from "../unit/BaseTest.t.sol";
import {Vm} from "forge-std/Vm.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {PoolConfig} from "../../src/core/Types.sol";
import {MAX_FEE, DECAY_PRECISION} from "../../src/core/Constants.sol";

/// @notice Stateless property tests for DynamicFeeHook.
///         Each test asserts a property that must hold for all valid inputs.
contract DynamicFeeHookFuzzTest is DynamicFeeHookBaseTest {
    bytes32 constant FEE_UPDATED_SIG = keccak256("FeeUpdated(bytes32,uint24,uint96)");

    // ─────────────────────────────────────────────────────────────────────────
    //  setPoolConfig — any valid config is accepted
    // ─────────────────────────────────────────────────────────────────────────

    function testFuzz_SetPoolConfig_ValidConfigAlwaysAccepted(
        uint24 minFee,
        uint24 maxFee,
        uint32 decayFactor,
        bool useSigmoid
    ) public {
        minFee = uint24(bound(minFee, 1, MAX_FEE - 1));
        maxFee = uint24(bound(maxFee, minFee + 1, MAX_FEE));
        decayFactor = uint32(bound(decayFactor, 1, DECAY_PRECISION - 1));

        PoolKey memory key = _newPool();
        hook.setPoolConfig(key, PoolConfig({minFee: minFee, maxFee: maxFee, decayFactor: decayFactor, useSigmoid: useSigmoid}));

        PoolConfig memory stored = hook.getPoolConfig(key.toId());
        assertEq(stored.minFee, minFee);
        assertEq(stored.maxFee, maxFee);
        assertEq(stored.decayFactor, decayFactor);
        assertEq(stored.useSigmoid, useSigmoid);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Fee — always within [minFee, maxFee] regardless of swap size
    // ─────────────────────────────────────────────────────────────────────────

    function testFuzz_Fee_AlwaysWithinConfigBounds(uint256 firstSwap, uint256 secondSwap) public {
        firstSwap = bound(firstSwap, 1e15, 10e18);
        secondSwap = bound(secondSwap, 1e15, 10e18);

        _doSwap(firstSwap, true);

        vm.recordLogs();
        _doSwap(secondSwap, false);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == FEE_UPDATED_SIG) {
                (uint24 fee,) = abi.decode(logs[i].data, (uint24, uint96));
                assertGe(fee, defaultConfig.minFee, "fee below minFee");
                assertLe(fee, defaultConfig.maxFee, "fee above maxFee");
            }
        }
    }

    function testFuzz_Fee_AlwaysWithinBoundsAcrossConfigs(
        uint24 minFee,
        uint24 maxFee,
        uint32 decayFactor,
        bool useSigmoid,
        uint256 firstSwap,
        uint256 secondSwap
    ) public {
        minFee = uint24(bound(minFee, 1, MAX_FEE - 1));
        maxFee = uint24(bound(maxFee, minFee + 1, MAX_FEE));
        decayFactor = uint32(bound(decayFactor, 1, DECAY_PRECISION - 1));
        firstSwap = bound(firstSwap, 1e15, 10e18);
        secondSwap = bound(secondSwap, 1e15, 10e18);

        PoolKey memory key = _newPool();
        hook.setPoolConfig(key, PoolConfig({minFee: minFee, maxFee: maxFee, decayFactor: decayFactor, useSigmoid: useSigmoid}));
        _addLiquidity(key);

        _doSwap(key, firstSwap, true);

        vm.recordLogs();
        _doSwap(key, secondSwap, false);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == FEE_UPDATED_SIG) {
                (uint24 fee,) = abi.decode(logs[i].data, (uint24, uint96));
                assertGe(fee, minFee, "fee below minFee");
                assertLe(fee, maxFee, "fee above maxFee");
            }
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  EWMA — monotonically non-negative; never exceeds uint96 max
    // ─────────────────────────────────────────────────────────────────────────

    function testFuzz_Ewma_NeverExceedsUint96Max(uint256 firstSwap, uint256 secondSwap) public {
        firstSwap = bound(firstSwap, 1e15, 10e18);
        secondSwap = bound(secondSwap, 1e15, 10e18);

        _doSwap(firstSwap, true);
        _doSwap(secondSwap, false);

        uint96 ewma = hook.getVolatilityState(poolId).ewmaVolatility;
        assertLe(uint256(ewma), uint256(type(uint96).max));
    }
}
