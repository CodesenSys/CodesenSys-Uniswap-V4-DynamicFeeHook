// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Types
/// @author CodesenSys (Haseeb Ali)
/// @notice Shared data structures for the DynamicFeeHook system.

// ══════════════════════════════════════════════════════════════════════════════
//                              STRUCTS
// ══════════════════════════════════════════════════════════════════════════════

/// @notice Configuration for a pool's dynamic fee behavior.
/// @dev Set once via setPoolConfig after pool initialization. Immutable thereafter.
///
///      Fee values are in Uniswap V4 "pips":
///        1 pip       = 0.0001%
///        100 pips    = 0.01%
///        3000 pips   = 0.30%
///        10000 pips  = 1.00%
///        1000000 pips = 100% (protocol maximum)
struct PoolConfig {
    /// @notice Minimum fee charged during low-volatility periods (in pips).
    /// @dev Must be > 0 and < maxFee.
    uint24 minFee;
    /// @notice Maximum fee charged during high-volatility periods (in pips).
    /// @dev Must be > minFee and <= MAX_FEE.
    uint24 maxFee;
    /// @notice EWMA decay factor, expressed as parts-per-thousand.
    /// @dev Controls how fast old observations fade. Valid range: [1, DECAY_PRECISION - 1].
    ///      α = decayFactor / DECAY_PRECISION.
    ///      Higher values (e.g. 950) → more weight on the latest observation.
    ///      Lower values (e.g. 500) → smoother, slower-moving estimate.
    uint32 decayFactor;
    /// @notice If true, use sigmoid fee curve. If false, use linear.
    /// @dev Sigmoid flattens at the extremes — prevents extreme fee jumps during flash crashes.
    ///      Linear is simpler to reason about and audit.
    bool useSigmoid;
}

/// @notice Per-pool volatility tracking state, updated on every swap.
/// @dev Packed into exactly 256 bits (one storage slot):
///      ewmaVolatility (96 bits) + lastSqrtPriceX96 (128 bits) + lastTimestamp (32 bits)
///
///      Packing rationale:
///        - 1 SLOAD in beforeSwap  (cold: 2,100 gas)
///        - 1 SLOAD in afterSwap   (warm: 100 gas — same slot, same tx)
///        - 1 SSTORE in afterSwap  (5,000 gas — slot already loaded)
///      vs. 3 separate slots: 3× each, adding ~14,100 gas per swap.
struct VolatilityState {
    /// @notice Current EWMA volatility estimate, WAD-scaled (1e18 = 1.0).
    /// @dev 96 bits → max ~7.9e28 WAD. Extreme crypto volatility stays well under 1e18.
    uint96 ewmaVolatility;
    /// @notice Last observed sqrtPriceX96, stored as its upper 128 bits.
    /// @dev We discard the lowest 32 bits to fit the storage budget.
    ///      Relative precision loss (~2^-128) is negligible for log-return computation.
    ///      Zero on the first swap — signals "no prior price" to skip EWMA update.
    uint128 lastSqrtPriceX96;
    /// @notice Block timestamp of the last update, truncated to uint32.
    /// @dev Overflows in year 2106 — not a concern for this application.
    uint32 lastTimestamp;
}
