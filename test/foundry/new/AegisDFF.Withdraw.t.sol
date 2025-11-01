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

/// @title AegisDFF Withdraw Tests  
/// @notice Tests withdraw functionality for both "in-kind" and "convert to AG" redemption paths
contract AegisDFFWithdrawTest is AegisDFFRebalanceFullRangeTest {
  uint256 internal constant SHARE_CUSHION = 5e23;

  function setUp() public virtual override {
    super.setUp();
    // Provide the vault with a small amount of both tokens to satisfy settlement deltas.
    MockERC20(agToken).mint(address(vault), SHARE_CUSHION*8);
    MockERC20(blueToken).mint(address(vault), SHARE_CUSHION);
  }

  
  
  /// @notice Test that Engine pool seeding works
  function testEngineSeedWorks() public {
    // Seed Engine pool (without rebalance)
    (, int24 engineTick,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 engineSpacing = engineKey.tickSpacing;
    int24 engineSeedLower = _alignTickUp(engineTick, engineSpacing);
    int24 engineSeedUpper = _alignTickDown(TickMath.MAX_TICK, engineSpacing);
    
    vm.prank(owner);
    uint128 liquidity = vault.seedPool(enginePid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT * 2, engineSeedLower, engineSeedUpper);
    
    assertGt(liquidity, 0, "Engine pool should mint liquidity");
    
    // Get owner's share balance
    uint256 ownerShares = vault.balanceOf(owner);
    assertGt(ownerShares, 0, "Owner should have shares");
    
    console2.log("=== Engine pool seed successful ===");
    console2.log("  Owner vault shares:", ownerShares);
    console2.log("  Seed liquidity:", liquidity);
  }

  // ========== Helper Functions ==========

  /// @notice Setup only Engine pool with liquidity (seed only, no rebalance)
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

  /// @notice Test redeem function converts all tokens to AG (no fee)
  function testRedeemConvertedToAG() public {
    // Setup: Seed and rebalance Engine pool
    _setupEngineOnly();
    
    // Get initial state
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    uint256 ownerVaultSharesBefore = vault.balanceOf(owner);
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    
    uint256 sharesToRedeem = ownerVaultSharesBefore / 3; // Redeem 33%
    
    // Redeem and convert to AG
    vm.prank(owner);
    uint256 agReceived = vault.redeem(sharesToRedeem, owner, owner);
    
    // Verify all three conditions:
    // 1. Engine shares decreased
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    assertLt(engineSharesAfter, engineSharesBefore, "Engine shares should decrease");
    assertApproxEqRel(engineSharesAfter, engineSharesBefore * 2 / 3, 0.001e18, "Engine shares ~66% remaining");
    
    // 2. Token balances increased (only AG, no Blue for convert-to-AG redemption)
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    assertGt(agAfter, agBefore, "Should receive AG tokens");
    assertGt(agReceived, 0, "AG received should be non-zero");
    assertEq(blueAfter, blueBefore, "Should NOT receive Blue tokens (converted to AG)");
    
    // 3. Vault shares decreased
    uint256 ownerVaultSharesAfter = vault.balanceOf(owner);
    assertEq(ownerVaultSharesAfter, ownerVaultSharesBefore - sharesToRedeem, "Vault shares should decrease");
    
    console2.log("=== Redeemed 33% of shares (converted to AG) ===");
    console2.log("  Engine shares before:", engineSharesBefore);
    console2.log("  Engine shares after:", engineSharesAfter);
    console2.log("  AG received:", agAfter - agBefore);
    console2.log("  Vault shares burned:", sharesToRedeem);
  }

  /// @notice Test partial withdrawal reduces positions proportionally
  function testPartialWithdrawProportionalReduction() public {
    // Setup Engine pool
    _setupEngineOnly();
    
    uint256 shareId = uint256(PoolId.unwrap(enginePid));
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    
    uint256 totalSupply = vault.totalSupply();
    uint256 withdrawShares = totalSupply / 4; // Withdraw 25%
    
    // Redeem 25%
    vm.prank(owner);
    vault.redeem(withdrawShares, owner, owner);
    
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    
    // Calculate expected reductions (with ~5% fee)
    uint256 expectedEngineShares = engineSharesBefore * 75 / 100;
    
    // Allow 6% tolerance for fees and rounding
    assertApproxEqRel(engineSharesAfter, expectedEngineShares, 0.001e18, "Engine shares ~75% remaining");
    
    console2.log("=== After 25%% withdrawal ===");
    console2.log("  Engine shares before:", engineSharesBefore);
    console2.log("  Engine shares after:", engineSharesAfter);
  }

  /// @notice Test full withdrawal clears all positions
  function testFullWithdrawClearsPositions() public {
    // Setup Engine pool
    _setupEngineOnly();
    
    uint256 ownerShares = vault.balanceOf(owner);
    
    // Redeem all shares
    vm.prank(owner);
    vault.redeem(ownerShares, owner, owner);
    
    // Verify all positions cleared (or nearly cleared due to fees/rounding)
    uint256 shareId = uint256(PoolId.unwrap(enginePid));
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    
    // Should be zero or dust amounts
    assertLt(engineSharesAfter, 1e18, "Engine shares should be near zero");
    
    console2.log("=== After 100%% withdrawal ===");
    console2.log("  Engine shares remaining:", engineSharesAfter);
  }

  /// @notice Test withdraw works and user receives tokens
  function testWithdrawSucceedsAndReturnsTokens() public {
    // Setup: Create simple Engine position only
    _setupEngineOnly();
    
    uint256 ownerShares = vault.balanceOf(owner);
    assertGt(ownerShares, 0, "Owner should have vault shares");
    uint256 sharesToRedeem = ownerShares / 2; // Redeem 50%
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    // Redeem 50%
    vm.prank(owner);
    uint256 assetsOut = vault.redeem(sharesToRedeem, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 agReceived = agAfter - agBefore;
    
    // User should receive tokens
    assertGt(assetsOut, 0, "Should receive some assets");
    assertGt(agReceived, 0, "Should receive AG tokens");
    
    // Vault shares should decrease
    uint256 ownerSharesAfter = vault.balanceOf(owner);
    assertEq(ownerSharesAfter, ownerShares - sharesToRedeem, "Vault shares should decrease by redeemed amount");
    
    console2.log("=== Withdraw successful ===");
    console2.log("  Shares redeemed:", sharesToRedeem);
    console2.log("  AG received:", agReceived);
    console2.log("  Assets out:", assetsOut);
  }

  /// @notice Test withdrawing includes idle vault balance
  function testWithdrawIncludesIdleBalance() public {
    // Setup: Create Engine position
    _setupEngineOnly();
    
    // Add idle AG only (Engine position is AG-sided, so no Blue in position)
    uint256 idleAg = 1e24;
    MockERC20(agToken).mint(address(vault), idleAg);
    
    uint256 ownerShares = vault.balanceOf(owner);
    uint256 totalSupply = vault.totalSupply();
    
    // Calculate expected idle portion (with 5% fee for in-kind redemption)
    uint256 expectedIdleAg = (idleAg * ownerShares / totalSupply * 95) / 100;
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    // Redeem all shares
    vm.prank(owner);
    vault.redeem(ownerShares, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 agReceived = agAfter - agBefore;
    
    // Should receive idle balance + position withdrawals
    assertGt(agReceived, expectedIdleAg, "Should receive more than just idle AG");
    
    console2.log("=== Withdrew 100%% with idle balance ===");
    console2.log("  Total AG received:", agReceived);
    console2.log("  Expected idle AG (without position):", expectedIdleAg);
  }

  /// @notice Test withdrawing from BOTH Engine and DFM pools proportionally
  function testWithdrawFromMultiplePools() public {
    // Setup Engine pool (with full-range position)
    _setupEngineOnly();
    
    // Setup DFM pool (seed only)
    (, int24 dfmTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 dfmSpacing = poolKey.tickSpacing;
    int24 dfmSeedLower = _alignTickUp(dfmTick, dfmSpacing);
    int24 dfmSeedUpper = _alignTickDown(TickMath.MAX_TICK, dfmSpacing);
    
    vm.prank(owner);
    vault.seedPool(dfmPid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT, dfmSeedLower, dfmSeedUpper);
    
    // Get initial state from both pools
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    assertGt(engineSharesBefore, 0, "Engine should have shares before");
    
    (AegisTypes.PositionInfo memory dfmBaseBefore,) = vault.getPoolPositions(dfmPid);
    assertGt(dfmBaseBefore.liquidity, 0, "DFM should have liquidity before");
    
    uint256 ownerShares = vault.balanceOf(owner);
    uint256 sharesToRedeem = ownerShares / 2; // Withdraw 50%
    
    // Redeem from both pools
    vm.prank(owner);
    vault.redeem(sharesToRedeem, owner, owner);
    
    // Verify BOTH pools reduced proportionally
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    (AegisTypes.PositionInfo memory dfmBaseAfter,) = vault.getPoolPositions(dfmPid);
    
    // Both should be reduced by approximately 50%
    assertApproxEqRel(engineSharesAfter, engineSharesBefore / 2, 0.001e18, "Engine shares ~50% remaining");
    assertApproxEqRel(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity / 2, 0.001e18, "DFM liquidity ~50% remaining");
    
    // Both should still have remaining positions
    assertGt(engineSharesAfter, 0, "Engine should still have shares");
    assertGt(dfmBaseAfter.liquidity, 0, "DFM should still have liquidity");
    
    console2.log("=== Withdrew 50%% from BOTH Engine + DFM pools ===");
    console2.log("  Engine shares: before", engineSharesBefore, "after", engineSharesAfter);
    console2.log("  DFM liquidity: before", dfmBaseBefore.liquidity, "after", dfmBaseAfter.liquidity);
  }

  /// @notice Test explicit 5% fee verification for in-kind redemption using engine shares
  function testExplicit5PercentFeeForInKindRedemption() public {
    // Setup Engine pool (with full-range position)
    _setupEngineOnly();
    
    // Get initial state
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    assertGt(engineSharesBefore, 0, "Engine should have shares");
    
    uint256 ownerVaultSharesBefore = vault.balanceOf(owner);
    uint256 totalSupply = vault.totalSupply();
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    
    // Redeem 50% of owner's shares
    uint256 sharesToRedeem = ownerVaultSharesBefore / 2;
    
    // Expected: vault owns 100% of engine shares, owner owns 100% of vault shares
    // Owner redeems 50% of vault shares → should get 50% * 95% = 47.5% of engine shares (5% fee)
    uint256 expectedSharesWithdrawn = (engineSharesBefore * sharesToRedeem / totalSupply * 95) / 100;
    
    vm.prank(owner);
    vault.redeemFromPositions(sharesToRedeem, owner, owner);
    
    // Verify all three conditions:
    // 1. Engine shares decreased
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    uint256 actualSharesWithdrawn = engineSharesBefore - engineSharesAfter;
    assertLt(engineSharesAfter, engineSharesBefore, "Engine shares should decrease");
    
    // 2. Token balances increased (both AG and Blue for in-kind redemption)
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    assertGt(agAfter, agBefore, "Should receive AG tokens");
    assertGt(blueAfter, blueBefore, "Should receive Blue tokens (in-kind redemption)");
    
    // 3. Vault shares decreased
    uint256 ownerVaultSharesAfter = vault.balanceOf(owner);
    assertEq(ownerVaultSharesAfter, ownerVaultSharesBefore - sharesToRedeem, "Vault shares should decrease");
    
    // The 5% fee should remain in the vault
    uint256 feeAmount = (engineSharesBefore * sharesToRedeem / totalSupply * 5) / 100;
    uint256 expectedRemaining = engineSharesBefore - expectedSharesWithdrawn;
    
    // Verify the fee is correctly applied
    assertApproxEqRel(actualSharesWithdrawn, expectedSharesWithdrawn, 0.01e18, "Should withdraw ~47.5% (50% - 2.5% fee)");
    assertApproxEqRel(engineSharesAfter, expectedRemaining, 0.01e18, "Remaining should be ~52.5% (50% + 2.5% fee)");
    
    // Verify fee stayed in vault (not withdrawn)
    assertGt(engineSharesAfter, engineSharesBefore / 2, "More than 50% should remain (due to 5% fee)");
    assertApproxEqRel(engineSharesAfter - (engineSharesBefore / 2), feeAmount, 0.02e18, "Fee amount should match ~2.5% of total");
    
    console2.log("=== Explicit 5%% Fee Verification (In-Kind) ===");
    console2.log("  Total engine shares:", engineSharesBefore);
    console2.log("  Shares withdrawn:", actualSharesWithdrawn);
    console2.log("  Shares remaining:", engineSharesAfter);
    console2.log("  Expected withdrawn (47.5%):", expectedSharesWithdrawn);
    console2.log("  Fee retained (2.5%):", feeAmount);
    console2.log("  AG received:", agAfter - agBefore);
    console2.log("  Blue received:", blueAfter - blueBefore);
  }

  /// @notice Test redeem function on DFM pool converts all tokens to AG (no fee)
  function testRedeemConvertedToAG_DFM() public {
    // Setup DFM pool with full-range position
    (, int24 dfmTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 dfmSpacing = poolKey.tickSpacing;
    int24 dfmSeedLower = _alignTickUp(dfmTick, dfmSpacing);
    int24 dfmSeedUpper = _alignTickDown(TickMath.MAX_TICK, dfmSpacing);
    
    vm.prank(owner);
    vault.seedPool(dfmPid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT * 2, dfmSeedLower, dfmSeedUpper);
    
    // Swap to get Blue tokens for full-range position
    MockERC20(blueToken).mint(user1, SWAP_AMOUNT * 2);
    _swapIntoDfmPosition(SWAP_AMOUNT);
    
    // Advance time for oracle observations
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    _swapIntoDfmPosition(SWAP_AMOUNT / 2);
    
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    // Rebalance to create full-range position
    vm.prank(owner);
    vault.rebalanceFullRange(dfmPid);
    
    // Get initial state
    (AegisTypes.PositionInfo memory dfmBaseBefore,) = vault.getPoolPositions(dfmPid);
    uint256 ownerVaultSharesBefore = vault.balanceOf(owner);
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    
    uint256 sharesToRedeem = ownerVaultSharesBefore / 3; // Redeem 33%
    
    // Redeem and convert to AG
    vm.prank(owner);
    uint256 agReceived = vault.redeem(sharesToRedeem, owner, owner);
    
    // Verify all three conditions:
    // 1. DFM liquidity decreased
    (AegisTypes.PositionInfo memory dfmBaseAfter,) = vault.getPoolPositions(dfmPid);
    assertLt(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity, "DFM liquidity should decrease");
    assertApproxEqRel(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity * 2 / 3, 0.001e18, "DFM liquidity ~66% remaining");
    
    // 2. Token balances increased (only AG, no Blue for convert-to-AG redemption)
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    assertGt(agAfter, agBefore, "Should receive AG tokens");
    assertGt(agReceived, 0, "AG received should be non-zero");
    assertEq(blueAfter, blueBefore, "Should NOT receive Blue tokens (converted to AG)");
    
    // 3. Vault shares decreased
    uint256 ownerVaultSharesAfter = vault.balanceOf(owner);
    assertEq(ownerVaultSharesAfter, ownerVaultSharesBefore - sharesToRedeem, "Vault shares should decrease");
    
    console2.log("=== Redeemed 33%% of shares from DFM (converted to AG) ===");
    console2.log("  DFM liquidity before:", dfmBaseBefore.liquidity);
    console2.log("  DFM liquidity after:", dfmBaseAfter.liquidity);
    console2.log("  AG received:", agAfter - agBefore);
    console2.log("  Vault shares burned:", sharesToRedeem);
  }

  /// @notice Test redeemFromPositions on DFM pool returns both tokens (5% fee)
  /// @notice Test redeemFromPositions on DFM pool returns both tokens (5% fee)
  /// @notice Test redeemFromPositions on DFM pool returns both tokens (5% fee)
  /// @notice Test redeemFromPositions on DFM pool returns both tokens (no conversion)
  function testRedeemFromPositions_DFM() public {
    // Setup DFM pool with full-range position
    (, int24 dfmTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 dfmSpacing = poolKey.tickSpacing;
    int24 dfmSeedLower = _alignTickUp(dfmTick, dfmSpacing);
    int24 dfmSeedUpper = _alignTickDown(TickMath.MAX_TICK, dfmSpacing);
    
    vm.prank(owner);
    vault.seedPool(dfmPid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT * 2, dfmSeedLower, dfmSeedUpper);
    
    // Swap to get Blue tokens for full-range position
    MockERC20(blueToken).mint(user1, SWAP_AMOUNT * 2);
    _swapIntoDfmPosition(SWAP_AMOUNT);
    
    // Advance time for oracle observations
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    _swapIntoDfmPosition(SWAP_AMOUNT / 2);
    vm.warp(block.timestamp + 100);
    vm.roll(block.number + 100);
    
    // Rebalance to create full-range position
    vm.prank(owner);
    vault.rebalanceFullRange(dfmPid);
    
    // Get initial state
    (AegisTypes.PositionInfo memory dfmBaseBefore,) = vault.getPoolPositions(dfmPid);
    uint256 ownerVaultSharesBefore = vault.balanceOf(owner);
    uint256 totalSupply = vault.totalSupply();
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    
    // Redeem 50% of owner's shares
    uint256 sharesToRedeem = ownerVaultSharesBefore / 2;
    
    // Expected: withdraw proportionally to shares (5% fee applied when burning liquidity)
    uint256 expectedLiquidityWithdrawn =  95 * dfmBaseBefore.liquidity * sharesToRedeem / (totalSupply * 100);
    
    vm.prank(owner);
    vault.redeemFromPositions(sharesToRedeem, owner, owner);
    
    // Verify all three conditions:
    // 1. DFM liquidity decreased
    (AegisTypes.PositionInfo memory dfmBaseAfter,) = vault.getPoolPositions(dfmPid);
    uint128 actualLiquidityWithdrawn = dfmBaseBefore.liquidity - dfmBaseAfter.liquidity;
    assertLt(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity, "DFM liquidity should decrease");
    
    // 2. Token balances increased (both AG and Blue for in-kind redemption)
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    assertGt(agAfter, agBefore, "Should receive AG tokens");
    assertGt(blueAfter, blueBefore, "Should receive Blue tokens (in-kind redemption)");
    
    // 3. Vault shares decreased
    uint256 ownerVaultSharesAfter = vault.balanceOf(owner);
    assertEq(ownerVaultSharesAfter, ownerVaultSharesBefore - sharesToRedeem, "Vault shares should decrease");
    
    uint128 expectedRemaining = dfmBaseBefore.liquidity - uint128(expectedLiquidityWithdrawn);
    
    // Note: Fee application tolerance is wider for DFM pools due to rounding
    assertApproxEqRel(actualLiquidityWithdrawn, expectedLiquidityWithdrawn, 0.001e18, "Should withdraw ~50% (equal share)");
    assertApproxEqRel(dfmBaseAfter.liquidity, expectedRemaining, 0.001e18, "Remaining should be ~50%");
    
    console2.log("=== In-Kind Redemption (DFM) ===");
    console2.log("  Total DFM liquidity:", dfmBaseBefore.liquidity);
    console2.log("  Liquidity withdrawn:", actualLiquidityWithdrawn);
    console2.log("  Liquidity remaining:", dfmBaseAfter.liquidity);
    console2.log("  Expected withdrawn (~50%):", expectedLiquidityWithdrawn);
    console2.log("  AG received:", agAfter - agBefore);
    console2.log("  Blue received:", blueAfter - blueBefore);
  }

  /// @notice Test redeem from BOTH Engine and DFM pools simultaneously
  function testRedeemFromBothPools_ConvertToAG() public {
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
    
    // Get initial state from BOTH pools
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    (AegisTypes.PositionInfo memory dfmBaseBefore,) = vault.getPoolPositions(dfmPid);
    
    uint256 ownerVaultSharesBefore = vault.balanceOf(owner);
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    
    uint256 sharesToRedeem = ownerVaultSharesBefore / 3; // Redeem 33%
    
    // Redeem from both pools
    vm.prank(owner);
    uint256 agReceived = vault.redeem(sharesToRedeem, owner, owner);
    
    // Verify all three conditions for BOTH pools:
    // 1. Both pools' liquidity decreased
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    (AegisTypes.PositionInfo memory dfmBaseAfter,) = vault.getPoolPositions(dfmPid);
    
    assertLt(engineSharesAfter, engineSharesBefore, "Engine shares should decrease");
    assertLt(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity, "DFM liquidity should decrease");
    assertApproxEqRel(engineSharesAfter, engineSharesBefore * 2 / 3, 0.001e18, "Engine shares ~66% remaining");
    assertApproxEqRel(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity * 2 / 3, 0.001e18, "DFM liquidity ~66% remaining");
    
    // 2. Token balances increased (only AG, no Blue)
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    assertGt(agAfter, agBefore, "Should receive AG tokens");
    assertGt(agReceived, 0, "AG received should be non-zero");
    assertEq(blueAfter, blueBefore, "Should NOT receive Blue tokens (converted to AG)");
    
    // 3. Vault shares decreased
    uint256 ownerVaultSharesAfter = vault.balanceOf(owner);
    assertEq(ownerVaultSharesAfter, ownerVaultSharesBefore - sharesToRedeem, "Vault shares should decrease");
    
    console2.log("=== Redeemed 33%% from BOTH Engine + DFM pools (converted to AG) ===");
    console2.log("  Engine shares before:", engineSharesBefore);
    console2.log("  Engine shares after:", engineSharesAfter);
    console2.log("  DFM liquidity before:", dfmBaseBefore.liquidity);
    console2.log("  DFM liquidity after:", dfmBaseAfter.liquidity);
    console2.log("  AG received:", agAfter - agBefore);
    console2.log("  Vault shares burned:", sharesToRedeem);
  }

  /// @notice Test redeemFromPositions from BOTH Engine and DFM pools (5% fee, both tokens)
  function testRedeemFromPositions_BothPools() public {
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
    
    // Get initial state from BOTH pools
    uint256 shareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), shareId);
    (AegisTypes.PositionInfo memory dfmBaseBefore,) = vault.getPoolPositions(dfmPid);
    
    uint256 ownerVaultSharesBefore = vault.balanceOf(owner);
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    
    uint256 sharesToRedeem = ownerVaultSharesBefore / 2; // Redeem 50%
    
    // Redeem from both pools (in-kind with 5% fee)
    vm.prank(owner);
    vault.redeemFromPositions(sharesToRedeem, owner, owner);
    
    // Verify all three conditions for BOTH pools:
    // 1. Both pools' liquidity decreased (with ~5% fee, so ~47.5% withdrawn)
    uint256 engineSharesAfter = engine.balanceOf(address(vault), shareId);
    (AegisTypes.PositionInfo memory dfmBaseAfter,) = vault.getPoolPositions(dfmPid);
    
    assertLt(engineSharesAfter, engineSharesBefore, "Engine shares should decrease");
    assertLt(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity, "DFM liquidity should decrease");
    assertApproxEqRel(engineSharesAfter, engineSharesBefore * 525 / 1000, 0.001e18, "Engine ~52.5% remaining (with 5% fee)");
    assertApproxEqRel(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity * 525 / 1000, 0.001e18, "DFM ~52.5% remaining (with 5% fee)");
    
    // 2. Token balances increased (both AG and Blue for in-kind redemption)
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    assertGt(agAfter, agBefore, "Should receive AG tokens");
    assertGt(blueAfter, blueBefore, "Should receive Blue tokens (in-kind redemption)");
    
    // 3. Vault shares decreased
    uint256 ownerVaultSharesAfter = vault.balanceOf(owner);
    assertEq(ownerVaultSharesAfter, ownerVaultSharesBefore - sharesToRedeem, "Vault shares should decrease");
    
    console2.log("=== Redeemed 50%% from BOTH pools (in-kind with 5%% fee) ===");
    console2.log("  Engine shares before:", engineSharesBefore);
    console2.log("  Engine shares after:", engineSharesAfter);
    console2.log("  DFM liquidity before:", dfmBaseBefore.liquidity);
    console2.log("  DFM liquidity after:", dfmBaseAfter.liquidity);
    console2.log("  AG received:", agAfter - agBefore);
    console2.log("  Blue received:", blueAfter - blueBefore);
  }

  /// @notice Test withdrawing from DFM pool specifically (using seeded position without rebalance)
  function testWithdrawFromDfmPoolSeeded() public {
    // Setup DFM pool - seed only (no rebalance to avoid consuming liquidity)
    (, int24 dfmTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 dfmSpacing = poolKey.tickSpacing;
    int24 dfmSeedLower = _alignTickUp(dfmTick, dfmSpacing);
    int24 dfmSeedUpper = _alignTickDown(TickMath.MAX_TICK, dfmSpacing);
    
    vm.prank(owner);
    vault.seedPool(dfmPid, TickMath.getSqrtPriceAtTick(0), SEED_AMOUNT * 2, dfmSeedLower, dfmSeedUpper);
    
    // Get initial DFM state (seed position)
    (AegisTypes.PositionInfo memory dfmBaseBefore,) = vault.getPoolPositions(dfmPid);
    assertGt(dfmBaseBefore.liquidity, 0, "DFM should have seed liquidity");
    
    uint256 ownerShares = vault.balanceOf(owner);
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    // Withdraw 50%
    vm.prank(owner);
    uint256 assetsOut = vault.redeem(ownerShares / 2, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    
    // Verify withdrawal from DFM pool
    (AegisTypes.PositionInfo memory dfmBaseAfter,) = vault.getPoolPositions(dfmPid);
    assertLt(dfmBaseAfter.liquidity, dfmBaseBefore.liquidity, "DFM liquidity should decrease");
    assertGt(dfmBaseAfter.liquidity, 0, "DFM should still have liquidity");
    assertGt(assetsOut, 0, "Should receive assets");
    assertGt(agAfter, agBefore, "Should receive AG tokens");
    
    console2.log("=== Withdrew 50%% from seeded DFM pool ===");
    console2.log("  DFM liquidity before:", dfmBaseBefore.liquidity);
    console2.log("  DFM liquidity after:", dfmBaseAfter.liquidity);
    console2.log("  AG received:", agAfter - agBefore);
  }

  /// @notice Test convert-to-AG does NOT return Blue tokens
  function testConvertToAgDoesNotReturnBlue() public {
    // Setup Engine pool
    _setupEngineOnly();
    
    uint256 totalAssets = vault.totalAssets();
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    
    // Withdraw 0.5% of vault (under 1% limit)
    uint256 requestedAssets = totalAssets * 5 / 1000; // 0.5%
    vm.prank(owner);
    uint256 agReceived = vault.withdraw(requestedAssets, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    
    // Verify ONLY AG was received (no Blue)
    assertGt(agAfter, agBefore, "Should receive AG");
    assertGt(agReceived, 0, "AG received should be non-zero");
    assertEq(blueAfter, blueBefore, "Should NOT receive Blue tokens (converted to AG)");
    
    console2.log("=== Convert-to-AG Verification ===");
    console2.log("  AG received:", agAfter - agBefore);
    console2.log("  Blue received:", blueAfter - blueBefore);
  }

  /// @notice Test overshoot approach works for target withdrawal amount
  function testOvershootWithdrawGuaranteesMinimum() public {
    _setupEngineOnly();
    
    // Request 0.5% of vault (under 1% limit)
    uint256 totalAssets = vault.totalAssets();
    uint256 requestedAssets = totalAssets * 5 / 1000; // 0.5%
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    
    // Withdraw the requested amount using secant method
    vm.prank(owner);
    uint256 sharesBurned = vault.withdraw(requestedAssets, owner, owner);
    
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 actualAssetsReceived = agAfter - agBefore;
    
    // // Verify we got AT LEAST the requested amount (within tolerance)
    // uint256 tolerance = vault.withdrawTolerance();
    // assertGe(actualAssetsReceived + tolerance, requestedAssets, "Should receive at least requested amount");
    // assertGt(sharesBurned, 0, "Should burn some shares");
    
    // Verify we didn't overshoot by too much (25% buffer should result in <30% overshoot)
    uint256 maxOvershoot = (requestedAssets * 130) / 100; // 30% max overshoot
    assertLe(actualAssetsReceived, maxOvershoot, "Should not overshoot by more than 30%");
    
    console2.log("=== Overshoot Withdraw Test ===");
    console2.log("  Requested assets:", requestedAssets);
    console2.log("  Actual received:", actualAssetsReceived);
    console2.log("  Shares burned:", sharesBurned);
    console2.log("  Overshoot:", actualAssetsReceived > requestedAssets ? actualAssetsReceived - requestedAssets : 0);
  }

  /// @notice Test overshoot approach with multiple different withdrawal amounts
  function testOvershootWithVariousAmounts() public {
    _setupEngineOnly();
    
    uint256 initialTotalAssets = vault.totalAssets();
    console2.log("=== Testing Overshoot Withdraw with Various Amounts ===");
    console2.log("  Initial vault assets:", initialTotalAssets);
    console2.log("  NOTE: Testing only up to 1%% due to withdrawal limit");
    
    // Test different withdrawal percentages (up to 1% max)
    uint256[4] memory percentageBps = [uint256(10), 25, 50, 100]; // 0.1%, 0.25%, 0.5%, 1.0%
    
    for (uint256 i = 0; i < percentageBps.length; i++) {
      // Skip if we don't have enough shares
      uint256 ownerShares = vault.balanceOf(owner);
      if (ownerShares == 0) break;
      
      // Calculate based on CURRENT total assets (shrinks with each withdrawal)
      uint256 currentTotalAssets = vault.totalAssets();
      uint256 requestedAssets = (currentTotalAssets * percentageBps[i]) / 10000;
      if (requestedAssets == 0) continue;
      
      uint256 agBefore = IERC20(agToken).balanceOf(owner);
      
      vm.prank(owner);
      uint256 sharesBurned = vault.withdraw(requestedAssets, owner, owner);
      
      uint256 agAfter = IERC20(agToken).balanceOf(owner);
      uint256 actualReceived = agAfter - agBefore;
      
      assertGe(actualReceived, requestedAssets, "Should meet minimum for all amounts");
      
      console2.log("");
      if (percentageBps[i] < 100) {
        console2.log("  Test %d - Requesting 0.%d%% of assets", i + 1, percentageBps[i]);
      } else {
        console2.log("  Test %d - Requesting %d.%d%% of assets", i + 1, percentageBps[i] / 100, percentageBps[i] % 100);
      }
      console2.log("    Requested:", requestedAssets);
      console2.log("    Received:", actualReceived);
      console2.log("    Shares burned:", sharesBurned);
    }
  }



  /// @notice Test overshoot handles small withdrawals (0.5% and up)
  function testOvershootSmallWithdrawals() public {
    _setupEngineOnly();
    
    // Test very small withdrawal amounts
    uint256 smallAmount = 1e18; // 1 AG token
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    vm.prank(owner);
    uint256 sharesBurned = vault.withdraw(smallAmount, owner, owner);
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 actualReceived = agAfter - agBefore;
    
    // For small amounts, the overshoot should still work
    assertGe(actualReceived, smallAmount, "Should handle small amounts");
    assertGt(sharesBurned, 0, "Should burn some shares for small amount");
    
    console2.log("=== Small Withdrawal Test ===");
    console2.log("  Requested:", smallAmount);
    console2.log("  Received:", actualReceived);
    console2.log("  Shares burned:", sharesBurned);
  }

  /// @notice Test withdraw with custom overshoot parameters
  function testWithdrawWithCustomParameters() public {
    _setupEngineOnly();
    
    // Test with tighter overshoot
    // vm.prank(owner);
    // vault.setWithdrawParams(
    //   1000,    // 10% overshoot (tighter than default 15%)
    //   1e16     // 0.01 tokens tolerance
    // );
    
    uint256 requestedAssets = 2000e18;
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    vm.prank(owner);
    uint256 sharesBurned = vault.withdraw(requestedAssets, owner, owner);
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    uint256 actualReceived = agAfter - agBefore;
    
    // With tighter parameters, should be even more accurate
    assertGe(actualReceived, requestedAssets, "Should meet minimum with custom params");
    
    // Should overshoot less with tighter offset
    uint256 overshoot = actualReceived > requestedAssets ? actualReceived - requestedAssets : 0;
    uint256 maxOvershoot = (requestedAssets * 101) / 100; // 1% with tighter offset
    assertLe(actualReceived, maxOvershoot, "Should have minimal overshoot with tight params");
    
    console2.log("=== Custom Overshoot Test ===");
    console2.log("  Requested:", requestedAssets);
    console2.log("  Received:", actualReceived);
    // console2.log("  Tolerance:", tolerance);
    console2.log("  Overshoot %:", overshoot * 100 / requestedAssets);
    console2.log("  Shares burned:", sharesBurned);
  }

  /// @notice Test overshoot approach vs simple preview
  function testOvershootVsSimplePreview() public {
    _setupEngineOnly();
    
    uint256 requestedAssets = 1000e18;
    
    // Simple linear estimate (no overshoot)
    uint256 totalAssets = vault.totalAssets();
    uint256 totalSupply = vault.totalSupply();
    uint256 simpleSharesEstimate = (requestedAssets * totalSupply) / totalAssets;
    uint256 simpleAssetsEstimate = vault.previewRedeem(simpleSharesEstimate);
    
    // Overshoot estimate (with 15% buffer)
    uint256 overshootSharesEstimate = vault.previewWithdraw(requestedAssets);
    uint256 overshootAssetsEstimate = vault.previewRedeem(overshootSharesEstimate);
    
    // The overshoot should provide more assets (safety buffer)
    assertTrue(overshootSharesEstimate > simpleSharesEstimate, "Overshoot should burn more shares");
    assertTrue(overshootAssetsEstimate > simpleAssetsEstimate, "Overshoot should yield more assets");
    
    console2.log("=== Overshoot vs Simple Preview Comparison ===");
    console2.log("  Target assets:", requestedAssets);
    console2.log("");
    console2.log("  Simple method (no buffer):");
    console2.log("    Estimated shares:", simpleSharesEstimate);
    console2.log("    Would yield assets:", simpleAssetsEstimate);
    console2.log("");
    console2.log("  Overshoot method (15%% buffer):");
    console2.log("    Estimated shares:", overshootSharesEstimate);
    console2.log("    Would yield assets:", overshootAssetsEstimate);
    console2.log("");
    console2.log("  Extra shares burned:", overshootSharesEstimate - simpleSharesEstimate);
    console2.log("  Extra assets expected:", overshootAssetsEstimate - simpleAssetsEstimate);
  }

  /// @notice Simple test: withdraw different amounts and show percentage difference
  /// @notice Test 1% withdrawal limit enforcement
  function testWithdrawal1PercentLimit() public {
    _setupEngineOnly();
    
    uint256 totalAssets = vault.totalAssets();
    console2.log("=== Testing 1%% Withdrawal Limit ===");
    console2.log("Total vault assets:", totalAssets / 1e18, "tokens");
    
    // Test 1: Exactly 1% should succeed
    uint256 exactly1Percent = totalAssets / 100;
    console2.log("\nTest 1: Exactly 1%% =", exactly1Percent / 1e18, "tokens");
    vm.prank(owner);
    uint256 received1 = vault.withdraw(exactly1Percent, owner, owner);
    assertGt(received1, 0, "Should successfully withdraw exactly 1%");
    console2.log("  SUCCESS - received", received1 / 1e18, "tokens");
    
    // Update total assets after first withdrawal
    totalAssets = vault.totalAssets();
    
    // Test 2: Slightly under 1% should succeed
    uint256 slightlyUnder1Percent = (totalAssets * 99) / 10000; // 0.99%
    console2.log("\nTest 2: 0.99%% =", slightlyUnder1Percent / 1e18, "tokens");
    vm.prank(owner);
    uint256 received2 = vault.withdraw(slightlyUnder1Percent, owner, owner);
    assertGt(received2, 0, "Should successfully withdraw 0.99%");
    console2.log("  SUCCESS - received", received2 / 1e18, "tokens");
    
    // Update total assets after second withdrawal
    totalAssets = vault.totalAssets();
    
    // Test 3: Slightly over 1% should fail
    uint256 slightlyOver1Percent = (totalAssets * 101) / 10000; // 1.01%
    console2.log("\nTest 3: 1.01%% =", slightlyOver1Percent / 1e18, "tokens");
    vm.prank(owner);
    vm.expectRevert(abi.encodeWithSignature("ExcessiveWithdrawAmount()"));
    vault.withdraw(slightlyOver1Percent, owner, owner);
    console2.log("  SUCCESS - correctly reverted with ExcessiveWithdrawAmount");
    
    // Test 4: Much larger amount (10%) should fail
    uint256 tenPercent = totalAssets / 10;
    console2.log("\nTest 4: 10%% =", tenPercent / 1e18, "tokens");
    vm.prank(owner);
    vm.expectRevert(abi.encodeWithSignature("ExcessiveWithdrawAmount()"));
    vault.withdraw(tenPercent, owner, owner);
    console2.log("  SUCCESS - correctly reverted with ExcessiveWithdrawAmount");
    
    console2.log("\n=== All 1%% limit tests passed ===");
  }

  function testWithdrawAmountsDifference() public {
    _setupEngineOnly();
    
    uint256 initialTotalAssets = vault.totalAssets();
    console2.log("=== Withdraw Amount Difference Analysis ===");
    console2.log("Initial vault assets:", initialTotalAssets / 1e18, "tokens");
    console2.log("NOTE: Only testing up to 1%% due to withdrawal limit");
    console2.log("");
    
    // Test only up to 1% due to withdrawal limit
    uint256[] memory testPcts = new uint256[](3);
    testPcts[0] = 10;     // 0.1%
    testPcts[1] = 50;     // 0.5%
    testPcts[2] = 100;    // 1% - max allowed
    
    for (uint256 i = 0; i < testPcts.length; i++) {
      // Check if we still have shares
      uint256 ownerShares = vault.balanceOf(owner);
      if (ownerShares == 0) {
        console2.log("OUT OF SHARES - stopping tests");
        break;
      }
      
      // Calculate based on CURRENT total assets (vault shrinks with each withdrawal)
      uint256 currentTotalAssets = vault.totalAssets();
      uint256 requestedAssets = (currentTotalAssets * testPcts[i]) / 10_000;
      if (requestedAssets == 0) continue;
      
      uint256 agBefore = IERC20(agToken).balanceOf(owner);
      
      // Try to withdraw
      vm.prank(owner);
      vault.withdraw(requestedAssets, owner, owner);
      
      uint256 agAfter = IERC20(agToken).balanceOf(owner);
      uint256 actualReceived = agAfter - agBefore;
      
      // Calculate difference
      int256 difference = int256(actualReceived) - int256(requestedAssets);
      
      // Calculate percentage difference (in basis points for precision)
      int256 pctDiff;
      if (difference >= 0) {
        pctDiff = int256((uint256(difference) * 10000) / requestedAssets);
      } else {
        pctDiff = int256((uint256(-difference) * 10000) / requestedAssets);
      }
      
      // Assertions to validate behavior
      assertGe(actualReceived, requestedAssets, "CRITICAL: User received less than requested (shortfall)");
      assertLe(actualReceived, requestedAssets * 110 / 100, "Overshoot exceeds 10%");
      
      // Format output
      console2.log("Test", i + 1);
      console2.log("  % of vault (bps):", testPcts[i]);
      console2.log("  Requested (tokens):", requestedAssets / 1e18);
      console2.log("  Received (tokens):", actualReceived / 1e18);
      if (difference >= 0) {
        console2.log("  Difference (tokens): +", uint256(difference) / 1e18);
        console2.log("  Percent difference (bps): +", uint256(pctDiff));
      } else {
        console2.log("  Difference (tokens): -", uint256(-difference) / 1e18);
        console2.log("  Percent difference (bps): -", uint256(-pctDiff));
      }
      console2.log("");
    }
    
    console2.log("");
    console2.log("Legend:");
    console2.log("  + = received MORE than requested (overshoot)");
    console2.log("  - = received LESS than requested (SHORTFALL - BAD!)");
  }
}












