// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";


import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";

import "./AegisDFF.EngineFlows.t.sol";

contract AegisDFFFullRangeGrowthTest is AegisDFFEngineFlowsTest {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  uint256 internal constant AG_SEED = 10e18;
  uint256 internal constant INITIAL_SWAP_IN = 500e18;
  uint256 internal constant FOLLOW_ON_DEPOSIT = 5e21;
  uint256 internal constant FOLLOW_ON_SWAP_IN = 750e18;
  uint256 internal constant REBALANCE_ROUNDS = 5;
  uint256 internal constant TOTAL_DEPOSIT = FOLLOW_ON_DEPOSIT * REBALANCE_ROUNDS;

  function test_FullRangeLiquidityAccretesAcrossRebalances() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    (int24 tailLower, int24 tailUpper) = _tailTicks(poolKey, poolId);

    vm.prank(owner);
    uint128 seeded = vault.seedPool(poolId, SQRT_PRICE_1_1, AG_SEED, tailLower, tailUpper);
    assertGt(seeded, 0, "seed should mint liquidity");

    vm.prank(owner);
    vault.deposit(TOTAL_DEPOSIT, owner);

    uint128 previousBase;

    bool grewAtLeastOnce;

    for (uint256 i = 0; i < REBALANCE_ROUNDS; ++i) {
      uint256 swapAmount = i == 0 ? INITIAL_SWAP_IN : FOLLOW_ON_SWAP_IN;
      _convertAgTailToBlue(swapAmount);

      vm.warp(block.timestamp + 1);
      vm.roll(block.number + 1);

      vm.prank(owner);
      (uint128 baseLiquidity,) = vault.rebalanceFullRange(poolId, type(uint256).max);
      if (i == 0) {
        assertGt(baseLiquidity, 0, "initial rebalance must build base");
      } else {
        assertGe(baseLiquidity, previousBase, "full range liquidity should not shrink while recycling AG");
        if (baseLiquidity > previousBase) grewAtLeastOnce = true;
      }
      previousBase = baseLiquidity;
    }
    assertTrue(grewAtLeastOnce, "full range liquidity should eventually grow after recycling AG");

    // Simulate net sells: push price back into AG by swapping bluechip into AG.
    uint256 preSellBaseLiquidity = previousBase;

    _convertBlueToAg(FOLLOW_ON_SWAP_IN * 2);

    vm.warp(block.timestamp + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    (uint128 baseAfterSell, uint128 tailAfterSell) = vault.rebalanceFullRange(poolId, type(uint256).max);
    assertGt(baseAfterSell, 0, "full range liquidity should remain deployed after sells");
    assertGe(baseAfterSell, preSellBaseLiquidity, "net sells should not reduce full-range liquidity");
    assertGt(tailAfterSell, 0, "tail liquidity should exist after reposition");
    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(poolId);
    assertEq(basePos.liquidity, baseAfterSell, "base position mismatch post sell");
    (uint160 sqrtPriceX96, int24 spotTick,,) = StateLibrary.getSlot0(manager, poolId);
    bool agIsToken0 = Currency.unwrap(poolKey.currency0) == agToken;
    int24 spacing = poolKey.tickSpacing;
    if (agIsToken0) {
      int24 expectedLower = _nextTickAbove(spotTick, spacing);
      assertGe(limitPos.tickLower, spotTick, "AG tail should sit above price when AG is token0");
      assertEq(limitPos.tickLower, expectedLower, "tail lower should align to next tick");
    } else {
      assertLe(limitPos.tickUpper, spotTick, "AG tail should sit below price when AG is token1");
      int24 expectedUpper = _nextTickBelow(spotTick, spacing);
      assertEq(limitPos.tickUpper, expectedUpper, "tail upper should align to previous tick");
    }
  }

  function _convertAgTailToBlue(uint256 amountIn) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    // Swap token0 for token1 to push price through the seeded AG-only range.
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amountIn),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  function _tailTicks(PoolKey memory key, PoolId pid) internal view returns (int24 lower, int24 upper) {
    int24 spacing = key.tickSpacing;
    (, int24 spotTick,,) = StateLibrary.getSlot0(manager, pid);
    lower = _alignTickUp(spotTick, spacing);
    upper = lower + spacing * 2;
  }

  function _convertBlueToAg(uint256 amountIn) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: true,
      amountSpecified: -int256(amountIn),
      sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  function _nextTickAbove(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 aligned = _alignTickUp(tick, spacing);
    return aligned == tick ? aligned + spacing : aligned;
  }

  function _nextTickBelow(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 aligned = _alignTickDown(tick, spacing);
    return aligned == tick ? aligned - spacing : aligned;
  }

}
