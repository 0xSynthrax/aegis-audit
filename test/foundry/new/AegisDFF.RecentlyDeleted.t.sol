// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { AegisDFFRebalanceFlowTest } from "./AegisDFF.RebalanceFlow.t.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { MAX_BPS, POSITIONS_FEE_BPS, OTHER_FEE_BPS } from "../../../contracts/libraries/Constants.sol";

import "forge-std/console2.sol";

contract AegisDFFRecentlyDeletedTest is AegisDFFRebalanceFlowTest {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  address internal alice = makeAddr("alice");
  address internal bob = makeAddr("bob");

  function setUp() public override {
    super.setUp();

    // Transfer initial shares from test contract to owner
    // (vault mints 1B shares to deployer, which is this test contract)
    vault.transfer(owner, vault.balanceOf(address(this)));

    // Keep dfmPid from parent setUp - tests will handle pool switching as needed
    // Note: Cannot have both dfmPid and enginePid with same token pair simultaneously

    // Fund vault with extra tokens
    deal(agToken, address(vault), SEED_AMOUNT * 5);
    deal(blueToken, address(vault), SEED_AMOUNT * 2);
  }

  function test_RemovePool_AddsTokenToRecentlyDeleted() public {
    // Seed the dfm pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    // Verify token1 not in recently deleted
    assertFalse(vault.isRecentlyDeleted(currency1));

    // Dismantle and remove dfm pool so currency1 is no longer used
    vm.startPrank(owner);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    // Verify token1 is now in recently deleted
    assertTrue(vault.isRecentlyDeleted(currency1));
    Currency[] memory deleted = vault.recentlyDeletedTokens();
    assertEq(deleted.length, 1);
    assertTrue(deleted[0] == currency1);
  }

  function test_RemovePool_DoesNotAddAssetToken() public {
    // Seed and remove dfm pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    // Verify AG token (currency0) is NOT in recently deleted
    assertFalse(vault.isRecentlyDeleted(currency0));
  }

  function test_AddPool_ClearsRecentlyDeleted() public {
    // Seed, remove dfm pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    // Verify token1 is in recently deleted
    assertTrue(vault.isRecentlyDeleted(currency1));

    // Re-add pool (using same pool key as dfmPid)
    vm.startPrank(owner);
    vault.addPool(poolKey);
    vm.stopPrank();

    // Verify token1 is cleared from recently deleted
    assertFalse(vault.isRecentlyDeleted(currency1));
    Currency[] memory deleted = vault.recentlyDeletedTokens();
    assertEq(deleted.length, 0);
  }

  function test_RemoveRecentlyDeletedToken_OnlyOwner() public {
    // Seed and remove dfm pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    assertTrue(vault.isRecentlyDeleted(currency1));

    // Try to remove as non-owner
    vm.startPrank(alice);
    vm.expectRevert();
    vault.removeRecentlyDeletedToken(currency1);
    vm.stopPrank();

    // Remove as owner
    vm.prank(owner);
    vault.removeRecentlyDeletedToken(currency1);

    assertFalse(vault.isRecentlyDeleted(currency1));
  }

  function test_EmergencyWithdraw_BlocksRecentlyDeletedTokens() public {
    // Seed and remove dfm pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    assertTrue(vault.isRecentlyDeleted(currency1));

    // Try emergency withdraw of recently deleted token
    vm.startPrank(owner);
    vm.expectRevert(AegisDFF.TokenInUse.selector);
    vault.emergencyWithdraw(currency1, 1e18, alice);
    vm.stopPrank();

    // Remove from recently deleted list
    vm.prank(owner);
    vault.removeRecentlyDeletedToken(currency1);

    // Now emergency withdraw should work
    uint256 balanceBefore = IERC20(blueToken).balanceOf(alice);
    vm.prank(owner);
    vault.emergencyWithdraw(currency1, 1e18, alice);
    uint256 balanceAfter = IERC20(blueToken).balanceOf(alice);

    assertEq(balanceAfter - balanceBefore, 1e18);
  }

  function test_Redeem_TransfersRecentlyDeletedTokens() public {
    // Seed pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    // Capture total supply and shares before removal
    uint256 totalSupply = vault.totalSupply();
    uint256 sharesToRedeem = totalSupply / 10;

    // Transfer shares to alice BEFORE removing pool
    vm.prank(owner);
    vault.transfer(alice, sharesToRedeem);

    // Now remove dfm pool (dismantling will burn some shares but alice already has hers)
    vm.startPrank(owner);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    assertTrue(vault.isRecentlyDeleted(currency1));

    uint256 vaultToken1Balance = IERC20(blueToken).balanceOf(address(vault));
    assertGt(vaultToken1Balance, 0);

    // Calculate expected amount with NO fee for redeem to AG
    uint256 expectedToken1 = Math.mulDiv(vaultToken1Balance, sharesToRedeem, totalSupply);

    uint256 aliceToken1Before = IERC20(blueToken).balanceOf(alice);

    // Redeem to AG
    vm.prank(alice);
    vault.redeem(sharesToRedeem, alice, alice, 0);

    uint256 aliceToken1After = IERC20(blueToken).balanceOf(alice);
    uint256 received = aliceToken1After - aliceToken1Before;

    // Assert alice received the expected amount (no fee)
    assertEq(received, expectedToken1, "Alice should receive proportional token1 without fee");
  }

  function test_MultipleRedemptions_ProportionalDistribution() public {
    // Seed pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    uint256 totalSupply = vault.totalSupply();

    // Transfer shares to alice and bob BEFORE removing pool
    uint256 aliceShares = totalSupply / 4; // 25%
    uint256 bobShares = totalSupply / 4; // 25%

    vm.startPrank(owner);
    vault.transfer(alice, aliceShares);
    vault.transfer(bob, bobShares);
    vm.stopPrank();

    // Now remove dfm pool (dismantling will burn some shares but alice and bob already have theirs)
    vm.startPrank(owner);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    uint256 vaultToken1Balance = IERC20(blueToken).balanceOf(address(vault));

    // Alice redeems
    uint256 aliceToken1Before = IERC20(blueToken).balanceOf(alice);
    vm.prank(alice);
    vault.redeem(aliceShares, alice, alice, 0);
    uint256 aliceToken1After = IERC20(blueToken).balanceOf(alice);
    uint256 aliceReceived = aliceToken1After - aliceToken1Before;

    // Bob redeems
    uint256 bobToken1Before = IERC20(blueToken).balanceOf(bob);
    vm.prank(bob);
    vault.redeem(bobShares, bob, bob, 0);
    uint256 bobToken1After = IERC20(blueToken).balanceOf(bob);
    uint256 bobReceived = bobToken1After - bobToken1Before;

    // Both should receive equal amounts since they redeemed equal shares
    assertEq(aliceReceived, bobReceived, "Alice and Bob should receive equal amounts");

    // Combined they should receive 50% of the vault's token1
    uint256 expectedTotal = Math.mulDiv(vaultToken1Balance, aliceShares + bobShares, totalSupply);
    assertEq(aliceReceived + bobReceived, expectedTotal, "Total received should match expected");
  }

  function test_RedeemFromPositions_TransfersRecentlyDeletedTokens() public {
    // Seed pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    uint256 totalSupply = vault.totalSupply();
    uint256 sharesToRedeem = totalSupply / 10;

    // Transfer shares to alice BEFORE removing pool
    vm.prank(owner);
    vault.transfer(alice, sharesToRedeem);

    // Now remove dfm pool (dismantling will burn some shares but alice already has hers)
    vm.startPrank(owner);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    assertTrue(vault.isRecentlyDeleted(currency1));

    uint256 vaultToken1Balance = IERC20(blueToken).balanceOf(address(vault));
    assertGt(vaultToken1Balance, 0);

    // Calculate expected amount with 2.5% fee
    uint256 expectedToken1 = Math.mulDiv(vaultToken1Balance, sharesToRedeem, totalSupply);
    uint256 netBps = MAX_BPS - POSITIONS_FEE_BPS;
    expectedToken1 = Math.mulDiv(expectedToken1, netBps, MAX_BPS);

    uint256 aliceToken1Before = IERC20(blueToken).balanceOf(alice);

    // Redeem from positions
    uint256[] memory minAmounts = new uint256[](0);
    vm.prank(alice);
    vault.redeemFromPositions(sharesToRedeem, alice, alice, minAmounts);

    uint256 aliceToken1After = IERC20(blueToken).balanceOf(alice);
    uint256 received = aliceToken1After - aliceToken1Before;

    // Assert alice received the expected amount
    assertEq(received, expectedToken1, "Alice should receive proportional token1 with fee");
  }

  function test_DismantleWithdrawsAllEngineShares() public {
    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);
    
    // Seed the engine pool and fund vault with blue tokens
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    // Fund vault with blue tokens so it can rebalance into engine
    deal(blueToken, address(vault), SEED_AMOUNT);

    // Rebalance to create engine shares
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid, false); // This creates engine shares for V2 pools

    // Get engine and verify vault has shares
    address engineAddr = address(vault.aegisEngine());
    IAegisEngine engine = IAegisEngine(engineAddr);
    uint256 shareId = uint256(PoolId.unwrap(enginePid));
    uint256 sharesBefore = engine.balanceOf(address(vault), shareId);

    assertGt(sharesBefore, 0, "Vault should have engine shares before dismantle");

    // Dismantle the engine pool
    vm.prank(owner);
    vault.dismantlePositions(enginePid);

    // Verify all shares are withdrawn
    uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
    assertEq(sharesAfter, 0, "Vault should have ZERO engine shares after dismantle");
  }

  function test_RemovePool_AddsTokenToRecentlyDeleted_Engine() public {
    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);

    // Seed the engine pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    // Verify token1 not in recently deleted
    assertFalse(vault.isRecentlyDeleted(currency1));

    // Dismantle and remove engine pool so currency1 is no longer used
    vm.startPrank(owner);
    vault.dismantlePositions(enginePid);
    vault.removePool(enginePid);
    vm.stopPrank();

    // Verify token1 is now in recently deleted
    assertTrue(vault.isRecentlyDeleted(currency1));
    Currency[] memory deleted = vault.recentlyDeletedTokens();
    assertEq(deleted.length, 1);
    assertTrue(deleted[0] == currency1);
  }

  function test_AddPool_ClearsRecentlyDeleted_Engine() public {
    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);

    // Seed, remove engine pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vault.dismantlePositions(enginePid);
    vault.removePool(enginePid);
    vm.stopPrank();

    // Verify token1 is in recently deleted
    assertTrue(vault.isRecentlyDeleted(currency1));

    // Re-add engine pool
    vm.startPrank(owner);
    vault.addPool(engineKey);
    vm.stopPrank();

    // Verify token1 is cleared from recently deleted
    assertFalse(vault.isRecentlyDeleted(currency1));
    Currency[] memory deleted = vault.recentlyDeletedTokens();
    assertEq(deleted.length, 0);
  }

  function test_Redeem_TransfersRecentlyDeletedTokens_Engine() public {
    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);

    // Seed engine pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    // Capture total supply and shares before removal
    uint256 totalSupply = vault.totalSupply();
    uint256 sharesToRedeem = totalSupply / 10;

    // Transfer shares to alice BEFORE removing pool
    vm.prank(owner);
    vault.transfer(alice, sharesToRedeem);

    // Now remove engine pool (dismantling will burn some shares but alice already has hers)
    vm.startPrank(owner);
    vault.dismantlePositions(enginePid);
    vault.removePool(enginePid);
    vm.stopPrank();

    assertTrue(vault.isRecentlyDeleted(currency1));

    uint256 vaultToken1Balance = IERC20(blueToken).balanceOf(address(vault));
    assertGt(vaultToken1Balance, 0);

    // Calculate expected amount with NO fee for redeem to AG
    uint256 expectedToken1 = Math.mulDiv(vaultToken1Balance, sharesToRedeem, totalSupply);

    uint256 aliceToken1Before = IERC20(blueToken).balanceOf(alice);

    // Redeem to AG
    vm.prank(alice);
    vault.redeem(sharesToRedeem, alice, alice, 0);

    uint256 aliceToken1After = IERC20(blueToken).balanceOf(alice);
    uint256 received = aliceToken1After - aliceToken1Before;

    // Assert alice received the expected amount (no fee)
    assertEq(received, expectedToken1, "Alice should receive proportional token1 without fee");
  }

  function test_RedeemFromPositions_TransfersRecentlyDeletedTokens_Engine() public {
    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);

    // Seed engine pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    uint256 totalSupply = vault.totalSupply();
    uint256 sharesToRedeem = totalSupply / 10;

    // Transfer shares to alice BEFORE removing pool
    vm.prank(owner);
    vault.transfer(alice, sharesToRedeem);

    // Now remove engine pool (dismantling will burn some shares but alice already has hers)
    vm.startPrank(owner);
    vault.dismantlePositions(enginePid);
    vault.removePool(enginePid);
    vm.stopPrank();

    assertTrue(vault.isRecentlyDeleted(currency1));

    uint256 vaultToken1Balance = IERC20(blueToken).balanceOf(address(vault));
    assertGt(vaultToken1Balance, 0);

    // Calculate expected amount with 2.5% fee
    uint256 expectedToken1 = Math.mulDiv(vaultToken1Balance, sharesToRedeem, totalSupply);
    uint256 netBps = MAX_BPS - POSITIONS_FEE_BPS;
    expectedToken1 = Math.mulDiv(expectedToken1, netBps, MAX_BPS);

    uint256 aliceToken1Before = IERC20(blueToken).balanceOf(alice);

    // Redeem from positions
    uint256[] memory minAmounts = new uint256[](0);
    vm.prank(alice);
    vault.redeemFromPositions(sharesToRedeem, alice, alice, minAmounts);

    uint256 aliceToken1After = IERC20(blueToken).balanceOf(alice);
    uint256 received = aliceToken1After - aliceToken1Before;

    // Assert alice received the expected amount
    assertEq(received, expectedToken1, "Alice should receive proportional token1 with fee");
  }

  function test_RecentlyDeletedTokensAreReceivedOnRedemption() public {
    // Seed pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    // Capture balances before removal
    uint256 vaultBlueBalanceBefore = IERC20(blueToken).balanceOf(address(vault));
    uint256 aliceBlueBalanceBefore = IERC20(blueToken).balanceOf(alice);

    assertGt(vaultBlueBalanceBefore, 0, "Vault should have blue tokens");

    uint256 totalSupply = vault.totalSupply();
    uint256 sharesToRedeem = totalSupply / 10;

    // Transfer shares to alice BEFORE removing pool
    vm.prank(owner);
    vault.transfer(alice, sharesToRedeem);

    // Now remove dfm pool
    vm.startPrank(owner);
    vault.dismantlePositions(dfmPid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    // Verify currency1 (blue token) is in recently deleted list
    assertTrue(vault.isRecentlyDeleted(currency1), "Blue token should be recently deleted");

    // Capture vault balance after removal (should still have the tokens)
    uint256 vaultBlueBalanceAfterRemoval = IERC20(blueToken).balanceOf(address(vault));
    assertGt(vaultBlueBalanceAfterRemoval, 0, "Vault should still have blue tokens after pool removal");

    // Calculate expected amount alice should receive
    uint256 expectedBlue = Math.mulDiv(vaultBlueBalanceAfterRemoval, sharesToRedeem, totalSupply);

    // Alice redeems (0% fee for redeem to AG)
    vm.prank(alice);
    vault.redeem(sharesToRedeem, alice, alice, 0);

    // Verify alice received the blue tokens
    uint256 aliceBlueBalanceAfter = IERC20(blueToken).balanceOf(alice);
    uint256 blueReceived = aliceBlueBalanceAfter - aliceBlueBalanceBefore;

    assertEq(blueReceived, expectedBlue, "Alice should receive proportional blue tokens");
    assertGt(blueReceived, 0, "Alice should have received SOME blue tokens");

    // Verify vault's blue balance decreased
    uint256 vaultBlueBalanceFinal = IERC20(blueToken).balanceOf(address(vault));
    assertEq(
      vaultBlueBalanceFinal,
      vaultBlueBalanceAfterRemoval - blueReceived,
      "Vault blue balance should decrease by amount sent to alice"
    );
  }

  function test_RecentlyDeletedTokensAreReceivedOnRedemption_Engine() public {
    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);

    // Seed engine pool
    vm.warp(vault.REBALANCE_START() + 2);
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    // Capture balances before removal
    uint256 vaultBlueBalanceBefore = IERC20(blueToken).balanceOf(address(vault));
    uint256 aliceBlueBalanceBefore = IERC20(blueToken).balanceOf(alice);

    assertGt(vaultBlueBalanceBefore, 0, "Vault should have blue tokens");

    uint256 totalSupply = vault.totalSupply();
    uint256 sharesToRedeem = totalSupply / 10;

    // Transfer shares to alice BEFORE removing pool
    vm.prank(owner);
    vault.transfer(alice, sharesToRedeem);

    // Now remove engine pool
    vm.startPrank(owner);
    vault.dismantlePositions(enginePid);
    vault.removePool(enginePid);
    vm.stopPrank();

    // Verify currency1 (blue token) is in recently deleted list
    assertTrue(vault.isRecentlyDeleted(currency1), "Blue token should be recently deleted");

    // Capture vault balance after removal (should still have the tokens)
    uint256 vaultBlueBalanceAfterRemoval = IERC20(blueToken).balanceOf(address(vault));
    assertGt(vaultBlueBalanceAfterRemoval, 0, "Vault should still have blue tokens after pool removal");

    // Calculate expected amount alice should receive
    uint256 expectedBlue = Math.mulDiv(vaultBlueBalanceAfterRemoval, sharesToRedeem, totalSupply);

    // Alice redeems (0% fee for redeem to AG)
    vm.prank(alice);
    vault.redeem(sharesToRedeem, alice, alice, 0);

    // Verify alice received the blue tokens
    uint256 aliceBlueBalanceAfter = IERC20(blueToken).balanceOf(alice);
    uint256 blueReceived = aliceBlueBalanceAfter - aliceBlueBalanceBefore;

    assertEq(blueReceived, expectedBlue, "Alice should receive proportional blue tokens");
    assertGt(blueReceived, 0, "Alice should have received SOME blue tokens");

    // Verify vault's blue balance decreased
    uint256 vaultBlueBalanceFinal = IERC20(blueToken).balanceOf(address(vault));
    assertEq(
      vaultBlueBalanceFinal,
      vaultBlueBalanceAfterRemoval - blueReceived,
      "Vault blue balance should decrease by amount sent to alice"
    );
  }
}
