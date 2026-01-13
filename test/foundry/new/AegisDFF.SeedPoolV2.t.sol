// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC721 } from "forge-std/interfaces/IERC721.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { PositionInfoLibrary, PositionInfo } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import { PositionConfig } from "v4-periphery/test/shared/PositionConfig.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { AegisDFFDependencies } from "../../../contracts/AegisDFFDependencies.sol";
import { IUniversalRouter } from "../../../contracts/interfaces/external/IUniversalRouter.sol";
import { IAegisErrors } from "../../../contracts/interfaces/IAegisErrors.sol";
import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";
import { AegisDFFPositionLib } from "../../../contracts/libraries/AegisDFFPositionLib.sol";
import { DFFTestHelper } from "../helpers/DFFTestHelper.sol";

import { Spot } from "aegis-dfm/Spot.sol";
import { console2 } from "forge-std/console2.sol";

/// @title AegisDFF SeedPool V2 Test
/// @notice Tests the new seedPool() function that uses PositionManager NFTs
contract AegisDFFSeedPoolV2Test is Base_Test {
  using SafeERC20 for IERC20;
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  AegisDFF internal vault;
  AegisDFFDependencies internal deps;
  Spot internal spotHook;

  PoolKey internal dfmKey;
  PoolId internal dfmPid;

  address internal agToken;
  address internal blueToken;
  address internal vaultOwner;

  uint256 internal constant SEED_AMOUNT = 1e24; // 1M AG tokens

  function setUp() public virtual override {
    super.setUp();

    vaultOwner = makeAddr("vaultOwner");
    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);

    // Deploy mock router and hook for deps
    IUniversalRouter mockUniversalRouter = IUniversalRouter(makeAddr("mockUniversalRouter"));
    address mockHook = makeAddr("mockHook");

    // Deploy vault with dependencies
    (vault, deps) = DFFTestHelper.deployVault(
      vm, agToken, address(manager), address(lpm), address(permit2), address(mockUniversalRouter), mockHook, vaultOwner
    );

    // Use the pool already configured by Base_Test
    spotHook = spot;
    dfmKey = poolKey;
    dfmPid = dfmKey.toId();

    // Register hook and add pool to vault
    vm.startPrank(vaultOwner);
    vault.setV1Hook(IHooks(address(spotHook)), true);
    vault.addPool(dfmKey);
    vm.stopPrank();

    // Fund vault with AG tokens
    deal(agToken, address(vault), 10e24);

    // Setup Permit2 approvals for vault
    vm.startPrank(vaultOwner);
    vault.approveToken(agToken);
    vault.approveToken(blueToken);
    vm.stopPrank();

    // Warp time forward to allow TWAP oracle to accumulate observations
    // Vault requires 60 second TWAP for redemptions, so we warp 5 minutes to be safe
    vm.warp(block.timestamp + 5 minutes);

    console2.log("\n=== Setup Complete ===");
    console2.log("Vault:", address(vault));
    console2.log("AG Token:", agToken);
    console2.log("Blue Token:", blueToken);
    console2.log("Pool ID:", uint256(PoolId.unwrap(dfmPid)));
    console2.log("Tick Spacing:", dfmKey.tickSpacing);
  }

  /// @notice Test seeding with AG as token0 (position above price)
  function test_seedPool_AGisToken0() public {
    console2.log("\n=== Test: Seed Pool (AG is Token0) ===");

    // Get initial state
    (uint160 sqrtPriceX96Before, int24 tickBefore,,) = StateLibrary.getSlot0(manager, dfmPid);
    console2.log("Initial tick:", tickBefore);
    console2.log("Initial sqrtPrice:", sqrtPriceX96Before);

    uint256 vaultBalanceBefore = IERC20(agToken).balanceOf(address(vault));
    console2.log("Vault AG balance before:", vaultBalanceBefore);

    // Seed the pool
    vm.prank(vaultOwner);
    uint256 tokenId = vault.seedPool(dfmPid, SEED_AMOUNT);

    console2.log("\n--- After Seeding ---");
    console2.log("Minted NFT tokenId:", tokenId);

    // Verify NFT was minted to vault
    assertEq(IERC721(address(lpm)).ownerOf(tokenId), address(vault), "Vault should own the NFT");

    // Get position info from PositionManager
    (PoolKey memory nftPoolKey, PositionInfo posInfo) = lpm.getPoolAndPositionInfo(tokenId);
    int24 tickLower = posInfo.tickLower();
    int24 tickUpper = posInfo.tickUpper();
    uint128 liquidity = lpm.getPositionLiquidity(tokenId);

    console2.log("Position tickLower:", tickLower);
    console2.log("Position tickUpper:", tickUpper);
    console2.log("Position liquidity:", liquidity);

    // Verify position is stored in vault
    (uint256 baseId, uint256 limitId) = vault.getPoolPositions(dfmPid);

    assertEq(baseId, 0, "Base position should be empty");
    assertEq(limitId, tokenId, "Limit position should store the NFT tokenId");

    // Verify position is above current price (AG is token0)
    int24 alignedTick = (tickBefore / dfmKey.tickSpacing) * dfmKey.tickSpacing;
    int24 expectedLower = alignedTick + dfmKey.tickSpacing;
    int24 expectedUpper = TickMath.MAX_TICK - (TickMath.MAX_TICK % dfmKey.tickSpacing);

    console2.log("Expected tickLower:", expectedLower);
    console2.log("Expected tickUpper:", expectedUpper);

    assertEq(tickLower, expectedLower, "Tick lower should be 1 spacing above aligned tick");
    assertEq(tickUpper, expectedUpper, "Tick upper should be at MAX_TICK");
    assertGt(liquidity, 0, "Should have non-zero liquidity");

    // Verify pool key matches
    assertEq(Currency.unwrap(nftPoolKey.currency0), Currency.unwrap(dfmKey.currency0), "Currency0 should match");
    assertEq(Currency.unwrap(nftPoolKey.currency1), Currency.unwrap(dfmKey.currency1), "Currency1 should match");

    // Verify AG was spent
    uint256 vaultBalanceAfter = IERC20(agToken).balanceOf(address(vault));
    console2.log("Vault AG balance after:", vaultBalanceAfter);
    assertLt(vaultBalanceAfter, vaultBalanceBefore, "AG should have been spent");

    console2.log("\n[PASS] Test passed: Position created above price");
  }

  /// @notice Test that seeding fails if pool already has positions
  function test_seedPool_revertsIfAlreadySeeded() public {
    console2.log("\n=== Test: Cannot Seed Twice ===");

    // Seed once
    vm.prank(vaultOwner);
    vault.seedPool(dfmPid, SEED_AMOUNT);

    // Try to seed again
    vm.prank(vaultOwner);
    vm.expectRevert(IAegisErrors.ActivePositions.selector);
    vault.seedPool(dfmPid, SEED_AMOUNT);

    console2.log("[PASS] Test passed: Correctly rejects duplicate seeding");
  }

  /// @notice Test that adding an uninitialized pool fails
  function test_seedPool_revertsIfPoolNotInitialized() public {
    console2.log("\n=== Test: Cannot Add Uninitialized Pool ===");

    // Create uninitialized pool
    PoolKey memory uninitKey = PoolKey({
      currency0: currency0,
      currency1: Currency.wrap(address(new MockERC20("Test", "TST", 18))),
      fee: 3000,
      tickSpacing: 60,
      hooks: spotHook
    });

    // Try to add uninitialized pool - should revert with PoolNotInitialized
    vm.prank(vaultOwner);
    vm.expectRevert(abi.encodeWithSignature("PoolNotInitialized()"));
    vault.addPool(uninitKey);

    console2.log("[PASS] Test passed: Correctly rejects uninitialized pool");
  }

  /// @notice Test that tick calculation is correct at tick spacing boundary
  function test_seedPool_tickCalculationAtBoundary() public {
    console2.log("\n=== Test: Tick Calculation at Spacing Boundary ===");

    // Move price to exactly a tick spacing boundary
    // Current tick should be exactly divisible by tickSpacing
    int24 targetTick = 0; // Perfectly aligned
    uint160 targetSqrtPrice = TickMath.getSqrtPriceAtTick(targetTick);

    // Create new pool at boundary, ordering currencies to avoid PoolId revert
    Currency boundaryToken = Currency.wrap(address(new MockERC20("Test2", "TST2", 18)));
    bool agIsCurrency0 = uint160(agToken) < uint160(Currency.unwrap(boundaryToken));
    PoolKey memory boundaryKey = PoolKey({
      currency0: agIsCurrency0 ? currency0 : boundaryToken,
      currency1: agIsCurrency0 ? boundaryToken : currency0,
      fee: dfmKey.fee,
      tickSpacing: 60,
      hooks: spotHook
    });
    PoolId boundaryPid = boundaryKey.toId();

    manager.initialize(boundaryKey, targetSqrtPrice);

    vm.prank(vaultOwner);
    vault.addPool(boundaryKey);

    // Fund with the non-AG token (for completeness in this test context)
    Currency agCurrency = Currency.wrap(agToken);
    Currency otherCurrency = boundaryKey.currency0 == agCurrency ? boundaryKey.currency1 : boundaryKey.currency0;
    deal(Currency.unwrap(otherCurrency), address(this), 10e24);

    // Warp time forward to accumulate TWAP observations for new pool
    vm.warp(block.timestamp + 5 minutes);

    // Seed and capture vault balance before/after to ensure AG is spent
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 otherTokenBefore = IERC20(Currency.unwrap(otherCurrency)).balanceOf(address(vault));

    vm.prank(vaultOwner);
    uint256 tokenId = vault.seedPool(boundaryPid, SEED_AMOUNT);

    // Get position
    (, PositionInfo posInfo) = lpm.getPoolAndPositionInfo(tokenId);
    uint128 liquidity = lpm.getPositionLiquidity(tokenId);
    int24 tickLower = posInfo.tickLower();
    int24 tickUpper = posInfo.tickUpper();

    console2.log("Boundary tick:", targetTick);
    console2.log("Position tickLower:", tickLower);
    console2.log("Position tickUpper:", tickUpper);
    console2.log("Boundary position liquidity:", liquidity);

    // Strict checks: vault owns NFT, stored in limit slot, liquidity > 0, AG spent
    assertEq(IERC721(address(lpm)).ownerOf(tokenId), address(vault), "Vault should own boundary NFT");
    (uint256 baseIdAfter, uint256 limitIdAfter) = vault.getPoolPositions(boundaryPid);
    assertEq(baseIdAfter, 0, "Boundary base slot should remain empty");
    assertEq(limitIdAfter, tokenId, "Boundary limit slot should store tokenId");
    assertGt(liquidity, 0, "Boundary position must have liquidity");

    uint256 vaultAgAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 otherTokenAfter = IERC20(Currency.unwrap(otherCurrency)).balanceOf(address(vault));

    assertEq(otherTokenAfter, otherTokenBefore, "Boundary seed should not consume non-AG tokens");

    uint256 agSpent = vaultAgBefore - vaultAgAfter;
    uint256 tolerance = 1;
    assertTrue(
      agSpent + tolerance >= SEED_AMOUNT && agSpent <= SEED_AMOUNT,
      "Boundary seed should spend the entire AG seed amount (within rounding tolerance)"
    );

    bool agIsToken0 = boundaryKey.currency0 == agCurrency;
    (int24 fullRangeLower, int24 fullRangeUpper) = AegisDFFPositionLib.getFullRangeTicks(boundaryKey.tickSpacing);
    int24 alignedTick = AegisDFFPositionLib.alignTickToSpacing(targetTick, boundaryKey.tickSpacing, agIsToken0);

    int24 expectedLower;
    int24 expectedUpper;

    if (agIsToken0) {
      expectedLower = alignedTick + boundaryKey.tickSpacing;
      expectedUpper = fullRangeUpper;
      assertGt(tickLower, targetTick, "Position should be above current tick");
    } else {
      expectedLower = fullRangeLower;
      expectedUpper = alignedTick;
      assertLe(tickUpper, targetTick, "Position should be at or below current tick");
    }

    assertEq(tickLower, expectedLower, "Tick lower should be 1 spacing away on the AG side");
    assertEq(tickUpper, expectedUpper, "Tick upper should extend to the AG side limit");

    console2.log("[PASS] Test passed: Correct tick calculation at boundary");
  }

  /// @notice Test position can be queried via PositionManager
  function test_seedPoolAmountsAndPositions() public {
    console2.log("\n=== Test: Position is Queryable ===");

    // Capture vault balances to ensure seeding spends funds
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 otherTokenBefore = IERC20(Currency.unwrap(dfmKey.currency1)).balanceOf(address(vault));

    vm.prank(vaultOwner);
    uint256 tokenId = vault.seedPool(dfmPid, SEED_AMOUNT);

    // Query directly from PositionManager
    uint128 liquidity = lpm.getPositionLiquidity(tokenId);
    (PoolKey memory poolKey, PositionInfo posInfo) = lpm.getPoolAndPositionInfo(tokenId);

    assertGt(liquidity, 0, "Should have liquidity");
    assertEq(Currency.unwrap(poolKey.currency0), Currency.unwrap(dfmKey.currency0), "Pool key should match");

    int24 tickLower = posInfo.tickLower();
    int24 tickUpper = posInfo.tickUpper();
    console2.log("Queried liquidity:", liquidity);
    console2.log("Queried tickLower:", tickLower);
    console2.log("Queried tickUpper:", tickUpper);

    // Confirm ticks match AG-sided range (closest AG tick to infinity)
    (, int24 currentTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 alignedTick = (currentTick / dfmKey.tickSpacing) * dfmKey.tickSpacing;
    (, int24 fullRangeUpper) = AegisDFFPositionLib.getFullRangeTicks(dfmKey.tickSpacing);
    int24 expectedLower = alignedTick + dfmKey.tickSpacing;
    assertEq(tickLower, expectedLower, "Tick lower should be nearest AG-side spacing above current tick");
    assertEq(tickUpper, fullRangeUpper, "Tick upper should extend to infinity on AG side");

    // Additional strict assertions: vault owns NFT, stored in limit slot, AG spent
    assertEq(IERC721(address(lpm)).ownerOf(tokenId), address(vault), "Vault should own seeded NFT");
    (uint256 baseIdAfter, uint256 limitIdAfter) = vault.getPoolPositions(dfmPid);
    assertEq(baseIdAfter, 0, "Base position should remain empty");
    assertEq(limitIdAfter, tokenId, "Limit position should store seeded NFT");

    uint256 vaultAgAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 otherTokenAfter = IERC20(Currency.unwrap(dfmKey.currency1)).balanceOf(address(vault));

    assertEq(otherTokenAfter, otherTokenBefore, "Seed should not consume the non-AG token");

    uint256 agSpent = vaultAgBefore - vaultAgAfter;
    uint256 tolerance = 1;
    assertTrue(
      agSpent + tolerance >= SEED_AMOUNT && agSpent <= SEED_AMOUNT,
      "Vault should spend the entire AG seed amount (within rounding tolerance)"
    );

    console2.log("[PASS] Test passed: Position is properly queryable");
  }

  function test_seedPoolFromPosition_transfersNFTIntoVault() public {
    // Ensure pool starts without stored positions
    (uint256 baseIdBefore, uint256 limitIdBefore) = vault.getPoolPositions(dfmPid);
    assertEq(baseIdBefore, 0, "Base position should be empty before seeding");
    assertEq(limitIdBefore, 0, "Limit position should be empty before seeding");

    // Fund vaultOwner with tokens and approvals for PositionManager
    deal(agToken, vaultOwner, 5e24);
    deal(blueToken, vaultOwner, 5e24);
    approvePosmFor(vaultOwner);

    int24 tickLower = TickMath.minUsableTick(dfmKey.tickSpacing);
    int24 tickUpper = TickMath.maxUsableTick(dfmKey.tickSpacing);

    uint256 tokenId = lpm.nextTokenId();

    // Mint a full-range position to vaultOwner that we will transfer into the vault
    // Note: The mint helper from Base_Test uses block.timestamp + 1 as deadline,
    // so we need to ensure we're not too far in the future
    vm.warp(1); // Reset to early timestamp for mint deadline

    vm.startPrank(vaultOwner);
    mint(PositionConfig({ poolKey: dfmKey, tickLower: tickLower, tickUpper: tickUpper }), 1e12, vaultOwner, bytes(""));
    vm.stopPrank();

    // Warp back forward to allow TWAP to work
    vm.warp(block.timestamp + 5 minutes);

    uint128 liquidityMinted = lpm.getPositionLiquidity(tokenId);
    assertGt(liquidityMinted, 0, "Seed NFT should have liquidity");

    // Approve the vault to pull the NFT and seed from the existing position
    vm.prank(vaultOwner);
    IERC721(address(lpm)).approve(address(vault), tokenId);

    vm.prank(vaultOwner);
    vault.seedPoolFromPosition(dfmPid, tokenId);

    // Vault should now own the NFT and store it as the limit position
    assertEq(IERC721(address(lpm)).ownerOf(tokenId), address(vault), "Vault should own seeded NFT");

    (uint256 baseIdAfter, uint256 limitIdAfter) = vault.getPoolPositions(dfmPid);
    assertEq(baseIdAfter, 0, "Base position should remain empty");
    assertEq(limitIdAfter, tokenId, "Limit position should record seeded tokenId");
  }
}
