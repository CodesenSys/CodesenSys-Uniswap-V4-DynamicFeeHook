// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {DynamicFeeHookBaseTest} from "./BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {PoolConfig, VolatilityState} from "../../src/core/Types.sol";
import {DEFAULT_FEE} from "../../src/core/Constants.sol";

/// @notice Tests for _beforeSwap: fee computation and override flag.
///
///         Key behaviors under test:
///         - First swap (no prior price) short-circuits with DEFAULT_FEE; no FeeUpdated event.
///         - Second swap uses the EWMA to compute a dynamic fee and emits FeeUpdated.
///         - The emitted fee is always within [minFee, maxFee] regardless of volatility.
///         - Both linear and sigmoid curves stay within configured bounds.
contract BeforeSwapTest is DynamicFeeHookBaseTest {
    // FeeUpdated(PoolId indexed poolId, uint24 fee, uint96 volatility)
    bytes32 constant FEE_UPDATED_SIG = keccak256("FeeUpdated(bytes32,uint24,uint96)");

    // ─────────────────────────────────────────────────────────────────────────
    //  First swap — no prior price, returns DEFAULT_FEE
    // ─────────────────────────────────────────────────────────────────────────

    function test_BeforeSwap_FirstSwap_DoesNotEmitFeeUpdated() public {
        vm.recordLogs();
        _doSwap(1e18, true);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertFalse(
                logs[i].emitter == address(hook) && logs[i].topics[0] == FEE_UPDATED_SIG,
                "FeeUpdated should not be emitted on first swap"
            );
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Second swap — dynamic fee computed and emitted
    // ─────────────────────────────────────────────────────────────────────────

    function test_BeforeSwap_SecondSwap_EmitsFeeUpdated() public {
        _doSwap(1e18, true);

        vm.recordLogs();
        _doSwap(1e18, false);

        assertTrue(_parseFeeFromLogs(vm.getRecordedLogs()) > 0, "FeeUpdated not emitted on second swap");
    }

    function test_BeforeSwap_SecondSwap_FeeWithinLinearConfigBounds() public {
        _doSwap(1e18, true);

        vm.recordLogs();
        _doSwap(1e18, false);

        (bool found, uint24 fee) = _tryParseFeeFromLogs(vm.getRecordedLogs());
        assertTrue(found, "FeeUpdated not emitted");
        assertGe(fee, defaultConfig.minFee, "fee below minFee");
        assertLe(fee, defaultConfig.maxFee, "fee above maxFee");
    }

    function test_BeforeSwap_SecondSwap_FeeWithinSigmoidConfigBounds() public {
        PoolKey memory key = _newPool();
        PoolConfig memory sigmoidConfig =
            PoolConfig({minFee: 500, maxFee: 50_000, decayFactor: 950, useSigmoid: true});
        hook.setPoolConfig(key, sigmoidConfig);
        _addLiquidity(key);

        _doSwap(key, 1e18, true);

        vm.recordLogs();
        _doSwap(key, 1e18, false);

        (bool found, uint24 fee) = _tryParseFeeFromLogs(vm.getRecordedLogs());
        assertTrue(found, "FeeUpdated not emitted");
        assertGe(fee, sigmoidConfig.minFee, "sigmoid fee below minFee");
        assertLe(fee, sigmoidConfig.maxFee, "sigmoid fee above maxFee");
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Helpers
    // ─────────────────────────────────────────────────────────────────────────

    function _parseFeeFromLogs(Vm.Log[] memory logs) internal view returns (uint24 fee) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == FEE_UPDATED_SIG) {
                (fee,) = abi.decode(logs[i].data, (uint24, uint96));
                return fee;
            }
        }
        revert("FeeUpdated event not found in logs");
    }

    function _tryParseFeeFromLogs(Vm.Log[] memory logs) internal view returns (bool found, uint24 fee) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == FEE_UPDATED_SIG) {
                (fee,) = abi.decode(logs[i].data, (uint24, uint96));
                return (true, fee);
            }
        }
    }
}
