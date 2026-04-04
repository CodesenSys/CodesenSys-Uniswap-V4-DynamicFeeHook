// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";

import {DynamicFeeHook} from "../../src/DynamicFeeHook.sol";
import {PoolConfig, VolatilityState} from "../../src/core/Types.sol";

/// @notice Drives state mutations for DynamicFeeHookInvariantTest.
///         The invariant fuzzer calls this contract's public functions in random sequences.
///
/// @dev Two operations are exposed:
///        - swap:                       executes a swap on one of the registered pools
///        - trySetConfigOnConfiguredPool: attempts to overwrite an already-set config (must always revert)
///
///      Ghost state tracks:
///        - The config captured at registration time (to compare against live contract state)
///        - Every fee emitted by FeeUpdated across all swaps (to assert fee bounds)
///        - Which pools have had at least one swap (to assert non-zero price invariant)
///
///      Token ownership: all swaps are executed as `actor` (the invariant test contract),
///      which holds tokens and approvals set up during setUp.
contract Handler is CommonBase, StdCheats, StdUtils {
    using PoolIdLibrary for PoolKey;

    // ─────────────────────────────────────────────────────────────────────────
    //  Constants
    // ─────────────────────────────────────────────────────────────────────────

    bytes32 constant FEE_UPDATED_SIG = keccak256("FeeUpdated(bytes32,uint24,uint96)");

    // ─────────────────────────────────────────────────────────────────────────
    //  Immutables
    // ─────────────────────────────────────────────────────────────────────────

    DynamicFeeHook public immutable hook;
    IUniswapV4Router04 public immutable swapRouter;

    /// @notice The invariant test contract — owns all tokens and ERC20/Permit2 approvals.
    address public immutable actor;

    // ─────────────────────────────────────────────────────────────────────────
    //  Pool registry
    // ─────────────────────────────────────────────────────────────────────────

    PoolKey[] internal _pools;

    // ─────────────────────────────────────────────────────────────────────────
    //  Ghost state
    // ─────────────────────────────────────────────────────────────────────────

    /// @dev Config captured at registration — must equal live contract state at all times.
    mapping(PoolId => PoolConfig) internal _ghostConfig;

    /// @dev Parallel arrays: poolId and fee for every FeeUpdated event observed.
    PoolId[] internal _feePoolIds;
    uint24[] internal _feeValues;

    /// @dev True once a pool has had at least one successful swap.
    mapping(PoolId => bool) internal _hasSwapped;

    // ─────────────────────────────────────────────────────────────────────────
    //  Constructor
    // ─────────────────────────────────────────────────────────────────────────

    constructor(DynamicFeeHook _hook, IUniswapV4Router04 _swapRouter, address _actor) {
        hook = _hook;
        swapRouter = _swapRouter;
        actor = _actor;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Setup (called by the invariant test, not the fuzzer)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Registers a pool and snapshots its config as ghost state.
    /// @dev Only the invariant test contract (actor) may call this.
    ///      The fuzzer calls handler functions from arbitrary senders — this guard
    ///      prevents it from injecting arbitrary ghost state even when targetSelector
    ///      does not fully restrict the selector list.
    function registerPool(PoolKey calldata key, PoolConfig calldata config) external {
        if (msg.sender != actor) return;
        _pools.push(key);
        _ghostConfig[key.toId()] = config;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Handler operations (called by the fuzzer)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Executes a swap on a randomly selected pool.
    ///         Records any FeeUpdated event emitted during the swap.
    function swap(uint256 poolSeed, uint256 amountIn, bool zeroForOne) external {
        if (_pools.length == 0) return;

        PoolKey memory key = _pools[poolSeed % _pools.length];
        PoolId id = key.toId();
        amountIn = bound(amountIn, 1e15, 5e18);

        vm.recordLogs();

        // Execute the swap as `actor`, which holds tokens and approvals.
        vm.prank(actor);
        try swapRouter.swapExactTokensForTokens(
            amountIn, 0, zeroForOne, key, "", actor, type(uint256).max
        ) {
            _hasSwapped[id] = true;
            _captureFee(id);
        } catch {
            // Swap may revert when price moves to the boundary of the tick range — skip.
        }
    }

    /// @notice Attempts to overwrite the config of an already-configured pool.
    ///         This MUST always revert with PoolAlreadyInitialized.
    ///         The invariant_ConfigIsImmutableAfterRegistration invariant will
    ///         catch any case where this silently succeeds.
    function trySetConfigOnConfiguredPool(uint256 poolSeed, PoolConfig calldata config) external {
        if (_pools.length == 0) return;

        PoolKey memory key = _pools[poolSeed % _pools.length];
        try hook.setPoolConfig(key, config) {} catch {}
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Internal
    // ─────────────────────────────────────────────────────────────────────────

    /// @dev Parses recorded logs for FeeUpdated and appends to ghost fee arrays.
    function _captureFee(PoolId id) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == FEE_UPDATED_SIG) {
                (uint24 fee,) = abi.decode(logs[i].data, (uint24, uint96));
                _feePoolIds.push(id);
                _feeValues.push(fee);
            }
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  View helpers (read by invariant assertions)
    // ─────────────────────────────────────────────────────────────────────────

    function pools() external view returns (PoolKey[] memory) {
        return _pools;
    }

    function ghostConfig(PoolId id) external view returns (PoolConfig memory) {
        return _ghostConfig[id];
    }

    function hasSwapped(PoolId id) external view returns (bool) {
        return _hasSwapped[id];
    }

    function recordedFeesLength() external view returns (uint256) {
        return _feeValues.length;
    }

    /// @notice Returns the pool ID and fee value for the i-th recorded FeeUpdated event.
    function recordedFee(uint256 i) external view returns (PoolId poolId, uint24 fee) {
        return (_feePoolIds[i], _feeValues[i]);
    }
}
