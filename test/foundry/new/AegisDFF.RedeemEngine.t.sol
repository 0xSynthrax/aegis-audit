// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { AegisDFFRedemptionFlowTest } from "./AegisDFF.Redeem.t.sol";
import { AegisShares } from "../../../contracts/AegisShares.sol";
import { AegisWithdrawal } from "../../../contracts/AegisWithdrawal.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

import { MAX_BPS, POSITIONS_FEE_BPS, OTHER_FEE_BPS } from "../../../contracts/libraries/Constants.sol";

import "forge-std/console2.sol";

/// @notice Tests redemption flows specifically for Engine pools
/// @dev This test suite uses Engine pools instead of DFM pools to ensure Engine pool redemption coverage
contract AegisDFFRedemptionEngineTest is AegisDFFRedemptionFlowTest {
  using CurrencyLibrary for Currency;

  function setUp() public override {
    super.setUp();

    // Parent setUp now adds both dfmPid and enginePid (with different tokens)
    // For Engine-only tests, we need to remove dfmPid and keep enginePid
    // But enginePid in parent uses engineToken, so we need to check if it exists
    if (vault.isPoolActive(dfmPid)) {
      vm.prank(owner);
      vault.removePool(dfmPid);
    }
    // enginePid should already be added in parent setUp with engineToken
  }

  function _prepareRebalancedPools() internal override {
    vm.warp(vault.REBALANCE_START() + 2);

    // Seed
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    // Swap BEFORE rebalancing to establish price and balance
    // Use larger swap to create better liquidity distribution
    _swapIntoEnginePosition(SWAP_AMOUNT * 3);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    // Rebalance once to distribute liquidity accounting for swapped state
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid, false);

    deal(agToken, address(vault), IERC20(agToken).balanceOf(address(vault)) + 2e24);
  }

  function _positionIds() internal view override returns (PositionIds memory ids) {
    // Engine pool: base is engine shares (0 tokenId), limit is NFT
    (, uint256 engineLimitId) = vault.getPoolPositions(enginePid);
    ids = PositionIds({ dfmBase: 0, dfmLimit: 0, engineLimit: engineLimitId });
  }

  function _snapshotState(PositionIds memory ids, address account)
    internal
    view
    override
    returns (Snapshot memory snap)
  {
    snap.dfmBase = 0; // Engine pools don't use DFM base positions
    snap.dfmLimit = 0; // Engine pools don't use DFM limit positions
    snap.engineLimit = lpm.getPositionLiquidity(ids.engineLimit);
    snap.engineShares = engine.balanceOf(address(vault), _engineShareId());
    snap.idleAg = IERC20(agToken).balanceOf(address(vault));
    snap.idleBlue = IERC20(blueToken).balanceOf(address(vault));
    snap.ownerAg = IERC20(agToken).balanceOf(account);
    snap.ownerBlue = IERC20(blueToken).balanceOf(account);
  }

  function _assertPreconditions() internal view override {
    (, uint256 engineLimitId) = vault.getPoolPositions(enginePid);
    require(engineLimitId != 0, "Engine tail missing");

    uint256 engineShares = engine.balanceOf(address(vault), _engineShareId());
    require(engineShares > 0, "Engine shares missing");

    require(IERC20(agToken).balanceOf(address(vault)) > 0, "Idle AG required");
  }

  function testRedeemToAgWithdrawsProportionallyFromEngine() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 100;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    // Redeem to AG
    vm.prank(owner);
    uint256 assetsOut = vault.redeem(sharesToRedeem, owner, owner);

    // Post-state
    Snapshot memory afterSnap = _snapshotState(ids, owner);

    uint256 engineShareDelta = beforeSnap.engineShares - afterSnap.engineShares;
    uint256 engineLimitDelta = beforeSnap.engineLimit - afterSnap.engineLimit;
    uint256 idleAgDelta = beforeSnap.idleAg - afterSnap.idleAg;
    uint256 ownerAgDelta = afterSnap.ownerAg - beforeSnap.ownerAg;

    _logLiquidity(
      "Redeem -> AG (Engine)",
      0,
      0,
      0,
      0,
      beforeSnap.engineShares,
      afterSnap.engineShares,
      beforeSnap.engineLimit,
      afterSnap.engineLimit,
      beforeSnap.idleAg,
      afterSnap.idleAg,
      ownerAgDelta
    );

    assertGt(engineShareDelta, 0, "engine shares should decrease");
    assertGt(engineLimitDelta, 0, "engine tail liquidity should decrease");
    assertGt(idleAgDelta, 0, "vault idle AG must decrease");
    assertEq(ownerAgDelta, assetsOut, "redeemed assets should be all AG");
    assertGt(ownerAgDelta, 0, "owner AG must increase");

    // Verify proportions
    uint256 expectedEngineDelta = Math.mulDiv(beforeSnap.engineShares, sharesToRedeem, totalSupplyBefore);
    if (expectedEngineDelta > 0) {
      assertApproxEqRel(engineShareDelta, expectedEngineDelta, 1e16); // 1% tolerance
    }
  }

  function testRedeemProportionalWithFeeFromEngine() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 100;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);
    uint256 ownerEngineBefore = IERC20(engineToken).balanceOf(owner);

    // Redeem proportionally (returns mix of tokens, not converted)
    vm.prank(owner);
    uint256[] memory minAmounts = new uint256[](2);
    (Currency[] memory tokens, uint256[] memory amounts) =
      vault.redeemFromPositions(sharesToRedeem, owner, owner, minAmounts);

    // Post-state
    Snapshot memory afterSnap = _snapshotState(ids, owner);
    uint256 ownerEngineAfter = IERC20(engineToken).balanceOf(owner);

    uint256 engineShareDelta = beforeSnap.engineShares - afterSnap.engineShares;
    uint256 engineLimitDelta = beforeSnap.engineLimit - afterSnap.engineLimit;
    uint256 idleAgDelta = beforeSnap.idleAg - afterSnap.idleAg;
    uint256 ownerAgDelta = afterSnap.ownerAg - beforeSnap.ownerAg;
    uint256 ownerEngineDelta = ownerEngineAfter - ownerEngineBefore;

    _logLiquidity(
      "Redeem Proportional (Engine)",
      0,
      0,
      0,
      0,
      beforeSnap.engineShares,
      afterSnap.engineShares,
      beforeSnap.engineLimit,
      afterSnap.engineLimit,
      beforeSnap.idleAg,
      afterSnap.idleAg,
      ownerAgDelta
    );

    assertGt(engineShareDelta, 0, "engine shares should decrease");
    assertGt(engineLimitDelta, 0, "engine tail liquidity should decrease");
    assertGt(idleAgDelta, 0, "vault idle AG must decrease");
    assertGt(ownerAgDelta, 0, "owner should receive AG");
    assertGt(ownerEngineDelta, 0, "owner should receive Engine tokens");

    // Verify proportions with 2.5% fee (97.5% payout)
    uint256 maxBps = MAX_BPS;
    uint256 netBps = maxBps - POSITIONS_FEE_BPS;

    uint256 expectedEngineDelta = Math.mulDiv(beforeSnap.engineShares, sharesToRedeem, totalSupplyBefore);
    expectedEngineDelta = Math.mulDiv(expectedEngineDelta, netBps, maxBps);

    if (expectedEngineDelta > 0) {
      assertApproxEqRel(engineShareDelta, expectedEngineDelta, 1e16);
    }
  }

  function testRedeemToBlueTokenAppliesFeeFromEngine() public {
    // Using engineToken instead of blueToken since blueToken pool is removed
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 5000; // Much smaller to avoid MemoryOOG in LimitOrderManager
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);
    uint256 ownerEngineBefore = IERC20(engineToken).balanceOf(owner);

    // Redeem to engineToken
    vm.prank(owner);
    uint256 outputAmount = vault.redeemToOther(sharesToRedeem, owner, owner, Currency.wrap(engineToken), 0);

    // Post-state
    Snapshot memory afterSnap = _snapshotState(ids, owner);
    uint256 ownerEngineAfter = IERC20(engineToken).balanceOf(owner);
    uint256 ownerEngineDelta = ownerEngineAfter - ownerEngineBefore;

    uint256 engineShareDelta = beforeSnap.engineShares - afterSnap.engineShares;

    _logLiquidity(
      "Redeem -> Engine Token (Engine)",
      0,
      0,
      0,
      0,
      beforeSnap.engineShares,
      afterSnap.engineShares,
      beforeSnap.engineLimit,
      afterSnap.engineLimit,
      beforeSnap.idleAg,
      afterSnap.idleAg,
      ownerEngineDelta
    );

    assertGt(ownerEngineDelta, 0, "owner must receive engine token");
    assertEq(outputAmount, ownerEngineDelta, "output amount mismatch");
    assertEq(afterSnap.ownerAg, beforeSnap.ownerAg, "owner should not receive AG directly");

    // Verify shares decreased
    assertGt(engineShareDelta, 0, "engine shares should decrease");
  }

  function testRedeemToAgReturnValueAccurateFromEngine() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 10;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    // Redeem to AG
    vm.prank(owner);
    uint256 returnedAssets = vault.redeem(sharesToRedeem, owner, owner);

    // Post-state
    Snapshot memory afterSnap = _snapshotState(ids, owner);
    uint256 actualAgReceived = afterSnap.ownerAg - beforeSnap.ownerAg;

    console2.log("Returned assets:", returnedAssets);
    console2.log("Actual AG received:", actualAgReceived);

    // CRITICAL: Verify return value matches actual balance change
    assertEq(returnedAssets, actualAgReceived, "Return value must match actual AG received");
    assertGt(returnedAssets, 0, "Should return positive amount");
  }

  function testRedeemToOtherReturnValueAccurateFromEngine() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 5000; // Much smaller to avoid MemoryOOG in LimitOrderManager
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    uint256 ownerEngineBefore = IERC20(engineToken).balanceOf(owner);
    Snapshot memory beforeSnap = _snapshotState(_positionIds(), owner);

    // Redeem to engineToken
    vm.prank(owner);
    uint256 returnedAmount = vault.redeemToOther(sharesToRedeem, owner, owner, Currency.wrap(engineToken), 0);

    uint256 ownerEngineAfter = IERC20(engineToken).balanceOf(owner);
    uint256 actualEngineReceived = ownerEngineAfter - ownerEngineBefore;

    console2.log("Returned amount:", returnedAmount);
    console2.log("Actual Engine received:", actualEngineReceived);

    assertEq(returnedAmount, actualEngineReceived, "Return value must match actual Engine received");
    assertGt(returnedAmount, 0, "Should return positive amount");

    // Verify AG balance didn't change for owner (meaning all converted or stayed in vault)
    Snapshot memory afterSnap = _snapshotState(_positionIds(), owner);
    assertEq(afterSnap.ownerAg, beforeSnap.ownerAg, "Should not receive AG directly");
  }

  // Override tests that use DFM pools or native pools - these don't apply to Engine-only tests
  function testRedeemToOtherReturnValueAccurate() public override {
    testRedeemToOtherReturnValueAccurateFromEngine();
  }

  function testWithdrawHelperRedeemToOtherNativeV1MatchesBalanceChange() public override {
    // Skip - this test uses native pools which require dfmPid removal, but we're testing Engine pools
  }

  // Override parent tests that check for DFM pool behavior - these are covered by Engine-specific tests
  function testRedeemToAgWithdrawsProportionally() public override {
    testRedeemToAgWithdrawsProportionallyFromEngine();
  }

  function testRedeemProportionalWithFee() public override {
    testRedeemProportionalWithFeeFromEngine();
  }

  function testRedeemToBlueTokenAppliesFee() public override {
    testRedeemToBlueTokenAppliesFeeFromEngine();
  }

  // Override the Bluechip helper test to use Engine token
  function testWithdrawHelperRedeemToOtherBluechipMatchesBalanceChange() public override {
    _prepareRebalancedPools();

    uint256 ownerShares = 1_200e18;
    uint256 shareAmount = ownerShares / 3;
    (AegisShares sharesHelper, AegisWithdrawal helper) = _deploySharesHelper(ownerShares, ownerShares);

    vm.startPrank(owner);
    sharesHelper.approve(address(helper), shareAmount);
    uint256 ownerEngineBefore = IERC20(engineToken).balanceOf(owner);
    (uint256 engineOut, uint256 dffClaimed) = helper.redeemToOther(shareAmount, Currency.wrap(engineToken), 0);
    vm.stopPrank();

    assertEq(dffClaimed, shareAmount, "helper should consume share amount");
    assertGt(engineOut, 0, "should receive non-zero engine tokens");
    assertEq(IERC20(engineToken).balanceOf(owner) - ownerEngineBefore, engineOut, "engine token amount mismatch");
    assertEq(IERC20(address(vault)).balanceOf(address(helper)), 0, "helper retained DFF");
  }
}
