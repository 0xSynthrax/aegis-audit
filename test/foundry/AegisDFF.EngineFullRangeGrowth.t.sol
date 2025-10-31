// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";

import "./AegisDFF.EngineFlows.t.sol";

contract AegisDFFEngineFullRangeGrowthTest is AegisDFFEngineFlowsTest {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using SafeERC20 for IERC20;

  uint256 internal constant INITIAL_SWAP_IN = 5e23;
  uint256 internal constant FOLLOW_ON_DEPOSIT = 1e24;
  uint256 internal constant FOLLOW_ON_SWAP_IN = 8e23;
  uint256 internal constant REBALANCE_ROUNDS = 5;
  uint256 internal constant TOTAL_DEPOSIT = FOLLOW_ON_DEPOSIT * REBALANCE_ROUNDS;

  function test_EngineFullRangeLiquidityAccretesAcrossRebalancesAndSells() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    _primeEngine();

    vm.prank(owner);
    vault.deposit(TOTAL_DEPOSIT, owner);

    uint256 shareId = _engineShareId();
    uint256 previousShares = engine.balanceOf(address(vault), shareId);
    assertGt(previousShares, 0, "engine should hold initial full-range shares");

    uint128 lastBaseTotal = 0;

    for (uint256 i = 0; i < REBALANCE_ROUNDS; ++i) {
      uint256 swapAmount = i == 0 ? INITIAL_SWAP_IN : FOLLOW_ON_SWAP_IN;
      _convertAgToBlue(swapAmount);

      vm.warp(block.timestamp + 1);
      vm.roll(block.number + 1);

      vm.prank(owner);
      (uint128 baseLiquidity, uint128 tailLiquidity) = vault.rebalanceFullRange(enginePid);
      uint256 currentShares = engine.balanceOf(address(vault), shareId);
      assertGt(baseLiquidity, 0, "engine rebalance must keep full-range metadata");
      assertGt(currentShares, previousShares, "engine shares should increase after redeploy");
      previousShares = currentShares;
      lastBaseTotal = baseLiquidity;
    }

    _convertBlueToAg(FOLLOW_ON_SWAP_IN * 2);

    vm.warp(block.timestamp + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    (uint128 baseAfterSell, uint128 tailAfterSell) = vault.rebalanceFullRange(enginePid);
    uint256 sharesAfterSell = engine.balanceOf(address(vault), shareId);

    assertEq(sharesAfterSell, previousShares, "engine shares should remain constant after net sells");
    assertEq(baseAfterSell, lastBaseTotal, "engine base liquidity should be unchanged after sells");
    assertGt(tailAfterSell, 0, "tail liquidity should redeploy near spot");

    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(enginePid);
    assertEq(basePos.liquidity, 0, "engine base metadata should be bookkeeping only");

    (uint160 sqrtPriceX96, int24 spotTick,,) = StateLibrary.getSlot0(manager, enginePid);
    bool agIsToken0 = Currency.unwrap(engineKey.currency0) == agToken;
    int24 spacing = engineKey.tickSpacing;
    if (agIsToken0) {
      int24 expectedLower = _nextTickAbove(spotTick, spacing);
      assertGe(limitPos.tickLower, spotTick, "AG tail should sit above current tick when AG is token0");
      assertEq(limitPos.tickLower, expectedLower, "tail lower should track next tick");
    } else {
      assertLe(limitPos.tickUpper, spotTick, "AG tail should sit below current tick when AG is token1");
      int24 expectedUpper = _nextTickBelow(spotTick, spacing);
      assertEq(limitPos.tickUpper, expectedUpper, "tail upper should track previous tick");
    }
  }

  function _convertAgToBlue(uint256 amountIn) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amountIn),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(engineKey, params, settings, bytes(""));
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
    swapRouter.swap(engineKey, params, settings, bytes(""));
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
