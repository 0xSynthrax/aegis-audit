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
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title Withdraw Analysis Tests
/// @notice Empirically tests different withdrawal sizes to determine optimal overshoot strategy
contract AegisDFFWithdraw2Test is AegisDFFRebalanceFullRangeTest {
  uint256 internal constant SHARE_CUSHION = 5e23;

  struct WithdrawResult {
    uint256 requestedAssets;
    uint256 withdrawalPct; // Percent of total assets (in bps)
    uint256 linearShares; // Shares without overshoot
    uint256 sharesWithOvershoot; // Shares with current overshoot
    uint256 actualAssetsReceived;
    int256 shortfall; // Negative if we got less than requested
    uint256 overshootPct; // Percentage overshoot used (in bps)
    uint256 excessAssets; // How much more we got than requested
  }

  function setUp() public virtual override {
    super.setUp();
    // Provide the vault with cushion for settlement
    MockERC20(agToken).mint(address(vault), SHARE_CUSHION * 8);
    MockERC20(blueToken).mint(address(vault), SHARE_CUSHION);
  }

  /// @notice Setup Engine pool only for consistent testing
  function _setupEngineOnly() internal {
    // Seed Engine pool with AG position
    (, int24 engineTick,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 engineSpacing = engineKey.tickSpacing;
    int24 engineSeedLower = _alignTickUp(engineTick, engineSpacing);
    int24 engineSeedUpper = _alignTickDown(TickMath.MAX_TICK, engineSpacing);
    
    vm.prank(owner);
    vault.seedPool(enginePid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT * 2, engineSeedLower, engineSeedUpper);
    
    // Swap to get Blue tokens for full-range position
    MockERC20(blueToken).mint(user1, SWAP_AMOUNT * 2);
    _swapIntoEnginePosition(SWAP_AMOUNT);
    
    // Advance time for oracle observations
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    _swapIntoEnginePosition(SWAP_AMOUNT / 2);
    
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    // Rebalance to create full-range position
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid);
  }

  /// @notice Calculate what linear (no overshoot) shares would be
  function _calculateLinearShares(uint256 targetAssets) internal view returns (uint256) {
    uint256 supply = vault.totalSupply();
    uint256 assets = vault.totalAssets();
    if (supply == 0 || assets == 0) return 0;
    return Math.mulDiv(targetAssets, supply, assets);
  }

  /// @notice Test withdrawal with custom overshoot percentage
  function _testWithdrawWithCustomOvershoot(
    uint256 requestedAssets,
    uint256 customOvershootBps
  ) internal returns (WithdrawResult memory result) {
    uint256 totalAssets = vault.totalAssets();
    uint256 totalSupply = vault.totalSupply();
    uint256 ownerShares = vault.balanceOf(owner);
    
    result.requestedAssets = requestedAssets;
    result.withdrawalPct = Math.mulDiv(requestedAssets, 10_000, totalAssets);
    result.linearShares = _calculateLinearShares(requestedAssets);
    result.overshootPct = customOvershootBps;
    
    // Calculate shares with custom overshoot
    result.sharesWithOvershoot = result.linearShares + 
      Math.mulDiv(result.linearShares, customOvershootBps, 10_000);
    
    // Cap at total supply
    if (result.sharesWithOvershoot > totalSupply) {
      result.sharesWithOvershoot = totalSupply;
    }
    
    // Cap at owner's balance (important for consecutive withdrawals)
    if (result.sharesWithOvershoot > ownerShares) {
      result.sharesWithOvershoot = ownerShares;
    }
    
    // If owner has no shares, return early
    if (ownerShares == 0 || result.sharesWithOvershoot == 0) {
      result.actualAssetsReceived = 0;
      result.shortfall = int256(requestedAssets);
      result.excessAssets = 0;
      return result;
    }
    
    // Execute withdrawal using redeem (to control exact shares)
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    vm.prank(owner);
    try vault.redeem(result.sharesWithOvershoot, owner, owner) returns (uint256 assetsOut) {
      result.actualAssetsReceived = assetsOut;
    } catch {
      // If redeem fails, record zero
      result.actualAssetsReceived = 0;
    }
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    result.actualAssetsReceived = agAfter - agBefore;
    
    // Calculate shortfall (negative if we got less than requested)
    if (result.actualAssetsReceived >= requestedAssets) {
      result.shortfall = 0;
      result.excessAssets = result.actualAssetsReceived - requestedAssets;
    } else {
      result.shortfall = int256(requestedAssets) - int256(result.actualAssetsReceived);
      result.excessAssets = 0;
    }
  }

  /// @notice Core test: Analyze multiple withdrawal sizes with current overshoot
  function testAnalyzeWithdrawalSizes() public {
    _setupEngineOnly();
    
    uint256 totalAssets = vault.totalAssets();
    console2.log("=== Withdrawal Size Analysis ===");
    console2.log("Total vault assets:", totalAssets);
    console2.log("Current overshoot setting:", vault.withdrawOvershootBps(), "bps");
    console2.log("");
    
    // Test various withdrawal percentages
    uint256[] memory testPcts = new uint256[](4);
    testPcts[0] = 1;     // 0.01%
    testPcts[1] = 10;    // 0.1%
    testPcts[2] = 30;    // 0.3%
    testPcts[3] = 50;    // 0.5%
    
    WithdrawResult[] memory results = new WithdrawResult[](testPcts.length);
    
    for (uint256 i = 0; i < testPcts.length; i++) {
      // Check if we still have shares
      if (vault.balanceOf(owner) == 0) {
        console2.log("Owner out of shares, stopping tests");
        break;
      }
      
      uint256 requestedAssets = Math.mulDiv(totalAssets, testPcts[i], 10_000);
      if (requestedAssets == 0) continue;
      
      // Get current overshoot setting
      uint256 currentOvershoot = vault.withdrawOvershootBps();
      
      results[i] = _testWithdrawWithCustomOvershoot(requestedAssets, currentOvershoot);
      
      _logResult(results[i], i + 1);
    }
    
    console2.log("");
    console2.log("=== Analysis Summary ===");
    _analyzeResults(results);
  }

  /// @notice Test to find optimal overshoot for each size category
  function testFindOptimalOvershootPerSize() public {
    console2.log("=== Finding Optimal Overshoot Per Size Category ===");
    console2.log("");
    
    // Test categories
    uint256[] memory sizePcts = new uint256[](6);
    sizePcts[0] = 25;    // 0.25% (tiny)
    sizePcts[1] = 100;   // 1% (small)
    sizePcts[2] = 500;   // 5% (medium)
    sizePcts[3] = 1500;  // 15% (large)
    sizePcts[4] = 2500;  // 25% (very large)
    sizePcts[5] = 5000;  // 50% (huge)
    
    for (uint256 i = 0; i < sizePcts.length; i++) {
      _setupEngineOnly(); // Fresh setup for each test
      
      uint256 totalAssets = vault.totalAssets();
      uint256 requestedAssets = Math.mulDiv(totalAssets, sizePcts[i], 10_000);
      
      console2.log("--- Testing %d.%d%% withdrawal ---", sizePcts[i] / 100, sizePcts[i] % 100);
      console2.log("Requested assets:", requestedAssets);
      
      // Test different overshoot values
      uint256[] memory overshoots = new uint256[](8);
      overshoots[0] = 500;   // 5%
      overshoots[1] = 1000;  // 10%
      overshoots[2] = 1500;  // 15%
      overshoots[3] = 2000;  // 20%
      overshoots[4] = 2500;  // 25%
      overshoots[5] = 3000;  // 30%
      overshoots[6] = 3500;  // 35%
      overshoots[7] = 4000;  // 40%
      
      uint256 bestOvershoot = 0;
      uint256 smallestExcess = type(uint256).max;
      bool foundSufficient = false;
      
      for (uint256 j = 0; j < overshoots.length; j++) {
        WithdrawResult memory result = _testWithdrawWithCustomOvershoot(
          requestedAssets,
          overshoots[j]
        );
        
        // Check if this overshoot is sufficient
        if (result.shortfall <= 0 && !foundSufficient) {
          foundSufficient = true;
          bestOvershoot = overshoots[j];
          smallestExcess = result.excessAssets;
          console2.log("  First sufficient overshoot: %d bps (excess: %d)", overshoots[j], result.excessAssets);
        }
        
        // Track best (sufficient with smallest excess)
        if (result.shortfall <= 0 && result.excessAssets < smallestExcess) {
          bestOvershoot = overshoots[j];
          smallestExcess = result.excessAssets;
        }
        
        // Re-setup for next iteration
        if (j < overshoots.length - 1) {
          // Reset by depositing back
          uint256 agBalance = IERC20(agToken).balanceOf(owner);
          if (agBalance > 0) {
            vm.startPrank(owner);
            IERC20(agToken).approve(address(vault), agBalance);
            vault.deposit(agBalance, owner);
            vm.stopPrank();
          }
        }
      }
      
      if (foundSufficient) {
        console2.log("  OPTIMAL: %d bps with excess %d tokens", bestOvershoot, smallestExcess);
      } else {
        console2.log("  WARNING: No tested overshoot was sufficient!");
      }
      console2.log("");
    }
  }

  /// @notice Test with different pool compositions (Engine vs DFM)
  function testWithdrawalWithMixedPools() public {
    console2.log("=== Withdrawal Analysis: Mixed Engine + DFM Pools ===");
    
    // Setup Engine pool
    _setupEngineOnly();
    
    // Setup DFM pool
    (, int24 dfmTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 dfmSpacing = poolKey.tickSpacing;
    int24 dfmSeedLower = _alignTickUp(dfmTick, dfmSpacing);
    int24 dfmSeedUpper = _alignTickDown(TickMath.MAX_TICK, dfmSpacing);
    
    vm.prank(owner);
    vault.seedPool(dfmPid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT, dfmSeedLower, dfmSeedUpper);
    
    MockERC20(blueToken).mint(user1, SWAP_AMOUNT);
    _swapIntoDfmPosition(SWAP_AMOUNT);
    
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    vm.prank(owner);
    vault.rebalanceFullRange(dfmPid);
    
    uint256 totalAssets = vault.totalAssets();
    console2.log("Total vault assets (mixed pools):", totalAssets);
    console2.log("");
    
    // Test various sizes with mixed pools
    uint256[] memory testPcts = new uint256[](5);
    testPcts[0] = 100;   // 1%
    testPcts[1] = 500;   // 5%
    testPcts[2] = 1000;  // 10%
    testPcts[3] = 2500;  // 25%
    testPcts[4] = 5000;  // 50%
    
    for (uint256 i = 0; i < testPcts.length; i++) {
      if (vault.balanceOf(owner) == 0) break;
      
      uint256 requestedAssets = Math.mulDiv(totalAssets, testPcts[i], 10_000);
      WithdrawResult memory result = _testWithdrawWithCustomOvershoot(
        requestedAssets,
        vault.withdrawOvershootBps()
      );
      
      console2.log("Test %d: %d.%d%% withdrawal", i + 1, testPcts[i] / 100, testPcts[i] % 100);
      console2.log("  Requested:", result.requestedAssets);
      console2.log("  Received:", result.actualAssetsReceived);
      console2.log("  Shortfall:", result.shortfall);
      console2.log("  Overshoot used:", result.overshootPct, "bps");
      console2.log("");
    }
  }

  /// @notice Helper to log individual result
  function _logResult(WithdrawResult memory result, uint256 testNum) internal view {
    if (result.withdrawalPct < 100) {
      // For values < 1%, show as 0.XX%
      if (result.withdrawalPct < 10) {
        console2.log("Test #%d: 0.0%d%% of vault", testNum, result.withdrawalPct);
      } else {
        console2.log("Test #%d: 0.%d%% of vault", testNum, result.withdrawalPct);
      }
    } else {
      // For values >= 1%, show as X.XX%
      console2.log("Test #%d: %d.%02d%% of vault", 
        testNum,
        result.withdrawalPct / 100, 
        result.withdrawalPct % 100
      );
    }
    console2.log("  Requested assets:", result.requestedAssets);
    console2.log("  Linear shares:", result.linearShares);
    console2.log("  Shares w/ overshoot:", result.sharesWithOvershoot);
    console2.log("  Overshoot used:", result.overshootPct, "bps");
    console2.log("  Actual received:", result.actualAssetsReceived);
    
    if (result.shortfall > 0) {
      console2.log("  SHORTFALL:", uint256(result.shortfall), "(NOT ENOUGH)");
      // Calculate what overshoot would have been needed
      uint256 neededAssets = result.requestedAssets;
      uint256 receivedAssets = result.actualAssetsReceived;
      if (receivedAssets > 0) {
        uint256 neededMultiplier = Math.mulDiv(neededAssets, 10_000, receivedAssets);
        uint256 additionalOvershoot = neededMultiplier > 10_000 ? neededMultiplier - 10_000 : 0;
        console2.log("  Estimated needed overshoot:", result.overshootPct + additionalOvershoot, "bps");
      }
    } else {
      console2.log("  Excess received:", result.excessAssets);
      uint256 excessPct = result.requestedAssets > 0 
        ? Math.mulDiv(result.excessAssets, 10_000, result.requestedAssets)
        : 0;
      console2.log("  Excess percentage (bps):", excessPct);
    }
    console2.log("");
  }

  /// @notice Analyze results and provide recommendations
  function _analyzeResults(WithdrawResult[] memory results) internal view {
    uint256 countShortfall = 0;
    uint256 totalExcessPct = 0;
    uint256 countSuccess = 0;
    uint256 maxShortfall = 0;
    
    for (uint256 i = 0; i < results.length; i++) {
      if (results[i].requestedAssets == 0) continue;
      
      if (results[i].shortfall > 0) {
        countShortfall++;
        if (uint256(results[i].shortfall) > maxShortfall) {
          maxShortfall = uint256(results[i].shortfall);
        }
      } else {
        countSuccess++;
        uint256 excessPct = Math.mulDiv(results[i].excessAssets, 10_000, results[i].requestedAssets);
        totalExcessPct += excessPct;
      }
    }
    
    console2.log("Results:");
    console2.log("  Successful withdrawals:", countSuccess);
    console2.log("  Insufficient (shortfall):", countShortfall);
    
    if (countSuccess > 0) {
      uint256 avgExcessPct = totalExcessPct / countSuccess;
      console2.log("  Average excess (bps):", avgExcessPct);
    }
    
    if (countShortfall > 0) {
      console2.log("  Max shortfall:", maxShortfall);
      console2.log("  WARNING: Current overshoot is INSUFFICIENT for some sizes");
    } else {
      console2.log("  SUCCESS: All withdrawals met minimum requirement");
    }
  }

  /// @notice Stress test: rapid consecutive withdrawals
  function testConsecutiveWithdrawals() public {
    _setupEngineOnly();
    
    console2.log("=== Stress Test: Consecutive Withdrawals ===");
    uint256 initialAssets = vault.totalAssets();
    console2.log("Initial vault assets:", initialAssets);
    console2.log("");
    
    // Perform 5 consecutive 10% withdrawals
    for (uint256 i = 0; i < 5; i++) {
      uint256 ownerShares = vault.balanceOf(owner);
      if (ownerShares == 0) {
        console2.log("Out of shares at iteration", i + 1);
        break;
      }
      
      uint256 currentAssets = vault.totalAssets();
      uint256 requestedAssets = currentAssets / 10; // 10% of current
      
      WithdrawResult memory result = _testWithdrawWithCustomOvershoot(
        requestedAssets,
        vault.withdrawOvershootBps()
      );
      
      console2.log("Withdrawal #%d:", i + 1);
      console2.log("  Vault assets before:", currentAssets);
      console2.log("  Requested (10%%):", requestedAssets);
      console2.log("  Received:", result.actualAssetsReceived);
      console2.log("  Shortfall:", result.shortfall);
      console2.log("  Vault assets after:", vault.totalAssets());
      console2.log("");
    }
  }

  /// @notice Test two-stage redeem: linear first, then correction if needed
  function testTwoStageRedeem() public {
    _setupEngineOnly();
    
    console2.log("=== Two-Stage Redeem vs Single-Stage Overshoot ===");
    console2.log("");
    
    uint256 totalAssets = vault.totalAssets();
    console2.log("Total vault assets:", totalAssets / 1e18, "tokens");
    console2.log("");
    
    // Test various withdrawal percentages
    uint256[] memory testPcts = new uint256[](8);
    testPcts[0] = 10;    // 0.1%
    testPcts[1] = 50;    // 0.5%
    testPcts[2] = 100;   // 1%
    testPcts[3] = 500;   // 5%
    testPcts[4] = 1000;  // 10%
    testPcts[5] = 1500;  // 15%
    testPcts[6] = 2000;  // 20%
    testPcts[7] = 2500;  // 25%
    
    for (uint256 i = 0; i < testPcts.length; i++) {
      if (vault.balanceOf(owner) < totalAssets / 10) {
        console2.log("Insufficient shares remaining, stopping");
        break;
      }
      
      uint256 requestedAssets = Math.mulDiv(totalAssets, testPcts[i], 10_000);
      
      console2.log("--- Test %d: %d.%d%% withdrawal ---", i + 1, testPcts[i] / 100, testPcts[i] % 100);
      console2.log("Requested:", requestedAssets / 1e18, "tokens");
      
      // Test 1: Single-stage with 25% overshoot (current approach)
      uint256 singleStageAssets = _testSingleStageRedeem(requestedAssets);
      
      // Test 2: Two-stage redeem
      uint256 twoStageAssets = _testTwoStageRedeem(requestedAssets);
      
      console2.log("Single-stage result:", singleStageAssets / 1e18, "tokens");
      console2.log("Two-stage result:", twoStageAssets / 1e18, "tokens");
      
      bool singleSuccess = singleStageAssets >= requestedAssets;
      bool twoStageSuccess = twoStageAssets >= requestedAssets;
      
      console2.log("Single-stage success:", singleSuccess);
      console2.log("Two-stage success:", twoStageSuccess);
      
      if (singleSuccess && twoStageSuccess) {
        int256 singleExcess = int256(singleStageAssets) - int256(requestedAssets);
        int256 twoStageExcess = int256(twoStageAssets) - int256(requestedAssets);
        console2.log("Single-stage excess:", singleExcess > 0 ? uint256(singleExcess) / 1e18 : 0, "tokens");
        console2.log("Two-stage excess:", twoStageExcess > 0 ? uint256(twoStageExcess) / 1e18 : 0, "tokens");
        
        if (twoStageExcess < singleExcess && twoStageExcess >= 0) {
          console2.log("Two-stage is MORE EFFICIENT (less excess)");
        }
      }
      
      console2.log("");
    }
  }

  /// @notice Helper: Test single-stage redeem with overshoot
  function _testSingleStageRedeem(uint256 requestedAssets) internal returns (uint256 actualAssets) {
    uint256 totalSupply = vault.totalSupply();
    uint256 totalAssets_ = vault.totalAssets();
    
    // Calculate shares with 25% overshoot
    uint256 linearShares = Math.mulDiv(requestedAssets, totalSupply, totalAssets_);
    uint256 sharesWithOvershoot = linearShares + Math.mulDiv(linearShares, 2500, 10_000);
    
    if (sharesWithOvershoot > vault.balanceOf(owner)) {
      sharesWithOvershoot = vault.balanceOf(owner);
    }
    
    vm.prank(owner);
    actualAssets = vault.redeem(sharesWithOvershoot, owner, owner);
  }

  /// @notice Helper: Test two-stage redeem
  function _testTwoStageRedeem(uint256 requestedAssets) internal returns (uint256 totalReceived) {
    uint256 totalSupply = vault.totalSupply();
    uint256 totalAssets_ = vault.totalAssets();
    
    // Stage 1: Redeem linear estimate (no overshoot)
    uint256 linearShares = Math.mulDiv(requestedAssets, totalSupply, totalAssets_);
    
    vm.prank(owner);
    uint256 firstRedeem = vault.redeem(linearShares, owner, owner);
    totalReceived = firstRedeem;
    
    // Stage 2: If short, do correction redeem with 25% overshoot
    if (firstRedeem < requestedAssets) {
      uint256 shortfall = requestedAssets - firstRedeem;
      
      // Recalculate based on new state (supply changed after first redeem)
      uint256 newTotalSupply = vault.totalSupply();
      uint256 newTotalAssets = vault.totalAssets();
      
      if (newTotalSupply > 0 && newTotalAssets > 0) {
        uint256 additionalShares = Math.mulDiv(shortfall, newTotalSupply, newTotalAssets);
        
        // Add 25% overshoot to correction (same as single-stage)
        additionalShares = additionalShares + Math.mulDiv(additionalShares, 2500, 10_000);
        
        if (additionalShares > vault.balanceOf(owner)) {
          additionalShares = vault.balanceOf(owner);
        }
        
        if (additionalShares > 0) {
          vm.prank(owner);
          uint256 secondRedeem = vault.redeem(additionalShares, owner, owner);
          totalReceived += secondRedeem;
        }
      }
    }
  }
}

