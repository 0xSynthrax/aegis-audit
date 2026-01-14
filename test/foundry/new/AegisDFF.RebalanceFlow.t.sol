// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { PoolManager } from "@uniswap/v4-core/src/PoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { HookMiner } from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { PositionInfo, PositionInfoLibrary } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import "forge-std/console.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { AegisDFFDependencies } from "../../../contracts/AegisDFFDependencies.sol";
import { DFFTestHelper } from "../helpers/DFFTestHelper.sol";

import { AegisEngine } from "@solo-labs/aegis-engine/contracts/AegisEngine.sol";
import { VaultRegistry } from "@solo-labs/aegis-engine/contracts/VaultRegistry.sol";
import { OracleManager } from "@solo-labs/aegis-engine/contracts/OracleManager.sol";
import { DynamicFeeManager } from "@solo-labs/aegis-engine/contracts/DynamicFeeManager.sol";
import { LimitOrderManager } from "@solo-labs/aegis-engine/contracts/LimitOrderManager.sol";
import { VariableInterestRate } from "@solo-labs/aegis-engine/contracts/VariableInterestRate.sol";
import { AegisHook } from "@solo-labs/aegis-engine/contracts/AegisHook.sol";
import { AegisRouterV1 } from "@solo-labs/aegis-engine/contracts/AegisRouterV1.sol";
import { IAegisRouterV1 } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisRouterV1.sol";
import { AegisRouterActions } from "@solo-labs/aegis-engine/contracts/libraries/router/AegisRouterActions.sol";
import { UniversalRouter } from "@uniswap/universal-router/contracts/UniversalRouter.sol";
import { RouterParameters } from "@uniswap/universal-router/contracts/types/RouterParameters.sol";
import { IUniversalRouter } from "../../../contracts/interfaces/external/IUniversalRouter.sol";

contract AegisDFFRebalanceFlowTest is Base_Test {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using PositionInfoLibrary for PositionInfo;

  AegisDFF internal vault;
  AegisDFFDependencies internal deps;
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
  PoolId internal dfmPid;

  address internal agToken;
  address internal blueToken;

  uint256 internal constant SEED_AMOUNT = 1e21;
  uint256 internal constant SWAP_AMOUNT = 5e20;

  function setUp() public virtual override {
    super.setUp();

    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);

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
    engineDfm = new DynamicFeeManager(owner, engineOracle);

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
      abi.encode(manager, engine, engineOracle, engineDfm, limitManager)
    );

    vm.startPrank(owner);
    engineHook = new AegisHook{ salt: hookSalt }(manager, engine, engineOracle, engineDfm, limitManager);
    vm.stopPrank();
    require(address(engineHook) == hookAddress, "engine hook mismatch");

    vm.prank(owner);
    engineDfm.authorizeHook(address(engineHook));
    vm.prank(owner);
    engineOracle.authorizeHook(address(engineHook));
    vm.prank(owner);
    engine.authorizeHook(address(engineHook));
    vm.prank(owner);
    limitManager.authorizeHook(address(engineHook));

    // Create router after engine is deployed
    router = new AegisRouterV1(manager, engine, IPositionManager(address(lpm)), limitManager, registry, permit2, _WETH9);
    RouterParameters memory routerParams = RouterParameters({
      permit2: address(permit2),
      weth9: address(_WETH9),
      v2Factory: address(0),
      v3Factory: address(0),
      pairInitCodeHash: bytes32(0),
      poolInitCodeHash: bytes32(0),
      v4PoolManager: address(manager),
      v3NFTPositionManager: address(0),
      v4PositionManager: address(lpm),
      spokePool: address(0)
    });
    UniversalRouter universalRouter = new UniversalRouter(routerParams);

    // Create vault after router with dependencies
    (vault, deps) = DFFTestHelper.deployVault(
      vm,
      agToken,
      address(manager),
      address(lpm),
      address(permit2),
      address(universalRouter),
      address(engineHook),
      owner
    );

    // Seed owner balances for bootstrap
    deal(agToken, owner, 1e26);
    deal(blueToken, owner, 1e26);

    vm.startPrank(owner);
    IERC20(agToken).approve(address(permit2), type(uint256).max);
    IERC20(blueToken).approve(address(permit2), type(uint256).max);
    permit2.approve(agToken, address(router), type(uint160).max, type(uint48).max);
    permit2.approve(blueToken, address(router), type(uint160).max, type(uint48).max);
    permit2.approve(agToken, address(lpm), type(uint160).max, type(uint48).max);
    permit2.approve(blueToken, address(lpm), type(uint160).max, type(uint48).max);
    vm.stopPrank();

    engineKey = PoolKey({
      currency0: currency0,
      currency1: currency1,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 1,
      hooks: IHooks(address(engineHook))
    });
    enginePid = engineKey.toId();

    manager.initialize(engineKey, SQRT_PRICE_1_1);

    _bootstrapEngineMarket();

    (uint160 sqrtPriceAfterBootstrap,,,) = StateLibrary.getSlot0(manager, enginePid);
    assertGt(sqrtPriceAfterBootstrap, 0, "Engine pool should be initialized with liquidity");

    vm.prank(owner);
    vault.setAegisRouter(router);
    vm.prank(owner);
    vault.setV1Hook(IHooks(address(spot)), true);
    vm.prank(owner);
    vault.setV2Hook(IHooks(address(engineHook)), true);

    console.log("operator pre-add", engine.isOperator(address(vault), address(router)));

    vm.prank(owner);
    vault.addPool(poolKey);
    dfmPid = poolKey.toId();

    deal(agToken, address(vault), 5e24);

    vm.prank(owner);
    vault.approveToken(agToken);
    vm.prank(owner);
    vault.approveToken(blueToken);

    deal(blueToken, user1, SWAP_AMOUNT * 4);
    vm.prank(user1);
    IERC20(blueToken).approve(address(swapRouter), type(uint256).max);

    vm.prank(owner);
    vault.setTwapPeriods(0, 0);
    vm.prank(owner);
    vault.setRebalanceTwapMaxTicks(0);
  }

  function test_seedSwapAndRebalanceDFM() public virtual {
    vm.warp(vault.REBALANCE_START() + 2);

    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    _swapIntoDfmPosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    uint256 dfmBeforeAg = IERC20(agToken).balanceOf(address(vault));
    uint256 dfmBeforeBlue = IERC20(blueToken).balanceOf(address(vault));
    vm.prank(owner);
    (uint128 dfmBaseLiquidity, uint128 dfmLimitLiquidity) = vault.rebalanceFullRange(dfmPid, false);

    uint256 dfmAfterAg = IERC20(agToken).balanceOf(address(vault));
    uint256 dfmAfterBlue = IERC20(blueToken).balanceOf(address(vault));

    assertGt(dfmBaseLiquidity, 0, "DFM base liquidity should be minted");
    assertGt(dfmLimitLiquidity, 0, "DFM limit liquidity should remain");

    (uint256 dfmBaseId, uint256 dfmLimitId) = vault.getPoolPositions(dfmPid);
    assertTrue(dfmBaseId != 0, "DFM base position missing");
    assertTrue(dfmLimitId != 0, "DFM limit position missing");

    console.log("\n=== DFM Rebalance Results ===");
    console.log("DFM vault AG before", dfmBeforeAg);
    console.log("DFM vault AG after", dfmAfterAg);
    console.log("DFM vault blue before", dfmBeforeBlue);
    console.log("DFM vault blue after", dfmAfterBlue);
    console.log("DFM base liquidity", dfmBaseLiquidity);
    console.log("DFM limit liquidity", dfmLimitLiquidity);

    // === Test Arbitrary Range Rebalancing ===
    console.log("\n=== DFM Arbitrary Range Rebalance ===");
    (, int24 dfmCurrentTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    console.log("Current DFM tick", int256(dfmCurrentTick));

    // Define custom range: 10k ticks below current, with a 1k tick gap
    int24 tickSpacing = poolKey.tickSpacing;
    int24 customLower = ((dfmCurrentTick / tickSpacing) - 10000 / tickSpacing) * tickSpacing;
    int24 customUpper = ((dfmCurrentTick / tickSpacing) - 1000 / tickSpacing) * tickSpacing;

    console.log("Custom range lower", int256(customLower));
    console.log("Custom range upper", int256(customUpper));
    console.log("Range width (ticks)", int256(customUpper - customLower));

    uint256 vaultAgBeforeArb = IERC20(agToken).balanceOf(address(vault));
    console.log("Vault AG before arbitrary rebalance", vaultAgBeforeArb);

    // Perform arbitrary range rebalance
    vm.prank(owner);
    (uint128 arbBaseLiquidity, uint128 arbLimitLiquidity) =
      vault.rebalanceArbitraryRange(dfmPid, customLower, customUpper, 0, 0, false);

    uint256 vaultAgAfterArb = IERC20(agToken).balanceOf(address(vault));
    console.log("Vault AG after arbitrary rebalance", vaultAgAfterArb);
    console.log("Arbitrary base liquidity", arbBaseLiquidity);
    console.log("Arbitrary limit liquidity", arbLimitLiquidity);

    // Verify positions were created
    (uint256 arbBaseId, uint256 arbLimitId) = vault.getPoolPositions(dfmPid);

    // Get base position details
    (, PositionInfo arbBaseInfo) = lpm.getPoolAndPositionInfo(arbBaseId);
    uint128 arbBaseLiqOnChain = lpm.getPositionLiquidity(arbBaseId);

    console.log("Arbitrary base tickLower", int256(arbBaseInfo.tickLower()));
    console.log("Arbitrary base tickUpper", int256(arbBaseInfo.tickUpper()));

    // Verify the base position matches our custom range
    assertEq(arbBaseInfo.tickLower(), customLower, "Base position lower tick mismatch");
    assertEq(arbBaseInfo.tickUpper(), customUpper, "Base position upper tick mismatch");
    assertGt(arbBaseLiquidity, 0, "Arbitrary base liquidity should be > 0");
    assertEq(arbBaseLiqOnChain, arbBaseLiquidity, "Base liquidity mismatch");

    // Get limit position details if it exists
    if (arbLimitLiquidity > 0) {
      (, PositionInfo arbLimitInfo) = lpm.getPoolAndPositionInfo(arbLimitId);
      uint128 arbLimitLiqOnChain = lpm.getPositionLiquidity(arbLimitId);

      console.log("Arbitrary limit tickLower", int256(arbLimitInfo.tickLower()));
      console.log("Arbitrary limit tickUpper", int256(arbLimitInfo.tickUpper()));

      assertGt(arbLimitLiquidity, 0, "Arbitrary limit liquidity should be > 0");
      assertEq(arbLimitLiqOnChain, arbLimitLiquidity, "Limit liquidity mismatch");
    }

    console.log("Arbitrary range rebalance successful!");
  }

  function test_seedSwapAndRebalanceEngine() public virtual {
    vm.warp(vault.REBALANCE_START() + 2);

    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);

    // Add engine pool
    vm.prank(owner);
    vault.addPool(engineKey);

    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    _swapIntoEnginePosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    uint256 engineShareId = _engineShareId();
    uint256 engineSharesBefore = engine.balanceOf(address(vault), engineShareId);

    console.log("\n=== Engine Rebalance ===");
    console.log("Engine shares before", engineSharesBefore);
    console.log("Vault AG before engine rebalance", IERC20(agToken).balanceOf(address(vault)));
    console.log("Vault blue before engine rebalance", IERC20(blueToken).balanceOf(address(vault)));

    vm.prank(owner);
    (uint128 engineBaseLiquidity, uint128 engineLimitLiquidity) = vault.rebalanceFullRange(enginePid, false);

    uint256 engineSharesAfter = engine.balanceOf(address(vault), engineShareId);

    console.log("Engine shares after", engineSharesAfter);
    console.log("Engine shares minted", engineSharesAfter - engineSharesBefore);
    console.log("Engine base liquidity", engineBaseLiquidity);
    console.log("Engine limit liquidity", engineLimitLiquidity);
    console.log("Vault AG after engine rebalance", IERC20(agToken).balanceOf(address(vault)));
    console.log("Vault blue after engine rebalance", IERC20(blueToken).balanceOf(address(vault)));

    assertGt(engineBaseLiquidity, 0, "Engine deposit missing");
    assertGt(engineSharesAfter, engineSharesBefore, "Engine shares should increase");

    // Verify positions
    (uint256 engineBaseId, uint256 engineLimitId) = vault.getPoolPositions(enginePid);
    assertEq(engineBaseId, 0, "Engine base should be 0 (uses shares)");
    assertTrue(engineLimitId != 0, "Engine limit position missing");
  }

  function test_migratePoolFromV1ToV2() public {
    vm.warp(vault.REBALANCE_START() + 2);

    // Create a second DFM pool with a different bluechip token for migration testing
    MockERC20 altBlueToken = new MockERC20("AltBlue", "ABLUE", 18);
    address altBlue = address(altBlueToken);
    altBlueToken.mint(owner, 1e26);
    altBlueToken.mint(user1, SWAP_AMOUNT * 4);

    vm.startPrank(owner);
    IERC20(altBlue).approve(address(permit2), type(uint256).max);
    permit2.approve(altBlue, address(lpm), type(uint160).max, type(uint48).max);
    vm.stopPrank();

    vm.prank(user1);
    IERC20(altBlue).approve(address(swapRouter), type(uint256).max);

    // Create DFM pool with altBlue
    PoolKey memory altDfmKey = PoolKey({
      currency0: currency0,
      currency1: Currency.wrap(altBlue),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 60,
      hooks: IHooks(address(spot))
    });

    manager.initialize(altDfmKey, SQRT_PRICE_1_1);

    vm.prank(owner);
    vault.addPool(altDfmKey);
    PoolId altDfmPid = altDfmKey.toId();

    // Approve altBlue token for vault operations
    vm.prank(owner);
    vault.approveToken(altBlue);

    // Seed the alt DFM pool
    vm.prank(owner);
    vault.seedPool(altDfmPid, SEED_AMOUNT);

    // Swap to create imbalance
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false, amountSpecified: -int256(SWAP_AMOUNT), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(altDfmKey, params, settings, bytes(""));

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    // Rebalance alt DFM pool to create full range + limit positions
    vm.prank(owner);
    (uint128 dfmBaseLiq, uint128 dfmLimitLiq) = vault.rebalanceFullRange(altDfmPid, false);

    console.log("\n=== DFM Pool Before Migration ===");
    console.log("DFM base liquidity", dfmBaseLiq);
    console.log("DFM limit liquidity", dfmLimitLiq);

    // Get DFM positions before migration
    (uint256 dfmBaseIdBefore, uint256 dfmLimitIdBefore) = vault.getPoolPositions(altDfmPid);
    assertTrue(dfmBaseIdBefore != 0, "DFM should have base position");
    assertTrue(dfmLimitIdBefore != 0, "DFM should have limit position");

    console.log("\n=== Engine Pool Before Migration ===");
    console.log("Engine pool not yet added to vault");

    // Get vault balances before migration
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultAltBlueBefore = IERC20(altBlue).balanceOf(address(vault));

    console.log("\n=== Vault Balances Before Migration ===");
    console.log("Vault AG", vaultAgBefore);
    console.log("Vault altBlue", vaultAltBlueBefore);

    // Create engine key with same token pair
    PoolKey memory altEngineKey = PoolKey({
      currency0: currency0,
      currency1: Currency.wrap(altBlue),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 1,
      hooks: IHooks(address(engineHook))
    });

    manager.initialize(altEngineKey, SQRT_PRICE_1_1);

    // Perform migration
    console.log("\n=== Migrating DFM to Engine ===");
    vm.prank(owner);
    (uint128 migratedBaseLiq, uint128 migratedLimitLiq) = vault.migratePoolFromV1ToV2(altDfmPid, altEngineKey, 0, 0);

    console.log("Migrated base liquidity (engine shares)", migratedBaseLiq);
    console.log("Migrated limit liquidity (tail)", migratedLimitLiq);

    // Note: DFM pool is removed during migration, so we can't query it anymore
    console.log("\n=== DFM Pool After Migration ===");
    console.log("DFM pool has been removed from vault");

    // Verify engine positions are created
    PoolId newEnginePid = altEngineKey.toId();
    (uint256 engineBaseIdAfter, uint256 engineLimitIdAfter) = vault.getPoolPositions(newEnginePid);
    uint256 engineShareId = uint256(PoolId.unwrap(newEnginePid));
    uint256 engineSharesAfter = engine.balanceOf(address(vault), engineShareId);

    console.log("\n=== Engine Pool After Migration ===");
    console.log("Engine base tokenId (should be 0, shares in engine)", engineBaseIdAfter);
    console.log("Engine limit tokenId", engineLimitIdAfter);
    console.log("Engine shares after", engineSharesAfter);

    // Verify engine received liquidity
    assertGt(migratedBaseLiq, 0, "Should have migrated base liquidity to engine");
    assertGt(engineSharesAfter, 0, "Engine shares should be created");

    // Verify tail position was created if there were remaining tokens
    if (migratedLimitLiq > 0) {
      assertTrue(engineLimitIdAfter != 0, "Engine should have tail position");
      console.log("Tail position created with liquidity", migratedLimitLiq);

      // Get tail position details
      (, PositionInfo tailInfo) = lpm.getPoolAndPositionInfo(engineLimitIdAfter);
      uint128 tailLiqOnChain = lpm.getPositionLiquidity(engineLimitIdAfter);

      console.log("Tail tickLower", int256(tailInfo.tickLower()));
      console.log("Tail tickUpper", int256(tailInfo.tickUpper()));
      console.log("Tail liquidity on-chain", uint256(tailLiqOnChain));

      assertEq(tailLiqOnChain, migratedLimitLiq, "Tail liquidity mismatch");
    }

    // Get vault balances after migration
    uint256 vaultAgAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultAltBlueAfter = IERC20(altBlue).balanceOf(address(vault));

    console.log("\n=== Vault Balances After Migration ===");
    console.log("Vault AG", vaultAgAfter);
    console.log("Vault altBlue", vaultAltBlueAfter);
    console.log("AG delta", int256(vaultAgAfter) - int256(vaultAgBefore));
    console.log("AltBlue delta", int256(vaultAltBlueAfter) - int256(vaultAltBlueBefore));

    console.log("\n=== Migration Successful! ===");
  }

  function _swapIntoDfmPosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false, amountSpecified: -int256(amount), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
  }

  function _swapIntoEnginePosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false, amountSpecified: -int256(amount), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(engineKey, params, settings, bytes(""));
  }

  function _bootstrapEngineMarket() internal {
    (int24 fullLower, int24 fullUpper) = _fullRangeTicks(engineKey.tickSpacing);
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
    return tick - remainder;
  }

  function _alignTickUp(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 remainder = tick % spacing;
    if (remainder == 0) return tick;
    int24 positiveSpacing = spacing > 0 ? spacing : -spacing;
    return tick + (positiveSpacing - remainder);
  }

  function _engineShareId() internal view returns (uint256) {
    return uint256(PoolId.unwrap(enginePid));
  }
}
