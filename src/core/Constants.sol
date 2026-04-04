// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Constants
/// @author CodesenSys (Haseeb Ali)
/// @notice Protocol-wide constants for the DynamicFeeHook system.

/// @dev Scaling factor for the EWMA decay parameter.
///      α = decayFactor / DECAY_PRECISION.
///      With DECAY_PRECISION = 1000, decayFactor = 950 gives α = 0.95.
uint32 constant DECAY_PRECISION = 1000;

/// @dev Maximum allowed swap fee in Uniswap V4 (100% = 1,000,000 pips).
///      The PoolManager reverts if a hook returns a fee above this value with the override flag set.
uint24 constant MAX_FEE = 1_000_000;

/// @dev Default fee returned on the first swap before any volatility data exists.
///      Set to 3000 pips (0.30%) — Uniswap's traditional default tier.
///      After the first swap establishes a price observation, dynamic fees take over.
uint24 constant DEFAULT_FEE = 3000;
