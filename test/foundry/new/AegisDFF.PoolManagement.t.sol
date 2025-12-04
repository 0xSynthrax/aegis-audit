// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { AegisDFFRebalanceFlowTest } from "./AegisDFF.RebalanceFlow.t.sol";

import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { BeforeSwapDelta } from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import { ModifyLiquidityParams, SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import { IDynamicFeeManager } from "@solo-labs/aegis-engine/contracts/interfaces/dfm/IDynamicFeeManager.sol";
import { IAegisEngine } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisEngine.sol";
import { IAegisHook } from "@solo-labs/aegis-engine/contracts/interfaces/IAegisHook.sol";
import { ILimitOrderManager } from "@solo-labs/aegis-engine/contracts/interfaces/ILimitOrderManager.sol";
import { IOracleManager } from "@solo-labs/aegis-engine/contracts/interfaces/IOracleManager.sol";

import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";
import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { IAegisDFF } from "../../../contracts/interfaces/IAegisDFF.sol";
import { IAegisErrors } from "../../../contracts/interfaces/IAegisErrors.sol";
import { MAX_TWAP_PERIOD, MAX_TICK_DEVIATION } from "../../../contracts/libraries/Constants.sol";

/// @dev Minimal IAegisHook implementation that reports a missing engine for revert testing.
contract MockHookNoEngine is IAegisHook {
  function MIN_REINVEST_LIQUIDITY() external pure override returns (uint128) {
    return 0;
  }

  function DYNAMIC_FEE_MANAGER() external pure override returns (IDynamicFeeManager) {
    return IDynamicFeeManager(address(0));
  }

  function ORACLE_MANAGER() external pure override returns (IOracleManager) {
    return IOracleManager(address(0));
  }

  function AEGIS_ENGINE() external pure override returns (IAegisEngine) {
    return IAegisEngine(address(0));
  }

  function LIMIT_ORDER_MANAGER() external pure override returns (ILimitOrderManager) {
    return ILimitOrderManager(address(0));
  }

  function pause(bool) external pure override { }

  function setHookFeePpm(PoolId, uint24) external pure override { }

  function withdrawMarketShares(PoolId, address, uint256) external pure override { }

  function hookFeePpm(PoolId) external pure override returns (uint24) {
    return 0;
  }

  function pendingFees(PoolId) external pure override returns (uint128, uint128) {
    return (0, 0);
  }

  function beforeInitialize(address, PoolKey calldata, uint160) external pure override returns (bytes4) {
    return bytes4(0);
  }

  function afterInitialize(address, PoolKey calldata, uint160, int24) external pure override returns (bytes4) {
    return bytes4(0);
  }

  function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
    external
    pure
    override
    returns (bytes4)
  {
    return bytes4(0);
  }

  function afterAddLiquidity(
    address,
    PoolKey calldata,
    ModifyLiquidityParams calldata,
    BalanceDelta,
    BalanceDelta,
    bytes calldata
  ) external pure override returns (bytes4, BalanceDelta) {
    return (bytes4(0), BalanceDelta.wrap(0));
  }

  function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
    external
    pure
    override
    returns (bytes4)
  {
    return bytes4(0);
  }

  function afterRemoveLiquidity(
    address,
    PoolKey calldata,
    ModifyLiquidityParams calldata,
    BalanceDelta,
    BalanceDelta,
    bytes calldata
  ) external pure override returns (bytes4, BalanceDelta) {
    return (bytes4(0), BalanceDelta.wrap(0));
  }

  function beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
    external
    pure
    override
    returns (bytes4, BeforeSwapDelta, uint24)
  {
    return (bytes4(0), BeforeSwapDelta.wrap(0), 0);
  }

  function afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
    external
    pure
    override
    returns (bytes4, int128)
  {
    return (bytes4(0), 0);
  }

  function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
    external
    pure
    override
    returns (bytes4)
  {
    return bytes4(0);
  }

  function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
    external
    pure
    override
    returns (bytes4)
  {
    return bytes4(0);
  }
}

contract AegisDFFPoolManagementTest is AegisDFFRebalanceFlowTest {
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;

  function setUp() public override {
    super.setUp();

    vm.prank(owner);
    vault.removePool(dfmPid);

    (PoolId[] memory ids,) = vault.listActivePools();
    assertEq(ids.length, 0, "pool registry not reset");
  }

  // Override inherited test - skip it for PoolManagement test suite
  // This test doesn't apply to PoolManagement which tests pool addition/removal
  function test_seedSwapAndRebalanceDFM() public override {
    // Skip this test - it's for RebalanceFlow, not PoolManagement
  }

  function test_seedSwapAndRebalanceEngine() public override {
    // Skip this test - it's for RebalanceFlow, not PoolManagement
  }

  function test_setV1HookTogglesConfiguration() public {
    (AegisTypes.HookVariant variant, address engineAddr) = vault.hookConfigs(IHooks(address(spot)));
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.V1));
    assertEq(engineAddr, address(0));

    vm.prank(owner);
    vault.setV1Hook(IHooks(address(spot)), false);

    (variant, engineAddr) = vault.hookConfigs(IHooks(address(spot)));
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.None));
    assertEq(engineAddr, address(0));

    vm.prank(owner);
    vault.setV1Hook(IHooks(address(spot)), true);

    (variant, engineAddr) = vault.hookConfigs(IHooks(address(spot)));
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.V1));
    assertEq(engineAddr, address(0));
  }

  function test_setV1HookZeroAddressReverts() public {
    vm.expectRevert(IAegisErrors.InvalidHook.selector);
    vm.prank(owner);
    vault.setV1Hook(IHooks(address(0)), true);
  }

  function test_setV2HookTogglesConfiguration() public {
    (AegisTypes.HookVariant variant, address engineAddr) = vault.hookConfigs(IHooks(address(engineHook)));
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.V2));
    assertEq(engineAddr, address(engine));

    vm.prank(owner);
    vault.setV2Hook(IHooks(address(engineHook)), false);

    (variant, engineAddr) = vault.hookConfigs(IHooks(address(engineHook)));
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.None));
    assertEq(engineAddr, address(0));

    vm.prank(owner);
    vault.setV2Hook(IHooks(address(engineHook)), true);

    (variant, engineAddr) = vault.hookConfigs(IHooks(address(engineHook)));
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.V2));
    assertEq(engineAddr, address(engine));
  }

  function test_setV2HookZeroAddressReverts() public {
    vm.expectRevert(IAegisErrors.InvalidHook.selector);
    vm.prank(owner);
    vault.setV2Hook(IHooks(address(0)), true);
  }

  function test_setTwapPeriodsUpdatesConfig() public {
    vm.prank(owner);
    vault.setTwapPeriods(120, 600);

    assertEq(vault.twapPeriod(), uint32(120));
    assertEq(vault.auxTwapPeriod(), uint32(600));
  }

  function test_setTwapPeriodsNonOwnerReverts() public {
    vm.expectRevert();
    vm.prank(user1);
    vault.setTwapPeriods(90, 450);
  }

  function test_setTwapPeriodsRevertsWhenExceedingLimit() public {
    uint32 invalidPrimary = MAX_TWAP_PERIOD + 1;
    uint32 invalidAux = MAX_TWAP_PERIOD + 1;

    vm.expectRevert(IAegisErrors.InvalidTwapPeriod.selector);
    vm.prank(owner);
    vault.setTwapPeriods(invalidPrimary, 300);

    vm.expectRevert(IAegisErrors.InvalidTwapPeriod.selector);
    vm.prank(owner);
    vault.setTwapPeriods(60, invalidAux);
  }

  function test_setRebalanceTwapMaxTicksUpdatesConfig() public {
    vm.prank(owner);
    vault.setRebalanceTwapMaxTicks(42);

    assertEq(vault.rebalanceTwapMaxTicks(), uint24(42));
  }

  function test_setRebalanceTwapMaxTicksRevertsWhenExceedingLimit() public {
    uint24 invalidTicks = MAX_TICK_DEVIATION + 1;

    vm.expectRevert(IAegisErrors.InvalidTickDeviation.selector);
    vm.prank(owner);
    vault.setRebalanceTwapMaxTicks(invalidTicks);
  }

  function test_setRedeemTwapMaxTicksUpdatesConfig() public {
    assertEq(vault.redeemTwapMaxTicks(), uint24(100));

    vm.prank(owner);
    vault.setRedeemTwapMaxTicks(150);

    assertEq(vault.redeemTwapMaxTicks(), uint24(150));
  }

  function test_setRedeemTwapMaxTicksRevertsWhenExceedingLimit() public {
    uint24 invalidTicks = MAX_TICK_DEVIATION + 1;

    vm.expectRevert(IAegisErrors.InvalidTickDeviation.selector);
    vm.prank(owner);
    vault.setRedeemTwapMaxTicks(invalidTicks);
  }

  function test_setV2HookRevertsWhenEngineMissing() public {
    MockHookNoEngine hook = new MockHookNoEngine();

    // Since setAegisRouter was called in parent setUp, we get EngineMismatch (not EngineMissing)
    // because the hook's engine address(0) doesn't match the stored engine
    vm.expectRevert(IAegisErrors.EngineMismatch.selector);
    vm.prank(owner);
    vault.setV2Hook(IHooks(address(hook)), true);
  }

  function test_addPoolRegistersSpotPool() public {
    vm.prank(owner);
    (PoolId pid, uint8 index) = vault.addPool(poolKey);
    PoolId[] memory ids;

    assertEq(index, 0);
    (ids,) = vault.listActivePools();
    assertEq(ids.length, 1);
    assertTrue(vault.isPoolActive(pid));
    assertEq(vault.poolIndex(pid), 0);
    assertEq(PoolId.unwrap(vault.poolIds(0)), PoolId.unwrap(pid));

    AegisTypes.PoolData memory slot = vault.pools(pid);
    assertTrue(slot.used);
    assertEq(uint256(slot.variant), uint256(AegisTypes.HookVariant.V1));
  }

  function test_addPoolRegistersEnginePool() public {
    vm.prank(owner);
    (PoolId pid,) = vault.addPool(engineKey);

    AegisTypes.PoolData memory slot = vault.pools(pid);
    assertTrue(slot.used);
    assertEq(uint256(slot.variant), uint256(AegisTypes.HookVariant.V2));
  }

  function test_addPoolRevertsWhenHookNotAllowed() public {
    vm.prank(owner);
    vault.setV1Hook(IHooks(address(spot)), false);

    vm.expectRevert(IAegisErrors.HookNotAllowed.selector);
    vm.prank(owner);
    vault.addPool(poolKey);
  }

  function test_addPoolRevertsWhenPoolMissingAsset() public {
    MockERC20 alt0 = new MockERC20("ALT0", "ALT0", 18);
    MockERC20 alt1 = new MockERC20("ALT1", "ALT1", 18);
    PoolKey memory key = PoolKey({
      currency0: Currency.wrap(address(alt0)),
      currency1: Currency.wrap(address(alt1)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: int24(10),
      hooks: IHooks(address(spot))
    });

    vm.expectRevert(IAegisErrors.PoolMissingAsset.selector);
    vm.prank(owner);
    vault.addPool(key);
  }

  function test_addPoolRevertsWhenNotInitialized() public {
    MockERC20 altToken = new MockERC20("ALT_UNINIT", "ALT_UNINIT", 18);
    PoolKey memory uninitialized = _spotPoolWithToken(altToken, int24(30));

    vm.expectRevert(IAegisErrors.PoolNotInitialized.selector);
    vm.prank(owner);
    vault.addPool(uninitialized);
  }

  function test_addPoolRevertsWhenDuplicate() public {
    vm.startPrank(owner);
    vault.addPool(poolKey);

    // TokenInUse is thrown before PoolAlreadyExists since token uniqueness is checked first
    vm.expectRevert(AegisDFF.TokenInUse.selector);
    vault.addPool(poolKey);
    vm.stopPrank();
  }

  function test_addPoolRevertsWhenMaxExceeded() public {
    vm.startPrank(owner);

    // First pool is already initialized from parent
    vault.addPool(poolKey);
    PoolId[] memory ids;

    // Initialize and add remaining pools
    PoolKey memory pool2 = _spotPoolWithToken(new MockERC20("ALT2", "ALT2", 18), int24(60));
    manager.initialize(pool2, SQRT_PRICE_1_1);
    vault.addPool(pool2);

    PoolKey memory pool3 = _spotPoolWithToken(new MockERC20("ALT3", "ALT3", 18), int24(10));
    manager.initialize(pool3, SQRT_PRICE_1_1);
    vault.addPool(pool3);

    PoolKey memory pool4 = _spotPoolWithToken(new MockERC20("ALT4", "ALT4", 18), int24(30));
    manager.initialize(pool4, SQRT_PRICE_1_1);
    vault.addPool(pool4);

    PoolKey memory pool5 = _spotPoolWithToken(new MockERC20("ALT5", "ALT5", 18), int24(90));
    manager.initialize(pool5, SQRT_PRICE_1_1);
    vault.addPool(pool5);

    (ids,) = vault.listActivePools();
    assertEq(ids.length, 5);

    // Try to add 6th pool - should fail with MaxPoolsExceeded
    MockERC20 alt6 = new MockERC20("ALT6", "ALT6", 18);
    PoolKey memory pool6 = _spotPoolWithToken(alt6, int24(120));
    manager.initialize(pool6, SQRT_PRICE_1_1);
    vm.expectRevert(IAegisErrors.MaxPoolsExceeded.selector);
    vault.addPool(pool6);
    vm.stopPrank();
  }

  function test_removePoolUpdatesIndices() public {
    vm.startPrank(owner);
    (PoolId pidA,) = vault.addPool(poolKey);
    PoolId[] memory ids;
    
    // Initialize pool B with different bluechip token
    PoolKey memory poolB = _spotPoolWithToken(new MockERC20("ALT6", "ALT6", 18), int24(60));
    manager.initialize(poolB, SQRT_PRICE_1_1);
    (PoolId pidB,) = vault.addPool(poolB);

    // Initialize pool C with yet another different bluechip token
    PoolKey memory poolC = _spotPoolWithToken(new MockERC20("ALT7", "ALT7", 18), int24(60));
    manager.initialize(poolC, SQRT_PRICE_1_1);
    (PoolId pidC,) = vault.addPool(poolC);

    assertEq(vault.poolIndex(pidA), 0);
    assertEq(vault.poolIndex(pidB), 1);
    assertEq(vault.poolIndex(pidC), 2);

    vault.removePool(pidB);

    (ids,) = vault.listActivePools();
    assertEq(ids.length, 2);
    assertEq(vault.poolIndex(pidA), 0);
    assertEq(vault.poolIndex(pidC), 1);

    (ids,) = vault.listActivePools();
    assertEq(ids.length, 2);
    assertEq(PoolId.unwrap(ids[0]), PoolId.unwrap(pidA));
    assertEq(PoolId.unwrap(ids[1]), PoolId.unwrap(pidC));
    vm.stopPrank();
  }

  function test_removePoolRevertsWhenPositionsActive() public {
    vm.startPrank(owner);
    (PoolId pid,) = vault.addPool(poolKey);
    vm.stopPrank();

    vm.prank(owner);
    vault.seedPool(pid, 1e21);

    vm.expectRevert(IAegisErrors.ActivePositions.selector);
    vm.prank(owner);
    vault.removePool(pid);
  }

  function test_emergencyWithdraw_allowsUnrelatedToken() public {
    MockERC20 stray = new MockERC20("STRAY", "STRAY", 18);
    uint256 amount = 1e18;
    stray.mint(address(vault), amount);

    vm.expectEmit(true, true, false, true, address(vault));
    emit IAegisDFF.EmergencyWithdrawal(Currency.wrap(address(stray)), amount, owner);

    vm.prank(owner);
    vault.emergencyWithdraw(Currency.wrap(address(stray)), amount, owner);

    assertEq(stray.balanceOf(address(vault)), 0, "vault balance not drained");
    assertEq(stray.balanceOf(owner), amount, "owner did not receive rescued funds");
  }

  function test_emergencyWithdraw_revertsForVaultAsset() public {
    uint256 amount = 1e18;
    deal(agToken, address(vault), amount);

    vm.expectRevert(AegisDFF.TokenInUse.selector);
    vm.prank(owner);
    vault.emergencyWithdraw(Currency.wrap(agToken), amount, owner);
  }

  function test_emergencyWithdraw_revertsWhenTokenRegisteredInPool() public {
    vm.startPrank(owner);
    vault.addPool(poolKey);
    vm.stopPrank();

    uint256 amount = 1e18;
    deal(blueToken, address(vault), amount);

    vm.expectRevert(AegisDFF.TokenInUse.selector);
    vm.prank(owner);
    vault.emergencyWithdraw(Currency.wrap(blueToken), amount, owner);
  }

  function test_listActivePoolsReturnsIdsAndKeys() public {
    // Create a second pool with different bluechip token
    MockERC20 altBlue = new MockERC20("AltBlue", "ABLUE", 18);
    PoolKey memory altKey = PoolKey({
      currency0: currency0,
      currency1: Currency.wrap(address(altBlue)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 60,
      hooks: IHooks(address(engineHook))
    });
    manager.initialize(altKey, SQRT_PRICE_1_1);
    
    vm.prank(owner);
    vault.approveToken(address(altBlue));
    
    vm.startPrank(owner);
    (PoolId spotPid,) = vault.addPool(poolKey);
    (PoolId altPid,) = vault.addPool(altKey);
    vm.stopPrank();

    (PoolId[] memory ids, PoolKey[] memory keys) = vault.listActivePools();
    assertEq(ids.length, 2);
    assertEq(keys.length, 2);
    assertEq(PoolId.unwrap(ids[0]), PoolId.unwrap(spotPid));
    assertEq(PoolId.unwrap(ids[1]), PoolId.unwrap(altPid));
    assertEq(address(keys[0].hooks), address(spot));
    assertEq(address(keys[1].hooks), address(engineHook));
  }

  function test_getPoolInfoReturnsStoredValues() public {
    vm.prank(owner);
    (PoolId pid,) = vault.addPool(engineKey);

    (AegisTypes.HookVariant variant, PoolKey memory returnedKey, address engineAddr, uint256 baseId, uint256 limitId) =
      vault.getPoolInfo(pid);

    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.V2));
    assertEq(address(returnedKey.hooks), address(engineKey.hooks));
    assertEq(engineAddr, address(engine));
    assertEq(baseId, 0);
    assertEq(limitId, 0);
  }

  function _spotPoolWithToken(MockERC20 token, int24 spacing) internal view returns (PoolKey memory) {
    return PoolKey({
      currency0: currency0,
      currency1: Currency.wrap(address(token)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: spacing,
      hooks: IHooks(address(spot))
    });
  }
}
