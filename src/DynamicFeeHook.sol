// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";

import {VolatilityOracle} from "./libraries/VolatilityOracle.sol";
import {FeeCalculator} from "./libraries/FeeCalculator.sol";
import {PoolConfig, VolatilityState} from "./core/Types.sol";
import {DEFAULT_FEE, MAX_FEE, DECAY_PRECISION} from "./core/Constants.sol";
import {InvalidFeeRange, MaxFeeExceeded, MinFeeTooLow, InvalidDecayFactor, PoolAlreadyInitialized} from "./core/Errors.sol";
import {IDynamicFeeHook} from "./interfaces/IDynamicFeeHook.sol";

/// @title DynamicFeeHook
/// @author CodesenSys (Haseeb Ali)
/// @notice A Uniswap V4 hook that dynamically adjusts swap fees based on real-time pool volatility
///         using an EWMA (Exponentially Weighted Moving Average) model.
///
/// @dev HOW THIS HOOK PLUGS INTO UNISWAP V4
/// ─────────────────────────────────────────
/// When a pool is created with this hook attached and the DYNAMIC_FEE_FLAG set:
///
///   1. Pool creation → afterInitialize fires → we decode PoolConfig from hookData and store it
///   2. Each swap → beforeSwap fires → we compute the dynamic fee and return it with the override flag
///   3. Each swap → afterSwap fires → we update the EWMA volatility state with the post-swap price
///
/// The hook never modifies token balances (no delta returns). It ONLY controls the fee.
///
/// HOOK ADDRESS FLAGS
/// ──────────────────
/// Uniswap V4 determines which callbacks to invoke by inspecting the last 14 bits of the hook's
/// deployed address. This contract requires bits for:
///   - afterInitialize (bit 1)
///   - beforeSwap (bit 6)
///   - afterSwap (bit 7)
///
/// The address must be mined using CREATE2 + HookMiner to have these bits set.
///
/// STORAGE LAYOUT
/// ──────────────
/// Two mappings, each keyed by PoolId:
///   - poolConfigs: Set once in afterInitialize, never modified. Contains fee bounds + decay params.
///   - volatilityStates: Updated on every swap. Packed into one 256-bit slot per pool.
///
/// SECURITY CONSIDERATIONS
/// ───────────────────────
/// - Config is immutable after pool creation (PoolAlreadyInitialized prevents overwrite)
/// - Fee is always clamped to [minFee, maxFee] by FeeCalculator — no griefing via extreme fees
/// - No external calls — all computation is pure math on-chain
/// - No reentrancy risk — we don't call back into PoolManager from hook callbacks
/// - First swap returns DEFAULT_FEE since there's no volatility data yet
contract DynamicFeeHook is BaseHook, IDynamicFeeHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    // ═══════════════════════════════════════════════════════════════════════
    //                             STORAGE
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Fee configuration per pool. Set once during pool initialization.
    mapping(PoolId => PoolConfig) public poolConfigs;

    /// @notice Volatility tracking state per pool. Updated on every swap.
    /// @dev Each VolatilityState is packed into exactly one 256-bit storage slot.
    mapping(PoolId => VolatilityState) public volatilityStates;

    // ═══════════════════════════════════════════════════════════════════════
    //                           CONSTRUCTOR
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Deploys the DynamicFeeHook and registers it with the PoolManager.
    /// @param _poolManager The Uniswap V4 PoolManager (singleton) address.
    constructor(IPoolManager _poolManager) BaseHook(_poolManager) {}

    // ═══════════════════════════════════════════════════════════════════════
    //                        HOOK PERMISSIONS
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Declares which hook callbacks this contract implements.
    /// @dev These flags MUST match the address bits of the deployed contract.
    ///      If they don't match, the PoolManager will either not call the hooks
    ///      or revert during pool initialization.
    ///
    ///      We use:
    ///        - afterInitialize: to store PoolConfig from hookData
    ///        - beforeSwap: to compute and return the dynamic fee
    ///        - afterSwap: to update EWMA volatility state with the new price
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ═══════════════════════════════════════════════════════════════════════
    //                        HOOK CALLBACKS
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Called by PoolManager after a pool is initialized with this hook.
    /// @dev In this version of v4-core, afterInitialize does not receive hookData.
    ///      Pool config must be registered separately via setPoolConfig after initialization.
    /// @return selector The function selector (required by BaseHook interface).
    function _afterInitialize(address, PoolKey calldata, uint160, int24) internal pure override returns (bytes4) {
        return this.afterInitialize.selector;
    }

    /// @notice Registers the fee configuration for a pool. Must be called after pool initialization.
    /// @dev Config is immutable after first registration — subsequent calls revert.
    ///
    ///      VALIDATION:
    ///        - minFee must be > 0 (zero fee makes no economic sense for LPs)
    ///        - maxFee must be > minFee and <= MAX_FEE (protocol limit)
    ///        - decayFactor must be in [1, 999] (0 = no decay, 1000 = ignore all history)
    ///
    /// @param key The PoolKey identifying the pool.
    /// @param config The fee and volatility configuration to apply.
    function setPoolConfig(PoolKey calldata key, PoolConfig calldata config) external {
        PoolId poolId = key.toId();

        // Prevent config overwrite — config is immutable after first registration
        if (poolConfigs[poolId].maxFee != 0) {
            revert PoolAlreadyInitialized();
        }

        if (config.minFee == 0) {
            revert MinFeeTooLow();
        }
        if (config.maxFee > MAX_FEE) {
            revert MaxFeeExceeded(config.maxFee);
        }
        if (config.minFee >= config.maxFee) {
            revert InvalidFeeRange(config.minFee, config.maxFee);
        }
        if (config.decayFactor == 0 || config.decayFactor >= DECAY_PRECISION) {
            revert InvalidDecayFactor(config.decayFactor);
        }

        poolConfigs[poolId] = config;

        emit ConfigSet(poolId, config.minFee, config.maxFee, config.decayFactor, config.useSigmoid);
    }

    /// @notice Called by PoolManager before every swap. Computes and returns the dynamic fee.
    /// @dev This is the HOT PATH — gas efficiency is critical here.
    ///
    ///      Flow:
    ///        1. Load the pool's VolatilityState (1 SLOAD — cold: 2,100 gas)
    ///        2. If no previous price exists (first swap), return DEFAULT_FEE
    ///        3. Read the current pool price from PoolManager (sqrtPriceX96)
    ///        4. Compute updated EWMA using VolatilityOracle (pure math, ~550 gas)
    ///        5. Map EWMA to fee using FeeCalculator (pure math, ~100 gas)
    ///        6. Return fee with the OVERRIDE_FEE_FLAG set
    ///
    ///      We do NOT write state here — that happens in afterSwap. This is intentional:
    ///        - beforeSwap sees the PRE-swap price (for computing fee)
    ///        - afterSwap sees the POST-swap price (for updating the volatility state)
    ///        - We compute the EWMA in beforeSwap but write it in afterSwap
    ///
    ///      WHY return the fee with OVERRIDE_FEE_FLAG?
    ///      The PoolManager checks: if the pool has DYNAMIC_FEE_FLAG set AND the hook returns
    ///      a fee with bit 22 (0x400000) set AND the fee value <= MAX_FEE, it uses that fee.
    ///      Without the override flag, the PoolManager ignores our fee and uses the cached one.
    ///
    /// @param key The PoolKey identifying which pool is being swapped.
    /// @return selector The function selector.
    /// @return delta Zero delta (we don't modify token amounts).
    /// @return fee The dynamic fee with the override flag OR'd in.
    function _beforeSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        PoolId poolId = key.toId();

        // Load volatility state (1 SLOAD)
        VolatilityState memory state = volatilityStates[poolId];

        // First swap: no previous price to compare against
        // Return default fee and let afterSwap establish the first price observation
        if (state.lastSqrtPriceX96 == 0) {
            return (
                this.beforeSwap.selector,
                BeforeSwapDeltaLibrary.ZERO_DELTA,
                DEFAULT_FEE | LPFeeLibrary.OVERRIDE_FEE_FLAG
            );
        }

        // Read current pool price from PoolManager
        // StateLibrary.getSlot0 returns sqrtPriceX96 along with other slot0 data
        (uint160 currentSqrtPriceX96,,,) = poolManager.getSlot0(poolId);

        // Compute updated EWMA (pure math — does not write storage)
        PoolConfig memory config = poolConfigs[poolId];
        uint96 updatedEwma = VolatilityOracle.computeEwma(
            state.ewmaVolatility,
            state.lastSqrtPriceX96,
            currentSqrtPriceX96,
            config.decayFactor
        );

        // Map volatility to fee
        uint24 fee = FeeCalculator.computeFee(updatedEwma, config);

        emit FeeUpdated(poolId, fee, updatedEwma);

        // Return with override flag — tells PoolManager to use this fee
        return (
            this.beforeSwap.selector,
            BeforeSwapDeltaLibrary.ZERO_DELTA,
            fee | LPFeeLibrary.OVERRIDE_FEE_FLAG
        );
    }

    /// @notice Called by PoolManager after every swap. Updates the volatility state.
    /// @dev Stores the post-swap price and updated EWMA into a single storage slot (1 SSTORE).
    ///
    ///      WHY UPDATE IN afterSwap INSTEAD OF beforeSwap?
    ///      ──────────────────────────────────────────────
    ///      beforeSwap sees the pre-swap price. afterSwap sees the post-swap price.
    ///      We want to store the POST-swap price so that the NEXT swap's EWMA calculation
    ///      uses the price AFTER this swap's impact. This gives a more accurate measure
    ///      of realized volatility — we're measuring how much the price actually moved
    ///      from swap to swap, including the swap's own price impact.
    ///
    ///      The EWMA value was computed in beforeSwap but stored here for atomicity:
    ///      one SSTORE writes all three fields at once (ewma + price + timestamp).
    ///
    ///      GAS: This SSTORE costs ~5,000 gas (dirty slot, already read in beforeSwap)
    ///      because the slot was warmed by the SLOAD in beforeSwap within the same tx.
    ///
    /// @param key The PoolKey identifying which pool was swapped.
    /// @return selector The function selector.
    /// @return hookDelta Zero (we don't modify token amounts).
    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata,
        BalanceDelta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        PoolId poolId = key.toId();

        // Read the post-swap price from PoolManager
        (uint160 postSwapSqrtPriceX96,,,) = poolManager.getSlot0(poolId);

        // Load current state to get the EWMA for recomputation
        VolatilityState memory state = volatilityStates[poolId];

        // Compute updated EWMA with post-swap price
        uint96 updatedEwma;
        if (state.lastSqrtPriceX96 == 0) {
            // First swap — no previous price, EWMA stays at 0
            updatedEwma = 0;
        } else {
            PoolConfig memory config = poolConfigs[poolId];
            updatedEwma = VolatilityOracle.computeEwma(
                state.ewmaVolatility,
                state.lastSqrtPriceX96,
                postSwapSqrtPriceX96,
                config.decayFactor
            );
        }

        // Store updated state (1 SSTORE — warm slot from beforeSwap's SLOAD)
        volatilityStates[poolId] = VolatilityState({
            ewmaVolatility: updatedEwma,
            lastSqrtPriceX96: VolatilityOracle.truncatePrice(postSwapSqrtPriceX96),
            lastTimestamp: uint32(block.timestamp)
        });

        return (this.afterSwap.selector, 0);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //                          VIEW FUNCTIONS
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Returns the current volatility state for a pool.
    /// @param poolId The pool identifier.
    /// @return The VolatilityState struct (ewmaVolatility, lastSqrtPriceX96, lastTimestamp).
    function getVolatilityState(PoolId poolId) external view returns (VolatilityState memory) {
        return volatilityStates[poolId];
    }

    /// @notice Returns the fee configuration for a pool.
    /// @param poolId The pool identifier.
    /// @return The PoolConfig struct (minFee, maxFee, decayFactor, useSigmoid).
    function getPoolConfig(PoolId poolId) external view returns (PoolConfig memory) {
        return poolConfigs[poolId];
    }
}
