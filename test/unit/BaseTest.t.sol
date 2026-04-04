// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseTest} from "../utils/BaseTest.sol";
import {EasyPosm} from "../utils/libraries/EasyPosm.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {DynamicFeeHook} from "../../src/DynamicFeeHook.sol";
import {PoolConfig} from "../../src/core/Types.sol";
import {DEFAULT_FEE, MAX_FEE, DECAY_PRECISION} from "../../src/core/Constants.sol";

abstract contract DynamicFeeHookBaseTest is BaseTest {
    using PoolIdLibrary for PoolKey;
    using EasyPosm for IPositionManager;

    // ─────────────────────────────────────────────────────────────────────────
    //  Constants
    // ─────────────────────────────────────────────────────────────────────────

    /// @dev sqrtPriceX96 for a 1:1 price ratio.
    uint160 public constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    int24 public constant TICK_LOWER = -887220;
    int24 public constant TICK_UPPER = 887220;

    // ─────────────────────────────────────────────────────────────────────────
    //  State
    // ─────────────────────────────────────────────────────────────────────────

    DynamicFeeHook public hook;
    PoolKey public poolKey;
    PoolId public poolId;

    PoolConfig public defaultConfig = PoolConfig({
        minFee: 100, // 0.01%
        maxFee: 10_000, // 1.00%
        decayFactor: 900,
        useSigmoid: false
    });

    // ─────────────────────────────────────────────────────────────────────────
    //  Setup
    // ─────────────────────────────────────────────────────────────────────────

    function setUp() public virtual {
        deployArtifactsAndLabel();

        uint160 flags = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);

        (address hookAddress, bytes32 salt) = HookMiner.find(
            address(this), flags, type(DynamicFeeHook).creationCode, abi.encode(address(poolManager))
        );

        hook = new DynamicFeeHook{salt: salt}(poolManager);
        require(address(hook) == hookAddress, "hook address mismatch");

        (Currency currency0, Currency currency1) = deployCurrencyPair();

        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolId = poolKey.toId();

        poolManager.initialize(poolKey, SQRT_PRICE_1_1);
        hook.setPoolConfig(poolKey, defaultConfig);
        _addLiquidity(poolKey);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Helpers
    // ─────────────────────────────────────────────────────────────────────────

    /// @dev Deploys a fresh initialized pool attached to the hook (no config, no liquidity).
    function _newPool() internal returns (PoolKey memory key) {
        (Currency c0, Currency c1) = deployCurrencyPair();
        key = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolManager.initialize(key, SQRT_PRICE_1_1);
    }

    /// @dev Adds full-range liquidity to any pool keyed to this hook.
    function _addLiquidity(PoolKey memory key) internal {
        positionManager.mint(
            key,
            TICK_LOWER,
            TICK_UPPER,
            100_000e18,
            type(uint256).max,
            type(uint256).max,
            address(this),
            block.timestamp + 60,
            ""
        );
    }

    /// @dev Executes an exact-input swap on the default pool.
    function _doSwap(uint256 amountIn, bool zeroForOne) internal {
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, poolKey, "", address(this), block.timestamp + 60);
    }

    /// @dev Executes an exact-input swap on an arbitrary pool.
    function _doSwap(PoolKey memory key, uint256 amountIn, bool zeroForOne) internal {
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", address(this), block.timestamp + 60);
    }
}
