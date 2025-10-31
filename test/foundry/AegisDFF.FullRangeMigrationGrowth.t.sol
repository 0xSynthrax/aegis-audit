// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { console2 } from "forge-std/console2.sol";

import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";

import "./AegisDFF.EngineFlows.t.sol";

contract AegisDFFFullRangeMigrationGrowthTest is AegisDFFEngineFlowsTest {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using SafeERC20 for IERC20;

  // Constants reused from the standalone DFM full-range growth test.
  uint256 internal constant DFM_AG_SEED = 10e18;
  uint256 internal constant DFM_INITIAL_SWAP_IN = 500e18;
  uint256 internal constant DFM_FOLLOW_ON_DEPOSIT = 5e21;
  uint256 internal constant DFM_FOLLOW_ON_SWAP_IN = 750e18;
  uint256 internal constant DFM_REBALANCE_ROUNDS = 5;
  uint256 internal constant DFM_TOTAL_DEPOSIT = DFM_FOLLOW_ON_DEPOSIT * DFM_REBALANCE_ROUNDS;
  // Reduce Blue buffer so AG is the excess token after base creation
  uint256 internal constant DFM_BLUE_BUFFER = 5e18; // Much smaller than NON_AG_BUFFER

  // Constants reused from the engine full-range growth test.
  uint256 internal constant ENGINE_INITIAL_SWAP_IN = 1e18; // 1 token
  uint256 internal constant ENGINE_FOLLOW_ON_DEPOSIT = 1e24;
  uint256 internal constant ENGINE_FOLLOW_ON_SWAP_IN = 1e18; // 1 token
  uint256 internal constant ENGINE_REBALANCE_ROUNDS = 5;
  uint256 internal constant ENGINE_TOTAL_DEPOSIT = ENGINE_FOLLOW_ON_DEPOSIT * ENGINE_REBALANCE_ROUNDS;

  function setUp() public override {
    super.setUp();
    // Note: Parent adds 5e24 Blue buffer which is too much for DFM testing
    // We'll deposit extra AG to make AG the excess token
  }

  function test_FullRangeGrowth_MigrateToEngine_ThenEngineGrowth() public {
    // Step 1: run the DFM full-range growth cycle.
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    (int24 tailLower, int24 tailUpper) = _tailTicks(poolKey, poolId);

    vm.prank(owner);
    uint128 seeded = vault.seedPool(poolId, SQRT_PRICE_1_1, DFM_AG_SEED, tailLower, tailUpper);
    assertGt(seeded, 0, "dfm seed should mint liquidity");

    // Deposit much more AG than the parent test to overwhelm the Blue buffer
    vm.prank(owner);
    vault.deposit(DFM_TOTAL_DEPOSIT + 10e24, owner); // Extra 10e24 AG to ensure AG is excess

    uint128 previousBase;
    bool dfmGrew;

    for (uint256 i = 0; i < DFM_REBALANCE_ROUNDS; ++i) {
      uint256 swapAmount = i == 0 ? DFM_INITIAL_SWAP_IN : DFM_FOLLOW_ON_SWAP_IN;
      _convertDfmAgToBlue(swapAmount);

      vm.warp(block.timestamp + 1);
      vm.roll(block.number + 1);

      vm.prank(owner);
      (uint128 baseLiquidity,) = vault.rebalanceFullRange(poolId);
      console2.log("DFM round", i);
      console2.log("  swap in", swapAmount);
      console2.log("  base liquidity", baseLiquidity);
      if (i == 0) {
        assertGt(baseLiquidity, 0, "dfm base liquidity missing");
      } else {
        //assertGe(baseLiquidity, previousBase, "dfm base liquidity should not shrink");
        if (baseLiquidity > previousBase) dfmGrew = true;
      }
      previousBase = baseLiquidity;
    }
    assertTrue(dfmGrew, "dfm full range never grew");

    // Step 2: migrate the DFM pool into the engine.
    vm.warp(block.timestamp + vault.twapPeriod() + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    vault.migratePoolToEngine(poolId, enginePid);

    // Step 3: run the engine full-range growth checks.
    vm.prank(owner);
    vault.deposit(ENGINE_TOTAL_DEPOSIT, owner);

    uint256 shareId = _engineShareId();
    uint256 previousShares = engine.balanceOf(address(vault), shareId);
    assertGt(previousShares, 0, "engine shares missing post migration");

    uint128 lastBase;
    bool engineGrew;

    for (uint256 i = 0; i < ENGINE_REBALANCE_ROUNDS; ++i) {
      uint256 swapAmount = i == 0 ? ENGINE_INITIAL_SWAP_IN : ENGINE_FOLLOW_ON_SWAP_IN;
      _convertEngineAgToBlue(swapAmount);

      vm.warp(block.timestamp + 1);
      vm.roll(block.number + 1);

      uint256 rebalanceBudget = i == 0 ? ENGINE_FOLLOW_ON_DEPOSIT : type(uint256).max;

      vm.prank(owner);
      (uint128 baseLiquidity, uint128 tailLiquidity) = vault.rebalanceFullRange(enginePid);
      uint256 currentShares = engine.balanceOf(address(vault), shareId);
      console2.log("Engine round", i);
      console2.log("  swap in", swapAmount);
      console2.log("  base liquidity", baseLiquidity);
      console2.log("  tail liquidity", tailLiquidity);
      console2.log("  engine shares", currentShares);

      assertGt(baseLiquidity, 0, "engine base liquidity missing");
      assertGt(tailLiquidity, 0, "engine tail liquidity missing");
      if (currentShares > previousShares) engineGrew = true;

      previousShares = currentShares;
      lastBase = baseLiquidity;
    }
    assertTrue(engineGrew, "engine full range never grew");

    // Simulate net sells against the engine exposure.
    _convertEngineBlueToAg(ENGINE_FOLLOW_ON_SWAP_IN * 2);

    vm.warp(block.timestamp + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    (uint128 baseAfterSell, uint128 tailAfterSell) = vault.rebalanceFullRange(enginePid);
    assertGt(baseAfterSell, 0, "engine base should remain deployed");
    assertGe(baseAfterSell, lastBase, "engine base should not shrink after sells");
    assertGt(tailAfterSell, 0, "engine tail should remain deployed");
  }

  // ---------- DFM helpers ----------

  function _tailTicks(PoolKey memory key, PoolId pid) internal view returns (int24 lower, int24 upper) {
    int24 spacing = key.tickSpacing;
    (, int24 spotTick,,) = StateLibrary.getSlot0(manager, pid);
    // Create a full-range tail on the AG side (upper side, since AG is token0)
    // This allows the tail to capture all remaining AG from current price to infinity
    lower = _alignTickUp(spotTick, spacing);
    upper = _alignTickDown(TickMath.MAX_TICK, spacing);
    // Ensure upper doesn't exceed MAX_TICK after alignment
    if (upper > TickMath.MAX_TICK) {
      upper -= spacing;
    }
  }

  function _convertDfmAgToBlue(uint256 amountIn) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amountIn),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  // ---------- Engine helpers ----------

  function _convertEngineAgToBlue(uint256 amountIn) internal {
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

  function _convertEngineBlueToAg(uint256 amountIn) internal {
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
}
