// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";

import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";
import { console2 } from "forge-std/console2.sol";

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";
import { Permit2 } from "permit2/src/Permit2.sol";

import { AegisDFF } from "../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";
import { AegisParams } from "../../contracts/libraries/AegisParams.sol";

contract AegisDFFRedeemTest is Base_Test {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using StateLibrary for IPoolManager;

  Permit2 internal permit2Contract;
  AegisDFF internal vault;
  PoolId internal pid;
  address internal agToken;
  address internal blueToken;

  function setUp() public override {
    Base_Test.setUp();

    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);
    permit2Contract = new Permit2();

    vault = new AegisDFF(IERC20Metadata(agToken), "Redeem", permit2Contract, block.timestamp, manager);
    vault.setSpotHook(address(spot), true);
    vault.addPool(poolKey);

    pid = poolId;

    // Remove pre-funded balances to start clean for share accounting
    uint256 agPrefund = IERC20(agToken).balanceOf(address(vault));
    if (agPrefund > 0) {
      MockERC20(agToken).burn(address(vault), agPrefund);
    }
    uint256 bluePrefund = IERC20(blueToken).balanceOf(address(vault));
    if (bluePrefund > 0) {
      MockERC20(blueToken).burn(address(vault), bluePrefund);
    }

    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vault.approvePermit2Token(blueToken, type(uint160).max, type(uint48).max);
  }

  function testRedeemFromPositionsProportionalAcrossSinglePool() public {
    _mintAndApprove(owner, 12e18);
    _mintAndApprove(user1, 12e18);

    _deposit(owner, 10e18);
    _deposit(user1, 10e18);

    // Provide extra non-AG inventory for limit bands
    MockERC20(blueToken).mint(address(vault), 6e18);

    _deployInitialPositions(8e18, 6e18);
    (AegisTypes.PositionInfo memory baseInfoBefore, AegisTypes.PositionInfo memory limitInfoBefore) =
      vault.getPoolPositions(pid);
    uint256 baseBefore = baseInfoBefore.liquidity;
    uint256 limitBefore = limitInfoBefore.liquidity;

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));

    uint256 user1AgBefore = IERC20(agToken).balanceOf(user1);
    uint256 user1BlueBefore = IERC20(blueToken).balanceOf(user1);

    console2.log("=== redeemFromPositions single pool: expect proportional burn ===");
    console2.log("total supply before");
    console2.logUint(totalSupplyBefore);
    console2.log("base liquidity before");
    console2.logUint(baseBefore);
    console2.log("limit liquidity before");
    console2.logUint(limitBefore);

    vm.startPrank(user1);
    uint256 idleClaimed = vault.redeemFromPositions(10e18, user1, user1);
    vm.stopPrank();

    assertEq(vault.balanceOf(user1), 0, "user1 shares not burned");
    assertEq(vault.totalSupply(), totalSupplyBefore - 10e18, "total supply mismatch");

    AegisTypes.PositionInfo memory baseAfter;
    AegisTypes.PositionInfo memory limitAfter;
    (baseAfter, limitAfter) = vault.getPoolPositions(pid);

    console2.log("shares burned");
    console2.logUint(10e18);
    console2.log("vault supply after");
    console2.logUint(vault.totalSupply());
    console2.log("base liquidity after");
    console2.logUint(baseAfter.liquidity);
    console2.log("limit liquidity after");
    console2.logUint(limitAfter.liquidity);
    console2.log("idle AG claimed");
    console2.logUint(idleClaimed);

    uint128 expectedBase = uint128(Math.mulDiv(baseBefore, vault.totalSupply(), totalSupplyBefore));
    uint128 expectedLimit = uint128(Math.mulDiv(limitBefore, vault.totalSupply(), totalSupplyBefore));

    assertApproxEqAbs(uint256(baseAfter.liquidity), uint256(expectedBase), 1, "base liquidity not proportional");
    assertApproxEqAbs(uint256(limitAfter.liquidity), uint256(expectedLimit), 1, "limit liquidity not proportional");

    uint256 user1AgAfter = IERC20(agToken).balanceOf(user1);
    uint256 user1BlueAfter = IERC20(blueToken).balanceOf(user1);

    assertTrue(user1BlueAfter > user1BlueBefore, "blue token not distributed");
    assertTrue(user1AgAfter >= user1AgBefore + idleClaimed, "AG distribution insufficient");

    uint256 vaultAgAfter = IERC20(agToken).balanceOf(address(vault));
    assertEq(vaultAgAfter, vaultAgBefore - idleClaimed, "vault AG should only drop by idle share");
    console2.log("vault AG after");
    console2.logUint(vaultAgAfter);
    console2.log("==> proportional withdraw returned pool + idle inventory");
  }

  function testRedeemFromPositionsAllSharesAcrossMultiplePoolsClearsState() public {
    _mintAndApprove(owner, 30e18);
    _deposit(owner, 20e18);

    // Second pool with synthetic WETH
    MockERC20 newWeth = new MockERC20("Fake WETH", "fWETH", 18);
    newWeth.mint(address(vault), 8e18);
    MockERC20(blueToken).mint(address(vault), 8e18);

    PoolKey memory wethKey = PoolKey({
      currency0: Currency.wrap(address(agToken) < address(newWeth) ? address(agToken) : address(newWeth)),
      currency1: Currency.wrap(address(agToken) < address(newWeth) ? address(newWeth) : address(agToken)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: poolKey.tickSpacing,
      hooks: IHooks(address(spot))
    });
    PoolId wethPid = wethKey.toId();

    vault.setSpotHook(address(spot), true);
    vault.addPool(wethKey);
    vault.approvePermit2Token(address(newWeth), type(uint160).max, type(uint48).max);

    _deployInitialPositions(10e18, 4e18);
    _deploySecondaryPoolPositions(wethPid, wethKey, 4e18, 2e18);

    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBefore = IERC20(blueToken).balanceOf(address(vault));
    uint256 vaultWethBefore = newWeth.balanceOf(address(vault));

    console2.log("=== redeemFromPositions multi-pool: expect full state clear ===");
    console2.log("total supply pre redeem");
    console2.logUint(vault.totalSupply());

    uint256 totalShares = vault.totalSupply();
    vm.prank(owner);
    vault.redeemFromPositions(totalShares, owner, owner);

    (AegisTypes.PositionInfo memory basePrimary, AegisTypes.PositionInfo memory limitPrimary) =
      vault.getPoolPositions(pid);
    assertEq(basePrimary.liquidity, 0, "primary base liquidity not cleared");
    assertEq(limitPrimary.liquidity, 0, "primary limit liquidity not cleared");

    (AegisTypes.PositionInfo memory baseSecondary, AegisTypes.PositionInfo memory limitSecondary) =
      vault.getPoolPositions(wethPid);
    assertEq(baseSecondary.liquidity, 0, "secondary base liquidity not cleared");
    assertEq(limitSecondary.liquidity, 0, "secondary limit liquidity not cleared");

    assertEq(vault.totalSupply(), 0, "shares remain after full redeem");
    uint256 agProRata = Math.mulDiv(vaultAgBefore, totalShares, totalShares);
    uint256 expectedAgResidual = vaultAgBefore - ((agProRata * 95) / 100);
    assertApproxEqAbs(IERC20(agToken).balanceOf(address(vault)), expectedAgResidual, 1, "vault AG residual");
    uint256 blueProRata = Math.mulDiv(vaultBlueBefore, totalShares, totalShares);
    uint256 expectedBlueResidual = vaultBlueBefore - ((blueProRata * 95) / 100);
    assertApproxEqAbs(IERC20(blueToken).balanceOf(address(vault)), expectedBlueResidual, 1, "vault blue residual");
    uint256 wethProRata = Math.mulDiv(vaultWethBefore, totalShares, totalShares);
    uint256 expectedWethResidual = vaultWethBefore - ((wethProRata * 95) / 100);
    assertApproxEqAbs(newWeth.balanceOf(address(vault)), expectedWethResidual, 1, "vault WETH residual");

    assertGt(IERC20(agToken).balanceOf(owner), 0, "owner AG missing");
    assertGt(IERC20(blueToken).balanceOf(owner), 0, "owner blue missing");
    assertGt(newWeth.balanceOf(owner), 0, "owner WETH missing");

    console2.log("vault supply post redeem");
    console2.logUint(vault.totalSupply());
    console2.log("owner AG balance");
    console2.logUint(IERC20(agToken).balanceOf(owner));
    console2.log("owner blue balance");
    console2.logUint(IERC20(blueToken).balanceOf(owner));
    console2.log("owner WETH balance");
    console2.logUint(newWeth.balanceOf(owner));
    console2.log("==> full share burn cleared both pools and returned idle tokens");
  }

  function testRedeemConvertsNonAgToAsset() public {
    _mintAndApprove(owner, 12e18);
    _mintAndApprove(user1, 12e18);

    _deposit(owner, 10e18);
    _deposit(user1, 10e18);

    MockERC20(blueToken).mint(address(vault), 4e18);

    _deployInitialPositions(10e18, 4e18);

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 user1AgBefore = IERC20(agToken).balanceOf(user1);
    uint256 user1BlueBefore = IERC20(blueToken).balanceOf(user1);

    console2.log("=== redeem convert-to-asset: expect AG-only payout ===");
    console2.log("vault total supply");
    console2.logUint(totalSupplyBefore);
    console2.log("vault AG before");
    console2.logUint(vaultAgBefore);

    vm.startPrank(user1);
    uint256 assetsOut = vault.redeem(10e18, user1, user1);
    vm.stopPrank();

    uint256 vaultAgAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 user1AgAfter = IERC20(agToken).balanceOf(user1);
    uint256 user1BlueAfter = IERC20(blueToken).balanceOf(user1);

    uint256 expectedIdle = Math.mulDiv(vaultAgBefore, 10e18, totalSupplyBefore);

    console2.log("shares burned");
    console2.logUint(10e18);
    console2.log("assets out");
    console2.logUint(assetsOut);
    console2.log("vault AG after");
    console2.logUint(vaultAgAfter);
    console2.log("expected idle share");
    console2.logUint(expectedIdle);
    console2.log("user AG delta");
    console2.logUint(user1AgAfter - user1AgBefore);

    assertEq(user1AgAfter, user1AgBefore + assetsOut, "AG transfer mismatch");
    assertEq(vaultAgBefore - vaultAgAfter, expectedIdle, "vault AG idle delta mismatch");
    assertEq(user1BlueAfter, user1BlueBefore, "user received non-AG tokens");
    assertLt(IERC20(blueToken).balanceOf(address(vault)), 1e17, "vault retained non-AG tokens");
    console2.log("==> redeem path swapped paired asset and delivered pure AG");
  }

  function testRedeemFromPositionsMultipleShareSizes() public {
    address user2 = makeAddr("user2");
    _mintAndApprove(owner, 20e18);
    _mintAndApprove(user1, 10e18);
    MockERC20(agToken).mint(user2, 6e18);
    vm.startPrank(user2);
    MockERC20(agToken).approve(address(vault), type(uint256).max);
    vm.stopPrank();

    _deposit(owner, 12e18);
    _deposit(user1, 6e18);
    vm.startPrank(user2);
    vault.deposit(6e18, user2);
    vm.stopPrank();

    MockERC20(blueToken).mint(address(vault), 6e18);

    _deployInitialPositions(12e18, 4e18);

    uint256 initialSupply = vault.totalSupply();
    console2.log("=== redeemFromPositions multiple share sizes ===");
    console2.log("initial supply");
    console2.logUint(initialSupply);
    uint256[] memory shareBurns = new uint256[](2);
    shareBurns[0] = 6e18;
    shareBurns[1] = 2e18;
    address[] memory redeemers = new address[](2);
    redeemers[0] = user1;
    redeemers[1] = user2;

    for (uint256 i = 0; i < shareBurns.length; i++) {
      uint256 sharesToBurn = shareBurns[i];
      address redeemer = redeemers[i];
      console2.log("--- redeem iteration ---");
      console2.log("redeemer index");
      console2.logUint(i);
      console2.log("shares to burn");
      console2.logUint(sharesToBurn);

      uint256 supplyBefore = vault.totalSupply();
      uint256 assetsBefore = vault.totalAssets();
      (AegisTypes.PositionInfo memory baseBefore, AegisTypes.PositionInfo memory limitBefore) =
        vault.getPoolPositions(pid);
      uint256 agIdleBefore = IERC20(agToken).balanceOf(address(vault));
      uint256 blueIdleBefore = IERC20(blueToken).balanceOf(address(vault));
      uint256 redeemerAgBefore = IERC20(agToken).balanceOf(redeemer);
      uint256 redeemerBlueBefore = IERC20(blueToken).balanceOf(redeemer);

      vm.startPrank(redeemer);
      vault.redeemFromPositions(sharesToBurn, redeemer, redeemer);
      vm.stopPrank();

      uint256 supplyAfter = vault.totalSupply();
      uint256 assetsAfter = vault.totalAssets();
      (AegisTypes.PositionInfo memory baseAfter, AegisTypes.PositionInfo memory limitAfter) =
        vault.getPoolPositions(pid);
      uint256 agIdleAfter = IERC20(agToken).balanceOf(address(vault));
      uint256 blueIdleAfter = IERC20(blueToken).balanceOf(address(vault));

      uint128 expectedBase = uint128(Math.mulDiv(baseBefore.liquidity, supplyAfter, supplyBefore));
      uint128 expectedLimit = uint128(Math.mulDiv(limitBefore.liquidity, supplyAfter, supplyBefore));
      uint256 proRataAg = Math.mulDiv(agIdleBefore, sharesToBurn, supplyBefore);
      uint256 expectedAgIdle = agIdleBefore - ((proRataAg * 95) / 100);
      uint256 proRataBlue = Math.mulDiv(blueIdleBefore, sharesToBurn, supplyBefore);
      uint256 expectedBlueIdle = blueIdleBefore - ((proRataBlue * 95) / 100);

      assertApproxEqAbs(uint256(baseAfter.liquidity), uint256(expectedBase), 1, "base liquidity mismatch after burn");
      assertApproxEqAbs(uint256(limitAfter.liquidity), uint256(expectedLimit), 1, "limit liquidity mismatch after burn");
      assertApproxEqAbs(agIdleAfter, expectedAgIdle, 1, "idle AG proportionality");
      assertApproxEqAbs(blueIdleAfter, expectedBlueIdle, 1, "idle blue proportionality");

      uint256 redeemerAgAfter = IERC20(agToken).balanceOf(redeemer);
      uint256 redeemerBlueAfter = IERC20(blueToken).balanceOf(redeemer);
      assertTrue(redeemerBlueAfter > redeemerBlueBefore, "redeemer did not receive blue tokens");
      assertTrue(redeemerAgAfter > redeemerAgBefore, "redeemer did not receive AG tokens");

      _assertTotalAssetsRatio(assetsBefore, assetsAfter, supplyBefore, supplyAfter);
      console2.log("supply after iteration");
      console2.logUint(supplyAfter);
      console2.log("redeemer AG received");
      console2.logUint(redeemerAgAfter - redeemerAgBefore);
      console2.log("redeemer non-AG received");
      console2.logUint(redeemerBlueAfter - redeemerBlueBefore);
    }

    uint256 expectedRemaining = initialSupply - shareBurns[0] - shareBurns[1];
    assertEq(vault.totalSupply(), expectedRemaining, "unexpected remaining supply");
    console2.log("expected remaining supply");
    console2.logUint(expectedRemaining);
    console2.log("actual remaining supply");
    console2.logUint(vault.totalSupply());
    console2.log("==> varying share burns all respected proportional accounting");
  }

  function testTotalAssetsAggregatesIdleAndLiquidity() public {
    _mintAndApprove(owner, 20e18);
    _deposit(owner, 12e18);
    _mintAndApprove(user1, 8e18);
    _deposit(user1, 8e18);

    MockERC20(blueToken).mint(address(vault), 4e18);

    _deployInitialPositions(10e18, 4e18);

    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(pid);
    (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(manager, pid);
    uint256 priceX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
    bool agIsToken0 = Currency.unwrap(poolKey.currency0) == agToken;

    uint256 expected = IERC20(agToken).balanceOf(address(vault));
    expected += _positionAgValueView(basePos, sqrtPriceX96, priceX192, agIsToken0);
    expected += _positionAgValueView(limitPos, sqrtPriceX96, priceX192, agIsToken0);

    uint256 idleBlue = IERC20(blueToken).balanceOf(address(vault));
    if (priceX192 > 0 && idleBlue > 0) {
      if (agIsToken0) {
        expected += FullMath.mulDiv(idleBlue, uint256(1) << 192, priceX192);
      } else {
        expected += FullMath.mulDiv(idleBlue, priceX192, uint256(1) << 192);
      }
    }

    uint256 totalAssetsComputed = vault.totalAssets();
    console2.log("=== totalAssets aggregates idle + liquidity ===");
    console2.log("expected AG-equivalent balance");
    console2.logUint(expected);
    console2.log("totalAssets() computed");
    console2.logUint(totalAssetsComputed);
    assertEq(totalAssetsComputed, expected, "total assets mismatch");
    console2.log("==> totalAssets snapshot matches MTM valuation");
  }

  function testRedeemMatchesTotalAssetsProRata() public {
    _mintAndApprove(owner, 20e18);
    _deposit(owner, 12e18);
    _mintAndApprove(user1, 8e18);
    _deposit(user1, 8e18);

    MockERC20(blueToken).mint(address(vault), 4e18);
    _deployInitialPositions(10e18, 4e18);

    uint256 totalAssetsBefore = vault.totalAssets();
    uint256 sharesToRedeem = 8e18;

    console2.log("=== redeem vs totalAssets delta ===");
    console2.log("total assets before");
    console2.logUint(totalAssetsBefore);
    console2.log("shares to redeem");
    console2.logUint(sharesToRedeem);

    uint256 userAgBefore = IERC20(agToken).balanceOf(user1);

    vm.startPrank(user1);
    uint256 assetsOut = vault.redeem(sharesToRedeem, user1, user1);
    vm.stopPrank();

    uint256 userAgAfter = IERC20(agToken).balanceOf(user1);
    assertEq(userAgAfter - userAgBefore, assetsOut, "AG transfer mismatch");

    uint256 totalAssetsAfter = vault.totalAssets();
    uint256 vaultAssetsDelta = totalAssetsBefore - totalAssetsAfter;
    console2.log("assets out to redeemer");
    console2.logUint(assetsOut);
    console2.log("total assets after");
    console2.logUint(totalAssetsAfter);
    console2.log("vault assets delta");
    console2.logUint(vaultAssetsDelta);
    assertApproxEqAbs(assetsOut, vaultAssetsDelta, 1e16, "redeem assets mismatch");

    // totalAssets should reduce by roughly the assets returned (subject to swap slippage)
    assertLt(totalAssetsAfter, totalAssetsBefore, "total assets did not decrease");
    console2.log("==> redeem reduced vault assets by the amount paid out");
  }

  function testWithdrawBurnsSharesAndPaysExactAssets() public {
    _mintAndApprove(owner, 20e18);
    _deposit(owner, 12e18);
    _mintAndApprove(user1, 8e18);
    _deposit(user1, 8e18);

    MockERC20(blueToken).mint(address(vault), 4e18);
    _deployInitialPositions(10e18, 4e18);

    uint256 assetsRequested = 4e18;
    uint256 tolerance = 5e16;
    uint256 userSharesBefore = vault.balanceOf(user1);
    uint256 userAgBefore = IERC20(agToken).balanceOf(user1);
    uint256 totalAssetsBefore = vault.totalAssets();
    uint256 previewShares = vault.previewWithdraw(assetsRequested);

    console2.log("=== withdraw exact assets ===");
    console2.log("assets requested");
    console2.logUint(assetsRequested);
    console2.log("preview shares");
    console2.logUint(previewShares);
    console2.log("user shares before");
    console2.logUint(userSharesBefore);
    console2.log("total assets before");
    console2.logUint(totalAssetsBefore);

    vm.expectEmit(true, true, true, false);
    emit AegisDFF.RedeemedAegis(pid, user1, user1, previewShares, 0);

    vm.startPrank(user1);
    uint256 sharesBurned = vault.withdraw(assetsRequested, user1, user1);
    vm.stopPrank();

    assertEq(sharesBurned, previewShares, "preview mismatch");
    assertEq(vault.balanceOf(user1), userSharesBefore - sharesBurned, "share balance incorrect");

    uint256 userAgAfter = IERC20(agToken).balanceOf(user1);
    uint256 agReceived = userAgAfter - userAgBefore;
    assertGe(agReceived + tolerance, assetsRequested, "AG received below request");
    assertLe(agReceived, assetsRequested + tolerance, "AG received exceeds tolerance");

    uint256 totalAssetsAfter = vault.totalAssets();
    assertLt(totalAssetsAfter, totalAssetsBefore, "total assets did not drop");
    assertApproxEqAbs(totalAssetsBefore - totalAssetsAfter, agReceived, tolerance, "total assets delta mismatch");
    console2.log("shares actually burned");
    console2.logUint(sharesBurned);
    console2.log("AG received");
    console2.logUint(agReceived);
    console2.log("total assets after");
    console2.logUint(totalAssetsAfter);
    console2.log("total assets delta");
    console2.logUint(totalAssetsBefore - totalAssetsAfter);
    console2.log("==> withdraw delivered requested assets within tolerance");
  }

  // ---------- Helpers ----------

  function _deployInitialPositions(uint256 agForBase, uint256 agForLimit) internal {
    (int24 lower, int24 upper) = _tailTicks(poolKey, pid);
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    vault.seedPool(pid, sqrtPrice, agForBase, lower, upper);

    if (agForLimit > 0) {
      vault.mintArbitraryRange(pid, -180, -120, 120, 180, agForLimit);
    }
  }

  function _deploySecondaryPoolPositions(
    PoolId secondaryPid,
    PoolKey memory secondaryKey,
    uint256 baseBudget,
    uint256 limitBudget
  ) internal {
    (int24 lower, int24 upper) = _tailTicks(secondaryKey, secondaryPid);
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    vault.seedPool(secondaryPid, sqrtPrice, baseBudget, lower, upper);
    vault.mintArbitraryRange(secondaryPid, -120, -60, 60, 120, limitBudget);
  }

  function _mintAndApprove(address account, uint256 agAmount) internal {
    MockERC20(agToken).mint(account, agAmount);
    vm.startPrank(account);
    MockERC20(agToken).approve(address(vault), type(uint256).max);
    vm.stopPrank();
  }

  function _deposit(address account, uint256 agAmount) internal {
    vm.startPrank(account);
    vault.deposit(agAmount, account);
    vm.stopPrank();
  }

  function _positionAgValueView(
    AegisTypes.PositionInfo memory pos,
    uint160 sqrtPriceX96,
    uint256 priceX192,
    bool agIsToken0
  ) internal pure returns (uint256) {
    if (pos.liquidity == 0) return 0;
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(pos.tickLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(pos.tickUpper);
    (uint256 amount0, uint256 amount1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, pos.liquidity);
    if (priceX192 == 0) {
      return agIsToken0 ? amount0 : amount1;
    }
    uint256 q192 = uint256(1) << 192;
    if (agIsToken0) {
      uint256 agFromToken1 = amount1 == 0 ? 0 : FullMath.mulDiv(amount1, q192, priceX192);
      return amount0 + agFromToken1;
    }
    uint256 agFromToken0 = amount0 == 0 ? 0 : FullMath.mulDiv(amount0, priceX192, q192);
    return amount1 + agFromToken0;
  }

  function _assertTotalAssetsRatio(
    uint256 assetsBefore,
    uint256 assetsAfter,
    uint256 supplyBefore,
    uint256 supplyAfter
  ) internal pure {
    uint256 expectedAssetsAfter = Math.mulDiv(assetsBefore, supplyAfter, supplyBefore);
    assertLe(assetsAfter, assetsBefore, "total assets increased after redeem");
    assertGe(assetsAfter, expectedAssetsAfter, "total assets dropped more than pro-rata after fee");
  }

  function _tailTicks(PoolKey memory key, PoolId id) internal view returns (int24 lower, int24 upper) {
    int24 spacing = key.tickSpacing;
    (, int24 currentTick,,) = StateLibrary.getSlot0(manager, id);
    int24 fullLower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (fullLower < TickMath.MIN_TICK) fullLower += spacing;
    int24 fullUpper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (fullUpper > TickMath.MAX_TICK) fullUpper -= spacing;

    bool agIsToken0Local = Currency.unwrap(key.currency0) == agToken;
    if (agIsToken0Local) {
      lower = _nextTickAbove(currentTick, spacing);
      upper = fullUpper;
      if (lower >= upper) lower = fullUpper - spacing;
    } else {
      lower = fullLower;
      upper = _nextTickBelow(currentTick, spacing);
      if (lower >= upper) upper = fullLower + spacing;
    }
  }

  function _alignTickDown(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;
    if (tick >= 0) return tick - remainder;
    return tick - (remainder + spacing);
  }

  function _alignTickUp(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;
    if (tick >= 0) return tick + (spacing - remainder);
    return tick - remainder;
  }

  function _nextTickAbove(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 aligned = _alignTickUp(tick, spacing);
    if (aligned <= tick) aligned += spacing;
    if (aligned > TickMath.MAX_TICK) aligned = TickMath.MAX_TICK;
    return aligned;
  }

  function _nextTickBelow(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 aligned = _alignTickDown(tick, spacing);
    if (aligned >= tick) aligned -= spacing;
    if (aligned < TickMath.MIN_TICK) aligned = TickMath.MIN_TICK;
    return aligned;
  }
}
