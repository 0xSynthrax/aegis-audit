// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { PoolManager } from "@uniswap/v4-core/src/PoolManager.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import { IPositionManager } from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import { HookMiner } from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import { LiquidityAmounts } from "aegis-dfm/libraries/LiquidityAmounts.sol";
import { PositionInfo, PositionInfoLibrary } from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";

import { UniversalRouter } from "@uniswap/universal-router/contracts/UniversalRouter.sol";
import { RouterParameters } from "@uniswap/universal-router/contracts/types/RouterParameters.sol";
import { IUniversalRouter } from "../../../contracts/interfaces/external/IUniversalRouter.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";
import { MAX_BPS, POSITIONS_FEE_BPS, OTHER_FEE_BPS } from "../../../contracts/libraries/Constants.sol";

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

import { MockERC20 } from "../../../vendor/solmate/src/test/utils/mocks/MockERC20.sol";

import "forge-std/console2.sol";

contract AegisDFFRedemptionFlowTest is Base_Test {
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
  UniversalRouter internal universalRouter;

  PoolKey internal dfmKey;
  PoolKey internal engineKey;
  PoolId internal dfmPid;
  PoolId internal enginePid;

  address internal agToken;
  address internal blueToken;

  uint256 internal constant SEED_AMOUNT = 1e21;
  uint256 internal constant SWAP_AMOUNT = 5e20;

  struct PositionIds {
    uint256 dfmBase;
    uint256 dfmLimit;
    uint256 engineLimit;
  }

  struct Snapshot {
    uint256 dfmBase;
    uint256 dfmLimit;
    uint256 engineLimit;
    uint256 engineShares;
    uint256 idleAg;
    uint256 idleBlue;
    uint256 ownerAg;
    uint256 ownerBlue;
  }

  function setUp() public override {
    super.setUp();

    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);

    // Deploy engine stack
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
    universalRouter = new UniversalRouter(routerParams);

    vault = new AegisDFF(
      IERC20Metadata(agToken),
      "Redeem Flow Vault",
      permit2,
      block.timestamp + 1,
      manager,
      IPositionManager(address(lpm)),
      IUniversalRouter(address(universalRouter))
    );

    vault.transferOwnership(owner);
    vm.prank(owner);
    vault.acceptOwnership();

    vm.prank(owner);
    vault.setAegisRouter(router);
    vm.prank(owner);
    vault.setV1Hook(IHooks(address(spot)), true);
    vm.prank(owner);
    vault.setV2Hook(IHooks(address(engineHook)), true);

    dfmKey = poolKey;
    vm.prank(owner);
    (dfmPid,) = vault.addPool(dfmKey);

    engineKey = PoolKey({
      currency0: currency0,
      currency1: currency1,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 1,
      hooks: IHooks(address(engineHook))
    });
    manager.initialize(engineKey, SQRT_PRICE_1_1);
    vm.prank(owner);
    (enginePid,) = vault.addPool(engineKey);

    deal(agToken, address(vault), 5e24);

    vm.startPrank(owner);
    vault.approveToken(agToken);
    vault.approveToken(blueToken);
    vm.stopPrank();

    deal(blueToken, user1, SWAP_AMOUNT * 4);
    vm.prank(user1);
    IERC20(blueToken).approve(address(swapRouter), type(uint256).max);

    vm.prank(owner);
    vault.setTwapPeriods(0, 0);
    vm.prank(owner);
    vault.setRebalanceTwapMaxTicks(0);
    vm.prank(owner);
    vault.setRedeemTwapMaxTicks(0);

    uint256 initialShares = vault.balanceOf(address(this));
    vault.transfer(owner, initialShares);
  }

  // -------------------------------------------------------------------------
  // Tests
  // -------------------------------------------------------------------------

  function testRedeemToAgReturnValueAccurate() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 10;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    // Redeem to AG
    vm.prank(owner);
    uint256 returnedAssets = vault.redeem(sharesToRedeem, owner, owner);

    // Post-state
    Snapshot memory afterSnap = _snapshotState(ids, owner);
    uint256 actualAgReceived = afterSnap.ownerAg - beforeSnap.ownerAg;

    console2.log("Returned assets:", returnedAssets);
    console2.log("Actual AG received:", actualAgReceived);

    // CRITICAL: Verify return value matches actual balance change
    assertEq(returnedAssets, actualAgReceived, "Return value must match actual AG received");
    assertGt(returnedAssets, 0, "Should return positive amount");
  }

  function testRedeemToAgWithdrawsProportionally() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 10;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    // Redeem to AG
    vm.prank(owner);
    uint256 assetsOut = vault.redeem(sharesToRedeem, owner, owner);

    // Post-state
    Snapshot memory afterSnap = _snapshotState(ids, owner);

    uint256 baseDelta = beforeSnap.dfmBase - afterSnap.dfmBase;
    uint256 limitDelta = beforeSnap.dfmLimit - afterSnap.dfmLimit;
    uint256 engineShareDelta = beforeSnap.engineShares - afterSnap.engineShares;
    uint256 engineLimitDelta = beforeSnap.engineLimit - afterSnap.engineLimit;
    uint256 idleAgDelta = beforeSnap.idleAg - afterSnap.idleAg;
    uint256 ownerAgDelta = afterSnap.ownerAg - beforeSnap.ownerAg;
    
    // Verify vault balances changed appropriately
    console2.log("Vault AG before", beforeSnap.idleAg);
    console2.log("Vault AG after", afterSnap.idleAg);
    console2.log("Vault Blue before", beforeSnap.idleBlue);
    console2.log("Vault Blue after", afterSnap.idleBlue);

    _logLiquidity(
      "Redeem -> AG",
      beforeSnap.dfmBase,
      afterSnap.dfmBase,
      beforeSnap.dfmLimit,
      afterSnap.dfmLimit,
      beforeSnap.engineShares,
      afterSnap.engineShares,
      beforeSnap.engineLimit,
      afterSnap.engineLimit,
      beforeSnap.idleAg,
      afterSnap.idleAg,
      ownerAgDelta
    );

    assertGt(baseDelta, 0, "dfm base liquidity should decrease");
    assertGt(limitDelta, 0, "dfm limit liquidity should decrease");
    assertGt(engineShareDelta, 0, "engine shares should decrease");
    assertGt(engineLimitDelta, 0, "engine tail liquidity should decrease");
    assertGt(idleAgDelta, 0, "vault idle AG must decrease");
    assertEq(ownerAgDelta, assetsOut, "redeemed assets should be all AG");
    assertGt(ownerAgDelta, 0, "owner AG must increase");
    
    // Verify vault isn't accumulating leftover tokens
    assertLe(afterSnap.idleBlue, beforeSnap.idleBlue + 1000, "vault blue balance should not increase significantly");
    assertEq(afterSnap.ownerBlue, beforeSnap.ownerBlue, "owner should not receive blue tokens");

    uint256 expectedBaseDelta = Math.mulDiv(beforeSnap.dfmBase, sharesToRedeem, totalSupplyBefore);
    uint256 expectedLimitDelta = Math.mulDiv(beforeSnap.dfmLimit, sharesToRedeem, totalSupplyBefore);
    uint256 expectedEngineDelta = Math.mulDiv(beforeSnap.engineShares, sharesToRedeem, totalSupplyBefore);

    if (expectedBaseDelta > 0) {
      assertApproxEqRel(baseDelta, expectedBaseDelta, 1e16); // 1% tolerance
    }
    if (expectedLimitDelta > 0) {
      assertApproxEqRel(limitDelta, expectedLimitDelta, 1e16);
    }
    if (expectedEngineDelta > 0) {
      assertApproxEqRel(engineShareDelta, expectedEngineDelta, 1e16);
    }
  }

  function testRedeemProportionalWithFee() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 10;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    // Redeem proportionally (returns mix of tokens, not converted)
    vm.prank(owner);
    uint256[] memory minAmounts = new uint256[](2);
    (Currency[] memory tokens, uint256[] memory amounts) = vault.redeemFromPositions(sharesToRedeem, owner, owner, minAmounts);

    // Post-state
    Snapshot memory afterSnap = _snapshotState(ids, owner);

    uint256 baseDelta = beforeSnap.dfmBase - afterSnap.dfmBase;
    uint256 limitDelta = beforeSnap.dfmLimit - afterSnap.dfmLimit;
    uint256 engineShareDelta = beforeSnap.engineShares - afterSnap.engineShares;
    uint256 engineLimitDelta = beforeSnap.engineLimit - afterSnap.engineLimit;
    uint256 idleAgDelta = beforeSnap.idleAg - afterSnap.idleAg;
    uint256 ownerAgDelta = afterSnap.ownerAg - beforeSnap.ownerAg;
    uint256 ownerBlueDelta = afterSnap.ownerBlue - beforeSnap.ownerBlue;

    // Verify vault balances
    console2.log("Vault AG before", beforeSnap.idleAg);
    console2.log("Vault AG after", afterSnap.idleAg);
    console2.log("Vault Blue before", beforeSnap.idleBlue);
    console2.log("Vault Blue after", afterSnap.idleBlue);

    _logLiquidity(
      "Redeem Proportional",
      beforeSnap.dfmBase,
      afterSnap.dfmBase,
      beforeSnap.dfmLimit,
      afterSnap.dfmLimit,
      beforeSnap.engineShares,
      afterSnap.engineShares,
      beforeSnap.engineLimit,
      afterSnap.engineLimit,
      beforeSnap.idleAg,
      afterSnap.idleAg,
      ownerAgDelta
    );

    // Verify withdrawals happened from all positions
    assertGt(baseDelta, 0, "dfm base liquidity should decrease");
    assertGt(limitDelta, 0, "dfm limit liquidity should decrease");
    assertGt(engineShareDelta, 0, "engine shares should decrease");
    assertGt(engineLimitDelta, 0, "engine tail liquidity should decrease");
    assertGt(idleAgDelta, 0, "vault idle AG must decrease");

    // Verify owner received tokens (should receive both AG and Blue)
    assertGt(tokens.length, 0, "should return tokens");
    assertGt(amounts.length, 0, "should return amounts");
    assertEq(tokens.length, amounts.length, "tokens and amounts mismatch");
    assertGt(ownerAgDelta, 0, "owner should receive AG");
    assertGt(ownerBlueDelta, 0, "owner should receive Blue tokens");

    console2.log("Tokens returned", tokens.length);
    console2.log("Owner AG delta", ownerAgDelta);
    console2.log("Owner Blue delta", ownerBlueDelta);
    
    // CRITICAL: Verify returned amounts match actual balance changes
    assertEq(tokens.length, 2, "Should return 2 tokens");
    
    // Check first token (should be AG or Blue)
    if (tokens[0] == Currency.wrap(agToken)) {
      assertEq(amounts[0], ownerAgDelta, "Returned AG amount must match actual");
      console2.log("Token[0] AG amount matches:", amounts[0]);
    } else {
      assertEq(amounts[0], ownerBlueDelta, "Returned Blue amount must match actual");
      console2.log("Token[0] Blue amount matches:", amounts[0]);
    }
    
    // Check second token
    if (tokens[1] == Currency.wrap(blueToken)) {
      assertEq(amounts[1], ownerBlueDelta, "Returned Blue amount must match actual");
      console2.log("Token[1] Blue amount matches:", amounts[1]);
    } else {
      assertEq(amounts[1], ownerAgDelta, "Returned AG amount must match actual");
      console2.log("Token[1] AG amount matches:", amounts[1]);
    }

    // Verify vault isn't accumulating leftover tokens
    assertLe(afterSnap.idleBlue, beforeSnap.idleBlue + 1000, "vault blue balance should not increase significantly");

    // Verify proportions with 2.5% fee (97.5% payout)
    uint256 maxBps = MAX_BPS;
    uint256 netBps = maxBps - POSITIONS_FEE_BPS;

    uint256 expectedBaseDelta = Math.mulDiv(beforeSnap.dfmBase, sharesToRedeem, totalSupplyBefore);
    expectedBaseDelta = Math.mulDiv(expectedBaseDelta, netBps, maxBps);

    uint256 expectedLimitDelta = Math.mulDiv(beforeSnap.dfmLimit, sharesToRedeem, totalSupplyBefore);
    expectedLimitDelta = Math.mulDiv(expectedLimitDelta, netBps, maxBps);

    uint256 expectedEngineDelta = Math.mulDiv(beforeSnap.engineShares, sharesToRedeem, totalSupplyBefore);
    expectedEngineDelta = Math.mulDiv(expectedEngineDelta, netBps, maxBps);

    if (expectedBaseDelta > 0) {
      assertApproxEqRel(baseDelta, expectedBaseDelta, 1e16);
    }
    if (expectedLimitDelta > 0) {
      assertApproxEqRel(limitDelta, expectedLimitDelta, 1e16);
    }
    if (expectedEngineDelta > 0) {
      assertApproxEqRel(engineShareDelta, expectedEngineDelta, 1e16);
    }
  }

  function testRedeemToOtherReturnValueAccurate() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 8;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    vm.prank(owner);
    uint256 returnedAmount = vault.redeemToOther(sharesToRedeem, owner, owner, Currency.wrap(blueToken), 0);

    Snapshot memory afterSnap = _snapshotState(ids, owner);
    uint256 actualBlueReceived = afterSnap.ownerBlue - beforeSnap.ownerBlue;

    console2.log("Returned amount:", returnedAmount);
    console2.log("Actual Blue received:", actualBlueReceived);

    // CRITICAL: Verify return value matches actual balance change
    assertEq(returnedAmount, actualBlueReceived, "Return value must match actual Blue received");
    assertGt(returnedAmount, 0, "Should return positive amount");
    assertEq(afterSnap.ownerAg, beforeSnap.ownerAg, "Should not receive AG directly");
  }

  function testRedeemToBlueTokenAppliesFee() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 8;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    vm.prank(owner);
    uint256 outputAmount = vault.redeemToOther(sharesToRedeem, owner, owner, Currency.wrap(blueToken), 0);

    Snapshot memory afterSnap = _snapshotState(ids, owner);

    uint256 ownerBlueDelta = afterSnap.ownerBlue - beforeSnap.ownerBlue;
    uint256 baseDelta = beforeSnap.dfmBase - afterSnap.dfmBase;
    uint256 limitDelta = beforeSnap.dfmLimit - afterSnap.dfmLimit;
    uint256 engineShareDelta = beforeSnap.engineShares - afterSnap.engineShares;
    uint256 engineLimitDelta = beforeSnap.engineLimit - afterSnap.engineLimit;
    
    // Verify vault balances
    console2.log("Vault AG before", beforeSnap.idleAg);
    console2.log("Vault AG after", afterSnap.idleAg);
    console2.log("Vault Blue before", beforeSnap.idleBlue);
    console2.log("Vault Blue after", afterSnap.idleBlue);

    _logLiquidity(
      "Redeem -> Blue",
      beforeSnap.dfmBase,
      afterSnap.dfmBase,
      beforeSnap.dfmLimit,
      afterSnap.dfmLimit,
      beforeSnap.engineShares,
      afterSnap.engineShares,
      beforeSnap.engineLimit,
      afterSnap.engineLimit,
      beforeSnap.idleAg,
      afterSnap.idleAg,
      ownerBlueDelta
    );

    assertGt(ownerBlueDelta, 0, "owner must receive blue token");
    assertEq(outputAmount, ownerBlueDelta, "output amount mismatch");
    assertEq(afterSnap.ownerAg, beforeSnap.ownerAg, "owner should not receive AG directly");
    assertLt(afterSnap.idleAg, beforeSnap.idleAg, "vault AG should decrease");
    assertGt(baseDelta, 0, "dfm base should decrease");
    assertGt(limitDelta, 0, "dfm limit should decrease");
    assertGt(engineShareDelta, 0, "engine shares should decrease");
    assertGt(engineLimitDelta, 0, "engine limit should decrease");
    
    // Verify vault isn't accumulating AG tokens (converted everything to blue)
    assertLe(afterSnap.idleAg, beforeSnap.idleAg, "vault AG should decrease or stay same");
    assertLe(afterSnap.idleBlue, beforeSnap.idleBlue + 1000, "vault blue balance should not increase significantly");

    uint256 maxBps = MAX_BPS;
    uint256 netBps = maxBps - OTHER_FEE_BPS;

    uint256 expectedBaseDelta = Math.mulDiv(beforeSnap.dfmBase, sharesToRedeem, totalSupplyBefore);
    expectedBaseDelta = Math.mulDiv(expectedBaseDelta, netBps, maxBps);

    uint256 expectedLimitDelta = Math.mulDiv(beforeSnap.dfmLimit, sharesToRedeem, totalSupplyBefore);
    expectedLimitDelta = Math.mulDiv(expectedLimitDelta, netBps, maxBps);

    uint256 expectedEngineDelta = Math.mulDiv(beforeSnap.engineShares, sharesToRedeem, totalSupplyBefore);
    expectedEngineDelta = Math.mulDiv(expectedEngineDelta, netBps, maxBps);

    if (expectedBaseDelta > 0) {
      assertApproxEqRel(baseDelta, expectedBaseDelta, 1e16);
    }
    if (expectedLimitDelta > 0) {
      assertApproxEqRel(limitDelta, expectedLimitDelta, 1e16);
    }
    if (expectedEngineDelta > 0) {
      assertApproxEqRel(engineShareDelta, expectedEngineDelta, 1e16);
    }
  }

  function testRedeemWithMinAmountOut() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 10;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);

    // Test the overloaded function with minAmountOut
    uint256 minAmountOut = 1; // Very low, just to ensure it doesn't revert
    
    vm.prank(owner);
    uint256 returnedAssets = vault.redeem(sharesToRedeem, owner, owner, minAmountOut);

    Snapshot memory afterSnap = _snapshotState(ids, owner);
    uint256 actualAgReceived = afterSnap.ownerAg - beforeSnap.ownerAg;

    console2.log("Returned assets with minAmountOut:", returnedAssets);
    console2.log("Actual AG received:", actualAgReceived);
    console2.log("Min amount out:", minAmountOut);

    // CRITICAL: Verify return value matches actual balance change
    assertEq(returnedAssets, actualAgReceived, "Return value must match actual AG received");
    assertGe(returnedAssets, minAmountOut, "Should meet minimum output");
    assertGt(returnedAssets, 0, "Should return positive amount");
  }

  function testRedeemWithMinAmountOutRevertsOnSlippage() public {
    _prepareRebalancedPools();

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 10;
    require(sharesToRedeem > 0, "sharesToRedeem=0");

    _assertPreconditions();

    // Set unrealistic minAmountOut (way too high)
    uint256 unrealisticMinAmountOut = type(uint256).max;

    vm.prank(owner);
    vm.expectRevert(abi.encodeWithSignature("InsufficientOutput()"));
    vault.redeem(sharesToRedeem, owner, owner, unrealisticMinAmountOut);
  }

  function testWithdrawReturnValueAccurate() public {
    _prepareRebalancedPools();

    uint256 totalAssetsBefore = vault.totalAssets();
    uint256 assetsToWithdraw = totalAssetsBefore / 100; // 1% of total
    require(assetsToWithdraw > 0, "assetsToWithdraw=0");

    _assertPreconditions();

    PositionIds memory ids = _positionIds();
    Snapshot memory beforeSnap = _snapshotState(ids, owner);
    uint256 sharesBefore = vault.balanceOf(owner);

    // Withdraw specific asset amount
    vm.prank(owner);
    uint256 returnedShares = vault.withdraw(assetsToWithdraw, owner, owner);

    Snapshot memory afterSnap = _snapshotState(ids, owner);
    uint256 sharesAfter = vault.balanceOf(owner);
    uint256 actualSharesBurned = sharesBefore - sharesAfter;
    uint256 actualAgReceived = afterSnap.ownerAg - beforeSnap.ownerAg;

    console2.log("Assets to withdraw:", assetsToWithdraw);
    console2.log("Returned shares:", returnedShares);
    console2.log("Actual shares burned:", actualSharesBurned);
    console2.log("Actual AG received:", actualAgReceived);

    // CRITICAL: Verify return value matches actual shares burned
    assertEq(returnedShares, actualSharesBurned, "Return value must match actual shares burned");
    assertGt(returnedShares, 0, "Should burn shares");
    assertGt(actualAgReceived, 0, "Owner should receive AG");
    
    // Verify positions were withdrawn from
    assertLt(afterSnap.dfmBase, beforeSnap.dfmBase, "DFM base should decrease");
    assertLt(afterSnap.dfmLimit, beforeSnap.dfmLimit, "DFM limit should decrease");
    assertLt(afterSnap.engineShares, beforeSnap.engineShares, "Engine shares should decrease");
  }

  function testRedeemToNativeCurrencyAcrossHooks() public {
    vm.warp(vault.REBALANCE_START() + 2);

    Currency nativeCurrency = Currency.wrap(address(0));

    PoolKey memory nativeV1Key = PoolKey({
      currency0: nativeCurrency,
      currency1: currency0,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 60,
      hooks: IHooks(address(spot))
    });
    manager.initialize(nativeV1Key, SQRT_PRICE_1_1);
    vm.prank(owner);
    (PoolId nativeV1Pid,) = vault.addPool(nativeV1Key);
    vm.prank(owner);
    vault.seedPool(nativeV1Pid, SEED_AMOUNT);

    PoolKey memory nativeV2Key = PoolKey({
      currency0: nativeCurrency,
      currency1: currency0,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 1,
      hooks: IHooks(address(engineHook))
    });
    manager.initialize(nativeV2Key, SQRT_PRICE_1_1);
    vm.prank(owner);
    (PoolId nativeV2Pid,) = vault.addPool(nativeV2Key);
    vm.prank(owner);
    vault.seedPool(nativeV2Pid, SEED_AMOUNT);

    _swapIntoNativePosition(nativeV1Key, SWAP_AMOUNT);
    _swapIntoNativePosition(nativeV2Key, SWAP_AMOUNT);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    vm.deal(address(vault), address(vault).balance + 3e24);

    vm.prank(owner);
    vault.rebalanceFullRange(nativeV1Pid, false);
    vm.prank(owner);
    vault.rebalanceFullRange(nativeV2Pid, false);

    // Verify native V1 pool holds an active full-range base position with liquidity
    (uint256 nativeV1BaseId, uint256 nativeV1LimitId) = vault.getPoolPositions(nativeV1Pid);
    assertGt(nativeV1BaseId, 0, "native V1 base position missing");
    assertGt(
      lpm.getPositionLiquidity(nativeV1BaseId), 0, "native V1 base position lacks liquidity after rebalance"
    );
    // Optional limit should either be zero or hold liquidity if present
    if (nativeV1LimitId != 0) {
      assertGt(
        lpm.getPositionLiquidity(nativeV1LimitId), 0, "native V1 limit position lacks liquidity after rebalance"
      );
    }

    // Verify native V2 pool minted engine shares and has an active tail position
    (uint256 nativeV2BaseId, uint256 nativeV2LimitId) = vault.getPoolPositions(nativeV2Pid);
    uint256 nativeV2ShareId = uint256(PoolId.unwrap(nativeV2Pid));
    assertGt(
      engine.balanceOf(address(vault), nativeV2ShareId), 0, "native V2 engine shares missing after rebalance"
    );
    assertEq(nativeV2BaseId, 0, "native V2 base position should remain unused");
    assertGt(nativeV2LimitId, 0, "native V2 tail position missing");
    assertGt(
      lpm.getPositionLiquidity(nativeV2LimitId), 0, "native V2 tail position lacks liquidity after rebalance"
    );

    deal(agToken, address(vault), IERC20(agToken).balanceOf(address(vault)) + 2e24);

    uint256 totalSupplyBefore = vault.totalSupply();
    uint256 sharesToRedeem = totalSupplyBefore / 15;
    if (sharesToRedeem == 0) sharesToRedeem = totalSupplyBefore;

    uint256 ownerEthBefore = owner.balance;
    uint256 vaultEthBefore = address(vault).balance;

    vm.prank(owner);
    uint256 nativeOut =
      vault.redeemToOther(sharesToRedeem, owner, owner, nativeCurrency, 0);

    uint256 ownerEthAfter = owner.balance;
    uint256 vaultEthAfter = address(vault).balance;

    assertGt(nativeOut, 0, "should redeem native currency");
    assertEq(ownerEthAfter - ownerEthBefore, nativeOut, "native amount mismatch");
    assertLe(vaultEthAfter, vaultEthBefore, "vault native balance should not increase");
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  function _prepareRebalancedPools() internal {
    vm.warp(vault.REBALANCE_START() + 2);

    vm.startPrank(owner);
    vault.seedPool(dfmPid, SEED_AMOUNT);
    vault.seedPool(enginePid, SEED_AMOUNT);
    vm.stopPrank();

    _swapIntoDfmPosition(SWAP_AMOUNT);
    _swapIntoEnginePosition(SWAP_AMOUNT);

    vm.warp(block.timestamp + 5);
    vm.roll(block.number + 1);

    vm.prank(owner);
    vault.rebalanceFullRange(dfmPid, false);
    vm.prank(owner);
    vault.rebalanceFullRange(enginePid, false);

    deal(agToken, address(vault), IERC20(agToken).balanceOf(address(vault)) + 2e24);
  }

  function _positionIds() internal view returns (PositionIds memory ids) {
    (uint256 dfmBaseId, uint256 dfmLimitId) = vault.getPoolPositions(dfmPid);
    (, uint256 engineLimitId) = vault.getPoolPositions(enginePid);
    ids = PositionIds({ dfmBase: dfmBaseId, dfmLimit: dfmLimitId, engineLimit: engineLimitId });
  }

  function _snapshotState(PositionIds memory ids, address account) internal view returns (Snapshot memory snap) {
    snap.dfmBase = lpm.getPositionLiquidity(ids.dfmBase);
    snap.dfmLimit = lpm.getPositionLiquidity(ids.dfmLimit);
    snap.engineLimit = lpm.getPositionLiquidity(ids.engineLimit);
    snap.engineShares = engine.balanceOf(address(vault), _engineShareId());
    snap.idleAg = IERC20(agToken).balanceOf(address(vault));
    snap.idleBlue = IERC20(blueToken).balanceOf(address(vault));
    snap.ownerAg = IERC20(agToken).balanceOf(account);
    snap.ownerBlue = IERC20(blueToken).balanceOf(account);
  }

  function _swapIntoDfmPosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(dfmKey, params, settings, bytes(""));
  }

  function _swapIntoEnginePosition(uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: false,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
    });
    vm.prank(user1);
    swapRouter.swap(engineKey, params, settings, bytes(""));
  }

  function _swapIntoNativePosition(PoolKey memory key, uint256 amount) internal {
    PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false });
    SwapParams memory params = SwapParams({
      zeroForOne: true,
      amountSpecified: -int256(amount),
      sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
    });
    vm.deal(user1, amount);
    vm.prank(user1);
    swapRouter.swap{ value: amount }(key, params, settings, bytes(""));
  }

  function _engineShareId() internal view returns (uint256) {
    return uint256(PoolId.unwrap(enginePid));
  }

  function _assertPreconditions() internal view {
    (uint256 dfmBaseId, uint256 dfmLimitId) = vault.getPoolPositions(dfmPid);
    require(dfmBaseId != 0, "DFM base missing");
    require(dfmLimitId != 0, "DFM limit missing");

    (uint256 engineBaseId, uint256 engineLimitId) = vault.getPoolPositions(enginePid);
    require(engineLimitId != 0, "Engine tail missing");

    uint256 engineShares = engine.balanceOf(address(vault), _engineShareId());
    require(engineShares > 0, "Engine shares missing");

    require(IERC20(agToken).balanceOf(address(vault)) > 0, "Idle AG required");
  }

  function _logLiquidity(
    string memory label,
    uint256 baseBefore,
    uint256 baseAfter,
    uint256 limitBefore,
    uint256 limitAfter,
    uint256 engineSharesBefore,
    uint256 engineSharesAfter,
    uint256 engineLimitBefore,
    uint256 engineLimitAfter,
    uint256 idleAgBefore,
    uint256 idleAgAfter,
    uint256 ownerDelta
  ) internal {
    console2.log(string.concat("\n--- ", label, " ---"));
    console2.log("DFM base before", baseBefore);
    console2.log("DFM base after", baseAfter);
    console2.log("DFM limit before", limitBefore);
    console2.log("DFM limit after", limitAfter);
    console2.log("Engine shares before", engineSharesBefore);
    console2.log("Engine shares after", engineSharesAfter);
    console2.log("Engine limit before", engineLimitBefore);
    console2.log("Engine limit after", engineLimitAfter);
    console2.log("Idle AG before", idleAgBefore);
    console2.log("Idle AG after", idleAgAfter);
    console2.log("Owner delta", ownerDelta);
  }
}
