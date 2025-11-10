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

contract AegisDFFSlippageProtectionTest is Base_Test {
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
  uint256 internal constant TARGET_AMOUNT = 5e18; // Target 5 tokens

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
      "Slippage Test Vault",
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
    vault.setRebalanceTwapMaxTicks(0);
    vm.prank(owner);
    vault.setRedeemTwapMaxTicks(0);

    uint256 initialShares = vault.balanceOf(address(this));
    vault.transfer(owner, initialShares);

    _prepareRebalancedPools();
  }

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

  // -------------------------------------------------------------------------
  // Slippage Protection Tests
  // -------------------------------------------------------------------------

  function testRedeemToAgStaticCallWithSlippageProtection() public {
    // Add some idle tokens to the vault to test idle coin withdrawal
    deal(agToken, address(vault), IERC20(agToken).balanceOf(address(vault)) + 5e23); // Add 500 AG
    deal(blueToken, address(vault), IERC20(blueToken).balanceOf(address(vault)) + 1e22); // Add 10 Blue
    
    uint256 sharesToRedeem = vault.totalSupply() / 100; // 1% of supply
    uint256 totalSupply = vault.totalSupply();
    
    // Record vault's idle token balances before
    uint256 vaultAgBalanceBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBalanceBefore = IERC20(blueToken).balanceOf(address(vault));
    console2.log("Vault idle AG balance before:", vaultAgBalanceBefore);
    console2.log("Vault idle Blue balance before:", vaultBlueBalanceBefore);
    
    // Take snapshot for static call simulation
    uint256 snapshot = vm.snapshot();
    
    // Simulate the call to predict output
    vm.prank(owner);
    uint256 expectedAssets = vault.redeem(sharesToRedeem, owner, owner);
    console2.log("Static call predicted AG:", expectedAssets);
    
    // Revert to snapshot
    vm.revertTo(snapshot);
    
    // Calculate min with 0.3% slippage tolerance
    uint256 minAmountOut = (expectedAssets * 997) / 1000;
    console2.log("Min amount with 0.3% slippage:", minAmountOut);
    
    // Record balance before redemption
    uint256 ownerAgBalanceBefore = IERC20(agToken).balanceOf(owner);
    
    // Execute with slippage protection
    vm.prank(owner);
    uint256 actualAssets = vault.redeem(sharesToRedeem, owner, owner, minAmountOut);
    
    console2.log("Actual AG received:", actualAssets);
    
    // Verify wallet balance increased by the returned amount
    uint256 ownerAgBalanceAfter = IERC20(agToken).balanceOf(owner);
    assertEq(ownerAgBalanceAfter - ownerAgBalanceBefore, actualAssets, "Owner wallet should receive exact returned amount");
    
    // Check vault's idle token balances after
    uint256 vaultAgBalanceAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBalanceAfter = IERC20(blueToken).balanceOf(address(vault));
    console2.log("Vault idle AG balance after:", vaultAgBalanceAfter);
    console2.log("Vault idle Blue balance after:", vaultBlueBalanceAfter);
    
    // Verify idle coins were withdrawn proportionally (no fee for redeemToAsset)
    uint256 netBps = 10000; // 100% goes to redeemer (no fee)
    if (vaultAgBalanceBefore > 0) {
      uint256 expectedIdleReduction = (vaultAgBalanceBefore * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualIdleReduction = vaultAgBalanceBefore - vaultAgBalanceAfter;
      console2.log("Idle AG - Expected reduction:", expectedIdleReduction);
      console2.log("Idle AG - Actual reduction:", actualIdleReduction);
      assertApproxEqRel(actualIdleReduction, expectedIdleReduction, 1e15, "Idle AG should be withdrawn proportionally");
    }
    
    if (vaultBlueBalanceBefore > 0) {
      uint256 expectedIdleReduction = (vaultBlueBalanceBefore * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualIdleReduction = vaultBlueBalanceBefore - vaultBlueBalanceAfter;
      console2.log("Idle Blue - Expected reduction:", expectedIdleReduction);
      console2.log("Idle Blue - Actual reduction:", actualIdleReduction);
      assertApproxEqRel(actualIdleReduction, expectedIdleReduction, 1e15, "Idle Blue should be withdrawn proportionally");
    }
    
    assertGe(actualAssets, minAmountOut, "Should meet slippage protection");
    assertApproxEqRel(actualAssets, expectedAssets, 1e15, "Should be within 0.1% of prediction");
  }

  function testRedeemToOtherStaticCallWithSlippageProtection() public {
    // Add some idle tokens to the vault to test idle coin withdrawal
    deal(agToken, address(vault), IERC20(agToken).balanceOf(address(vault)) + 5e23); // Add 500 AG
    deal(blueToken, address(vault), IERC20(blueToken).balanceOf(address(vault)) + 1e22); // Add 10 Blue
    
    uint256 sharesToRedeem = vault.totalSupply() / 50; // 2% of supply
    uint256 totalSupply = vault.totalSupply();
    
    // Record vault's idle token balances before
    uint256 vaultAgBalanceBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBalanceBefore = IERC20(blueToken).balanceOf(address(vault));
    console2.log("Vault idle AG balance before:", vaultAgBalanceBefore);
    console2.log("Vault idle Blue balance before:", vaultBlueBalanceBefore);
    
    // Take snapshot for static call simulation
    uint256 snapshot = vm.snapshot();
    
    // Simulate the call to predict output
    vm.prank(owner);
    uint256 expectedBlue = vault.redeemToOther(sharesToRedeem, owner, owner, Currency.wrap(blueToken), 0);
    console2.log("Static call predicted Blue:", expectedBlue);
    
    // Revert to snapshot
    vm.revertTo(snapshot);
    
    // Calculate min with 0.3% slippage tolerance
    uint256 minAmountOut = (expectedBlue * 997) / 1000;
    console2.log("Min amount with 0.3% slippage:", minAmountOut);
    
    // Record balance before redemption
    uint256 balanceBefore = IERC20(blueToken).balanceOf(owner);
    
    // Execute with slippage protection
    vm.prank(owner);
    uint256 actualBlue = vault.redeemToOther(sharesToRedeem, owner, owner, Currency.wrap(blueToken), minAmountOut);
    
    console2.log("Actual Blue received:", actualBlue);
    
    // Verify wallet balance increased by the returned amount
    uint256 balanceAfter = IERC20(blueToken).balanceOf(owner);
    assertEq(balanceAfter - balanceBefore, actualBlue, "Owner wallet should receive exact returned amount");
    
    // Check vault's idle token balances after
    uint256 vaultAgBalanceAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBalanceAfter = IERC20(blueToken).balanceOf(address(vault));
    console2.log("Vault idle AG balance after:", vaultAgBalanceAfter);
    console2.log("Vault idle Blue balance after:", vaultBlueBalanceAfter);
    
    // Verify idle coins were withdrawn proportionally (accounting for 5% fee: netBps = 9500)
    uint256 netBps = 9500; // 95% goes to redeemer (5% fee for redeemToOther)
    if (vaultAgBalanceBefore > 0) {
      uint256 expectedIdleReduction = (vaultAgBalanceBefore * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualIdleReduction = vaultAgBalanceBefore - vaultAgBalanceAfter;
      console2.log("Idle AG - Expected reduction:", expectedIdleReduction);
      console2.log("Idle AG - Actual reduction:", actualIdleReduction);
      assertApproxEqRel(actualIdleReduction, expectedIdleReduction, 1e15, "Idle AG should be withdrawn proportionally");
    }
    
    if (vaultBlueBalanceBefore > 0) {
      uint256 expectedIdleReduction = (vaultBlueBalanceBefore * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualIdleReduction = vaultBlueBalanceBefore - vaultBlueBalanceAfter;
      console2.log("Idle Blue - Expected reduction:", expectedIdleReduction);
      console2.log("Idle Blue - Actual reduction:", actualIdleReduction);
      assertApproxEqRel(actualIdleReduction, expectedIdleReduction, 1e15, "Idle Blue should be withdrawn proportionally");
    }
    
    assertGe(actualBlue, minAmountOut, "Should meet slippage protection");
    assertApproxEqRel(actualBlue, expectedBlue, 1e15, "Should be within 0.1% of prediction");
  }

  function testRedeemFromPositionsStaticCallWithSlippageProtection() public {
    // Add some idle tokens to the vault to test idle coin withdrawal
    deal(agToken, address(vault), IERC20(agToken).balanceOf(address(vault)) + 5e23); // Add 500 AG
    deal(blueToken, address(vault), IERC20(blueToken).balanceOf(address(vault)) + 1e22); // Add 10 Blue
    
    uint256 sharesToRedeem = vault.totalSupply() / 100; // 1% of supply
    uint256 totalSupply = vault.totalSupply();
    
    console2.log("=== BEFORE REDEMPTION ===");
    console2.log("Total supply:", totalSupply);
    console2.log("Shares to redeem:", sharesToRedeem);
    console2.log("Redemption percentage:", (sharesToRedeem * 10000) / totalSupply, "bps");
    
    // Record vault's idle token balances
    uint256 vaultAgBalanceBefore = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBalanceBefore = IERC20(blueToken).balanceOf(address(vault));
    console2.log("Vault idle AG balance before:", vaultAgBalanceBefore);
    console2.log("Vault idle Blue balance before:", vaultBlueBalanceBefore);
    
    // Record DFM pool NFT positions (V1 hook uses NFT positions for both base and limit)
    (uint256 dfmBaseBefore, uint256 dfmLimitBefore) = vault.getPoolPositions(dfmPid);
    uint128 dfmBaseLiqBefore = dfmBaseBefore != 0 ? lpm.getPositionLiquidity(dfmBaseBefore) : 0;
    uint128 dfmLimitLiqBefore = dfmLimitBefore != 0 ? lpm.getPositionLiquidity(dfmLimitBefore) : 0;
    
    console2.log("DFM base liquidity before:", dfmBaseLiqBefore);
    console2.log("DFM limit liquidity before:", dfmLimitLiqBefore);
    
    // Record engine pool: base position = engine shares, limit position = NFT
    (uint256 engineBaseBefore, uint256 engineLimitBefore) = vault.getPoolPositions(enginePid);
    uint128 engineLimitLiqBefore = engineLimitBefore != 0 ? lpm.getPositionLiquidity(engineLimitBefore) : 0;
    
    uint256 engineSharesBefore = 0;
    if (address(vault.AEGIS_ENGINE()) != address(0)) {
      uint256 engineShareId = uint256(PoolId.unwrap(enginePid));
      engineSharesBefore = vault.AEGIS_ENGINE().balanceOf(address(vault), engineShareId);
      console2.log("Engine shares (base liquidity) before:", engineSharesBefore);
    }
    console2.log("Engine limit liquidity before:", engineLimitLiqBefore);
    
    // Take snapshot for static call simulation
    uint256 snapshot = vm.snapshot();
    
    // Simulate the call to predict output
    vm.prank(owner);
    uint256[] memory minAmounts1 = new uint256[](0);
    (Currency[] memory expectedTokens, uint256[] memory expectedAmounts) = vault.redeemFromPositions(sharesToRedeem, owner, owner, minAmounts1);
    
    console2.log("Static call predicted tokens:", expectedTokens.length);
    for (uint256 i = 0; i < expectedTokens.length; i++) {
      console2.log("Token", i, "amount:", expectedAmounts[i]);
    }
    
    // Revert to snapshot
    vm.revertTo(snapshot);
    
    // Calculate min with 0.3% slippage tolerance
    uint256[] memory minAmountsOut = new uint256[](expectedAmounts.length);
    for (uint256 i = 0; i < expectedAmounts.length; i++) {
      minAmountsOut[i] = (expectedAmounts[i] * 997) / 1000;
      console2.log("Token", i, "min amount:", minAmountsOut[i]);
    }
    
    // Execute with slippage protection
    vm.prank(owner);
    (Currency[] memory actualTokens, uint256[] memory actualAmounts) = vault.redeemFromPositions(sharesToRedeem, owner, owner, minAmountsOut);
    
    assertEq(actualTokens.length, expectedTokens.length, "Token count should match");
    for (uint256 i = 0; i < actualAmounts.length; i++) {
      console2.log("Actual token", i, "amount:", actualAmounts[i]);
      assertGe(actualAmounts[i], minAmountsOut[i], "Should meet slippage protection");
      assertApproxEqRel(actualAmounts[i], expectedAmounts[i], 1e15, "Should be within 0.1% of prediction");
    }
    
    console2.log("=== AFTER REDEMPTION ===");
    
    // Check vault's idle token balances after
    uint256 vaultAgBalanceAfter = IERC20(agToken).balanceOf(address(vault));
    uint256 vaultBlueBalanceAfter = IERC20(blueToken).balanceOf(address(vault));
    console2.log("Vault idle AG balance after:", vaultAgBalanceAfter);
    console2.log("Vault idle Blue balance after:", vaultBlueBalanceAfter);
    
    // Check DFM pool NFT positions after
    (uint256 dfmBaseAfter, uint256 dfmLimitAfter) = vault.getPoolPositions(dfmPid);
    uint128 dfmBaseLiqAfter = dfmBaseAfter != 0 ? lpm.getPositionLiquidity(dfmBaseAfter) : 0;
    uint128 dfmLimitLiqAfter = dfmLimitAfter != 0 ? lpm.getPositionLiquidity(dfmLimitAfter) : 0;
    
    // Check engine pool: limit position NFT and engine shares
    (uint256 engineBaseAfter, uint256 engineLimitAfter) = vault.getPoolPositions(enginePid);
    uint128 engineLimitLiqAfter = engineLimitAfter != 0 ? lpm.getPositionLiquidity(engineLimitAfter) : 0;
    
    uint256 engineSharesAfter = 0;
    if (address(vault.AEGIS_ENGINE()) != address(0)) {
      uint256 engineShareId = uint256(PoolId.unwrap(enginePid));
      engineSharesAfter = vault.AEGIS_ENGINE().balanceOf(address(vault), engineShareId);
      console2.log("Engine shares (base liquidity) after:", engineSharesAfter);
    }
    console2.log("Engine limit liquidity after:", engineLimitLiqAfter);
    
    // Verify each position was reduced proportionally (accounting for 2.5% fee: netBps = 9750)
    uint256 netBps = 9750; // 97.5% goes to redeemer
    console2.log("=== PROPORTIONAL VERIFICATION (net 97.5% after 2.5% fee) ===");
    
    // Verify idle coins were withdrawn proportionally
    if (vaultAgBalanceBefore > 0) {
      uint256 expectedIdleReduction = (vaultAgBalanceBefore * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualIdleReduction = vaultAgBalanceBefore - vaultAgBalanceAfter;
      console2.log("Idle AG - Expected:", expectedIdleReduction);
      console2.log("Idle AG - Actual:", actualIdleReduction);
      assertApproxEqRel(actualIdleReduction, expectedIdleReduction, 1e15, "Idle AG should be withdrawn proportionally");
    }
    
    if (vaultBlueBalanceBefore > 0) {
      uint256 expectedIdleReduction = (vaultBlueBalanceBefore * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualIdleReduction = vaultBlueBalanceBefore - vaultBlueBalanceAfter;
      console2.log("Idle Blue - Expected:", expectedIdleReduction);
      console2.log("Idle Blue - Actual:", actualIdleReduction);
      assertApproxEqRel(actualIdleReduction, expectedIdleReduction, 1e15, "Idle Blue should be withdrawn proportionally");
    }
    
    // DFM pool - both base and limit are NFT positions
    if (dfmBaseLiqBefore > 0) {
      uint256 expectedReduction = (uint256(dfmBaseLiqBefore) * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualReduction = dfmBaseLiqBefore - dfmBaseLiqAfter;
      console2.log("DFM base NFT - Expected:", expectedReduction);
      console2.log("DFM base NFT - Actual:", actualReduction);
      assertApproxEqRel(actualReduction, expectedReduction, 1e15, "DFM base position should be reduced proportionally");
    }
    
    if (dfmLimitLiqBefore > 0) {
      uint256 expectedReduction = (uint256(dfmLimitLiqBefore) * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualReduction = dfmLimitLiqBefore - dfmLimitLiqAfter;
      console2.log("DFM limit NFT - Expected:", expectedReduction);
      console2.log("DFM limit NFT - Actual:", actualReduction);
      assertApproxEqRel(actualReduction, expectedReduction, 1e15, "DFM limit position should be reduced proportionally");
    }
    
    // Engine pool - base is engine shares, limit is NFT position
    if (engineSharesBefore > 0) {
      uint256 expectedShareReduction = (engineSharesBefore * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualShareReduction = engineSharesBefore - engineSharesAfter;
      console2.log("Engine base (shares) - Expected:", expectedShareReduction);
      console2.log("Engine base (shares) - Actual:", actualShareReduction);
      assertApproxEqRel(actualShareReduction, expectedShareReduction, 1e15, "Engine base (shares) should be reduced proportionally");
    }
    
    if (engineLimitLiqBefore > 0) {
      uint256 expectedReduction = (uint256(engineLimitLiqBefore) * sharesToRedeem * netBps) / (totalSupply * 10000);
      uint256 actualReduction = engineLimitLiqBefore - engineLimitLiqAfter;
      console2.log("Engine limit NFT - Expected:", expectedReduction);
      console2.log("Engine limit NFT - Actual:", actualReduction);
      assertApproxEqRel(actualReduction, expectedReduction, 1e15, "Engine limit NFT position should be reduced proportionally");
    }
  }

  function testFindSharesForTargetAgAmount() public {
    uint256 targetAmount = TARGET_AMOUNT; // 5 AG tokens
    console2.log("Target AG amount:", targetAmount);
    
    // Binary search for shares that give approximately target amount
    uint256 totalShares = vault.balanceOf(owner);
    uint256 low = 1;
    uint256 high = totalShares / 10; // Cap at 10% of supply
    uint256 bestShares = 0;
    uint256 bestOutput = 0;
    
    for (uint256 i = 0; i < 150; i++) { // Max 150 iterations for extreme precision
      uint256 tryShares = (low + high) / 2;
      
      // Take snapshot for static call
      uint256 snapshot = vm.snapshot();
      
      // Static call to estimate
      vm.prank(owner);
      uint256 estimatedAssets = vault.redeem(tryShares, owner, owner);
      console2.log("Try shares:", tryShares, "| Estimated AG:", estimatedAssets);
      
      // Revert snapshot
      vm.revertTo(snapshot);
      
      if (estimatedAssets < targetAmount) {
        low = tryShares + 1;
      } else {
        high = tryShares - 1;
        bestShares = tryShares;
        bestOutput = estimatedAssets;
      }
      
      // If we're within 0.01% of target, that's good enough (extremely tight)
      if (estimatedAssets >= targetAmount && estimatedAssets <= (targetAmount * 100001) / 100000) {
        bestShares = tryShares;
        bestOutput = estimatedAssets;
        break;
      }
    }
    
    require(bestShares > 0, "Could not find suitable shares");
    console2.log("Best shares found:", bestShares);
    console2.log("Expected output:", bestOutput);
    
    // Now redeem with 0.1% tolerance
    uint256 minAmountOut = (bestOutput * 999) / 1000;
    console2.log("Min amount (0.1% tolerance):", minAmountOut);
    
    uint256 agBefore = IERC20(agToken).balanceOf(owner);
    vm.prank(owner);
    uint256 actualAssets = vault.redeem(bestShares, owner, owner, minAmountOut);
    uint256 agAfter = IERC20(agToken).balanceOf(owner);
    
    console2.log("Actual AG received:", actualAssets);
    console2.log("Difference from target:", actualAssets > targetAmount ? actualAssets - targetAmount : targetAmount - actualAssets);
    
    // Verify within 0.1% of expected
    assertGe(actualAssets, minAmountOut, "Should meet minimum");
    assertApproxEqRel(actualAssets, bestOutput, 1e15, "Should be within 0.1% of static call prediction");
    assertApproxEqRel(actualAssets, targetAmount, 5e15, "Should be within 0.5% of target with 150 iterations");
  }

  function testFindSharesForTargetBlueAmount() public {
    uint256 targetAmount = TARGET_AMOUNT; // 5 Blue tokens
    console2.log("Target Blue amount:", targetAmount);
    
    // Binary search for shares that give approximately target amount
    uint256 totalShares = vault.balanceOf(owner);
    uint256 low = 1;
    uint256 high = totalShares / 5; // Cap at 20% of supply (need more for Blue due to swaps/fees)
    uint256 bestShares = 0;
    uint256 bestOutput = 0;
    
    for (uint256 i = 0; i < 150; i++) { // Max 150 iterations for extreme precision
      uint256 tryShares = (low + high) / 2;
      
      // Take snapshot for static call
      uint256 snapshot = vm.snapshot();
      
      // Static call to estimate
      vm.prank(owner);
      uint256 estimatedBlue = vault.redeemToOther(tryShares, owner, owner, Currency.wrap(blueToken), 0);
      console2.log("Try shares:", tryShares, "| Estimated Blue:", estimatedBlue);
      
      // Revert snapshot
      vm.revertTo(snapshot);
      
      if (estimatedBlue < targetAmount) {
        low = tryShares + 1;
      } else {
        high = tryShares - 1;
        bestShares = tryShares;
        bestOutput = estimatedBlue;
      }
      
      // If we're within 0.02% of target, that's good enough (very tight for swaps)
      if (estimatedBlue >= targetAmount && estimatedBlue <= (targetAmount * 100002) / 100000) {
        bestShares = tryShares;
        bestOutput = estimatedBlue;
        break;
      }
    }
    
    require(bestShares > 0, "Could not find suitable shares");
    console2.log("Best shares found:", bestShares);
    console2.log("Expected output:", bestOutput);
    
    // Now redeem with 0.1% tolerance
    uint256 minAmountOut = (bestOutput * 999) / 1000;
    console2.log("Min amount (0.1% tolerance):", minAmountOut);
    
    uint256 blueBefore = IERC20(blueToken).balanceOf(owner);
    vm.prank(owner);
    uint256 actualBlue = vault.redeemToOther(bestShares, owner, owner, Currency.wrap(blueToken), minAmountOut);
    uint256 blueAfter = IERC20(blueToken).balanceOf(owner);
    
    console2.log("Actual Blue received:", actualBlue);
    console2.log("Difference from target:", actualBlue > targetAmount ? actualBlue - targetAmount : targetAmount - actualBlue);
    
    // Verify within 0.1% of expected
    assertGe(actualBlue, minAmountOut, "Should meet minimum");
    assertApproxEqRel(actualBlue, bestOutput, 1e15, "Should be within 0.1% of static call prediction");
    assertApproxEqRel(actualBlue, targetAmount, 5e15, "Should be within 0.5% of target with 150 iterations");
  }
}

