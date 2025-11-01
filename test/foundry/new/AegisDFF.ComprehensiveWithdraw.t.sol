// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { AegisDFFRebalanceFullRangeTest } from "./AegisDFF.RebalanceFullRange.t.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";
import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { console2 } from "forge-std/console2.sol";

/// @title Comprehensive Withdraw Test
/// @notice Tests complete withdrawal scenarios with manually set up DFM and Engine pools
contract AegisDFFComprehensiveWithdrawTest is AegisDFFRebalanceFullRangeTest {
  uint256 internal constant TEST_SEED_AMOUNT = 2000e18;
  uint256 internal constant TEST_SWAP_AMOUNT = 500e18;

  function setUp() public virtual override {
    super.setUp();
    // Provide vault with cushion for settlement
    MockERC20(agToken).mint(address(vault), 1e24);
    MockERC20(blueToken).mint(address(vault), 1e23);

    // Enable two-stage withdraw with default params
    vm.prank(owner);
    vault.setWithdrawParams(500);
  }

  /// @notice Setup DFM pool with seed, swap, and full range rebalance
  function _setupDfmPoolComplete() internal {
    console2.log("=== Setting up DFM Pool ===");
    
    // Step 1: Seed DFM pool
    (, int24 dfmTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 dfmSpacing = poolKey.tickSpacing;
    int24 dfmSeedLower = _alignTickUp(dfmTick, dfmSpacing);
    int24 dfmSeedUpper = _alignTickDown(TickMath.MAX_TICK, dfmSpacing);
    
    console2.log("  Seeding DFM pool...");
    vm.prank(owner);
    vault.seedPool(dfmPid, TickMath.getSqrtPriceAtTick(0), TEST_SEED_AMOUNT, dfmSeedLower, dfmSeedUpper);
    
    (AegisTypes.PositionInfo memory baseBefore,) = vault.getPoolPositions(dfmPid);
    console2.log("  DFM seed liquidity:", baseBefore.liquidity);
    
    // Step 2: Mint blue chip into vault and swap to create imbalance
    console2.log("  Minting blue chip and swapping...");
    MockERC20(blueToken).mint(user1, TEST_SWAP_AMOUNT * 2);
    _swapIntoDfmPosition(TEST_SWAP_AMOUNT);
    
    // Advance time for oracle observations
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    _swapIntoDfmPosition(TEST_SWAP_AMOUNT / 2);
    
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    // Step 3: Rebalance to create full range position
    console2.log("  Rebalancing to full range...");
    vm.prank(owner);
    vault.rebalanceFullRange(dfmPid);
    
    (AegisTypes.PositionInfo memory baseAfter, AegisTypes.PositionInfo memory limitAfter) = 
      vault.getPoolPositions(dfmPid);
    
    console2.log("  DFM base liquidity after rebalance:", baseAfter.liquidity);
    console2.log("  DFM tail liquidity:", limitAfter.liquidity);
    console2.log("  DFM setup complete!");
  }

  /// @notice Setup Engine pool with seed, swap, and full range rebalance
  function _setupEnginePoolComplete() internal {
    console2.log("=== Setting up Engine Pool ===");
    
    // Step 1: Seed Engine pool
    (, int24 engineTick,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 engineSpacing = engineKey.tickSpacing;
    int24 engineSeedLower = _alignTickUp(engineTick, engineSpacing);
    int24 engineSeedUpper = _alignTickDown(TickMath.MAX_TICK, engineSpacing);
    
    console2.log("  Seeding Engine pool...");
    vm.prank(owner);
    vault.seedPool(enginePid, TickMath.getSqrtPriceAtTick(0), TEST_SEED_AMOUNT * 2, engineSeedLower, engineSeedUpper);
    
    uint256 shareId = _engineShareId();
    uint256 sharesBefore = engine.balanceOf(address(vault), shareId);
    console2.log("  Engine seed shares:", sharesBefore);
    
    // Step 2: Mint blue chip into vault and swap to create imbalance
    console2.log("  Minting blue chip and swapping...");
    MockERC20(blueToken).mint(user1, TEST_SWAP_AMOUNT * 2);
    _swapIntoEnginePosition(TEST_SWAP_AMOUNT);
    
    // Advance time for oracle observations
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    _swapIntoEnginePosition(TEST_SWAP_AMOUNT / 2);
    
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    // Step 3: Rebalance to create full range position
    console2.log("  Rebalancing to full range...");
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid);
    
    uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
    console2.log("  Engine shares after rebalance:", sharesAfter);
    console2.log("  Engine setup complete!");
  }

  /// @notice Test redeem from DFM pool only
  function testRedeemDfmPoolOnly() public {
    _setupDfmPoolComplete();
    
    console2.log("\n=== Testing Redeem from DFM Pool Only ===");
    
    uint256 totalAssetsBefore = vault.totalAssets();
    uint256 ownerSharesBefore = vault.balanceOf(owner);
    uint256 sharesToRedeem = ownerSharesBefore * 5 / 1000; // 0.5%
    
    (AegisTypes.PositionInfo memory baseBeforeRedeem, AegisTypes.PositionInfo memory limitBeforeRedeem) = 
      vault.getPoolPositions(dfmPid);
    
    console2.log("  Total vault assets:", totalAssetsBefore / 1e18, "tokens");
    console2.log("  Owner shares:", ownerSharesBefore / 1e18);
    console2.log("  Redeeming 0.5% of shares:", sharesToRedeem / 1e18);
    console2.log("  DFM base liquidity before:", baseBeforeRedeem.liquidity);
    console2.log("  DFM tail liquidity before:", limitBeforeRedeem.liquidity);
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    vm.prank(owner);
    uint256 assetsReceived = vault.redeem(sharesToRedeem, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 agReceived = agAfter - agBefore;
    
    (AegisTypes.PositionInfo memory baseAfterRedeem, AegisTypes.PositionInfo memory limitAfterRedeem) = 
      vault.getPoolPositions(dfmPid);
    
    uint256 totalAssetsAfter = vault.totalAssets();
    uint256 ownerSharesAfter = vault.balanceOf(owner);
    
    console2.log("  Assets received:", assetsReceived / 1e18, "tokens");
    console2.log("  AG tokens received:", agReceived / 1e18);
    console2.log("  DFM base liquidity after:", baseAfterRedeem.liquidity);
    console2.log("  DFM tail liquidity after:", limitAfterRedeem.liquidity);
    console2.log("  Owner shares after:", ownerSharesAfter / 1e18);
    
    // Assertions
    assertGt(assetsReceived, 0, "Should receive assets");
    assertGt(agReceived, 0, "Should receive AG tokens");
    assertEq(ownerSharesAfter, ownerSharesBefore - sharesToRedeem, "Shares should be burned");
    assertLt(baseAfterRedeem.liquidity, baseBeforeRedeem.liquidity, "Base liquidity should decrease");
    assertLt(totalAssetsAfter, totalAssetsBefore, "Total assets should decrease");
    
    console2.log("  SUCCESS: DFM pool redeem working correctly");
  }

  /// @notice Test redeem from Engine pool only
  function testRedeemEnginePoolOnly() public {
    _setupEnginePoolComplete();
    
    console2.log("\n=== Testing Redeem from Engine Pool Only ===");
    
    uint256 totalAssetsBefore = vault.totalAssets();
    uint256 ownerSharesBefore = vault.balanceOf(owner);
    uint256 sharesToRedeem = ownerSharesBefore * 5 / 1000; // 0.5%
    
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    
    console2.log("  Total vault assets:", totalAssetsBefore / 1e18, "tokens");
    console2.log("  Owner shares:", ownerSharesBefore / 1e18);
    console2.log("  Redeeming 0.5% of shares:", sharesToRedeem / 1e18);
    console2.log("  Engine shares before:", engineSharesBefore);
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    vm.prank(owner);
    uint256 assetsReceived = vault.redeem(sharesToRedeem, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 agReceived = agAfter - agBefore;
    
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    uint256 totalAssetsAfter = vault.totalAssets();
    uint256 ownerSharesAfter = vault.balanceOf(owner);
    
    console2.log("  Assets received:", assetsReceived / 1e18, "tokens");
    console2.log("  AG tokens received:", agReceived / 1e18);
    console2.log("  Engine shares after:", engineSharesAfter);
    console2.log("  Owner shares after:", ownerSharesAfter / 1e18);
    
    // Assertions
    assertGt(assetsReceived, 0, "Should receive assets");
    assertGt(agReceived, 0, "Should receive AG tokens");
    assertEq(ownerSharesAfter, ownerSharesBefore - sharesToRedeem, "Shares should be burned");
    assertLt(engineSharesAfter, engineSharesBefore, "Engine shares should decrease");
    assertLt(totalAssetsAfter, totalAssetsBefore, "Total assets should decrease");
    
    console2.log("  SUCCESS: Engine pool redeem working correctly");
  }

  /// @notice Test redeem from both DFM and Engine pools
  function testRedeemBothPools() public {
    // Setup both pools
    _setupDfmPoolComplete();
    _setupEnginePoolComplete();
    
    console2.log("\n=== Testing Redeem from BOTH Pools ===");
    
    uint256 totalAssetsBefore = vault.totalAssets();
    uint256 ownerSharesBefore = vault.balanceOf(owner);
    uint256 sharesToRedeem = ownerSharesBefore * 5 / 1000; // 0.5%
    
    // Get DFM state
    (AegisTypes.PositionInfo memory dfmBaseBefore, AegisTypes.PositionInfo memory dfmLimitBefore) = 
      vault.getPoolPositions(dfmPid);
    
    // Get Engine state
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    
    console2.log("  Total vault assets:", totalAssetsBefore / 1e18, "tokens");
    console2.log("  Owner shares:", ownerSharesBefore / 1e18);
    console2.log("  Redeeming 0.5% of shares:", sharesToRedeem / 1e18);
    console2.log("  DFM base liquidity before:", dfmBaseBefore.liquidity);
    console2.log("  DFM tail liquidity before:", dfmLimitBefore.liquidity);
    console2.log("  Engine shares before:", engineSharesBefore);
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    vm.prank(owner);
    uint256 assetsReceived = vault.redeem(sharesToRedeem, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 agReceived = agAfter - agBefore;
    
    // Get state after redeem
    (AegisTypes.PositionInfo memory dfmBaseAfter, AegisTypes.PositionInfo memory dfmLimitAfter) = 
      vault.getPoolPositions(dfmPid);
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    uint256 totalAssetsAfter = vault.totalAssets();
    uint256 ownerSharesAfter = vault.balanceOf(owner);
    
    console2.log("  Assets received:", assetsReceived / 1e18, "tokens");
    console2.log("  AG tokens received:", agReceived / 1e18);
    console2.log("  DFM base liquidity after:", dfmBaseAfter.liquidity);
    console2.log("  DFM tail liquidity after:", dfmLimitAfter.liquidity);
    console2.log("  Engine shares after:", engineSharesAfter);
    console2.log("  Owner shares after:", ownerSharesAfter / 1e18);
    
    // Assertions
    assertGt(assetsReceived, 0, "Should receive assets");
    assertGt(agReceived, 0, "Should receive AG tokens");
    assertEq(ownerSharesAfter, ownerSharesBefore - sharesToRedeem, "Shares should be burned");
    
    // Both pools should have reduced liquidity
    assertLt(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity, "DFM base liquidity should decrease");
    assertLt(engineSharesAfter, engineSharesBefore, "Engine shares should decrease");
    assertLt(totalAssetsAfter, totalAssetsBefore, "Total assets should decrease");
    
    // Verify proportional reduction from both pools
    console2.log("\n  Proportional reduction check:");
    console2.log("    DFM base reduced by:", 
      (dfmBaseBefore.liquidity - dfmBaseAfter.liquidity) * 10000 / dfmBaseBefore.liquidity, "bps");
    console2.log("    Engine reduced by:", 
      (engineSharesBefore - engineSharesAfter) * 10000 / engineSharesBefore, "bps");
    
    console2.log("  SUCCESS: Both pools redeem working correctly");
  }

  /// @notice Test withdraw (not redeem) from both pools - respects 1% limit
  function testWithdrawBothPools() public {
    // Setup both pools
    _setupDfmPoolComplete();
    _setupEnginePoolComplete();
    
    console2.log("\n=== Testing Withdraw from BOTH Pools (1%% limit) ===");
    
    uint256 totalAssetsBefore = vault.totalAssets();
    uint256 ownerSharesBefore = vault.balanceOf(owner);
    uint256 requestedAssets = totalAssetsBefore * 5 / 1000; // 0.5% - under 1% limit
    
    // Get DFM state
    (AegisTypes.PositionInfo memory dfmBaseBefore, AegisTypes.PositionInfo memory dfmLimitBefore) = 
      vault.getPoolPositions(dfmPid);
    
    // Get Engine state
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    
    console2.log("  Total vault assets:", totalAssetsBefore / 1e18, "tokens");
    console2.log("  Requesting 0.5% of assets:", requestedAssets / 1e18, "tokens");
    console2.log("  DFM base liquidity before:", dfmBaseBefore.liquidity);
    console2.log("  DFM tail liquidity before:", dfmLimitBefore.liquidity);
    console2.log("  Engine shares before:", engineSharesBefore);
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    vm.prank(owner);
    uint256 sharesBurned = vault.withdraw(requestedAssets, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 agReceived = agAfter - agBefore;
    
    // Get state after withdraw
    (AegisTypes.PositionInfo memory dfmBaseAfter, AegisTypes.PositionInfo memory dfmLimitAfter) = 
      vault.getPoolPositions(dfmPid);
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    uint256 totalAssetsAfter = vault.totalAssets();
    uint256 ownerSharesAfter = vault.balanceOf(owner);
    
    console2.log("  Shares burned:", sharesBurned / 1e18);
    console2.log("  AG tokens received:", agReceived / 1e18);
    console2.log("  DFM base liquidity after:", dfmBaseAfter.liquidity);
    console2.log("  DFM tail liquidity after:", dfmLimitAfter.liquidity);
    console2.log("  Engine shares after:", engineSharesAfter);
    console2.log("  Owner shares after:", ownerSharesAfter / 1e18);
    
    // Assertions
    assertGe(agReceived, requestedAssets, "Should receive at least requested amount");
    assertLe(agReceived, requestedAssets * 110 / 100, "Overshoot should be < 10%");
    assertEq(ownerSharesAfter, ownerSharesBefore - sharesBurned, "Shares should be burned");
    
    // Both pools should have reduced liquidity
    assertLt(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity, "DFM liquidity should decrease");
    assertLt(dfmLimitAfter.liquidity, dfmLimitBefore.liquidity, "DFM tail liquidity should decrease");
    assertLt(engineSharesAfter, engineSharesBefore, "Engine shares should decrease");
    
    console2.log("  SUCCESS: Withdraw from both pools working correctly");
  }

  /// @notice Test that withdraw over 1% is rejected
  function testWithdrawOver1PercentRejected() public {
    _setupDfmPoolComplete();
    
    console2.log("\n=== Testing 1%% Withdrawal Limit ===");
    
    uint256 totalAssets = vault.totalAssets();
    uint256 over1Percent = totalAssets * 101 / 10000; // 1.01%
    
    console2.log("  Total vault assets:", totalAssets / 1e18, "tokens");
    console2.log("  Attempting to withdraw 1.01%:", over1Percent / 1e18, "tokens");
    
    vm.prank(owner);
    vm.expectRevert(abi.encodeWithSignature("ExcessiveWithdrawAmount()"));
    vault.withdraw(over1Percent, owner, owner);
    
    console2.log("  SUCCESS: Correctly rejected withdrawal over 1%%");
  }

  /// @notice Test multiple consecutive withdrawals (each under 1%)
  function testMultipleConsecutiveWithdrawals() public {
    _setupEnginePoolComplete();
    
    console2.log("\n=== Testing Multiple Consecutive Withdrawals ===");
    
    uint256 initialTotalAssets = vault.totalAssets();
    console2.log("  Initial vault assets:", initialTotalAssets / 1e18, "tokens");
    
    // Perform 3 consecutive 0.5% withdrawals
    for (uint256 i = 0; i < 3; i++) {
      uint256 currentTotalAssets = vault.totalAssets();
      uint256 requestedAssets = currentTotalAssets * 5 / 1000; // 0.5%
      
      console2.log("\n  Withdrawal", i + 1);
      console2.log("    Current vault assets:", currentTotalAssets / 1e18, "tokens");
      console2.log("    Requesting 0.5%:", requestedAssets / 1e18, "tokens");
      
      uint256 agBefore = IERC20(agToken).balanceOf(owner);
      
      vm.prank(owner);
      uint256 sharesBurned = vault.withdraw(requestedAssets, owner, owner);
      
      uint256 agAfter = IERC20(agToken).balanceOf(owner);
      uint256 agReceived = agAfter - agBefore;
      
      console2.log("    Shares burned:", sharesBurned / 1e18);
      console2.log("    Received:", agReceived / 1e18, "tokens");
      
      assertGe(agReceived, requestedAssets, "Should receive at least requested");
      assertGt(sharesBurned, 0, "Should burn shares");
    }
    
    uint256 finalTotalAssets = vault.totalAssets();
    console2.log("\n  Final vault assets:", finalTotalAssets / 1e18, "tokens");
    console2.log("  Total reduction:", (initialTotalAssets - finalTotalAssets) / 1e18, "tokens");
    
    assertLt(finalTotalAssets, initialTotalAssets, "Vault should have less assets");
    console2.log("  SUCCESS: Multiple consecutive withdrawals working");
  }
}

