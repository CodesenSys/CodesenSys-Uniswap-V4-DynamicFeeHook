// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import {BaseScript} from "./base/BaseScript.sol";

contract SwapScript is BaseScript {
    function run() external {
        PoolKey memory poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG, // must match pool — 0x800000 = 8388608
            tickSpacing: 60,
            hooks: hookContract
        });
        bytes memory hookData = new bytes(0);

        vm.startBroadcast();

        token1.approve(address(swapRouter), type(uint256).max);
        token0.approve(address(swapRouter), type(uint256).max);

        // Tx 1 — Prime swap: large reverse (token1 → token0) to spike the EWMA.
        // This swap itself gets fee = minFee (stored EWMA from prior swaps is near-zero).
        // afterSwap stores a very large EWMA based on the ~100%+ price reversal,
        // which is then visible to the next swap's beforeSwap.
        swapRouter.swapExactTokensForTokens({
            amountIn: 10e18,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: hookData,
            receiver: deployerAddress,
            deadline: block.timestamp + 3600
        });

        // Tx 2 — Swap 3: forward swap (token0 → token1).
        // beforeSwap decays the prime swap's stored EWMA by (1 - 0.9) = 10%.
        // Even after decay, the EWMA exceeds MAX_VOLATILITY_REFERENCE (1e16),
        // so the fee should jump to near maxFee (10,000 pips = 1.00%).
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: hookData,
            receiver: deployerAddress,
            deadline: block.timestamp + 3600
        });

        vm.stopBroadcast();
    }
}
