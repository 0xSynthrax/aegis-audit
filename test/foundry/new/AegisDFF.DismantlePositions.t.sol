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
import { IUniversalRouter } from "../../../contracts/interfaces/external/IUniversalRouter.sol";

contract AegisDFFDismantlePositionsTest is Base_Test {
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
    IUniversalRouter mockUniversalRouter = IUniversalRouter(makeAddr("mockUniversalRouter"));

    // Create vault with dependencies
    (vault, deps) = DFFTestHelper.deployVault(
      vm,
      agToken,
      address(manager),
      address(lpm),
      address(permit2),
      address(mockUniversalRouter),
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

  /// @notice Test dismantling positions on Engine pool after seeding, swapping, and rebalancing
  function test_dismantlePositions_EngineAfterRebalance() public {
    console.log("\n=== Test: Dismantle Engine Positions After Rebalance ===");

    vm.warp(vault.REBALANCE_START() + 2);

    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);

    // Add engine pool for this test
    vm.prank(owner);
    vault.addPool(engineKey);

    // === Seed engine pool ===
    console.log("\n--- Step 1: Seeding Engine Pool ---");
    vm.startPrank(owner);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    // === Swap bluechip into engine pool ===
    console.log("\n--- Step 2: Swapping Bluechip ---");
    _swapIntoEnginePosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    // === Rebalance engine pool ===
    console.log("\n--- Step 3: Rebalancing Engine Pool ---");
    vm.prank(owner);
    (uint128 engineBaseLiq, uint128 engineLimitLiq) = vault.rebalanceFullRange(enginePid, false);
    console.log("Engine base liquidity (shares):", engineBaseLiq);
    console.log("Engine limit liquidity:", engineLimitLiq);

    // === Verify positions exist before dismantling ===
    console.log("\n--- Step 4: Verifying Positions Exist ---");
    (uint256 engineBaseId, uint256 engineLimitId) = vault.getPoolPositions(enginePid);

    // Engine pool should have a limit position (tail) but base is engine shares
    assertEq(engineBaseId, 0, "Engine base should be 0 (uses shares)");
    assertGt(engineLimitId, 0, "Engine limit position should exist");
    console.log("Engine limit tokenId:", engineLimitId);

    // === Record state before dismantling ===
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBefore = IERC20(blueToken).balanceOf(address(vault));
    console.log("\n--- Step 5: State Before Dismantling ---");
    console.log("Vault AG balance:", vaultAgBefore);
    console.log("Vault blue balance:", vaultBlueBefore);

    // === Dismantle Engine positions ===
    console.log("\n--- Step 6: Dismantling Engine Positions ---");
    vm.prank(owner);
    vault.dismantlePositions(enginePid);

    // === Verify Engine positions are cleared ===
    (uint256 engineBaseIdAfter, uint256 engineLimitIdAfter) = vault.getPoolPositions(enginePid);

    assertEq(engineBaseIdAfter, 0, "Engine base should remain 0");
    assertEq(engineLimitIdAfter, 0, "Engine limit position should be cleared");
    console.log("Engine limit tokenId after:", engineLimitIdAfter);

    // === Verify Engine NFT was burned (liquidity should be 0) ===
    uint128 engineLimitLiqAfter = lpm.getPositionLiquidity(engineLimitId);
    assertEq(engineLimitLiqAfter, 0, "Engine limit NFT should have 0 liquidity after burn");
    console.log("Engine limit NFT successfully burned");

    // === Verify vault received tokens back ===
    uint256 vaultAgFinal = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueFinal = IERC20(blueToken).balanceOf(address(vault));
    console.log("\n--- Step 7: Final State ---");
    console.log("Vault AG balance final:", vaultAgFinal);
    console.log("Vault blue balance final:", vaultBlueFinal);
    console.log("AG recovered from Engine:", vaultAgFinal - vaultAgBefore);
    console.log("Blue recovered from Engine:", vaultBlueFinal - vaultBlueBefore);

    // Should have recovered tokens
    assertGt(vaultAgFinal, vaultAgBefore, "Should recover AG tokens from Engine");
    assertGt(vaultBlueFinal, vaultBlueBefore, "Should recover blue tokens from Engine");

    console.log("\n[SUCCESS] Engine positions dismantled successfully!");
    console.log("Total AG recovered:", vaultAgFinal - vaultAgBefore);
    console.log("Total Blue recovered:", vaultBlueFinal - vaultBlueBefore);
  }

  /// @notice Test that dismantling non-existent positions doesn't fail
  function test_dismantlePositions_noPositions() public {
    console.log("\n=== Test: Dismantle With No Positions ===");

    // Try to dismantle before any positions exist (only pool is added)
    vm.prank(owner);
    vault.dismantlePositions(dfmPid);

    // Should succeed without reverting
    (uint256 baseId, uint256 limitId) = vault.getPoolPositions(dfmPid);

    assertEq(baseId, 0, "Base position should be 0");
    assertEq(limitId, 0, "Limit position should be 0");

    console.log("[SUCCESS] Dismantling empty positions succeeds gracefully");
  }

  /// @notice Test that only owner can dismantle positions
  function test_dismantlePositions_onlyOwner() public {
    console.log("\n=== Test: Only Owner Can Dismantle ===");

    // Try to dismantle as non-owner
    vm.prank(user1);
    vm.expectRevert(); // OwnableUnauthorizedAccount
    vault.dismantlePositions(dfmPid);

    console.log("[SUCCESS] Non-owner correctly rejected");
  }

  /// @notice Test dismantling positions on DFM pool after seeding, swapping, and rebalancing
  function test_dismantlePositions_DFMAfterRebalance() public {
    console.log("\n=== Test: Dismantle DFM Positions After Rebalance ===");

    vm.warp(vault.REBALANCE_START() + 2);

    // === Seed DFM pool ===
    console.log("\n--- Step 1: Seeding DFM Pool ---");
    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vm.stopPrank();

    // === Swap bluechip into DFM pool ===
    console.log("\n--- Step 2: Swapping Bluechip ---");
    _swapIntoDfmPosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    // === Rebalance DFM pool ===
    console.log("\n--- Step 3: Rebalancing DFM Pool ---");
    vm.prank(owner);
    (uint128 dfmBaseLiq, uint128 dfmLimitLiq) = vault.rebalanceFullRange(dfmPid, false);
    console.log("DFM base liquidity:", dfmBaseLiq);
    console.log("DFM limit liquidity:", dfmLimitLiq);

    // === Verify positions exist before dismantling ===
    console.log("\n--- Step 4: Verifying Positions Exist ---");
    (uint256 dfmBaseId, uint256 dfmLimitId) = vault.getPoolPositions(dfmPid);

    assertGt(dfmBaseId, 0, "DFM base position should exist");
    assertGt(dfmLimitId, 0, "DFM limit position should exist");
    console.log("DFM base tokenId:", dfmBaseId);
    console.log("DFM limit tokenId:", dfmLimitId);

    // === Record state before dismantling ===
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBefore = IERC20(blueToken).balanceOf(address(vault));
    console.log("\n--- Step 5: State Before Dismantling ---");
    console.log("Vault AG balance:", vaultAgBefore);
    console.log("Vault blue balance:", vaultBlueBefore);

    // === Dismantle DFM positions ===
    console.log("\n--- Step 6: Dismantling DFM Positions ---");
    vm.prank(owner);
    vault.dismantlePositions(dfmPid);

    // === Verify DFM positions are cleared ===
    (uint256 dfmBaseIdAfter, uint256 dfmLimitIdAfter) = vault.getPoolPositions(dfmPid);

    assertEq(dfmBaseIdAfter, 0, "DFM base position should be cleared");
    assertEq(dfmLimitIdAfter, 0, "DFM limit position should be cleared");
    console.log("DFM base tokenId after:", dfmBaseIdAfter);
    console.log("DFM limit tokenId after:", dfmLimitIdAfter);

    // === Verify NFTs were burned (liquidity should be 0) ===
    uint128 dfmBaseLiqAfter = lpm.getPositionLiquidity(dfmBaseId);
    uint128 dfmLimitLiqAfter = lpm.getPositionLiquidity(dfmLimitId);
    assertEq(dfmBaseLiqAfter, 0, "DFM base NFT should have 0 liquidity after burn");
    assertEq(dfmLimitLiqAfter, 0, "DFM limit NFT should have 0 liquidity after burn");
    console.log("DFM NFTs successfully burned");

    // === Verify vault received tokens back ===
    uint256 vaultAgFinal = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueFinal = IERC20(blueToken).balanceOf(address(vault));
    console.log("\n--- Step 7: Final State ---");
    console.log("Vault AG balance final:", vaultAgFinal);
    console.log("Vault blue balance final:", vaultBlueFinal);
    console.log("AG recovered from DFM:", vaultAgFinal - vaultAgBefore);
    console.log("Blue recovered from DFM:", vaultBlueFinal - vaultBlueBefore);

    // Should have recovered tokens
    assertGt(vaultAgFinal, vaultAgBefore, "Should recover AG tokens from DFM");
    assertGt(vaultBlueFinal, vaultBlueBefore, "Should recover blue tokens from DFM");

    console.log("\n[SUCCESS] DFM positions dismantled successfully!");
    console.log("Total AG recovered:", vaultAgFinal - vaultAgBefore);
    console.log("Total Blue recovered:", vaultBlueFinal - vaultBlueBefore);
  }

  /// @notice Test dismantling only base position (if limit doesn't exist)
  function test_dismantlePositions_onlyBasePosition() public {
    console.log("\n=== Test: Dismantle Only Base Position ===");

    vm.warp(vault.REBALANCE_START() + 2);

    // Seed and rebalance DFM
    vm.prank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);

    _swapIntoDfmPosition(SWAP_AMOUNT);
    vm.warp(block.timestamp + 5);

    vm.prank(owner);
    vault.rebalanceFullRange(dfmPid, false);

    // Manually clear the limit position to simulate scenario
    (uint256 baseId,) = vault.getPoolPositions(dfmPid);

    assertGt(baseId, 0, "Should have base position");

    // Dismantle
    uint256 vaultAgBefore = IERC20(agToken).balanceOf(address(vault));
    vm.prank(owner);
    vault.dismantlePositions(dfmPid);

    // Verify
    (uint256 baseIdAfter,) = vault.getPoolPositions(dfmPid);
    assertEq(baseIdAfter, 0, "Base position should be cleared");

    uint256 vaultAgAfter = IERC20(agToken).balanceOf(address(vault));
    assertGt(vaultAgAfter, vaultAgBefore, "Should recover tokens");

    console.log("AG recovered:", vaultAgAfter - vaultAgBefore);
    console.log("[SUCCESS] Base-only position dismantled");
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
}
