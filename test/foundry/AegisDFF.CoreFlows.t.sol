// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";
import { Permit2 } from "permit2/src/Permit2.sol";

import { console2 } from "forge-std/console2.sol";

import { AegisDFF } from "../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";
import { AegisParams } from "../../contracts/libraries/AegisParams.sol";
import { IAegisErrors } from "../../contracts/interfaces/IAegisErrors.sol";

contract AegisDFFCoreFlowsTest is Base_Test {
  using SafeERC20 for IERC20;
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using StateLibrary for IPoolManager;

  Permit2 internal permit2Contract;
  AegisDFF internal vault;
  PoolId internal pid;
  address internal agToken;
  address internal blueToken;

  function setUp() public virtual override {
    Base_Test.setUp();

    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);
    permit2Contract = new Permit2();

    vault = new AegisDFF(IERC20Metadata(agToken), "Test", permit2Contract, block.timestamp, manager);
    vault.setSpotHook(address(spot), true);
    vault.addPool(poolKey);

    MockERC20(agToken).mint(address(vault), 1_000e18);
    MockERC20(blueToken).mint(address(vault), 1_000e18);

    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vault.approvePermit2Token(blueToken, type(uint160).max, type(uint48).max);

    pid = poolId;
  }

  function testSeedPoolMintsBasePosition() public {
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 lower, int24 upper) = _tailTicks(poolKey, pid);
    console2.log("=== seedPool: expect base liquidity minted and tracked ===");
    console2.log("AG budget (wei)");
    console2.logUint(1e18);
    console2.log("tick lower");
    console2.logInt(lower);
    console2.log("tick upper");
    console2.logInt(upper);
    uint128 liquidity = vault.seedPool(pid, sqrtPrice, 1e18, lower, upper);

    assertGt(liquidity, 0, "liquidity not minted");
    console2.log("liquidity minted");
    console2.logUint(liquidity);

    (AegisTypes.PositionInfo memory basePos,) = vault.getPoolPositions(pid);
    assertEq(basePos.tickLower, lower, "base lower mismatch");
    assertEq(basePos.tickUpper, upper, "base upper mismatch");
    console2.log("stored base tick lower");
    console2.logInt(basePos.tickLower);
    console2.log("stored base tick upper");
    console2.logInt(basePos.tickUpper);
    console2.log("stored base liquidity");
    console2.logUint(basePos.liquidity);

    (uint128 storedLiquidity,,) =
      StateLibrary.getPositionInfo(manager, pid, address(vault), basePos.tickLower, basePos.tickUpper, basePos.salt);
    assertEq(storedLiquidity, basePos.liquidity, "stored liquidity mismatch");
    console2.log("on-chain base liquidity");
    console2.logUint(storedLiquidity);
    console2.log("==> base range seeded successfully");
  }

  function testMintArbitraryRangeBaseAndLimit() public {
    (int24 lower, int24 upper) = _tailTicks(poolKey, pid);
    vault.seedPool(pid, TickMath.getSqrtPriceAtTick(0), 2e18, lower, upper);
    console2.log("=== mintArbitraryRange: updating base & limit ===");
    console2.log("target base ticks");
    console2.logInt(-180);
    console2.logInt(-120);
    console2.log("target limit ticks");
    console2.logInt(120);
    console2.logInt(180);

    (uint128 baseLiq, uint128 limitLiq) = vault.mintArbitraryRange(pid, -180, -120, 120, 180, 10e18);

    assertGt(baseLiq, 0, "base liquidity missing");
    console2.log("base liquidity after mint");
    console2.logUint(baseLiq);
    console2.log("limit liquidity after mint");
    console2.logUint(limitLiq);

    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(pid);
    assertEq(basePos.tickLower, -180, "base lower updated");
    console2.log("stored base ticks");
    console2.logInt(basePos.tickLower);
    console2.logInt(basePos.tickUpper);

    if (limitLiq > 0) {
      assertEq(limitPos.tickLower, 120, "limit lower updated");
    } else {
      assertEq(limitPos.tickLower, 0, "limit cleared");
    }
    console2.log("stored limit ticks");
    console2.logInt(limitPos.tickLower);
    console2.logInt(limitPos.tickUpper);

    (uint128 baseLiquidity,,) =
      StateLibrary.getPositionInfo(manager, pid, address(vault), basePos.tickLower, basePos.tickUpper, basePos.salt);
    assertEq(baseLiquidity, basePos.liquidity, "base liquidity mismatch");
    console2.log("on-chain base liquidity");
    console2.logUint(baseLiquidity);
    console2.log("==> base/limit positions align with on-chain state");
  }

  function testUnlockCallbackRestrictedToPoolManager() public {
    bytes memory payload = AegisParams.encodeSeed(
      AegisParams.SeedParams({
        pid: pid, sqrtPriceX96IfNeeded: 0, amountAg: 10e18, tickLower: -60, tickUpper: 60, salt: bytes32(0)
      })
    );

    console2.log("=== unlockCallback access control ===");
    console2.log("expect revert when caller is not PoolManager");
    vm.expectRevert(IAegisErrors.OnlyPoolManager.selector);
    vault.unlockCallback(payload);
    console2.log("==> revert observed as expected");
  }

  function testRebalanceFullRangeCreatesTail() public {
    vault.setPriceGuard(0, 0);
    (int24 seedLower, int24 seedUpper) = _tailTicks(poolKey, pid);
    vault.seedPool(pid, TickMath.getSqrtPriceAtTick(0), 2e18, seedLower, seedUpper);
    vault.mintArbitraryRange(pid, -180, -120, 120, 180, 1e18);

    MockERC20(agToken).mint(address(vault), 2e18);
    MockERC20(blueToken).mint(address(vault), 2e18);

    console2.log("=== rebalanceFullRange: expect full-range base plus directional tail ===");
    console2.log("AG balance pre");
    console2.logUint(IERC20(agToken).balanceOf(address(vault)));
    console2.log("non-AG balance pre");
    console2.logUint(IERC20(blueToken).balanceOf(address(vault)));

    uint256 agBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBefore = IERC20(blueToken).balanceOf(address(vault));
    console2.log("ag before", agBefore);
    console2.log("blue before", blueBefore);
    console2.log("blue before", blueBefore);
    console2.log("ag before", agBefore);

    (uint128 baseLiq, uint128 tailLiq) = vault.rebalanceFullRange(pid, 1e18);
    assertGt(baseLiq, 0, "base liquidity after rebalance");
    console2.log("base liquidity post rebalance");
    console2.logUint(baseLiq);
    console2.log("tail liquidity post rebalance");
    console2.logUint(tailLiq);

    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(pid);

    int24 spacing = poolKey.tickSpacing;
    int24 fullLower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (fullLower < TickMath.MIN_TICK) fullLower += spacing;
    int24 fullUpper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (fullUpper > TickMath.MAX_TICK) fullUpper -= spacing;

    assertEq(basePos.tickLower, fullLower, "base full-range lower");
    assertEq(basePos.tickUpper, fullUpper, "base full-range upper");

    bool agIsToken0 = Currency.unwrap(poolKey.currency0) == agToken;
    int24 expectedLower;
    int24 expectedUpper;
    if (agIsToken0) {
      expectedLower = _nextTickAbove(0, spacing);
      expectedUpper = fullUpper;
    } else {
      expectedLower = fullLower;
      expectedUpper = _nextTickBelow(0, spacing);
    }

    if (tailLiq > 0) {
      assertEq(limitPos.tickLower, expectedLower, "tail lower mismatch");
      assertEq(limitPos.tickUpper, expectedUpper, "tail upper mismatch");
    } else {
      assertEq(limitPos.liquidity, 0, "tail cleared");
    }
    console2.log("expected tail tick lower");
    console2.logInt(expectedLower);
    console2.log("expected tail tick upper");
    console2.logInt(expectedUpper);
    console2.log("recorded tail tick lower");
    console2.logInt(limitPos.tickLower);
    console2.log("recorded tail tick upper");
    console2.logInt(limitPos.tickUpper);

    uint256 agAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 blueAfter = IERC20(blueToken).balanceOf(address(vault));
    console2.log("ag after", agAfter);
    console2.log("blue after", blueAfter);
    console2.log("blue after", blueAfter);
    console2.log("ag after", agAfter);
    assertLt(agAfter, agBefore, "AG not spent");
    assertLe(blueAfter, blueBefore, "bluechip increased");
    console2.log("AG spent");
    console2.logUint(agBefore - agAfter);
    console2.log("non-AG delta");
    console2.logUint(blueBefore - blueAfter);
    console2.log("==> rebalance produced full-range base and consistent tail");
  }

  function testRebalanceBluechipRunsOutFirst() public {
    vault.setPriceGuard(0, 0);
    
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    int24 spacing = poolKey.tickSpacing;
    int24 fullLower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (fullLower < TickMath.MIN_TICK) fullLower += spacing;
    int24 fullUpper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (fullUpper > TickMath.MAX_TICK) fullUpper -= spacing;
    
    vault.seedPool(pid, sqrtPrice, 0.1e18, fullLower, fullUpper);
    
    MockERC20(agToken).mint(address(vault), 50e18);
    MockERC20(blueToken).mint(address(vault), 1e18);

    uint256 agBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBefore = IERC20(blueToken).balanceOf(address(vault));
    console2.log("blue before", blueBefore);
    console2.log("ag before", agBefore);

    (uint128 baseLiq, uint128 tailLiq) = vault.rebalanceFullRange(pid, type(uint256).max);

    uint256 agAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 blueAfter = IERC20(blueToken).balanceOf(address(vault));
    console2.log("blue after", blueAfter);
    console2.log("ag after", agAfter);
    console2.log("blue consumed", blueBefore - blueAfter);
    console2.log("ag consumed", agBefore - agAfter);
    
    assertGt(baseLiq, 0, "base liquidity after rebalance");
    assertGt(tailLiq, 0, "tail liquidity should exist");
    
    uint256 blueConsumedPct = ((blueBefore - blueAfter) * 100) / blueBefore;
    uint256 agConsumedPct = ((agBefore - agAfter) * 100) / agBefore;
    
    assertGt(blueConsumedPct, 98, "should consume >98% of bluechip");
    assertGt(agConsumedPct, 98, "should consume >98% of AG");
    
    (, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(pid);
    
    bool agIsToken0 = Currency.unwrap(poolKey.currency0) == agToken;
    if (agIsToken0) {
      assertGt(limitPos.tickLower, 0, "tail should be above current tick (AG side)");
    } else {
      assertLt(limitPos.tickUpper, 0, "tail should be below current tick (AG side)");
    }
  }

  function testRebalanceAgRunsOutFirst() public {
    vault.setPriceGuard(0, 0);
    
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    int24 spacing = poolKey.tickSpacing;
    int24 fullLower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (fullLower < TickMath.MIN_TICK) fullLower += spacing;
    int24 fullUpper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (fullUpper > TickMath.MAX_TICK) fullUpper -= spacing;
    
    vault.seedPool(pid, sqrtPrice, 0.1e18, fullLower, fullUpper);
    
    MockERC20(agToken).mint(address(vault), 1e18);
    MockERC20(blueToken).mint(address(vault), 50e18);

    uint256 agBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBefore = IERC20(blueToken).balanceOf(address(vault));
    console2.log("ag before", agBefore);
    console2.log("blue before", blueBefore);

    (uint128 baseLiq, uint128 tailLiq) = vault.rebalanceFullRange(pid, type(uint256).max);

    uint256 agAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 blueAfter = IERC20(blueToken).balanceOf(address(vault));
    console2.log("ag after", agAfter);
    console2.log("blue after", blueAfter);
    console2.log("ag consumed", agBefore - agAfter);
    console2.log("blue consumed", blueBefore - blueAfter);
    
    assertGt(baseLiq, 0, "base liquidity after rebalance");
    assertGt(tailLiq, 0, "tail liquidity should exist");
    
    uint256 agConsumedPct = ((agBefore - agAfter) * 100) / agBefore;
    uint256 blueConsumedPct = ((blueBefore - blueAfter) * 100) / blueBefore;
    
    assertGt(agConsumedPct, 98, "should consume >98% of AG");
    assertGt(blueConsumedPct, 98, "should consume >98% of bluechip");
    
    (, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(pid);
    
    bool agIsToken0 = Currency.unwrap(poolKey.currency0) == agToken;
    if (agIsToken0) {
      assertLt(limitPos.tickUpper, 0, "tail should be below current tick (blue side)");
    } else {
      assertGt(limitPos.tickLower, 0, "tail should be above current tick (blue side)");
    }
  }

  function testRebalanceFullRangeTreatsZeroBudgetAsUnlimited() public {
    vault.setPriceGuard(0, 0);

    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 tailLower, int24 tailUpper) = _tailTicks(poolKey, pid);
    vault.seedPool(pid, sqrtPrice, 2e18, tailLower, tailUpper);

    MockERC20(agToken).mint(address(vault), 4e18);
    MockERC20(blueToken).mint(address(vault), 4e18);

    uint256 snapshotId = vm.snapshot();

    uint256 agBeforeUnlimited = IERC20(agToken).balanceOf(address(vault));
    (uint128 baseMax, uint128 tailMax) = vault.rebalanceFullRange(pid, type(uint256).max);
    uint256 agAfterUnlimited = IERC20(agToken).balanceOf(address(vault));
    assertGt(baseMax, 0, "setup: unlimited base missing");
    assertLt(agAfterUnlimited, agBeforeUnlimited, "setup: unlimited run did not spend AG");

    bool reverted = vm.revertTo(snapshotId);
    assertTrue(reverted, "snapshot revert failed");

    uint256 agBeforeZero = IERC20(agToken).balanceOf(address(vault));
    (uint128 baseZero, uint128 tailZero) = vault.rebalanceFullRange(pid, 0);
    uint256 agAfterZero = IERC20(agToken).balanceOf(address(vault));

    assertEq(baseZero, baseMax, "zero budget unexpectedly changes base liquidity");
    assertEq(tailZero, tailMax, "zero budget unexpectedly changes tail liquidity");
    assertEq(
      agBeforeZero - agAfterZero,
      agBeforeUnlimited - agAfterUnlimited,
      "zero budget should match unlimited AG spend"
    );
  }

  function testRebalanceFullRangeCapsBaseBudgetWhenPositive() public {
    vault.setPriceGuard(0, 0);

    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 tailLower, int24 tailUpper) = _tailTicks(poolKey, pid);
    vault.seedPool(pid, sqrtPrice, 2e18, tailLower, tailUpper);

    MockERC20(agToken).mint(address(vault), 6e18);
    MockERC20(blueToken).mint(address(vault), 6e18);

    uint256 snapshotId = vm.snapshot();

    uint256 agBeforeUnlimited = IERC20(agToken).balanceOf(address(vault));
    (uint128 baseMax, uint128 tailMax) = vault.rebalanceFullRange(pid, type(uint256).max);
    uint256 agAfterUnlimited = IERC20(agToken).balanceOf(address(vault));
    assertGt(baseMax, 0, "setup: unlimited base missing");
    assertLt(agAfterUnlimited, agBeforeUnlimited, "setup: unlimited run did not spend AG");

    bool reverted = vm.revertTo(snapshotId);
    assertTrue(reverted, "snapshot revert failed for capped run");

    uint256 agBeforeLimited = IERC20(agToken).balanceOf(address(vault));
    uint256 limitedBudget = 1e18;
    (uint128 baseLimited, uint128 tailLimited) = vault.rebalanceFullRange(pid, limitedBudget);
    uint256 agAfterLimited = IERC20(agToken).balanceOf(address(vault));

    assertGt(baseLimited, 0, "capped run should still mint base liquidity");
    assertLt(baseLimited, baseMax, "capped run should mint less base liquidity");
    assertGt(tailLimited, tailMax, "capped run should redirect liquidity to tail");
    assertLt(agAfterLimited, agBeforeLimited, "capped run should still consume some AG");
  }

  function testDismantlePositionsClearsSpotPool() public {
    vault.setPriceGuard(0, 0);

    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 tailLower, int24 tailUpper) = _tailTicks(poolKey, pid);
    vault.seedPool(pid, sqrtPrice, 2e18, tailLower, tailUpper);
    vault.mintArbitraryRange(pid, -120, -60, 60, 120, 1e18);

    MockERC20(agToken).mint(address(vault), 3e18);
    MockERC20(blueToken).mint(address(vault), 3e18);

    (uint128 baseBefore, uint128 tailBefore) = vault.rebalanceFullRange(pid, type(uint256).max);
    assertGt(baseBefore, 0, "setup: base liquidity missing");
    assertGt(tailBefore, 0, "setup: tail liquidity missing");

    (AegisTypes.PositionInfo memory basePosBefore, AegisTypes.PositionInfo memory limitPosBefore) =
      vault.getPoolPositions(pid);
    assertGt(basePosBefore.liquidity, 0, "setup: base slot empty");
    assertGt(limitPosBefore.liquidity, 0, "setup: limit slot empty");

    uint8 poolCountBefore = vault.poolCount();
    uint256 agBeforeDismantle = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBeforeDismantle = IERC20(blueToken).balanceOf(address(vault));

    vault.dismantlePositions(pid);

    (AegisTypes.PositionInfo memory basePosAfter, AegisTypes.PositionInfo memory limitPosAfter) =
      vault.getPoolPositions(pid);
    assertEq(basePosAfter.liquidity, 0, "base position not cleared");
    assertEq(basePosAfter.tickLower, 0, "base tick lower not reset");
    assertEq(basePosAfter.tickUpper, 0, "base tick upper not reset");
    assertEq(limitPosAfter.liquidity, 0, "limit position not cleared");
    assertEq(limitPosAfter.tickLower, 0, "limit tick lower not reset");
    assertEq(limitPosAfter.tickUpper, 0, "limit tick upper not reset");

    (uint128 base,,) =
      StateLibrary.getPositionInfo(manager, pid, address(vault), basePosBefore.tickLower, basePosBefore.tickUpper, basePosBefore.salt);
    assertEq(base, 0, "on-chain base liquidity not cleared");
    (uint128 limit,,) =
      StateLibrary.getPositionInfo(manager, pid, address(vault), limitPosBefore.tickLower, limitPosBefore.tickUpper, limitPosBefore.salt);
    assertEq(limit, 0, "on-chain limit liquidity not cleared");

    uint256 agAfterDismantle = IERC20(agToken).balanceOf(address(vault));
    uint256 blueAfterDismantle = IERC20(blueToken).balanceOf(address(vault));
    assertGt(agAfterDismantle, agBeforeDismantle, "AG balance did not increase after dismantle");
    assertGt(blueAfterDismantle, blueBeforeDismantle, "non-AG balance did not increase after dismantle");

    vault.removePool(pid, false);
    assertEq(vault.poolCount(), poolCountBefore - 1, "pool count not decremented");
    vm.expectRevert(IAegisErrors.UnknownPool.selector);
    vault.getPoolPositions(pid);
  }

  function testSeedMultiplePoolsLogsRanges() public {
    MockERC20 newWeth = new MockERC20("Fake WETH", "fWETH", 18);
    newWeth.mint(address(vault), 1_000e18);
    vault.approvePermit2Token(address(newWeth), type(uint160).max, type(uint48).max);

    PoolKey memory wethKey = PoolKey({
      currency0: Currency.wrap(address(agToken) < address(newWeth) ? address(agToken) : address(newWeth)),
      currency1: Currency.wrap(address(agToken) < address(newWeth) ? address(newWeth) : address(agToken)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: poolKey.tickSpacing,
      hooks: IHooks(address(spot))
    });

    PoolId wethPid = wethKey.toId();
    vault.addPool(wethKey);

    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 usdcLower, int24 usdcUpper) = _tailTicks(poolKey, pid);
    (int24 wethLower, int24 wethUpper) = _tailTicks(wethKey, wethPid);
    vault.seedPool(pid, sqrtPrice, 1e18, usdcLower, usdcUpper);
    vault.seedPool(wethPid, sqrtPrice, 1e18, wethLower, wethUpper);

    (AegisTypes.PositionInfo memory usdcBase,) = vault.getPoolPositions(pid);
    (AegisTypes.PositionInfo memory wethBase,) = vault.getPoolPositions(wethPid);

    assertEq(usdcBase.tickLower, usdcLower, "USDC lower mismatch");
    assertEq(usdcBase.tickUpper, usdcUpper, "USDC upper mismatch");
    assertEq(wethBase.tickLower, wethLower, "WETH lower mismatch");
    assertEq(wethBase.tickUpper, wethUpper, "WETH upper mismatch");

    console2.log("AG/USDC base liquidity");
    console2.logUint(usdcBase.liquidity);
    console2.log("AG/USDC tick lower/upper");
    console2.logInt(usdcBase.tickLower);
    console2.logInt(usdcBase.tickUpper);

    console2.log("AG/WETH base liquidity");
    console2.logUint(wethBase.liquidity);
    console2.log("AG/WETH tick lower/upper");
    console2.logInt(wethBase.tickLower);
    console2.logInt(wethBase.tickUpper);

    (uint128 storedUsdc,,) =
      StateLibrary.getPositionInfo(manager, pid, address(vault), usdcBase.tickLower, usdcBase.tickUpper, usdcBase.salt);
    (uint128 storedWeth,,) = StateLibrary.getPositionInfo(
      manager, wethPid, address(vault), wethBase.tickLower, wethBase.tickUpper, wethBase.salt
    );

    assertEq(storedUsdc, usdcBase.liquidity, "USDC position mismatch");
    assertEq(storedWeth, wethBase.liquidity, "WETH position mismatch");
  }

  function testLifecycleDualPoolsHandlesBluechipTail() public {
    vault.setPriceGuard(0, 0);
    MockERC20 newWeth = new MockERC20("Fake WETH", "fWETH", 18);
    newWeth.mint(address(vault), 2_000e18);
    vault.approvePermit2Token(address(newWeth), type(uint160).max, type(uint48).max);

    PoolKey memory wethKey = PoolKey({
      currency0: Currency.wrap(address(agToken) < address(newWeth) ? address(agToken) : address(newWeth)),
      currency1: Currency.wrap(address(agToken) < address(newWeth) ? address(newWeth) : address(agToken)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: poolKey.tickSpacing,
      hooks: IHooks(address(spot))
    });

    PoolId wethPid = wethKey.toId();
    vault.addPool(wethKey);

    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 usdcLower, int24 usdcUpper) = _tailTicks(poolKey, pid);
    (int24 wethLower, int24 wethUpper) = _tailTicks(wethKey, wethPid);

    vault.seedPool(pid, sqrtPrice, 2e18, usdcLower, usdcUpper);
    vault.seedPool(wethPid, sqrtPrice, 2e18, wethLower, wethUpper);

    console2.log("== Seeded Pools ==");
    console2.log("AG/USDC tail lower");
    console2.logInt(usdcLower);
    console2.log("AG/USDC tail upper");
    console2.logInt(usdcUpper);
    console2.log("AG/WETH tail lower");
    console2.logInt(wethLower);
    console2.log("AG/WETH tail upper");
    console2.logInt(wethUpper);

    // simulate volume by minting extra tokens to vault (pretend swap profits) and rebalance
    MockERC20(blueToken).mint(address(vault), 5e18);
    newWeth.mint(address(vault), 5e18);

    (uint128 agUsdcBase,) = vault.rebalanceFullRange(pid, 1e18);
    (uint128 agWethBase,) = vault.rebalanceFullRange(wethPid, 2e18);
    assertGt(agUsdcBase, 0, "AG/USDC base missing");
    assertGt(agWethBase, 0, "AG/WETH base missing");

    console2.log("== After First Rebalance ==");
    console2.log("AG/USDC base liquidity");
    console2.logUint(agUsdcBase);
    console2.log("AG/WETH base liquidity");
    console2.logUint(agWethBase);

    (AegisTypes.PositionInfo memory usdcBasePos, AegisTypes.PositionInfo memory usdcTail) = vault.getPoolPositions(pid);
    (AegisTypes.PositionInfo memory wethBasePos, AegisTypes.PositionInfo memory wethTail) =
      vault.getPoolPositions(wethPid);

    console2.log("AG/USDC base tick lower");
    console2.logInt(usdcBasePos.tickLower);
    console2.log("AG/USDC base tick upper");
    console2.logInt(usdcBasePos.tickUpper);
    console2.log("AG/USDC base liquidity snapshot");
    console2.logUint(usdcBasePos.liquidity);
    console2.log("AG/WETH base tick lower");
    console2.logInt(wethBasePos.tickLower);
    console2.log("AG/WETH base tick upper");
    console2.logInt(wethBasePos.tickUpper);
    console2.log("AG/WETH base liquidity snapshot");
    console2.logUint(wethBasePos.liquidity);
    console2.log("AG/WETH tail tick lower");
    console2.logInt(wethTail.tickLower);
    console2.log("AG/WETH tail tick upper");
    console2.logInt(wethTail.tickUpper);
    console2.log("AG/WETH tail liquidity");
    console2.logUint(wethTail.liquidity);
    console2.log("AG/USDC tail liquidity");
    console2.logUint(usdcTail.liquidity);
    console2.log("AG/USDC tail ticks");
    console2.logInt(usdcTail.tickLower);
    console2.logInt(usdcTail.tickUpper);

    int24 spacing = poolKey.tickSpacing;
    int24 fullLower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (fullLower < TickMath.MIN_TICK) fullLower += spacing;
    int24 fullUpper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (fullUpper > TickMath.MAX_TICK) fullUpper -= spacing;

    assertEq(usdcBasePos.tickLower, fullLower, "USDC base lower");
    assertEq(usdcBasePos.tickUpper, fullUpper, "USDC base upper");
    assertEq(wethBasePos.tickLower, fullLower, "WETH base lower");
    assertEq(wethBasePos.tickUpper, fullUpper, "WETH base upper");

    // force AG shortage on AG/WETH pool (only bluechip tail expected)
    newWeth.mint(address(vault), 3e18);
    uint256 agBalanceBefore = IERC20(agToken).balanceOf(address(vault));
    address nonAgToken = Currency.unwrap(wethKey.currency0) == agToken
      ? Currency.unwrap(wethKey.currency1)
      : Currency.unwrap(wethKey.currency0);
    uint256 nonAgBalanceBefore = IERC20(nonAgToken).balanceOf(address(vault));

    console2.log("== Before AG Drain ==");
    console2.log("AG balance");
    console2.logUint(agBalanceBefore);
    console2.log("Non-AG balance");
    console2.logUint(nonAgBalanceBefore);

    vm.prank(address(vault));
    IERC20(agToken).safeTransfer(address(this), agBalanceBefore);

    vault.rebalanceFullRange(wethPid, 0);

    (AegisTypes.PositionInfo memory wethBaseAfter, AegisTypes.PositionInfo memory wethTailAfter) =
      vault.getPoolPositions(wethPid);

    (int24 blueLower, int24 blueUpper) = _nonAgTailTicks(wethKey, wethPid);
    console2.log("Expected blue tail lower");
    console2.logInt(blueLower);
    console2.log("Expected blue tail upper");
    console2.logInt(blueUpper);
    console2.log("Actual blue tail lower");
    console2.logInt(wethTailAfter.tickLower);
    console2.log("Actual blue tail upper");
    console2.logInt(wethTailAfter.tickUpper);
    console2.log("Tail liquidity after second rebalance");
    console2.logUint(wethTailAfter.liquidity);
    assertEq(wethTailAfter.tickLower, blueLower, "blue tail lower");
    assertEq(wethTailAfter.tickUpper, blueUpper, "blue tail upper");
    assertGt(wethTailAfter.liquidity, 0, "bluechip tail not minted");

    console2.log("== After Final Rebalance ==");
    console2.log("AG balance");
    console2.logUint(IERC20(agToken).balanceOf(address(vault)));
    console2.log("Non-AG balance");
    console2.logUint(IERC20(nonAgToken).balanceOf(address(vault)));

    assertEq(IERC20(agToken).balanceOf(address(vault)), 0, "AG not drained");
    assertLt(IERC20(nonAgToken).balanceOf(address(vault)), nonAgBalanceBefore, "non-AG not spent");
    assertGt(wethBaseAfter.liquidity, 0, "WETH base missing after final rebalance");
    console2.log("WETH base ticks after final rebalance");
    console2.logInt(wethBaseAfter.tickLower);
    console2.logInt(wethBaseAfter.tickUpper);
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

  function _nonAgTailTicks(PoolKey memory key, PoolId id) internal view returns (int24 lower, int24 upper) {
    int24 spacing = key.tickSpacing;
    (, int24 currentTick,,) = StateLibrary.getSlot0(manager, id);
    int24 fullLower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (fullLower < TickMath.MIN_TICK) fullLower += spacing;
    int24 fullUpper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (fullUpper > TickMath.MAX_TICK) fullUpper -= spacing;

    bool agIsToken0Local = Currency.unwrap(key.currency0) == agToken;
    if (agIsToken0Local) {
      lower = fullLower;
      upper = _nextTickBelow(currentTick, spacing);
      if (lower >= upper) upper = fullLower + spacing;
    } else {
      lower = _nextTickAbove(currentTick, spacing);
      upper = fullUpper;
      if (lower >= upper) lower = fullUpper - spacing;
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
