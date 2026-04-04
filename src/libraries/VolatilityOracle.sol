// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {VolatilityState} from "../core/Types.sol";
import {DECAY_PRECISION} from "../core/Constants.sol";

/// @title VolatilityOracle
/// @author CodesenSys (Haseeb Ali)
/// @notice Pure math library for computing EWMA (Exponentially Weighted Moving Average) volatility
///         from Uniswap V4 pool price observations.
///
/// @dev THE EWMA MODEL
/// ──────────────────
/// On each swap, we observe the pool's sqrtPriceX96 and compute a "squared log-return":
///
///     r = ln(sqrtPrice_new / sqrtPrice_old)
///     r² = r × r
///
/// Note: Because we're using sqrtPrice (not price), ln(sqrtP_new/sqrtP_old) = 0.5 × ln(P_new/P_old).
/// This gives us half the log-return, but since we're squaring it (r²), the factor becomes 0.25×.
/// This is fine — we're estimating RELATIVE volatility for fee mapping, not absolute variance.
/// The FeeCalculator normalizes against its own scale, so the 0.25× factor cancels out.
///
/// The EWMA update:
///
///     σ²_new = α × r²  +  (1 - α) × σ²_old
///
/// Where α = decayFactor / 1000. Higher α = more weight on the latest observation.
///
/// WHY lnWad?
/// ──────────
/// Solidity has no floating-point, so we use Solady's lnWad() which computes ln(x) where
/// x is WAD-scaled (1e18 = 1.0). It costs ~400 gas and handles the full uint256 range.
/// The output is an int256 in WAD scale: lnWad(2e18) ≈ 0.693e18.
///
/// GAS PROFILE
/// ───────────
/// - Price ratio computation: ~50 gas (mulDiv)
/// - lnWad: ~400 gas
/// - Squaring + EWMA blend: ~100 gas
/// - Total compute: ~550 gas (excluding storage reads/writes)
library VolatilityOracle {
    using FixedPointMathLib for uint256;

    /// @notice Computes the updated EWMA volatility given a new price observation.
    /// @dev This is a PURE function — it does not read or write storage.
    ///      The caller (DynamicFeeHook) handles storage reads/writes for gas control.
    ///
    /// @param currentEwma The previous EWMA volatility value (WAD-scaled, 96-bit).
    /// @param lastSqrtPrice The sqrtPriceX96 from the previous swap (128-bit truncated).
    /// @param newSqrtPrice The current sqrtPriceX96 from this swap (full 160-bit value).
    ///        We pass the full value here so the caller doesn't need to truncate before computing.
    /// @param decayFactor The EWMA decay parameter (1–999). α = decayFactor / 1000.
    ///
    /// @return updatedEwma The new EWMA volatility estimate (WAD-scaled, fits in 96 bits).
    function computeEwma(
        uint96 currentEwma,
        uint128 lastSqrtPrice,
        uint160 newSqrtPrice,
        uint32 decayFactor
    ) internal pure returns (uint96 updatedEwma) {
        // ── Step 1: Compute the price ratio (newPrice / oldPrice) as a WAD value ──
        //
        // We want: ratio = newSqrtPrice / lastSqrtPrice, scaled to WAD (1e18).
        //
        // Both values represent sqrt(price) × 2^96 (or a truncated version of it).
        // The 2^96 scaling cancels in the ratio, leaving us with sqrt(P_new / P_old).
        //
        // We shift newSqrtPrice by 1e18 before dividing to maintain WAD precision:
        //   ratio = (newSqrtPrice * 1e18) / lastSqrtPrice
        //
        // If ratio = 1e18, price hasn't changed.
        // If ratio = 2e18, sqrtPrice doubled (price quadrupled).
        //
        // Edge case: lastSqrtPrice could be stored as uint128 (truncated from uint160).
        // We need to also truncate newSqrtPrice to uint128 for a fair comparison,
        // OR we scale lastSqrtPrice back up. We truncate newSqrtPrice for consistency.

        uint128 newSqrtPriceTruncated = uint128(newSqrtPrice >> 32);

        // Avoid division by zero if this is a corrupted/zero state
        if (lastSqrtPrice == 0 || newSqrtPriceTruncated == 0) {
            return currentEwma;
        }

        // Compute ratio in WAD scale
        // Using mulDiv to avoid overflow: (newSqrtPriceTruncated * 1e18) / lastSqrtPrice
        uint256 priceRatioWad = FixedPointMathLib.mulDiv(
            uint256(newSqrtPriceTruncated),
            1e18,
            uint256(lastSqrtPrice)
        );

        // ── Step 2: Compute the log-return ──
        //
        // logReturn = ln(priceRatio)
        //
        // lnWad expects input in WAD scale and returns int256 in WAD scale.
        // If price didn't change: priceRatioWad = 1e18, lnWad(1e18) = 0.
        // If price doubled (ratio = 2e18): lnWad(2e18) ≈ 0.693e18.
        //
        // lnWad reverts if input is 0 or negative. We've already checked for zero above,
        // and our ratio is always positive (uint256 division of positive values).

        // Safety: if the ratio somehow rounds to 0, return current EWMA unchanged
        if (priceRatioWad == 0) {
            return currentEwma;
        }

        int256 logReturn = FixedPointMathLib.lnWad(int256(priceRatioWad));

        // ── Step 3: Square the log-return ──
        //
        // squaredReturn = logReturn² / 1e18
        //
        // We divide by 1e18 because both logReturn values are WAD-scaled:
        //   (0.693e18)² = 0.480e36 → divide by 1e18 → 0.480e18
        //
        // Using mulWad handles the scaling automatically.
        // Note: logReturn can be negative (price decreased), but squaring makes it positive.

        uint256 squaredReturn;
        if (logReturn >= 0) {
            squaredReturn = FixedPointMathLib.mulWad(uint256(logReturn), uint256(logReturn));
        } else {
            // Make positive first, then square
            uint256 absReturn = uint256(-logReturn);
            squaredReturn = FixedPointMathLib.mulWad(absReturn, absReturn);
        }

        // ── Step 4: EWMA update ──
        //
        // σ²_new = α × r²  +  (1 - α) × σ²_old
        //
        // Where α = decayFactor / DECAY_PRECISION (e.g., 950/1000 = 0.95)
        //
        // We compute this in two parts to avoid overflow:
        //   part1 = (decayFactor * squaredReturn) / DECAY_PRECISION
        //   part2 = ((DECAY_PRECISION - decayFactor) * currentEwma) / DECAY_PRECISION
        //   result = part1 + part2
        //
        // All values are WAD-scaled. The decay arithmetic is integer (no WAD needed).

        uint256 alpha = uint256(decayFactor);
        uint256 oneMinusAlpha = uint256(DECAY_PRECISION) - alpha;

        uint256 newComponent = (alpha * squaredReturn) / DECAY_PRECISION;
        uint256 oldComponent = (oneMinusAlpha * uint256(currentEwma)) / DECAY_PRECISION;

        uint256 result = newComponent + oldComponent;

        // ── Step 5: Clamp to uint96 ──
        //
        // Max uint96 ≈ 7.9e28. In WAD terms that's ~7.9e10.
        // No realistic volatility reaches this — annualized 10,000% vol would produce
        // an EWMA of ~1e18. But we clamp defensively to prevent overflow.

        if (result > type(uint96).max) {
            return type(uint96).max;
        }

        return uint96(result);
    }

    /// @notice Truncates a full 160-bit sqrtPriceX96 to 128 bits for storage.
    /// @dev Shifts right by 32 bits, discarding the lowest-precision bits.
    ///      Relative error: ~2^-128 ≈ 2.9e-39 — negligible for volatility estimation.
    /// @param sqrtPriceX96 The full-precision price from PoolManager.
    /// @return truncated The upper 128 bits of sqrtPriceX96.
    function truncatePrice(uint160 sqrtPriceX96) internal pure returns (uint128 truncated) {
        truncated = uint128(sqrtPriceX96 >> 32);
    }
}
