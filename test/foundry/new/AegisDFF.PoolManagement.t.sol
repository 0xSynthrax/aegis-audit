// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { AegisDFFRebalanceFlowTest } from "./AegisDFF.RebalanceFlow.t.sol";

import { MockERC20 } from "../../../vendor/solmate/src/test/utils/mocks/MockERC20.sol";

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
import { IAegisErrors } from "../../../contracts/interfaces/IAegisErrors.sol";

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

  function pause(bool) external pure override {}

  function setHookFeePpm(PoolId, uint24) external pure override {}

  function withdrawMarketShares(PoolId, address, uint256) external pure override {}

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

    vm.startPrank(owner);
    vault.removePool(enginePid);
    vault.removePool(dfmPid);
    vm.stopPrank();

    assertEq(vault.poolCount(), 0, "pool registry not reset");
  }

  function test_setSpotHookTogglesConfiguration() public {
    (bool allowed, AegisTypes.HookVariant variant, address engineAddr) = vault.hookConfigs(address(spot));
    assertTrue(allowed);
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.DFM));
    assertEq(engineAddr, address(0));

    vm.prank(owner);
    vault.setSpotHook(address(spot), false);

    (allowed,, engineAddr) = vault.hookConfigs(address(spot));
    assertFalse(allowed);
    assertEq(engineAddr, address(0));

    vm.prank(owner);
    vault.setSpotHook(address(spot), true);

    (allowed, variant, engineAddr) = vault.hookConfigs(address(spot));
    assertTrue(allowed);
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.DFM));
    assertEq(engineAddr, address(0));
  }

  function test_setSpotHookZeroAddressReverts() public {
    vm.expectRevert(IAegisErrors.InvalidHook.selector);
    vm.prank(owner);
    vault.setSpotHook(address(0), true);
  }

  function test_setEngineHookTogglesConfiguration() public {
    (bool allowed, AegisTypes.HookVariant variant, address engineAddr) = vault.hookConfigs(address(engineHook));
    assertTrue(allowed);
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.Engine));
    assertEq(engineAddr, address(engine));

    vm.prank(owner);
    vault.setEngineHook(address(engineHook), false);

    (allowed,, engineAddr) = vault.hookConfigs(address(engineHook));
    assertFalse(allowed);
    assertEq(engineAddr, address(0));

    vm.prank(owner);
    vault.setEngineHook(address(engineHook), true);

    (allowed, variant, engineAddr) = vault.hookConfigs(address(engineHook));
    assertTrue(allowed);
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.Engine));
    assertEq(engineAddr, address(engine));
  }

  function test_setEngineHookZeroAddressReverts() public {
    vm.expectRevert(IAegisErrors.InvalidHook.selector);
    vm.prank(owner);
    vault.setEngineHook(address(0), true);
  }

  function test_setEngineHookRevertsWhenEngineMissing() public {
    MockHookNoEngine hook = new MockHookNoEngine();

    vm.expectRevert(IAegisErrors.EngineMissing.selector);
    vm.prank(owner);
    vault.setEngineHook(address(hook), true);
  }

  function test_addPoolRegistersSpotPool() public {
    vm.prank(owner);
    (PoolId pid, uint8 index) = vault.addPool(poolKey);

    assertEq(index, 0);
    assertEq(vault.poolCount(), 1);
    assertTrue(vault.isPoolActive(pid));
    assertEq(vault.poolIndex(pid), 0);
    assertEq(PoolId.unwrap(vault.poolIds(0)), PoolId.unwrap(pid));

    AegisTypes.PoolSlot memory slot = vault.pools(pid);
    assertTrue(slot.used);
    assertEq(uint256(slot.variant), uint256(AegisTypes.HookVariant.DFM));
    assertEq(slot.engine, address(0));
  }

  function test_addPoolRegistersEnginePool() public {
    vm.prank(owner);
    (PoolId pid,) = vault.addPool(engineKey);

    AegisTypes.PoolSlot memory slot = vault.pools(pid);
    assertTrue(slot.used);
    assertEq(uint256(slot.variant), uint256(AegisTypes.HookVariant.Engine));
    assertEq(slot.engine, address(engine));
  }

  function test_addPoolRevertsWhenHookNotAllowed() public {
    vm.prank(owner);
    vault.setSpotHook(address(spot), false);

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

  function test_addPoolRevertsWhenDuplicate() public {
    vm.startPrank(owner);
    vault.addPool(poolKey);

    vm.expectRevert(IAegisErrors.PoolAlreadyExists.selector);
    vault.addPool(poolKey);
    vm.stopPrank();
  }

  function test_addPoolRevertsWhenMaxExceeded() public {
    vm.startPrank(owner);

    vault.addPool(poolKey);
    vault.addPool(_spotPoolWithToken(new MockERC20("ALT2", "ALT2", 18), int24(60)));
    vault.addPool(_spotPoolWithToken(new MockERC20("ALT3", "ALT3", 18), int24(10)));
    vault.addPool(_spotPoolWithToken(new MockERC20("ALT4", "ALT4", 18), int24(30)));
    vault.addPool(_spotPoolWithToken(new MockERC20("ALT5", "ALT5", 18), int24(90)));

    assertEq(vault.poolCount(), 5);

    MockERC20 alt6 = new MockERC20("ALT6", "ALT6", 18);
    vm.expectRevert(IAegisErrors.MaxPoolsExceeded.selector);
    vault.addPool(_spotPoolWithToken(alt6, int24(120)));
    vm.stopPrank();
  }

  function test_removePoolUpdatesIndices() public {
    vm.startPrank(owner);
    (PoolId pidA,) = vault.addPool(poolKey);
    (PoolId pidB,) = vault.addPool(engineKey);
    (PoolId pidC,) = vault.addPool(_spotPoolWithToken(new MockERC20("ALT7", "ALT7", 18), int24(60)));

    assertEq(vault.poolIndex(pidA), 0);
    assertEq(vault.poolIndex(pidB), 1);
    assertEq(vault.poolIndex(pidC), 2);

    vault.removePool(pidB);

    assertEq(vault.poolCount(), 2);
    assertEq(vault.poolIndex(pidA), 0);
    assertEq(vault.poolIndex(pidC), 1);

    (PoolId[] memory ids,) = vault.listActivePools();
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

  function test_listActivePoolsReturnsIdsAndKeys() public {
    vm.startPrank(owner);
    (PoolId spotPid,) = vault.addPool(poolKey);
    (PoolId enginePidLocal,) = vault.addPool(engineKey);
    vm.stopPrank();

    (PoolId[] memory ids, PoolKey[] memory keys) = vault.listActivePools();
    assertEq(ids.length, 2);
    assertEq(keys.length, 2);
    assertEq(PoolId.unwrap(ids[0]), PoolId.unwrap(spotPid));
    assertEq(PoolId.unwrap(ids[1]), PoolId.unwrap(enginePidLocal));
    assertEq(address(keys[0].hooks), address(spot));
    assertEq(address(keys[1].hooks), address(engineHook));
  }

  function test_getPoolInfoReturnsStoredValues() public {
    vm.prank(owner);
    (PoolId pid,) = vault.addPool(engineKey);

    (
      AegisTypes.HookVariant variant,
      PoolKey memory returnedKey,
      address engineAddr,
      AegisTypes.PositionInfo memory basePos,
      AegisTypes.PositionInfo memory limitPos
    ) = vault.getPoolInfo(pid);

    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.Engine));
    assertEq(address(returnedKey.hooks), address(engineKey.hooks));
    assertEq(engineAddr, address(engine));
    assertEq(basePos.tokenId, 0);
    assertEq(limitPos.tokenId, 0);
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

 
