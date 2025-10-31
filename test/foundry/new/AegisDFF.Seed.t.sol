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

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";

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
import { IAegisErrors } from "../../../contracts/interfaces/IAegisErrors.sol";
import { console2 } from "forge-std/console2.sol";

contract AegisDFFSeedTest is Base_Test {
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
  PoolId internal dfmPid;

  address internal agToken;
  address internal blueToken;

  uint256 internal constant INITIAL_DEPOSIT = 2e24;
  uint256 internal constant NON_AG_BUFFER = 5e24;
  uint256 internal constant SEED_AMOUNT = 1e24;

  function setUp() public virtual override {
    super.setUp();

    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);

    vault = new AegisDFF(IERC20Metadata(agToken), "SeedVault", permit2, block.timestamp, manager);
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

    dfmPid = poolKey.toId();

    vm.prank(owner);
    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vm.prank(owner);
    vault.approvePermit2Token(blueToken, type(uint160).max, type(uint48).max);

    vm.startPrank(owner);
    IERC20(agToken).approve(address(vault), type(uint256).max);
    uint256 mintedShares = vault.deposit(INITIAL_DEPOSIT, owner);
    assertEq(mintedShares, INITIAL_DEPOSIT, "shares minted mismatch");
    //IERC20(blueToken).safeTransfer(address(vault), NON_AG_BUFFER);
    vm.stopPrank();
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

  function test_SeedAgFromAboveTickToInfinityInEnginePool() public {
    (, int24 spotTick,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 spacing = engineKey.tickSpacing;
    int24 seedLower = _alignTickUp(spotTick, spacing);
    int24 seedUpper = _alignTickDown(TickMath.MAX_TICK, spacing);

    vm.prank(owner);
    uint128 liquidity = vault.seedPool(enginePid, SQRT_PRICE_1_1, SEED_AMOUNT, seedLower, seedUpper);

    assertGt(liquidity, 0, "engine pool should mint liquidity");
    
    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) =
      vault.getPoolPositions(enginePid);
    
    assertGt(basePos.liquidity, 0, "base position should have liquidity");
    assertGe(basePos.tickLower, spotTick, "seed lower should be at or above spot");
    assertEq(basePos.tickLower, seedLower, "seed lower mismatch");
    assertEq(basePos.tickUpper, seedUpper, "seed upper mismatch");

    console2.log("Engine Pool Seeded:");
    console2.log("  Spot Tick:", spotTick);
    console2.log("  Seed Lower:", seedLower);
    console2.log("  Seed Upper:", seedUpper);
    console2.log("  Liquidity:", liquidity);
  }

  function test_SeedAgFromAboveTickToInfinityInDfmPool() public {
    (, int24 spotTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 spacing = poolKey.tickSpacing;
    int24 seedLower = _alignTickUp(spotTick, spacing);
    int24 seedUpper = _alignTickDown(TickMath.MAX_TICK, spacing);

    vm.prank(owner);
    uint128 liquidity = vault.seedPool(dfmPid, SQRT_PRICE_1_1, SEED_AMOUNT, seedLower, seedUpper);

    assertGt(liquidity, 0, "dfm pool should mint liquidity");
    
    (AegisTypes.PositionInfo memory basePos, AegisTypes.PositionInfo memory limitPos) =
      vault.getPoolPositions(dfmPid);
    
    assertGt(basePos.liquidity, 0, "base position should have liquidity");
    assertGe(basePos.tickLower, spotTick, "seed lower should be at or above spot");
    assertEq(basePos.tickLower, seedLower, "seed lower mismatch");
    assertEq(basePos.tickUpper, seedUpper, "seed upper mismatch");

    console2.log("DFM Pool Seeded:");
    console2.log("  Spot Tick:", spotTick);
    console2.log("  Seed Lower:", seedLower);
    console2.log("  Seed Upper:", seedUpper);
    console2.log("  Liquidity:", liquidity);
  }

  function test_SeedBothPools() public {
    (, int24 engineSpotTick,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 engineSpacing = engineKey.tickSpacing;
    int24 engineSeedLower = _alignTickUp(engineSpotTick, engineSpacing);
    int24 engineSeedUpper = _alignTickDown(TickMath.MAX_TICK, engineSpacing);

    vm.prank(owner);
    uint128 engineLiquidity = vault.seedPool(enginePid, SQRT_PRICE_1_1, SEED_AMOUNT, engineSeedLower, engineSeedUpper);

    (, int24 dfmSpotTick,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 dfmSpacing = poolKey.tickSpacing;
    int24 dfmSeedLower = _alignTickUp(dfmSpotTick, dfmSpacing);
    int24 dfmSeedUpper = _alignTickDown(TickMath.MAX_TICK, dfmSpacing);

    vm.prank(owner);
    uint128 dfmLiquidity = vault.seedPool(dfmPid, SQRT_PRICE_1_1, SEED_AMOUNT, dfmSeedLower, dfmSeedUpper);

    assertGt(engineLiquidity, 0, "engine pool should mint liquidity");
    assertGt(dfmLiquidity, 0, "dfm pool should mint liquidity");

    console2.log("Both Pools Seeded:");
    console2.log("  Engine Liquidity:", engineLiquidity);
    console2.log("  DFM Liquidity:", dfmLiquidity);
  }
}

