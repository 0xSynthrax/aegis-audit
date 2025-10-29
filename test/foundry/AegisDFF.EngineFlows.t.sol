// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolManager } from "@uniswap/v4-core/src/PoolManager.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { HookMiner } from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { AegisDFF } from "../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";

import { AegisEngine } from "aegis-engine/AegisEngine.sol";
import { VaultRegistry } from "aegis-engine/VaultRegistry.sol";
import { OracleManager } from "aegis-engine/OracleManager.sol";
import { DynamicFeeManager } from "aegis-engine/dfm/DynamicFeeManager.sol";
import { IPoolPolicyManager } from "aegis-engine/interfaces/dfm/IPoolPolicyManager.sol";
import { LimitOrderManager } from "aegis-engine/LimitOrderManager.sol";
import { VariableInterestRate } from "aegis-engine/VariableInterestRate.sol";
import { AegisHook } from "aegis-engine/AegisHook.sol";
import { AegisRouterV1 } from "aegis-engine/AegisRouterV1.sol";
import { IAegisRouterV1 } from "aegis-engine/interfaces/IAegisRouterV1.sol";
import { AegisRouterActions } from "aegis-engine/libraries/router/AegisRouterActions.sol";
import { IAegisErrors } from "../../contracts/interfaces/IAegisErrors.sol";
import { console2 } from "forge-std/console2.sol";

contract AegisDFFEngineFlowsTest is Base_Test {
  using SafeERC20 for IERC20;
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  AegisDFF internal vault;
  AegisEngine internal engine;
  VaultRegistry internal registry;
  OracleManager internal engineOracle;
  DynamicFeeManager internal engineDfm;
  LimitOrderManager internal limitManager;
  VariableInterestRate internal rateModel;
  AegisHook internal engineHook;
  AegisRouterV1 internal router;

  PoolKey internal engineKey;
  PoolId internal enginePid;

  address internal agToken;
  address internal blueToken;

  uint256 internal constant INITIAL_DEPOSIT = 2e24;
  uint256 internal constant NON_AG_BUFFER = 5e24;
  uint256 internal constant ENGINE_EXTRA_DEPOSIT = 1e24;
  uint256 internal constant ENGINE_MINT_BUDGET = 8e23;
  uint256 internal constant MIN_WITHDRAW_RATIO_BPS = 4000; // 40%

  function setUp() public virtual override {
    super.setUp();

    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);

    vault = new AegisDFF(IERC20Metadata(agToken), "EngineVault", permit2, block.timestamp, manager);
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
    engineHook = new AegisHook{ salt: hookSalt }(
      manager,
      engine,
      IPoolPolicyManager(address(policyManager)),
      engineOracle,
      engineDfm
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
    MockERC20(blueToken).mint(owner, 1e27);

    vm.prank(owner);
    IERC20(agToken).approve(address(permit2), type(uint256).max);
    vm.prank(owner);
    IERC20(blueToken).approve(address(permit2), type(uint256).max);
    vm.prank(owner);
    permit2.approve(agToken, address(router), type(uint160).max, type(uint48).max);
    vm.prank(owner);
    permit2.approve(blueToken, address(router), type(uint160).max, type(uint48).max);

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

    _bootstrapEngineFullRange();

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
    vault.approvePermit2Token(blueToken, type(uint160).max, type(uint48).max);

    vm.startPrank(owner);
    IERC20(agToken).approve(address(vault), type(uint256).max);
    uint256 mintedShares = vault.deposit(INITIAL_DEPOSIT, owner);
    assertEq(mintedShares, INITIAL_DEPOSIT, "shares minted mismatch");
    IERC20(blueToken).safeTransfer(address(vault), NON_AG_BUFFER);
    vm.stopPrank();
  }

  function _engineShareId() internal view returns (uint256) {
    return uint256(PoolId.unwrap(enginePid));
  }

  function _bootstrapEngineFullRange() internal {
    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(engineKey.tickSpacing);
    uint160 sqrtCurrent = TickMath.getSqrtPriceAtTick(0);
    uint160 sqrtLower = TickMath.getSqrtPriceAtTick(fullLower);
    uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(fullUpper);

    uint256 amount0Desired = 1e12;
    uint256 amount1Desired = 1e12;
    uint128 liquidityDelta =
      LiquidityAmounts.getLiquidityForAmounts(sqrtCurrent, sqrtLower, sqrtUpper, amount0Desired, amount1Desired);
    require(liquidityDelta > 0, "bootstrap liquidity zero");
    require(amount0Desired <= type(uint128).max, "amount0 too large");
    require(amount1Desired <= type(uint128).max, "amount1 too large");

    bytes memory actions = new bytes(3);
    actions[0] = bytes1(uint8(AegisRouterActions.SETTLE_AE));
    actions[1] = bytes1(uint8(AegisRouterActions.SETTLE_AE));
    actions[2] = bytes1(uint8(AegisRouterActions.AE_MODIFY_LIQUIDITY));

    bytes[] memory params = new bytes[](3);
    params[0] = abi.encode(currency0, amount0Desired, true);
    params[1] = abi.encode(currency1, amount1Desired, true);
    params[2] = abi.encode(
      enginePid,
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

  function _fullRangeTicks(int24 spacing) internal pure returns (int24 minTick, int24 maxTick) {
    minTick = _alignTickDown(TickMath.MIN_TICK, spacing);
    if (minTick < TickMath.MIN_TICK) {
      minTick += spacing;
    }
    maxTick = _alignTickUp(TickMath.MAX_TICK, spacing);
    if (maxTick > TickMath.MAX_TICK) {
      maxTick -= spacing;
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

  function _primeEngine() internal {
    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(engineKey.tickSpacing);
    vm.prank(owner);
    vault.seedPool(enginePid, SQRT_PRICE_1_1, INITIAL_DEPOSIT, fullLower, fullUpper);
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid, type(uint256).max);
  }

  function testEngineSeedAndTotalAssets() public {
    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(engineKey.tickSpacing);
    uint256 blueBalance = IERC20(blueToken).balanceOf(address(vault));
    if (blueBalance < NON_AG_BUFFER) {
      vm.prank(owner);
      IERC20(blueToken).safeTransfer(address(vault), NON_AG_BUFFER - blueBalance);
    }
    vm.prank(owner);
    uint128 liquidity = vault.seedPool(enginePid, SQRT_PRICE_1_1, INITIAL_DEPOSIT, fullLower, fullUpper);
    assertGt(liquidity, 0, "engine liquidity not minted");

    uint256 shareId = _engineShareId();
    assertEq(engine.balanceOf(address(vault), shareId), 0, "engine shares should not mint on seed");

    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) =
      vault.getPoolPositions(enginePid);
    assertEq(basePos.liquidity, liquidity, "vault base liquidity mismatch");
    assertEq(basePos.tickLower, fullLower, "vault base lower mismatch");
    assertEq(basePos.tickUpper, fullUpper, "vault base upper mismatch");
    assertEq(limitPos.liquidity, 0, "vault limit position should start empty");

    (uint128 onChainLiquidity,,) = StateLibrary.getPositionInfo(
      manager, enginePid, address(vault), TickMath.MIN_TICK, TickMath.MAX_TICK, bytes32(0)
    );
    assertGt(onChainLiquidity, 0, "engine position mismatch");

    assertGt(vault.totalAssets(), 0, "total assets should include engine value");
  }

  function testRedeemFromEnginePositionsEqual() public {
    _primeEngine();

    address receiver = makeAddr("receiver-equal");
    uint256 ownerShares = vault.balanceOf(owner);
    assertGt(ownerShares, 0, "owner shares missing");

    vm.prank(owner);
    vault.redeemFromPositions(ownerShares / 2, receiver, owner);

    assertGt(IERC20(agToken).balanceOf(receiver), 0, "receiver AG missing");
    assertGt(IERC20(blueToken).balanceOf(receiver), 0, "receiver non-AG missing");
  }

  function testWithdrawEngineToAssets() public {
    _primeEngine();

    address receiver = makeAddr("receiver-ag");
    uint256 ownerShares = vault.balanceOf(owner);
    uint256 assetsPreview = vault.previewRedeem(ownerShares / 2);

    vm.prank(owner);
    uint256 sharesBurned = vault.withdraw(assetsPreview, receiver, owner);
    uint256 receiverAg = IERC20(agToken).balanceOf(receiver);

    assertEq(sharesBurned, ownerShares / 2, "shares burned mismatch");
    assertEq(IERC20(blueToken).balanceOf(receiver), 0, "receiver should not receive non-AG");
    uint256 minAcceptable = (assetsPreview * MIN_WITHDRAW_RATIO_BPS) / 10_000;
    assertGe(receiverAg, minAcceptable, "receiver AG below tolerance");
  }

  function testWithdrawEngineToAssetsSmallPortion() public {
    _primeEngine();

    vm.startPrank(owner);
    vault.deposit(INITIAL_DEPOSIT * 5, owner);
    IERC20(blueToken).safeTransfer(address(vault), NON_AG_BUFFER * 5);
    vm.stopPrank();

    address receiver = makeAddr("receiver-ag-small");
    uint256 ownerShares = vault.balanceOf(owner);
    uint256 sharesSlice = ownerShares / 200; // 0.5%
    uint256 assetsPreview = vault.previewRedeem(sharesSlice);

    vm.prank(owner);
    uint256 sharesBurned = vault.withdraw(assetsPreview, receiver, owner);
    uint256 receiverAgSmall = IERC20(agToken).balanceOf(receiver);

    assertLe(sharesBurned, sharesSlice, "should not burn more than 0.5% shares");
    assertEq(IERC20(blueToken).balanceOf(receiver), 0, "receiver should not receive non-AG (small)");
    uint256 minAcceptableSmall = (assetsPreview * MIN_WITHDRAW_RATIO_BPS) / 10_000;
    assertGe(receiverAgSmall, minAcceptableSmall, "receiver AG below tolerance (small)");
  }

  function testMigrateDfmPoolToEngine() public {
    vm.prank(owner);
    vault.seedPool(poolId, SQRT_PRICE_1_1, 4e18, -120, 120);
    vm.prank(owner);
    vault.mintArbitraryRange(poolId, -180, -120, 120, 180, 3e18);

    uint256 shareId = _engineShareId();
    assertEq(engine.balanceOf(address(vault), shareId), 0, "engine should start empty");

    vm.warp(block.timestamp + vault.twapPeriod() + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    vault.migratePoolToEngine(poolId, enginePid);

    vm.expectRevert(IAegisErrors.UnknownPool.selector);
    vault.getPoolPositions(poolId);

    assertEq(vault.poolCount(), 1, "only engine pool should remain");
    assertGt(engine.balanceOf(address(vault), shareId), 0, "engine should hold migrated shares");

    uint256 totalAssetsAfter = vault.totalAssets();
    assertGt(totalAssetsAfter, 0, "total assets should remain positive");
  }

  function testMigrateDfmFullRangePoolToEngine() public {
    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(poolKey.tickSpacing);

    vm.prank(owner);
    uint128 seeded = vault.seedPool(poolId, SQRT_PRICE_1_1, 5e18, fullLower, fullUpper);
    assertGt(seeded, 0, "dfm full-range seed failed");

    (AegisTypes.PositionInfo memory baseBefore, AegisTypes.PositionInfo memory limitBefore) =
      vault.getPoolPositions(poolId);
    assertEq(baseBefore.tickLower, fullLower, "dfm base lower mismatch");
    assertEq(baseBefore.tickUpper, fullUpper, "dfm base upper mismatch");
    assertEq(limitBefore.liquidity, 0, "dfm limit position should be empty");

    vm.warp(block.timestamp + vault.twapPeriod() + 1);
    vm.roll(block.number + 1);

    vm.prank(owner);
    vault.migratePoolToEngine(poolId, enginePid);

    vm.expectRevert(IAegisErrors.UnknownPool.selector);
    vault.getPoolPositions(poolId);

    assertEq(vault.poolCount(), 1, "dfm pool should be removed after migration");
    uint256 shareId = _engineShareId();
    assertGt(engine.balanceOf(address(vault), shareId), 0, "engine should hold migrated liquidity");

    (AegisTypes.PositionInfo memory engineBase, AegisTypes.PositionInfo memory engineLimit) =
      vault.getPoolPositions(enginePid);
    assertEq(engineBase.liquidity, 0, "engine base slot should remain bookkeeping-only");
    assertEq(engineLimit.liquidity, 0, "engine limit slot should start empty post-migration");
  }

  function testEngineMintArbitraryRangeDepositsBase() public {
    uint256 shareId = _engineShareId();
    uint256 sharesBefore = engine.balanceOf(address(vault), shareId);

    vm.startPrank(owner);
    IERC20(agToken).safeTransfer(address(vault), ENGINE_EXTRA_DEPOSIT);
    IERC20(blueToken).safeTransfer(address(vault), ENGINE_EXTRA_DEPOSIT);
    vm.stopPrank();

    vm.prank(owner);
    (uint128 baseLiquidity, uint128 limitLiquidity) = vault.mintArbitraryRange(
      enginePid, TickMath.MIN_TICK, TickMath.MAX_TICK, 0, 0, ENGINE_MINT_BUDGET
    );

    assertGt(baseLiquidity, 0, "engine base liquidity missing");
    assertEq(limitLiquidity, 0, "limit liquidity should remain disabled");

    uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
    assertGt(sharesAfter, sharesBefore, "engine share balance should increase");

    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) =
      vault.getPoolPositions(enginePid);
    assertEq(basePos.liquidity, 0, "engine base position should not track liquidity");
    assertEq(limitPos.liquidity, 0, "limit position should stay empty");
  }

  function testEngineRebalanceFullRangeDeploysTail() public {
    _primeEngine();

    uint256 shareId = _engineShareId();
    uint256 sharesBefore = engine.balanceOf(address(vault), shareId);

    vm.startPrank(owner);
    IERC20(agToken).safeTransfer(address(vault), ENGINE_EXTRA_DEPOSIT / 2);
    IERC20(blueToken).safeTransfer(address(vault), ENGINE_EXTRA_DEPOSIT);
    vm.stopPrank();

    vm.prank(owner);
    (uint128 baseLiquidity, uint128 tailLiquidity) = vault.rebalanceFullRange(enginePid, type(uint256).max);

    assertGt(baseLiquidity, 0, "engine base liquidity missing after rebalance");
    assertGt(tailLiquidity, 0, "tail liquidity should be minted");

    uint256 sharesAfter = engine.balanceOf(address(vault), shareId);
    assertGt(sharesAfter, sharesBefore, "engine share balance should increase after rebalance");

    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) =
      vault.getPoolPositions(enginePid);
    assertEq(basePos.liquidity, 0, "base slots should remain empty for engine pools");
    assertEq(limitPos.liquidity, tailLiquidity, "tail liquidity mismatch");
  }

  function testEngineRebalanceBluechipRunsOutFirst() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(engineKey.tickSpacing);
    vm.prank(owner);
    vault.seedPool(enginePid, sqrtPrice, 0.1e18, fullLower, fullUpper);

    uint256 agBaseline = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBaseline = IERC20(blueToken).balanceOf(address(vault));

    uint256 agTopUp = 4e24;
    uint256 blueTopUp = 1e24;
    MockERC20(agToken).mint(address(vault), agTopUp);
    MockERC20(blueToken).mint(address(vault), blueTopUp);

    uint256 agBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBefore = IERC20(blueToken).balanceOf(address(vault));

    vm.prank(owner);
    (uint128 baseLiq, uint128 tailLiq) = vault.rebalanceFullRange(enginePid, type(uint256).max);
    console2.log("baseLiq", baseLiq);
    console2.log("tailLiq", tailLiq);

    uint256 agAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 blueAfter = IERC20(blueToken).balanceOf(address(vault));

    assertGt(baseLiq, 0, "base liquidity after rebalance");
    assertGt(tailLiq, 0, "tail liquidity should exist");

    uint256 agBudget = agBefore > agBaseline ? agBefore - agBaseline : 0;
    uint256 blueBudget = blueBefore > blueBaseline ? blueBefore - blueBaseline : 0;
    uint256 agRemaining = agAfter > agBaseline ? agAfter - agBaseline : 0;
    uint256 blueRemaining = blueAfter > blueBaseline ? blueAfter - blueBaseline : 0;

    uint256 agConsumed = agBudget > agRemaining ? agBudget - agRemaining : 0;
    uint256 blueConsumed = blueBudget > blueRemaining ? blueBudget - blueRemaining : 0;
    uint256 agConsumedPct = agBudget > 0 ? (agConsumed * 100) / agBudget : 0;
    uint256 blueConsumedPct = blueBudget > 0 ? (blueConsumed * 100) / blueBudget : 0;
    console2.log("agBudget(delta)", agBudget);
    console2.log("blueBudget(delta)", blueBudget);
    console2.log("agConsumed", agConsumed);
    console2.log("blueConsumed", blueConsumed);
    console2.log("agConsumedPct", agConsumedPct);
    console2.log("blueConsumedPct", blueConsumedPct);
    console2.log("agBudget(delta)", agBudget);
    console2.log("blueBudget(delta)", blueBudget);
    console2.log("agConsumed", agConsumed);
    console2.log("blueConsumed", blueConsumed);
    console2.log("agConsumedPct", agConsumedPct);
    console2.log("blueConsumedPct", blueConsumedPct);

    assertGt(blueConsumedPct, 95, "should consume >95% of bluechip");
    assertGt(agConsumedPct, 95, "should consume >95% of AG");

    (, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(enginePid);
    assertGt(limitPos.liquidity, 0, "tail position should exist");

    bool agIsToken0 = Currency.unwrap(engineKey.currency0) == agToken;
    if (agIsToken0) {
      assertGt(limitPos.tickLower, 0, "tail should be above current tick (AG side)");
    } else {
      assertLt(limitPos.tickUpper, 0, "tail should be below current tick (AG side)");
    }
  }

  function testEngineRebalanceAgRunsOutFirst() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(engineKey.tickSpacing);
    vm.prank(owner);
    vault.seedPool(enginePid, sqrtPrice, 0.1e18, fullLower, fullUpper);

    uint256 agBaseline = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBaseline = IERC20(blueToken).balanceOf(address(vault));

    uint256 agTopUp = 1e24;
    uint256 blueTopUp = 4e24;
    MockERC20(agToken).mint(address(vault), agTopUp);
    MockERC20(blueToken).mint(address(vault), blueTopUp);

    uint256 agBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBefore = IERC20(blueToken).balanceOf(address(vault));

    vm.prank(owner);
    (uint128 baseLiq, uint128 tailLiq) = vault.rebalanceFullRange(enginePid, type(uint256).max);

    uint256 agAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 blueAfter = IERC20(blueToken).balanceOf(address(vault));

    assertGt(baseLiq, 0, "base liquidity after rebalance");
    assertGt(tailLiq, 0, "tail liquidity should exist");

    uint256 agBudget = agBefore > agBaseline ? agBefore - agBaseline : 0;
    uint256 blueBudget = blueBefore > blueBaseline ? blueBefore - blueBaseline : 0;
    uint256 agRemaining = agAfter > agBaseline ? agAfter - agBaseline : 0;
    uint256 blueRemaining = blueAfter > blueBaseline ? blueAfter - blueBaseline : 0;

    uint256 agConsumed = agBudget > agRemaining ? agBudget - agRemaining : 0;
    uint256 blueConsumed = blueBudget > blueRemaining ? blueBudget - blueRemaining : 0;
    uint256 agConsumedPct = agBudget > 0 ? (agConsumed * 100) / agBudget : 0;
    uint256 blueConsumedPct = blueBudget > 0 ? (blueConsumed * 100) / blueBudget : 0;

    assertGt(agConsumedPct, 95, "should consume >95% of AG");
    assertGt(blueConsumedPct, 95, "should consume >95% of bluechip");

    (, AegisTypes.PositionInfo memory limitPos) = vault.getPoolPositions(enginePid);
    assertGt(limitPos.liquidity, 0, "tail position should exist");

    bool agIsToken0 = Currency.unwrap(engineKey.currency0) == agToken;
    if (agIsToken0) {
      assertLt(limitPos.tickUpper, 0, "tail should be below current tick (blue side)");
    } else {
      assertGt(limitPos.tickLower, 0, "tail should be above current tick (blue side)");
    }
  }

  function testEngineDismantlePositionsClearsPool() public {
    _primeEngine();

    vm.startPrank(owner);
    IERC20(agToken).safeTransfer(address(vault), ENGINE_EXTRA_DEPOSIT / 2);
    IERC20(blueToken).safeTransfer(address(vault), ENGINE_EXTRA_DEPOSIT);
    vm.stopPrank();

    vm.prank(owner);
    vault.rebalanceFullRange(enginePid, type(uint256).max);

    uint256 shareId = _engineShareId();
    uint256 sharesBefore = engine.balanceOf(address(vault), shareId);
    assertGt(sharesBefore, 0, "setup: engine shares missing");

    (, AegisTypes.PositionInfo memory limitBefore) = vault.getPoolPositions(enginePid);
    assertGt(limitBefore.liquidity, 0, "setup: tail liquidity missing");

    uint8 poolCountBefore = vault.poolCount();
    uint256 agBeforeDismantle = IERC20(agToken).balanceOf(address(vault));
    uint256 blueBeforeDismantle = IERC20(blueToken).balanceOf(address(vault));

    vm.prank(owner);
    vault.dismantlePositions(enginePid);

    assertEq(engine.balanceOf(address(vault), shareId), 0, "engine shares not cleared");

    (AegisTypes.PositionInfo memory baseAfter, AegisTypes.PositionInfo memory limitAfter) =
      vault.getPoolPositions(enginePid);
    assertEq(baseAfter.liquidity, 0, "engine base slot not cleared");
    assertEq(limitAfter.liquidity, 0, "engine tail not cleared");
    assertEq(limitAfter.tickLower, 0, "engine tail lower tick not reset");
    assertEq(limitAfter.tickUpper, 0, "engine tail upper tick not reset");

    uint256 agAfterDismantle = IERC20(agToken).balanceOf(address(vault));
    uint256 blueAfterDismantle = IERC20(blueToken).balanceOf(address(vault));
    assertGt(agAfterDismantle, agBeforeDismantle, "AG balance did not increase after dismantle");
    assertGt(blueAfterDismantle, blueBeforeDismantle, "non-AG balance did not increase after dismantle");

    vm.prank(owner);
    vault.removePool(enginePid, false);
    assertEq(vault.poolCount(), poolCountBefore - 1, "pool count not decremented for engine pool");
    vm.expectRevert(IAegisErrors.UnknownPool.selector);
    vault.getPoolPositions(enginePid);
  }
}
