// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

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
import { console2 } from "forge-std/console2.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";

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
import { IAegisErrors } from "../../../contracts/interfaces/IAegisErrors.sol";

contract AegisDFFMigrationTest is Base_Test {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using PositionInfoLibrary for PositionInfo;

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
      v4PositionManager: address(lpm)
    });
    UniversalRouter universalRouter = new UniversalRouter(routerParams);

    // Create vault after router
    vault = new AegisDFF(
      IERC20Metadata(agToken),
      "MigrationTest",
      permit2,
      block.timestamp + 1,
      manager,
      IPositionManager(address(lpm)),
      router,
      IUniversalRouter(address(universalRouter))
    );
    vault.transferOwnership(owner);
    vm.prank(owner);
    vault.acceptOwnership();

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
    vault.setSpotHook(address(spot), true);
    vm.prank(owner);
    vault.setEngineHook(address(engineHook), true);

    vm.prank(owner);
    vault.addPool(engineKey);

    vm.prank(owner);
    vault.addPool(poolKey);
    dfmPid = poolKey.toId();

    deal(agToken, address(vault), 5e24);

    vm.prank(owner);
    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vm.prank(owner);
    vault.approvePermit2Token(blueToken, type(uint160).max, type(uint48).max);

    deal(blueToken, user1, SWAP_AMOUNT * 4);
    vm.prank(user1);
    IERC20(blueToken).approve(address(swapRouter), type(uint256).max);

    vm.prank(owner);
    vault.setRebalanceTwapGuard(0, 0);
  }

  function test_migrateDFMToEngine() public {
    vm.warp(vault.REBALANCE_START() + 2);

    console2.log("\n=== Setup: Seed and Swap DFM Pool ===");
    
    // Seed DFM pool
    vm.prank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    
    // Swap to create imbalance
    _swapIntoDfmPosition(SWAP_AMOUNT);
    
    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    // Rebalance DFM to create full range + limit positions
    console2.log("\n=== Rebalance DFM Pool ===");
    vm.prank(owner);
    (uint128 dfmBaseLiq, uint128 dfmLimitLiq) = vault.rebalanceFullRange(dfmPid);
    
    console2.log("DFM base liquidity", dfmBaseLiq);
    console2.log("DFM limit liquidity", dfmLimitLiq);
    
    assertGt(dfmBaseLiq, 0, "DFM should have base liquidity");
    assertGt(dfmLimitLiq, 0, "DFM should have limit liquidity");

    // Get DFM positions before migration
    (AegisTypes.PositionInfo memory dfmBaseBefore, AegisTypes.PositionInfo memory dfmLimitBefore) = vault.getPoolPositions(dfmPid);
    uint128 dfmBaseLiqBefore = lpm.getPositionLiquidity(dfmBaseBefore.tokenId);
    uint128 dfmLimitLiqBefore = lpm.getPositionLiquidity(dfmLimitBefore.tokenId);
    
    console2.log("\n=== DFM Positions Before Migration ===");
    console2.log("DFM base tokenId", dfmBaseBefore.tokenId);
    console2.log("DFM base liquidity", dfmBaseLiqBefore);
    console2.log("DFM limit tokenId", dfmLimitBefore.tokenId);
    console2.log("DFM limit liquidity", dfmLimitLiqBefore);

    // Get engine positions before migration (should be none except bootstrap)
    uint256 engineShareId = uint256(PoolId.unwrap(enginePid));
    uint256 engineSharesBefore = engine.balanceOf(address(vault), engineShareId);
    console2.log("\n=== Engine Before Migration ===");
    console2.log("Engine shares before", engineSharesBefore);

    // Track vault balances (idle tokens, not in positions)
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBefore = IERC20(blueToken).balanceOf(address(vault));
    console2.log("Vault AG before migration (idle)", vaultAgBefore);
    console2.log("Vault blue before migration (idle)", vaultBlueBefore);

    // Perform migration
    console2.log("\n=== Migrate DFM to Engine ===");
    
    vm.prank(owner);
    vault.removePool(enginePid);

    vm.prank(owner);
    (uint128 engineBaseLiq, uint128 engineLimitLiq) = vault.migratePoolToEngine(dfmPid, engineKey);
    
    console2.log("Engine base liquidity (shares)", engineBaseLiq);
    console2.log("Engine limit liquidity", engineLimitLiq);

    // Verify DFM slot is removed
    console2.log("\n=== DFM Positions After Migration ===");
    vm.expectRevert(IAegisErrors.UnknownPool.selector);
    vault.getPoolPositions(dfmPid);
    console2.log("DFM pool removed from vault");

    // Verify engine positions are created
    (AegisTypes.PositionInfo memory engineBase, AegisTypes.PositionInfo memory engineLimit) = vault.getPoolPositions(enginePid);
    uint256 engineSharesAfter = engine.balanceOf(address(vault), engineShareId);
    
    console2.log("\n=== Engine Positions After Migration ===");
    console2.log("Engine shares after", engineSharesAfter);
    console2.log("Engine shares gained", engineSharesAfter - engineSharesBefore);
    console2.log("Engine base liquidity returned", engineBaseLiq);
    console2.log("Engine limit tokenId", engineLimit.tokenId);
    
    if (engineLimit.tokenId != 0) {
      uint128 engineLimitLiqOnChain = lpm.getPositionLiquidity(engineLimit.tokenId);
      console2.log("Engine limit liquidity on-chain", engineLimitLiqOnChain);
      assertEq(engineLimitLiqOnChain, engineLimitLiq, "Engine limit liquidity mismatch");
    }

    // Verify engine received liquidity
    assertGt(engineBaseLiq, 0, "Engine should have base liquidity (shares)");
    assertGt(engineSharesAfter, engineSharesBefore, "Engine shares should increase");

    // Verify vault balances changed appropriately
    uint256 vaultAgAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueAfter = IERC20(blueToken).balanceOf(address(vault));
    console2.log("\n=== Vault Balances After Migration ===");
    console2.log("Vault AG after migration", vaultAgAfter);
    console2.log("Vault blue after migration", vaultBlueAfter);
    console2.log("Vault AG delta", int256(vaultAgAfter) - int256(vaultAgBefore));
    console2.log("Vault blue delta", int256(vaultBlueAfter) - int256(vaultBlueBefore));

    console2.log("\n=== Migration Successful! ===");
  }

  function _swapIntoDfmPosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(poolKey, params, settings, bytes(""));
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
}

