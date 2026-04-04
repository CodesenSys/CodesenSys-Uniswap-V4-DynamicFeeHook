// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {PoolConfig} from "../core/Types.sol";

/// @title FeeCalculator
/// @author CodesenSys (Haseeb Ali)
/// @notice Pure library that maps a volatility value to a swap fee within configured bounds.
///
/// @dev TWO CURVE OPTIONS
/// ─────────────────────
///
/// 1. LINEAR (default):
///    fee = minFee + (volatility / MAX_VOLATILITY_REFERENCE) × (maxFee - minFee)
///
///    Simple proportional mapping. If volatility = 0, fee = minFee.
///    If volatility >= MAX_VOLATILITY_REFERENCE, fee = maxFee.
///    Pros: Easy to reason about, easy to audit.
///    Cons: Can jump to maxFee quickly during flash crashes.
///
/// 2. SIGMOID:
///    fee = minFee + (maxFee - minFee) × sigmoid(volatility)
///
///    S-curve that rises steeply in the middle range but flattens at both extremes.
///    Pros: Prevents extreme fee jumps. Fee transitions are smooth.
///    Cons: More complex, slightly more gas (~200 gas extra for the approximation).
///
/// Both curves ALWAYS clamp output to [minFee, maxFee]. There is no input that can
/// produce a fee outside this range — this is a security invariant.
///
/// WHAT IS MAX_VOLATILITY_REFERENCE?
/// ─────────────────────────────────
/// A normalization constant representing "very high volatility" in WAD terms.
/// When EWMA reaches this value, the fee hits maxFee (linear) or the sigmoid's
/// upper plateau. Set to 1e16 (0.01 in real terms), which corresponds to roughly
/// a 10% price swing in a single observation — extreme by any DeFi standard.
/// Pool deployers don't configure this; it's a protocol constant.
library FeeCalculator {
    using FixedPointMathLib for uint256;

    /// @notice Reference point for "maximum expected volatility" (WAD-scaled).
    /// @dev 1e16 = 0.01 in WAD terms. An EWMA of 1e16 means the average squared
    ///      log-return is 0.01, implying ~10% typical price moves — very high.
    ///      Adjust this if targeting assets with fundamentally different vol profiles.
    uint256 internal constant MAX_VOLATILITY_REFERENCE = 1e16;

    /// @notice Midpoint for the sigmoid curve (WAD-scaled).
    /// @dev The sigmoid inflection point — where the S-curve is steepest.
    ///      Set to half of MAX_VOLATILITY_REFERENCE for symmetric behavior.
    uint256 internal constant SIGMOID_MIDPOINT = MAX_VOLATILITY_REFERENCE / 2;

    /// @notice Steepness factor for the sigmoid curve.
    /// @dev Higher = sharper transition. Lower = more gradual.
    ///      Expressed as a simple multiplier applied before the sigmoid function.
    uint256 internal constant SIGMOID_STEEPNESS = 4;

    /// @notice Computes the dynamic fee based on current volatility and pool config.
    /// @dev Pure function — no storage access. The caller passes in everything needed.
    ///
    ///      INVARIANT: Output is always in [config.minFee, config.maxFee].
    ///      This is enforced by clamping, not by trusting the math to stay in range.
    ///
    /// @param volatility Current EWMA volatility estimate (WAD-scaled, uint96).
    /// @param config The pool's fee configuration (minFee, maxFee, useSigmoid).
    /// @return fee The computed swap fee in pips (Uniswap V4 fee units).
    function computeFee(uint96 volatility, PoolConfig memory config) internal pure returns (uint24 fee) {
        // If volatility is zero (first swap or perfectly stable), return minimum fee.
        // This is both a gas optimization (skip math) and correct behavior.
        if (volatility == 0) {
            return config.minFee;
        }

        uint256 feeRange = uint256(config.maxFee) - uint256(config.minFee);

        uint256 feeContribution;
        if (config.useSigmoid) {
            feeContribution = _sigmoidFee(uint256(volatility), feeRange);
        } else {
            feeContribution = _linearFee(uint256(volatility), feeRange);
        }

        // Clamp: fee = minFee + feeContribution, but never exceed maxFee
        uint256 rawFee = uint256(config.minFee) + feeContribution;
        if (rawFee > uint256(config.maxFee)) {
            return config.maxFee;
        }

        return uint24(rawFee);
    }

    /// @notice Linear fee mapping: proportional to volatility.
    /// @dev fee_contribution = (volatility / MAX_VOL_REF) × feeRange
    ///
    ///      If volatility >= MAX_VOL_REF, returns full feeRange (capped by caller).
    ///
    ///      Gas: ~50 gas (one mulDiv).
    ///
    /// @param volatility Current EWMA value (WAD-scaled).
    /// @param feeRange maxFee - minFee.
    /// @return contribution The fee amount to add on top of minFee.
    function _linearFee(uint256 volatility, uint256 feeRange) private pure returns (uint256 contribution) {
        // If volatility exceeds our reference, return full range (caller clamps)
        if (volatility >= MAX_VOLATILITY_REFERENCE) {
            return feeRange;
        }

        // contribution = (volatility × feeRange) / MAX_VOLATILITY_REFERENCE
        // Using mulDiv for overflow safety: volatility (up to ~7.9e28) × feeRange (up to 1e6)
        // can exceed uint256 in theory, though practically it won't. mulDiv is safe regardless.
        contribution = FixedPointMathLib.mulDiv(volatility, feeRange, MAX_VOLATILITY_REFERENCE);
    }

    /// @notice Sigmoid fee mapping: S-curve that flattens at extremes.
    /// @dev Uses a piecewise linear approximation of the sigmoid function to avoid
    ///      expensive exp() operations on-chain.
    ///
    ///      The approximation divides the volatility range into 3 zones:
    ///        Zone 1 (vol < midpoint/2):     Flat low region — fee rises slowly
    ///        Zone 2 (midpoint/2 ≤ vol < midpoint×2): Steep middle — fee rises fast
    ///        Zone 3 (vol ≥ midpoint×2):     Flat high region — fee approaches maxFee
    ///
    ///      This gives us the characteristic S-shape: slow→fast→slow, without any
    ///      exponential math. Gas cost: ~100 gas (comparisons + one mulDiv).
    ///
    ///      WHY NOT A REAL SIGMOID?
    ///      A true sigmoid requires e^(-x), which costs ~800 gas via Solady's expWad.
    ///      The piecewise approximation achieves the same practical effect (preventing
    ///      extreme fees) at 1/8th the gas cost. The tradeoff is a less smooth curve,
    ///      but since fees are integer pips, the smoothness difference is invisible.
    ///
    /// @param volatility Current EWMA value (WAD-scaled).
    /// @param feeRange maxFee - minFee.
    /// @return contribution The fee amount to add on top of minFee.
    function _sigmoidFee(uint256 volatility, uint256 feeRange) private pure returns (uint256 contribution) {
        // Zone boundaries
        uint256 lowThreshold = SIGMOID_MIDPOINT / 2;
        uint256 highThreshold = SIGMOID_MIDPOINT * 2;

        if (volatility >= highThreshold) {
            // Zone 3: Saturated — return full fee range
            return feeRange;
        } else if (volatility <= lowThreshold) {
            // Zone 1: Low volatility — gentle linear ramp from 0 to 15% of feeRange
            // contribution = (volatility / lowThreshold) × (feeRange × 15 / 100)
            uint256 zone1Max = (feeRange * 15) / 100;
            contribution = FixedPointMathLib.mulDiv(volatility, zone1Max, lowThreshold);
        } else {
            // Zone 2: Steep middle region — linear ramp from 15% to 85% of feeRange
            // Maps [lowThreshold, highThreshold] → [15%, 85%] of feeRange
            uint256 zone2Min = (feeRange * 15) / 100;
            uint256 zone2Range = (feeRange * 70) / 100; // 85% - 15% = 70%
            uint256 position = volatility - lowThreshold;
            uint256 zone2Width = highThreshold - lowThreshold;
            contribution = zone2Min + FixedPointMathLib.mulDiv(position, zone2Range, zone2Width);
        }
    }
}
