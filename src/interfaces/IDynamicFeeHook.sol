// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {PoolConfig, VolatilityState} from "../core/Types.sol";

/// @title IDynamicFeeHook
/// @author CodesenSys (Haseeb Ali)
/// @notice External interface for the DynamicFeeHook contract.
///
/// @dev Callers interact with this hook via:
///      1. setPoolConfig   — registers fee config for a pool after initialization
///      2. getPoolConfig   — reads the immutable fee config for a pool
///      3. getVolatilityState — reads the live EWMA state for a pool
interface IDynamicFeeHook {
    // ─────────────────────────────────────────────────────────────────────────
    //  Events
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Emitted when a pool's fee config is registered for the first time.
    /// @param poolId The unique identifier of the pool.
    /// @param minFee The configured minimum fee (pips).
    /// @param maxFee The configured maximum fee (pips).
    /// @param decayFactor The EWMA decay parameter (parts-per-thousand).
    /// @param useSigmoid Whether the sigmoid fee curve is enabled.
    event ConfigSet(PoolId indexed poolId, uint24 minFee, uint24 maxFee, uint32 decayFactor, bool useSigmoid);

    /// @notice Emitted on each swap when the dynamic fee is computed.
    /// @param poolId The pool where the swap occurred.
    /// @param fee The fee applied to this swap (pips).
    /// @param volatility The EWMA volatility used to compute the fee (WAD-scaled).
    event FeeUpdated(PoolId indexed poolId, uint24 fee, uint96 volatility);

    // ─────────────────────────────────────────────────────────────────────────
    //  Mutating
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Registers the fee configuration for a pool.
    /// @dev Must be called after poolManager.initialize. Config is immutable after first call.
    ///      Reverts with PoolAlreadyInitialized if called a second time for the same pool.
    /// @param key The PoolKey identifying the pool.
    /// @param config The fee and volatility configuration to apply.
    function setPoolConfig(PoolKey calldata key, PoolConfig calldata config) external;

    // ─────────────────────────────────────────────────────────────────────────
    //  View
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Returns the fee configuration for a pool.
    /// @param poolId The pool identifier.
    /// @return The PoolConfig struct. All fields are zero if setPoolConfig has not been called.
    function getPoolConfig(PoolId poolId) external view returns (PoolConfig memory);

    /// @notice Returns the current EWMA volatility state for a pool.
    /// @param poolId The pool identifier.
    /// @return The VolatilityState struct. All fields are zero before the first swap.
    function getVolatilityState(PoolId poolId) external view returns (VolatilityState memory);
}
