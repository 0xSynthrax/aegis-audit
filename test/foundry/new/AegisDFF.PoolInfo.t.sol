// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { AegisDFFDismantlePositionsTest } from "./AegisDFF.DismantlePositions.t.sol";
import { AegisDFFView } from "../../../contracts/AegisDFFView.sol";
import { IAegisDFF } from "../../../contracts/interfaces/IAegisDFF.sol";
import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { PositionInfo } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import { AegisStateLibrary } from "@solo-labs/aegis-engine/contracts/libraries/ae/state/AegisStateLibrary.sol";
import "forge-std/console2.sol";

contract AegisDFFPoolInfoTest is AegisDFFDismantlePositionsTest {
  AegisDFFView internal poolInfo;

  function setUp() public override {
    super.setUp();
    
    // Keep dfmPid from parent setUp - individual tests will handle pool switching as needed
    // Note: Cannot have both dfmPid and enginePid with same token pair simultaneously
    
    poolInfo = new AegisDFFView(vault);
  }

  /// @notice Test getting pool info for DFM pool with base and limit positions
  function test_getPoolInfo_DFM_withBaseAndLimit() public {
    console2.log("\n=== Test: Get Pool Info for DFM Pool ===");

    vm.warp(vault.REBALANCE_START() + 2);

    // Setup: Seed and rebalance DFM pool
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    _swapIntoDfmPosition(SWAP_AMOUNT);
    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    vm.prank(owner);
    (uint128 dfmBaseLiq, uint128 dfmLimitLiq) = vault.rebalanceFullRange(dfmPid, false);

    console2.log("DFM base liquidity:", dfmBaseLiq);
    console2.log("DFM limit liquidity:", dfmLimitLiq);

    // Get pool info
    AegisDFFView.PoolInfo memory info = poolInfo.getPoolInfo(dfmPid);

    // Verify pool key
    assertEq(
      uint256(PoolId.unwrap(dfmPid)),
      uint256(PoolId.unwrap(info.key.toId())),
      "Pool key should match"
    );

    // Verify current price
    (uint160 sqrtPriceX96, int24 tick,,) = StateLibrary.getSlot0(manager, dfmPid);
    assertEq(info.sqrtPriceX96, sqrtPriceX96, "sqrtPriceX96 should match");
    assertEq(info.currentTick, tick, "currentTick should match");

    // Verify base position exists
    assertTrue(info.basePosition.exists, "Base position should exist");
    assertGt(info.basePosition.liquidity, 0, "Base position should have liquidity");
    assertGt(info.basePosition.tickUpper, info.basePosition.tickLower, "Base position tickUpper > tickLower");

    // Verify limit position exists
    assertTrue(info.limitPosition.exists, "Limit position should exist");
    assertGt(info.limitPosition.liquidity, 0, "Limit position should have liquidity");
    assertGt(info.limitPosition.tickUpper, info.limitPosition.tickLower, "Limit position tickUpper > tickLower");

    // Verify token amounts are calculated correctly for base position
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(info.basePosition.tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(info.basePosition.tickUpper);
    (uint256 expectedAmount0, uint256 expectedAmount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, info.basePosition.liquidity);
    assertEq(info.basePosition.amount0, expectedAmount0, "Base position amount0 should match");
    assertEq(info.basePosition.amount1, expectedAmount1, "Base position amount1 should match");

    // Verify token amounts are calculated correctly for limit position
    sqrtLower = TickMath.getSqrtPriceAtTick(info.limitPosition.tickLower);
    sqrtUpper = TickMath.getSqrtPriceAtTick(info.limitPosition.tickUpper);
    (expectedAmount0, expectedAmount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, info.limitPosition.liquidity);
    assertEq(info.limitPosition.amount0, expectedAmount0, "Limit position amount0 should match");
    assertEq(info.limitPosition.amount1, expectedAmount1, "Limit position amount1 should match");

    // DFM pool should not have engine shares
    assertEq(info.engineShares, 0, "DFM pool should not have engine shares");
    assertEq(info.totalEngineShares, 0, "DFM pool should not have total engine shares");

    console2.log("\n[SUCCESS] DFM pool info verified:");
    console2.log("  Base position liquidity:", info.basePosition.liquidity);
    console2.log("  Base position amount0:", info.basePosition.amount0);
    console2.log("  Base position amount1:", info.basePosition.amount1);
    console2.log("  Limit position liquidity:", info.limitPosition.liquidity);
    console2.log("  Limit position amount0:", info.limitPosition.amount0);
    console2.log("  Limit position amount1:", info.limitPosition.amount1);
  }

  /// @notice Test getting pool info for Engine pool with engine shares and limit position
  function test_getPoolInfo_Engine_withEngineSharesAndLimit() public {
    console2.log("\n=== Test: Get Pool Info for Engine Pool ===");

    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);

    vm.warp(vault.REBALANCE_START() + 2);

    // Setup: Seed and rebalance Engine pool
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    _swapIntoEnginePosition(SWAP_AMOUNT);
    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    vm.prank(owner);
    (uint128 engineBaseLiq, uint128 engineLimitLiq) = vault.rebalanceFullRange(enginePid, false);

    console2.log("Engine base liquidity (shares):", engineBaseLiq);
    console2.log("Engine limit liquidity:", engineLimitLiq);

    // Get engine shares directly
    uint256 shareId = uint256(PoolId.unwrap(enginePid));
    uint256 expectedEngineShares = engine.balanceOf(address(vault), shareId);
    uint256 expectedTotalEngineShares = AegisStateLibrary.getTotalSupply(engine, shareId);

    console2.log("Expected engine shares:", expectedEngineShares);
    console2.log("Expected total engine shares:", expectedTotalEngineShares);

    // Get pool info
    AegisDFFView.PoolInfo memory info = poolInfo.getPoolInfo(enginePid);

    // Verify pool key
    assertEq(
      uint256(PoolId.unwrap(enginePid)),
      uint256(PoolId.unwrap(info.key.toId())),
      "Pool key should match"
    );

    // Verify current price
    (uint160 sqrtPriceX96, int24 tick,,) = StateLibrary.getSlot0(manager, enginePid);
    assertEq(info.sqrtPriceX96, sqrtPriceX96, "sqrtPriceX96 should match");
    assertEq(info.currentTick, tick, "currentTick should match");

    // Engine pool should not have base position (uses engine shares instead)
    assertFalse(info.basePosition.exists, "Engine pool should not have base NFT position");

    // Verify limit position exists
    assertTrue(info.limitPosition.exists, "Limit position should exist");
    assertGt(info.limitPosition.liquidity, 0, "Limit position should have liquidity");
    assertGt(info.limitPosition.tickUpper, info.limitPosition.tickLower, "Limit position tickUpper > tickLower");

    // Verify token amounts are calculated correctly for limit position
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(info.limitPosition.tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(info.limitPosition.tickUpper);
    (uint256 expectedAmount0, uint256 expectedAmount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, info.limitPosition.liquidity);
    assertEq(info.limitPosition.amount0, expectedAmount0, "Limit position amount0 should match");
    assertEq(info.limitPosition.amount1, expectedAmount1, "Limit position amount1 should match");

    // Verify engine shares
    assertEq(info.engineShares, expectedEngineShares, "Engine shares should match");
    assertEq(info.totalEngineShares, expectedTotalEngineShares, "Total engine shares should match");
    assertGt(info.engineShares, 0, "Engine pool should have engine shares");
    assertGt(info.totalEngineShares, 0, "Engine pool should have total engine shares");

    console2.log("\n[SUCCESS] Engine pool info verified:");
    console2.log("  Engine shares:", info.engineShares);
    console2.log("  Total engine shares:", info.totalEngineShares);
    console2.log("  Limit position liquidity:", info.limitPosition.liquidity);
    console2.log("  Limit position amount0:", info.limitPosition.amount0);
    console2.log("  Limit position amount1:", info.limitPosition.amount1);
  }

  /// @notice Test getting pool info for both pools after rebalancing (tested sequentially)
  function test_getPoolInfo_bothPoolsSequentially() public {
    console2.log("\n=== Test: Get Pool Info for Both Pools Sequentially ===");

    vm.warp(vault.REBALANCE_START() + 2);

    // Setup: Seed dfm pool first
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    // Swap into dfm pool
    _swapIntoDfmPosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    // Rebalance dfm pool
    vm.prank(owner);
    vault.rebalanceFullRange(dfmPid, false);
    
    // Get DFM pool info before removing it
    AegisDFFView.PoolInfo memory dfmInfo = poolInfo.getPoolInfo(dfmPid);
    console2.log("\nDFM Pool Info:");
    console2.log("  Base exists:", dfmInfo.basePosition.exists);
    console2.log("  Base liquidity:", dfmInfo.basePosition.liquidity);
    console2.log("  Base amount0:", dfmInfo.basePosition.amount0);
    console2.log("  Base amount1:", dfmInfo.basePosition.amount1);
    console2.log("  Limit exists:", dfmInfo.limitPosition.exists);
    console2.log("  Limit liquidity:", dfmInfo.limitPosition.liquidity);
    console2.log("  Limit amount0:", dfmInfo.limitPosition.amount0);
    console2.log("  Limit amount1:", dfmInfo.limitPosition.amount1);
    console2.log("  Engine shares:", dfmInfo.engineShares);
    
    // Now remove dfm and test engine pool
    vm.prank(owner);
    vault.dismantlePositions(dfmPid);
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);
    
    // Seed and rebalance engine pool
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();
    
    _swapIntoEnginePosition(SWAP_AMOUNT);
    
    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);
    
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid, false);

    // Get Engine pool info
    AegisDFFView.PoolInfo memory engineInfo = poolInfo.getPoolInfo(enginePid);
    console2.log("\nEngine Pool Info:");
    console2.log("  Base exists:", engineInfo.basePosition.exists);
    console2.log("  Limit exists:", engineInfo.limitPosition.exists);
    console2.log("  Limit liquidity:", engineInfo.limitPosition.liquidity);
    console2.log("  Limit amount0:", engineInfo.limitPosition.amount0);
    console2.log("  Limit amount1:", engineInfo.limitPosition.amount1);
    console2.log("  Engine shares:", engineInfo.engineShares);
    console2.log("  Total engine shares:", engineInfo.totalEngineShares);

    // Verify DFM has both positions (from earlier)
    assertTrue(dfmInfo.basePosition.exists, "DFM should have base position");
    assertTrue(dfmInfo.limitPosition.exists, "DFM should have limit position");
    assertEq(dfmInfo.engineShares, 0, "DFM should not have engine shares");

    // Verify Engine has limit position and engine shares
    assertFalse(engineInfo.basePosition.exists, "Engine should not have base NFT position");
    assertTrue(engineInfo.limitPosition.exists, "Engine should have limit position");
    assertGt(engineInfo.engineShares, 0, "Engine should have engine shares");
    assertGt(engineInfo.totalEngineShares, 0, "Engine should have total engine shares");

    console2.log("\n[SUCCESS] Both pools info verified correctly (tested sequentially)");
  }

  /// @notice Test getting pool info for pool with no positions (just seeded)
  function test_getPoolInfo_seededOnly() public {
    console2.log("\n=== Test: Get Pool Info for Seeded Pool (No Rebalance) ===");

    vm.warp(vault.REBALANCE_START() + 2);

    // Seed DFM pool but don't rebalance
    vm.prank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);

    // Get pool info
    AegisDFFView.PoolInfo memory info = poolInfo.getPoolInfo(dfmPid);

    // Verify pool key
    assertEq(
      uint256(PoolId.unwrap(dfmPid)),
      uint256(PoolId.unwrap(info.key.toId())),
      "Pool key should match"
    );

    // Verify current price
    (uint160 sqrtPriceX96, int24 tick,,) = StateLibrary.getSlot0(manager, dfmPid);
    assertEq(info.sqrtPriceX96, sqrtPriceX96, "sqrtPriceX96 should match");
    assertEq(info.currentTick, tick, "currentTick should match");

    // Base position should not exist (only limit exists after seeding)
    assertFalse(info.basePosition.exists, "Base position should not exist before rebalance");

    // Limit position should exist (created during seeding)
    assertTrue(info.limitPosition.exists, "Limit position should exist after seeding");
    assertGt(info.limitPosition.liquidity, 0, "Limit position should have liquidity");

    console2.log("\n[SUCCESS] Seeded pool info verified:");
    console2.log("  Limit position liquidity:", info.limitPosition.liquidity);
    console2.log("  Limit position amount0:", info.limitPosition.amount0);
    console2.log("  Limit position amount1:", info.limitPosition.amount1);
  }
}

