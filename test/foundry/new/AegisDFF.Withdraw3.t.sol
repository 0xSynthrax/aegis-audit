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

/// @title Withdraw Overshoot testing
contract AegisDFFWithdraw3Test is AegisDFFRebalanceFullRangeTest {
  uint256 internal constant SHARE_CUSHION = 5e23;

  struct DataPoint {
    uint256 withdrawalPct; // in bps (e.g., 100 = 1%)
    uint256 minOvershootNeeded; // in bps (e.g., 2500 = 25%)
    bool testPassed;
  }

  function setUp() public virtual override {
    super.setUp();
    MockERC20(agToken).mint(address(vault), SHARE_CUSHION * 8);
    MockERC20(blueToken).mint(address(vault), SHARE_CUSHION);
  }

  /// @notice Setup Engine pool for testing
  function _setupEngineOnly() internal {
    (, int24 engineTick,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 engineSpacing = engineKey.tickSpacing;
    int24 engineSeedLower = _alignTickUp(engineTick, engineSpacing);
    int24 engineSeedUpper = _alignTickDown(TickMath.MAX_TICK, engineSpacing);
    
    vm.prank(owner);
    vault.seedPool(enginePid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT * 2, engineSeedLower, engineSeedUpper);
    
    MockERC20(blueToken).mint(user1, SWAP_AMOUNT * 2);
    _swapIntoEnginePosition(SWAP_AMOUNT);
    
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    _swapIntoEnginePosition(SWAP_AMOUNT / 2);
    
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid);
  }

  /// @notice Test a range of overshoots and return minimum that works
  function _findMinOvershoot(
    uint256 requestedAssets
  ) internal returns (uint256 minOvershoot) {
    // Test specific overshoot values
    uint256[] memory overshoots = new uint256[](10);
    overshoots[0] = 500;   // 5%
    overshoots[1] = 1000;  // 10%
    overshoots[2] = 1500;  // 15%
    overshoots[3] = 2000;  // 20%
    overshoots[4] = 2500;  // 25%
    overshoots[5] = 3000;  // 30%
    overshoots[6] = 3500;  // 35%
    overshoots[7] = 4000;  // 40%
    overshoots[8] = 5000;  // 50%
    overshoots[9] = 6000;  // 60%
    
    for (uint256 i = 0; i < overshoots.length; i++) {
      bool success = _testOvershoot(requestedAssets, overshoots[i]);
      if (success) {
        return overshoots[i];
      }
    }
    
    return 10000; // Failed to find sufficient overshoot
  }

  /// @notice Test if a specific overshoot is sufficient
  function _testOvershoot(uint256 requestedAssets, uint256 overshootBps) internal returns (bool) {
    uint256 totalAssets = vault.totalAssets();
    uint256 totalSupply = vault.totalSupply();
    uint256 ownerShares = vault.balanceOf(owner);
    
    if (ownerShares == 0) return false;
    
    // Calculate shares
    uint256 linearShares = Math.mulDiv(requestedAssets, totalSupply, totalAssets);
    uint256 sharesWithOvershoot = linearShares + Math.mulDiv(linearShares, overshootBps, 10_000);
    
    if (sharesWithOvershoot > ownerShares) {
      sharesWithOvershoot = ownerShares;
    }
    
    // Execute withdrawal
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    vm.prank(owner);
    try vault.redeem(sharesWithOvershoot, owner, owner) returns (uint256) {
      uint256 agAfter = IERC20(agToken).balanceOf(owner);
      uint256 received = agAfter - agBefore;
      
      // Check if we got at least requested amount
      return received >= requestedAssets;
    } catch {
      return false;
    }
  }

  /// @notice Test a specific formula to see how well it works
  function testFormulaAccuracy() public {
    _setupEngineOnly();
    
    console2.log("=== Testing Formula Accuracy ===");
    console2.log("");
    
    // Test sizes
    uint256[] memory testSizes = new uint256[](7);
    testSizes[0] = 100;   // 1%
    testSizes[1] = 500;   // 5%
    testSizes[2] = 1000;  // 10%
    testSizes[3] = 1500;  // 15%
    testSizes[4] = 2000;  // 20%
    testSizes[5] = 2500;  // 25%
    testSizes[6] = 3500;  // 35%
    
    for (uint256 i = 0; i < testSizes.length; i++) {
      uint256 ownerShares = vault.balanceOf(owner);
      if (ownerShares == 0) {
        console2.log("Out of shares, stopping");
        break;
      }
      
      uint256 totalAssets = vault.totalAssets();
      uint256 requestedAssets = Math.mulDiv(totalAssets, testSizes[i], 10_000);
      
      // Calculate overshoot using proposed formula
      uint256 formulaOvershoot = _calculateFormulaOvershoot(testSizes[i]);
      
      // Test if it works
      uint256 agBefore = IERC20(agToken).balanceOf(owner);
      
      uint256 totalSupply = vault.totalSupply();
      uint256 linearShares = Math.mulDiv(requestedAssets, totalSupply, totalAssets);
      uint256 sharesWithOvershoot = linearShares + Math.mulDiv(linearShares, formulaOvershoot, 10_000);
      
      if (sharesWithOvershoot > ownerShares) sharesWithOvershoot = ownerShares;
      
      vm.prank(owner);
      vault.redeem(sharesWithOvershoot, owner, owner);
      
      uint256 agAfter = IERC20(agToken).balanceOf(owner);
      uint256 received = agAfter - agBefore;
      
      bool success = received >= requestedAssets;
      int256 diff = int256(received) - int256(requestedAssets);
      
      console2.log("Test size (bps):", testSizes[i]);
      console2.log("  Formula overshoot (bps):", formulaOvershoot);
      console2.log("  Success:", success);
      console2.log("  Diff:", uint256(diff > 0 ? diff : -diff));
      console2.log("");
    }
  }

  /// @notice Proposed formula for overshoot calculation
  function _calculateFormulaOvershoot(uint256 withdrawalPctBps) internal pure returns (uint256 overshootBps) {
    // Piecewise linear formula based on expected pattern
    // withdrawalPctBps is in basis points (e.g., 100 = 1%)
    
    if (withdrawalPctBps < 500) {
      // < 5%: Flat 25%
      return 2500;
    } else if (withdrawalPctBps < 1500) {
      // 5-15%: Linear increase from 25% to 30%
      // slope = (3000 - 2500) / (1500 - 500) = 500 / 1000 = 0.5
      uint256 excess = withdrawalPctBps - 500;
      return 2500 + (excess * 500) / 1000;
    } else if (withdrawalPctBps < 3000) {
      // 15-30%: Linear increase from 30% to 42%
      // slope = (4200 - 3000) / (3000 - 1500) = 1200 / 1500 = 0.8
      uint256 excess = withdrawalPctBps - 1500;
      return 3000 + (excess * 1200) / 1500;
    } else {
      // 30%+: Linear increase from 42%
      // slope = 1.2 (more aggressive for very large withdrawals)
      uint256 excess = withdrawalPctBps - 3000;
      return 4200 + (excess * 1200) / 1000;
    }
  }
}

