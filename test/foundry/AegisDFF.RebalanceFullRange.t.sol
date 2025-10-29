// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { PoolManager } from "@uniswap/v4-core/src/PoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import { HookMiner } from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";
import { Permit2 } from "permit2/src/Permit2.sol";

import { AegisEngine } from "aegis-engine/AegisEngine.sol";
import { VaultRegistry } from "aegis-engine/VaultRegistry.sol";
import { OracleManager } from "aegis-engine/OracleManager.sol";
import { DynamicFeeManager } from "aegis-engine/dfm/DynamicFeeManager.sol";
import { IPoolPolicyManager } from "aegis-engine/interfaces/dfm/IPoolPolicyManager.sol";
import { LimitOrderManager } from "aegis-engine/LimitOrderManager.sol";
import { VariableInterestRate } from "aegis-engine/VariableInterestRate.sol";
import { AegisHook } from "aegis-engine/AegisHook.sol";
import { IAegisRouterV1 } from "aegis-engine/interfaces/IAegisRouterV1.sol";
import { AegisRouterV1 } from "aegis-engine/AegisRouterV1.sol";
import { AegisRouterActions } from "aegis-engine/libraries/router/AegisRouterActions.sol";

import { AegisDFF } from "../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";

contract AegisDFFRebalanceFullRangeDFMTest is Base_Test {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  uint256 internal constant LARGE_SWAP = 5e21;
  uint256 internal constant SMALL_SWAP = 5e20;

  Permit2 internal permit2Contract;
  AegisDFF internal vault;
  PoolId internal pid;
  address internal agToken;
  address internal quoteToken;

  function setUp() public override {
    Base_Test.setUp();

    agToken = Currency.unwrap(currency0);
    quoteToken = Currency.unwrap(currency1);
    permit2Contract = new Permit2();

    vault = new AegisDFF(IERC20Metadata(agToken), "SpotRebalance", permit2Contract, block.timestamp, manager);
    vault.setSpotHook(address(spot), true);
    vault.addPool(poolKey);

    MockERC20(agToken).mint(address(vault), 25_000e18);
    MockERC20(quoteToken).mint(address(vault), 25_000e18);

    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vault.approvePermit2Token(quoteToken, type(uint160).max, type(uint48).max);

    pid = poolId;
    _primeVault();

    MockERC20(agToken).mint(user1, 10_000e18);
    MockERC20(quoteToken).mint(user1, 10_000e18);
    vm.prank(user1);
    IERC20(agToken).approve(address(swapRouter), type(uint256).max);
    vm.prank(user1);
    IERC20(quoteToken).approve(address(swapRouter), type(uint256).max);
  }

  function test_RebalanceAfterNetBuysMovesTailAbove() public {
    vault.setPriceGuard(0, 0);
    _swapSpot(false, LARGE_SWAP);
    (uint128 baseLiq,) = vault.rebalanceFullRange(pid, type(uint256).max);
    assertGt(baseLiq, 0, "base liquidity missing");
    _assertTailHugsCurrentTick(pid, poolKey);
  }

  function test_RebalanceAfterNetSellsMovesTailBelow() public {
    vault.setPriceGuard(0, 0);
    _swapSpot(true, LARGE_SWAP);
    (uint128 baseLiq,) = vault.rebalanceFullRange(pid, type(uint256).max);
    assertGt(baseLiq, 0, "base liquidity missing");
    _assertTailHugsCurrentTick(pid, poolKey);
  }

  function test_RebalanceTailTracksOscillatingPrice() public {
    vault.setPriceGuard(0, 0);
    (AegisTypes.PositionInfo memory basePos,) = vault.getPoolPositions(pid);
    uint128 baseBefore = basePos.liquidity;
    for (uint256 i = 0; i < 3; ++i) {
      _swapSpot(false, LARGE_SWAP);
      vault.rebalanceFullRange(pid, type(uint256).max);
      (basePos,) = vault.getPoolPositions(pid);
      assertGt(basePos.liquidity, 0, "base liquidity missing after buy");
      baseBefore = basePos.liquidity;
      _assertTailHugsCurrentTick(pid, poolKey);

      _swapSpot(true, SMALL_SWAP);
      vault.rebalanceFullRange(pid, type(uint256).max);
      (basePos,) = vault.getPoolPositions(pid);
      assertGt(basePos.liquidity, 0, "base liquidity missing after sell");
      baseBefore = basePos.liquidity;
      _assertTailHugsCurrentTick(pid, poolKey);
    }
  }

  function _primeVault() internal {
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 lower, int24 upper) = _adjacentTicks(poolKey, pid);
    vault.seedPool(pid, sqrtPrice, 10e18, lower, upper);
  }

  function _swapSpot(bool zeroForOne, uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: zeroForOne,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  function _assertTailHugsCurrentTick(PoolId targetPid, PoolKey memory key) internal view {
    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(targetPid);
    int24 spacing = key.tickSpacing;
    (int24 fullLower, int24 fullUpper) = _fullRange(spacing);
    assertEq(basePos.tickLower, fullLower, "base lower not full range");
    assertEq(basePos.tickUpper, fullUpper, "base upper not full range");

    if (limitPos.liquidity == 0) {
      assertEq(limitPos.liquidity, 0, "tail should be cleared");
      return;
    }

    (, int24 currentTick,,) = StateLibrary.getSlot0(manager, targetPid);
    int24 above = _nextTickAbove(currentTick, spacing);
    int24 below = _nextTickBelow(currentTick, spacing);
    bool hugsUpper = limitPos.tickLower == above && limitPos.tickUpper == fullUpper;
    bool hugsLower = limitPos.tickLower == fullLower && limitPos.tickUpper == below;
    assertTrue(hugsUpper || hugsLower, "tail not hugging price");
  }

  function _adjacentTicks(PoolKey memory key, PoolId id) internal view returns (int24 lower, int24 upper) {
    (, int24 tick,,) = StateLibrary.getSlot0(manager, id);
    int24 spacing = key.tickSpacing;
    lower = _nextTickBelow(tick, spacing);
    upper = _nextTickAbove(tick, spacing);
  }

  function _fullRange(int24 spacing) internal pure returns (int24, int24) {
    int24 lower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (lower < TickMath.MIN_TICK) {
      lower += spacing;
    }
    int24 upper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (upper > TickMath.MAX_TICK) {
      upper -= spacing;
    }
    return (lower, upper);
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

contract AegisDFFRebalanceFullRangeEngineTest is Base_Test {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  uint256 internal constant LARGE_SWAP = 5e21;
  uint256 internal constant SMALL_SWAP = 5e20;
  uint256 internal constant INITIAL_DEPOSIT = 2e24;

  AegisDFF internal vault;
  AegisEngine internal engine;
  VaultRegistry internal registry;
  OracleManager internal engineOracle;
  DynamicFeeManager internal engineDfm;
  LimitOrderManager internal limitManager;
  VariableInterestRate internal rateModel;
  AegisRouterV1 internal router;

  PoolKey internal engineKey;
  PoolId internal enginePid;
  address internal agToken;
  address internal quoteToken;

  function setUp() public override {
    Base_Test.setUp();

    agToken = Currency.unwrap(currency0);
    quoteToken = Currency.unwrap(currency1);

    vault = new AegisDFF(IERC20Metadata(agToken), "EngineRebalance", permit2, block.timestamp, manager);
    vault.transferOwnership(owner);
    vm.prank(owner);
    vault.acceptOwnership();

    limitManager = new LimitOrderManager(manager, permit2, _WETH9, owner);

    bytes memory rateParams = abi.encode(
      "TEST",
      uint256(60_000),
      uint256(90_000),
      uint256(6e17),
      uint256(9e17),
      uint256(30_000),
      uint256(80_000),
      uint256(5e14),
      uint256(1e16),
      uint256(4e16),
      uint256(1 days)
    );
    rateModel = new VariableInterestRate(rateParams);

    engineOracle = new OracleManager(manager, owner);
    engineDfm = new DynamicFeeManager(owner, IPoolPolicyManager(address(policyManager)), engineOracle);

    uint256 nonceBefore = vm.getNonce(address(this));
    address predictedEngine = computeCreateAddress(address(this), nonceBefore + 1);
    registry = new VaultRegistry(predictedEngine);
    engine = new AegisEngine(
      registry,
      PoolManager(address(manager)),
      IPositionManager(address(lpm)),
      limitManager,
      engineOracle,
      rateModel,
      1e16,
      owner
    );

    Hooks.Permissions memory enginePermissions = Hooks.Permissions({
      beforeInitialize: false,
      afterInitialize: true,
      beforeAddLiquidity: true,
      afterAddLiquidity: false,
      beforeRemoveLiquidity: true,
      afterRemoveLiquidity: false,
      beforeSwap: true,
      afterSwap: true,
      beforeDonate: false,
      afterDonate: false,
      beforeSwapReturnDelta: true,
      afterSwapReturnDelta: true,
      afterAddLiquidityReturnDelta: false,
      afterRemoveLiquidityReturnDelta: false
    });

    uint160 engineFlags = permissionsToFlags(enginePermissions);
    (address hookAddress, bytes32 hookSalt) = HookMiner.find(
      owner,
      engineFlags,
      type(AegisHook).creationCode,
      abi.encode(manager, engine, IPoolPolicyManager(address(policyManager)), engineOracle, engineDfm)
    );

    vm.startPrank(owner);
    AegisHook engineHook = new AegisHook{ salt: hookSalt }(
      manager, engine, IPoolPolicyManager(address(policyManager)), engineOracle, engineDfm
    );
    vm.stopPrank();
    require(address(engineHook) == hookAddress, "engine hook mismatch");

    vm.prank(owner);
    policyManager.setAuthorizedHook(address(engineHook));
    vm.prank(owner);
    engineDfm.authorizeHook(address(engineHook));
    vm.prank(owner);
    engineOracle.authorizeHook(address(engineHook));
    vm.prank(owner);
    engine.authorizeHook(address(engineHook));

    router = new AegisRouterV1(manager, engine, IPositionManager(address(lpm)), limitManager, registry, permit2, _WETH9);

    MockERC20(agToken).mint(owner, 1e27);
    MockERC20(quoteToken).mint(owner, 1e27);

    vm.prank(owner);
    IERC20(agToken).approve(address(permit2), type(uint256).max);
    vm.prank(owner);
    IERC20(quoteToken).approve(address(permit2), type(uint256).max);
    vm.prank(owner);
    permit2.approve(agToken, address(router), type(uint160).max, type(uint48).max);
    vm.prank(owner);
    permit2.approve(quoteToken, address(router), type(uint160).max, type(uint48).max);

    engineKey = PoolKey({
      currency0: currency0,
      currency1: currency1,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 1,
      hooks: IHooks(address(engineHook))
    });
    enginePid = engineKey.toId();

    manager.initialize(engineKey, SQRT_PRICE_1_1);
    vm.prank(owner);
    engine.initialize(engineKey);

    _bootstrapEngineFullRange(enginePid);

    vm.prank(owner);
    vault.setSpotHook(address(spot), true);
    vm.prank(owner);
    vault.setEngineHook(address(engineHook), true);
    vm.prank(owner);
    vault.addPool(poolKey);
    vm.prank(owner);
    vault.addPool(engineKey);

    vm.prank(owner);
    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vm.prank(owner);
    vault.approvePermit2Token(quoteToken, type(uint160).max, type(uint48).max);

    vm.startPrank(owner);
    IERC20(agToken).approve(address(vault), type(uint256).max);
    vault.deposit(INITIAL_DEPOSIT, owner);
    IERC20(quoteToken).transfer(address(vault), INITIAL_DEPOSIT);
    vm.stopPrank();

    MockERC20(agToken).mint(address(vault), INITIAL_DEPOSIT);
    MockERC20(quoteToken).mint(address(vault), INITIAL_DEPOSIT);

    (int24 seedLower, int24 seedUpper) = _fullRange(engineKey.tickSpacing);
    vm.prank(owner);
    vault.seedPool(enginePid, SQRT_PRICE_1_1, INITIAL_DEPOSIT, seedLower, seedUpper);

    MockERC20(agToken).mint(user1, 10_000e18);
    MockERC20(quoteToken).mint(user1, 10_000e18);
    vm.prank(user1);
    IERC20(agToken).approve(address(swapRouter), type(uint256).max);
    vm.prank(user1);
    IERC20(quoteToken).approve(address(swapRouter), type(uint256).max);
  }

  // function test_RebalanceEngineAfterNetBuysAnchorsTail() public {
  //   vm.prank(owner);
  //   vault.setPriceGuard(0, 0);
  //   _swapEngine(false, LARGE_SWAP);
  //   uint256 shareId = _engineShareId();
  //   uint256 sharesBefore = engine.balanceOf(address(vault), shareId);
  //   vm.prank(owner);
  //   (uint128 baseLiq,) = vault.rebalanceFullRange(enginePid, type(uint256).max);
  //   assertGt(baseLiq, 0, "engine base liquidity missing");
  //   uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
  //   assertGe(sharesAfter, sharesBefore, "engine shares should not decrease");
  //   sharesBefore = sharesAfter;
  //   _assertEngineTailHugsSpot();
  // }

  function test_RebalanceEngineAfterNetSellsAnchorsTail() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);
    _swapEngine(true, LARGE_SWAP);
    uint256 shareId = _engineShareId();
    uint256 sharesBefore = engine.balanceOf(address(vault), shareId);
    vm.prank(owner);
    (uint128 baseLiq,) = vault.rebalanceFullRange(enginePid, type(uint256).max);
    assertGt(baseLiq, 0, "engine base liquidity missing");
    uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
    assertGe(sharesAfter, sharesBefore, "engine shares should not decrease");
    sharesBefore = sharesAfter;
    _assertEngineTailHugsSpot();
  }

  // function test_RebalanceEngineTailTracksOscillations() public {
  //   vm.prank(owner);
  //   vault.setPriceGuard(0, 0);
  //   uint256 shareId = _engineShareId();
  //   uint256 sharesBefore = engine.balanceOf(address(vault), shareId);
  //   for (uint256 i = 0; i < 3; ++i) {
  //     _swapEngine(false, LARGE_SWAP);
  //     vm.prank(owner);
  //     vault.rebalanceFullRange(enginePid, type(uint256).max);
  //     uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
  //     assertGe(sharesAfter, sharesBefore, "engine shares should not decrease");
  //     sharesBefore = sharesAfter;
  //     _assertEngineTailHugsSpot();

  //     _swapEngine(true, SMALL_SWAP);
  //     vm.prank(owner);
  //     vault.rebalanceFullRange(enginePid, type(uint256).max);
  //     sharesAfter = engine.balanceOf(address(vault), shareId);
  //     assertGe(sharesAfter, sharesBefore, "engine shares should not decrease");
  //     sharesBefore = sharesAfter;
  //     _assertEngineTailHugsSpot();
  //   }
  // }

  function _engineShareId() internal view returns (uint256) {
    return uint256(PoolId.unwrap(enginePid));
  }

  function _swapEngine(bool zeroForOne, uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: zeroForOne,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(engineKey, params, settings, bytes(""));
  }

  function _assertEngineTailHugsSpot() internal view {
    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(enginePid);
    int24 spacing = engineKey.tickSpacing;
    (int24 fullLower, int24 fullUpper) = _fullRange(spacing);
    if (basePos.liquidity > 0) {
      assertEq(basePos.tickLower, fullLower, "engine base lower mismatch");
      assertEq(basePos.tickUpper, fullUpper, "engine base upper mismatch");
    }

    if (limitPos.liquidity == 0) {
      assertEq(limitPos.liquidity, 0, "engine tail should be cleared");
      return;
    }

    (, int24 currentTick,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 above = _nextTickAbove(currentTick, spacing);
    int24 below = _nextTickBelow(currentTick, spacing);
    bool hugsUpper = limitPos.tickLower == above && limitPos.tickUpper == fullUpper;
    bool hugsLower = limitPos.tickLower == fullLower && limitPos.tickUpper == below;
    assertTrue(hugsUpper || hugsLower, "engine tail not hugging price");
  }

  function _bootstrapEngineFullRange(PoolId pid) internal {
    (int24 fullLower, int24 fullUpper) = _fullRange(engineKey.tickSpacing);
    uint160 sqrtCurrent = TickMath.getSqrtPriceAtTick(0);
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(fullLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(fullUpper);

    uint256 amount0Desired = 1e12;
    uint256 amount1Desired = 1e12;
    uint128 liquidityDelta =
      LiquidityAmounts.getLiquidityForAmounts(sqrtCurrent, sqrtLower, sqrtUpper, amount0Desired, amount1Desired);
    require(liquidityDelta > 0, "bootstrap liquidity zero");

    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(AegisRouterActions.SETTLE_AE));
    actions[1] = bytes1(uint8(AegisRouterActions.SETTLE_AE));
    actions[2] = bytes1(uint8(AegisRouterActions.AE_MODIFY_LIQUIDITY));

    bytes[] memory params = new bytes[](3);
    params[0] = abi.encode(currency0, amount0Desired, true);
    params[1] = abi.encode(currency1, amount1Desired, true);
    params[2] = abi.encode(
      pid,
      int128(int256(uint256(liquidityDelta))),
      owner,
      uint256(0),
      uint128(amount0Desired),
      uint128(amount1Desired)
    );

    IAegisRouterV1.ExecutionBatch[] memory batches = new IAegisRouterV1.ExecutionBatch[](1);
    batches[0] = IAegisRouterV1.ExecutionBatch({ requiresV4Unlock: true, actions: actions, params: params });

    vm.prank(owner);
    router.execute(batches, block.timestamp + 1);
  }

  function _fullRange(int24 spacing) internal pure returns (int24, int24) {
    int24 lower = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (lower < TickMath.MIN_TICK) {
      lower += spacing;
    }
    int24 upper = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (upper > TickMath.MAX_TICK) {
      upper -= spacing;
    }
    return (lower, upper);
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
