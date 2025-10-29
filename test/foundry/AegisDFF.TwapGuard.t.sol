// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";
import { Permit2 } from "permit2/src/Permit2.sol";

import { console2 } from "forge-std/console2.sol";
import { AegisDFF } from "../../contracts/AegisDFF.sol";
import { TruncGeoOracleMulti } from "aegis-dfm/TruncGeoOracleMulti.sol";

contract AegisDFFTwapGuardTest is Base_Test {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  uint256 internal constant LARGE_SWAP = 5e21;
  uint256 internal constant SMALL_SWAP = 1e20;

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

    vault = new AegisDFF(IERC20Metadata(agToken), "Guard", permit2Contract, block.timestamp, manager);
    vault.setSpotHook(address(spot), true);
    vault.addPool(poolKey);

    MockERC20(agToken).mint(address(vault), 1_000e18);
    MockERC20(blueToken).mint(address(vault), 1_000e18);

    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vault.approvePermit2Token(blueToken, type(uint160).max, type(uint48).max);

    pid = poolId;
    _primeVault();
  }

  function test_RebalanceRevertsWhenTwapDeviationExceedsMaxTicks() public {
    vault.setPriceGuard(60, 5);
    vm.warp(block.timestamp + 61);
    _swap(true, LARGE_SWAP);
    TruncGeoOracleMulti oracle = TruncGeoOracleMulti(address(spot.truncGeoOracle()));
    (int24 twapTick,) = oracle.consult(poolKey, 60);
    (, int24 spotTick,,) = StateLibrary.getSlot0(manager, pid);
    console2.log("=== twap guard positive deviation ===");
    console2.log("twap tick");
    console2.logInt(twapTick);
    console2.log("spot tick");
    console2.logInt(spotTick);
    console2.log("max deviation ticks");
    console2.logUint(5);
    vm.expectRevert(abi.encodeWithSelector(AegisDFF.HighVolatility.selector, twapTick, spotTick, 5));
    vault.rebalanceFullRange(pid, 1e18);
    console2.log("==> guard blocked rebalance on positive deviation");
  }

  function test_RebalanceRevertsForNegativeDeviation() public {
    vault.setPriceGuard(60, 5);
    vm.warp(block.timestamp + 61);
    _swap(false, LARGE_SWAP);
    TruncGeoOracleMulti oracle = TruncGeoOracleMulti(address(spot.truncGeoOracle()));
    (int24 twapTick,) = oracle.consult(poolKey, 60);
    (, int24 spotTick,,) = StateLibrary.getSlot0(manager, pid);
    console2.log("=== twap guard negative deviation ===");
    console2.log("twap tick");
    console2.logInt(twapTick);
    console2.log("spot tick");
    console2.logInt(spotTick);
    console2.log("max deviation ticks");
    console2.logUint(5);
    vm.expectRevert(abi.encodeWithSelector(AegisDFF.HighVolatility.selector, twapTick, spotTick, 5));
    vault.rebalanceFullRange(pid, 1e18);
    console2.log("==> guard blocked rebalance on negative deviation");
  }

  function test_RebalanceSucceedsWithinGuard() public {
    vault.setPriceGuard(60, 500);
    vm.warp(block.timestamp + 61);
    _swap(true, SMALL_SWAP);
    (uint128 baseLiq,) = vault.rebalanceFullRange(pid, 1e18);
    assertGt(baseLiq, 0, "base liquidity missing");
    console2.log("=== twap guard within threshold ===");
    console2.log("base liquidity after guarded rebalance");
    console2.logUint(baseLiq);
    console2.log("==> guard allows rebalance when deviation within range");
  }

  function test_RebalanceBypassesGuardWhenDisabled() public {
    vault.setPriceGuard(0, 0);
    vm.warp(block.timestamp + 61);
    _swap(true, LARGE_SWAP);
    vault.rebalanceFullRange(pid, 1e18);
    console2.log("=== twap guard disabled ===");
    console2.log("==> rebalance succeeded without guard enforcement");
  }

  function _primeVault() internal {
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 lower, int24 upper) = _tailTicks(poolKey, pid);
    vault.seedPool(pid, sqrtPrice, 2e18, lower, upper);
    //vault.mintArbitraryRange(pid, -180, -120, 120, 180, 1e18);
    console2.log("Primed vault with seed and initial mint");
    console2.log("seed ticks");
    console2.logInt(lower);
    console2.logInt(upper);
  }

  function _swap(bool zeroForOne, uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: zeroForOne,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
    });
    console2.log("executing swap in guard test");
    console2.log("direction zeroForOne");
    console2.logBool(zeroForOne);
    console2.log("amount specified");
    console2.logUint(amount);
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  function _tailTicks(PoolKey memory key, PoolId id) internal view returns (int24 lower, int24 upper) {
    (, int24 tick,,) = StateLibrary.getSlot0(manager, id);
    int24 spacing = key.tickSpacing;
    lower = _nextTickBelow(tick, spacing);
    upper = _nextTickAbove(tick, spacing);
  }

  function _nextTickAbove(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick + spacing;
    return tick >= 0 ? tick - remainder + spacing : tick - remainder;
  }

  function _nextTickBelow(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick - spacing;
    return tick >= 0 ? tick - remainder : tick - remainder - spacing;
  }
}
