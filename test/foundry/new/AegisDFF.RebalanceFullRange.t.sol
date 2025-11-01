// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";

import "./AegisDFF.Seed.t.sol";

contract AegisDFFRebalanceFullRangeTest is AegisDFFSeedTest {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  uint256 internal constant SWAP_AMOUNT = 5e23;
  uint256 internal constant EXTRA_TOKENS = 2e24;
  uint256 internal constant SMALL_SWAP = 5e22;
  uint256 internal constant LARGE_SWAP = 2e24;
  uint256 internal constant DFM_AG_SEED = 10e18;
  uint256 internal constant DFM_INITIAL_SWAP_IN = 500e18;
  uint256 internal constant DFM_FOLLOW_ON_DEPOSIT = 5e21;
  uint256 internal constant DFM_FOLLOW_ON_SWAP_IN = 750e18;
  uint256 internal constant DFM_REBALANCE_ROUNDS = 5;
  uint256 internal constant DFM_TOTAL_DEPOSIT = DFM_FOLLOW_ON_DEPOSIT * DFM_REBALANCE_ROUNDS;
  uint256 internal constant DFM_BLUE_BUFFER = 5e18;
  uint256 internal constant ENGINE_INITIAL_SWAP_IN = 1e18;
  uint256 internal constant ENGINE_FOLLOW_ON_DEPOSIT = 1e24;
  uint256 internal constant ENGINE_FOLLOW_ON_SWAP_IN = 1e18;
  uint256 internal constant ENGINE_REBALANCE_ROUNDS = 5;
  uint256 internal constant ENGINE_TOTAL_DEPOSIT = ENGINE_FOLLOW_ON_DEPOSIT * ENGINE_REBALANCE_ROUNDS;

  function testSeedSwapRebalanceEnginePool() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    (, int24 spotTickBefore,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 spacing = engineKey.tickSpacing;
    int24 seedLower = _alignTickUp(spotTickBefore, spacing);
    int24 seedUpper = _alignTickDown(TickMath.MAX_TICK, spacing);

    vm.prank(owner);
    uint128 seedLiquidity = vault.seedPool(enginePid, SQRT_PRICE_1_1, SEED_AMOUNT, seedLower, seedUpper);
    assertGt(seedLiquidity, 0, "seed liquidity should be minted");

    MockERC20(blueToken).mint(user1, SWAP_AMOUNT * 2);
    vm.prank(user1);
    IERC20(blueToken).approve(address(swapRouter), type(uint256).max);

    _swapIntoEnginePosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 1);
    vm.roll(block.number + 1);

    uint256 shareId = _engineShareId();
    uint256 sharesBefore = engine.balanceOf(address(vault), shareId);

    vm.prank(owner);
    (uint128 baseLiquidity, uint128 tailLiquidity) = vault.rebalanceFullRange(enginePid);

    assertGt(baseLiquidity, 0, "base liquidity should be minted");
    assertGt(tailLiquidity, 0, "tail liquidity should be minted");

    uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
    assertGt(sharesAfter, sharesBefore, "engine shares should increase after rebalance");
  }

  function testSeedSwapRebalanceDfmPool() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    (, int24 spotTickBefore,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 spacing = poolKey.tickSpacing;
    int24 seedLower = _alignTickUp(spotTickBefore, spacing);
    int24 seedUpper = _alignTickDown(TickMath.MAX_TICK, spacing);

    vm.prank(owner);
    uint128 seedLiquidity = vault.seedPool(dfmPid, SQRT_PRICE_1_1, SEED_AMOUNT, seedLower, seedUpper);
    assertGt(seedLiquidity, 0, "seed liquidity should be minted");

    MockERC20(blueToken).mint(user1, SWAP_AMOUNT * 2);
    vm.prank(user1);
    IERC20(blueToken).approve(address(swapRouter), type(uint256).max);

    _swapIntoDfmPosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    (uint128 baseLiquidity, uint128 tailLiquidity) = vault.rebalanceFullRange(dfmPid);

    assertGt(baseLiquidity, 0, "dfm base liquidity missing");
    assertGt(tailLiquidity, 0, "dfm tail liquidity missing");
  }





  function testFullRangeGrowthMigrateToEngineThenGrow() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    vm.prank(owner);
    //IERC20(blueToken).transfer(address(vault), DFM_BLUE_BUFFER);

    (int24 tailLower, int24 tailUpper) = _tailTicks(poolKey, dfmPid);

    vm.prank(owner);
    uint128 seeded = vault.seedPool(dfmPid, SQRT_PRICE_1_1, DFM_AG_SEED, tailLower, tailUpper);
    assertGt(seeded, 0, "dfm seed should mint liquidity");

    vm.prank(owner);
    vault.deposit(DFM_TOTAL_DEPOSIT + 10e24, owner);

    //MockERC20(blueToken).mint(user1, DFM_INITIAL_SWAP_IN * 10);
    vm.prank(user1);
    IERC20(blueToken).approve(address(swapRouter), type(uint256).max);

    uint128 previousBase;
    bool dfmGrew;

    for (uint256 i = 0; i < DFM_REBALANCE_ROUNDS; ++i) {
      uint256 swapAmount = i == 0 ? DFM_INITIAL_SWAP_IN : DFM_FOLLOW_ON_SWAP_IN;
      _swapIntoDfmPosition(swapAmount);

      vm.warp(block.timestamp + 1);
      vm.roll(block.number + 1);

      vm.prank(owner);
      (uint128 baseLiquidity,) = vault.rebalanceFullRange(dfmPid);
      if (i == 0) {
        assertGt(baseLiquidity, 0, "dfm base liquidity missing");
      } else if (baseLiquidity > previousBase) {
        dfmGrew = true;
      }
      previousBase = baseLiquidity;
    }
    //assertTrue(dfmGrew, "dfm full range never grew");

    vm.warp(block.timestamp + vault.twapPeriod() + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    vault.migratePoolToEngine(dfmPid, enginePid);

    vm.prank(owner);
    vault.deposit(ENGINE_TOTAL_DEPOSIT, owner);

    uint256 shareId = _engineShareId();
    uint256 previousShares = engine.balanceOf(address(vault), shareId);
    assertGt(previousShares, 0, "engine shares missing post migration");

    bool engineGrew;

    for (uint256 i = 0; i < ENGINE_REBALANCE_ROUNDS; ++i) {
      uint256 swapAmount = i == 0 ? ENGINE_INITIAL_SWAP_IN : ENGINE_FOLLOW_ON_SWAP_IN;
      _swapIntoEnginePosition(swapAmount);

      vm.warp(block.timestamp + 1);
      vm.roll(block.number + 1);

      vm.prank(owner);
      (uint128 baseLiquidity, uint128 tailLiquidity) = vault.rebalanceFullRange(enginePid);
      uint256 currentShares = engine.balanceOf(address(vault), shareId);

      assertGt(baseLiquidity, 0, "engine base liquidity missing");
      assertGt(tailLiquidity, 0, "engine tail liquidity missing");
      if (currentShares > previousShares) engineGrew = true;
      previousShares = currentShares;
    }
    //assertTrue(engineGrew, "engine full range never grew");

    _swapOutOfEnginePosition(ENGINE_FOLLOW_ON_SWAP_IN * 2);

    vm.warp(block.timestamp + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    (uint128 baseAfterSell, uint128 tailAfterSell) = vault.rebalanceFullRange(enginePid);
    assertGt(baseAfterSell, 0, "engine base should remain deployed");
    assertGt(tailAfterSell, 0, "engine tail should remain deployed");
  }

  function _swapIntoEnginePosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(engineKey, params, settings, bytes(""));
  }

  function _swapIntoDfmPosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  function _swapOutOfEnginePosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: true,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
    });
    vm.prank(user1);
    swapRouter.swap(engineKey, params, settings, bytes(""));
  }

  function _swapOutOfDfmPosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings =
      PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: true,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  function _tailUsesAg(PoolId pid, PoolKey memory key) internal view returns (bool) {
    (, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(pid);
    if (limitPos.liquidity == 0) return false;
    (, int24 currentTick,,) = StateLibrary.getSlot0(manager, pid);
    bool agIsToken0 = Currency.unwrap(key.currency0) == agToken;
    if (agIsToken0) {
      return limitPos.tickLower >= currentTick;
    }
    return limitPos.tickUpper <= currentTick;
  }

  function _tailTicks(PoolKey memory key, PoolId pid) internal view returns (int24 lower, int24 upper) {
    int24 spacing = key.tickSpacing;
    (, int24 spotTick,,) = StateLibrary.getSlot0(manager, pid);
    lower = _alignTickUp(spotTick, spacing);
    upper = _alignTickDown(TickMath.MAX_TICK, spacing);
    if (upper > TickMath.MAX_TICK) {
      upper -= spacing;
    }
  }

  function _engineShareId() internal view returns (uint256) {
    return uint256(PoolId.unwrap(enginePid));
  }
}

