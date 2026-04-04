// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Errors
/// @author CodesenSys (Haseeb Ali)
/// @notice Centralized custom errors for the DynamicFeeHook system.
///
/// @dev Custom errors are used throughout in preference to string reverts:
///      they cost less gas to deploy and revert, and their typed selectors
///      enable precise matching in tests and off-chain tooling.

/// @notice Thrown when PoolConfig has minFee >= maxFee.
/// @param minFee The provided minimum fee.
/// @param maxFee The provided maximum fee.
error InvalidFeeRange(uint24 minFee, uint24 maxFee);

/// @notice Thrown when PoolConfig.maxFee exceeds the protocol maximum (MAX_FEE).
/// @param maxFee The provided maximum fee.
error MaxFeeExceeded(uint24 maxFee);

/// @notice Thrown when PoolConfig.minFee is zero.
///         A zero minimum fee makes no economic sense for LPs.
error MinFeeTooLow();

/// @notice Thrown when PoolConfig.decayFactor is outside the valid range [1, DECAY_PRECISION - 1].
/// @param decayFactor The provided decay factor.
error InvalidDecayFactor(uint32 decayFactor);

/// @notice Thrown when a pool config is set more than once.
///         Config is immutable after the first registration — prevents griefing via overwrite.
error PoolAlreadyInitialized();
