// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { AegisDFF } from "../../contracts/AegisDFF.sol";
import { IAegisErrors } from "../../contracts/interfaces/IAegisErrors.sol";
import { AegisTypes } from "../../contracts/libraries/AegisTypes.sol";

import "./AegisDFF.EngineFlows.t.sol";

contract AegisDFFPoolRegistryTest is AegisDFFEngineFlowsTest {
  IHooks internal spotHook;
  PoolKey internal basePoolKey;

  function setUp() public virtual override {
    super.setUp();

    spotHook = IHooks(address(spot));
    basePoolKey = poolKey;
  }

  function testPoolRegistryLifecycle() public {
    vm.startPrank(owner);
    vm.expectRevert(IAegisErrors.PoolAlreadyExists.selector);
    vault.addPool(basePoolKey);
    vm.stopPrank();

    vm.prank(owner);
    vault.setSpotHook(address(spotHook), false);

    (bool allowed, AegisTypes.HookVariant variant, address engineAddr) = vault.hookConfigs(address(spotHook));
    assertFalse(allowed, "spot should start disabled");

    vm.prank(owner);
    vault.setSpotHook(address(spotHook), true);
    (allowed, variant, engineAddr) = vault.hookConfigs(address(spotHook));
    assertTrue(allowed, "spot enabled");
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.DFM), "spot variant");
    assertEq(engineAddr, address(0), "spot engine cleared");

    vm.prank(owner);
    vault.setSpotHook(address(spotHook), false);
    (allowed,,) = vault.hookConfigs(address(spotHook));
    assertFalse(allowed, "spot removed");

    vm.prank(owner);
    vault.setSpotHook(address(spotHook), true);

    (allowed,,) = vault.hookConfigs(address(engineHook));
    assertFalse(allowed, "engine hook starts disabled");

    vm.prank(owner);
    vault.setEngineHook(address(engineHook), true);
    (allowed, variant, engineAddr) = vault.hookConfigs(address(engineHook));
    assertTrue(allowed, "engine hook enabled");
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.Engine), "engine variant");
    assertEq(engineAddr, address(engine), "engine stored");

    vm.prank(owner);
    vault.setEngineHook(address(engineHook), false);
    (allowed,,) = vault.hookConfigs(address(engineHook));
    assertFalse(allowed, "engine hook removed");

    vm.prank(owner);
    vault.setEngineHook(address(engineHook), true);

    vm.prank(owner);
    (PoolId dfmPid,) = vault.addPool(basePoolKey);

    PoolKey memory engineKey = PoolKey({
      currency0: Currency.wrap(address(agToken)),
      currency1: Currency.wrap(address(blueToken)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: int24(30),
      hooks: IHooks(address(engineHook))
    });

    vm.prank(owner);
    (PoolId enginePid,) = vault.addPool(engineKey);

    (PoolId[] memory activeIds,) = vault.listActivePools();
    assertEq(activeIds.length, 2, "two pools registered");
    assertEq(PoolId.unwrap(activeIds[0]), PoolId.unwrap(dfmPid), "dfm index");
    assertEq(PoolId.unwrap(activeIds[1]), PoolId.unwrap(enginePid), "engine index");

    vm.prank(owner);
    vault.removePool(dfmPid, false);

    (PoolId[] memory afterRemoval,) = vault.listActivePools();
    assertEq(afterRemoval.length, 1, "one pool after removal");
    assertEq(PoolId.unwrap(afterRemoval[0]), PoolId.unwrap(enginePid), "engine retained");

    string[4] memory names = ["Aux1", "Aux2", "Aux3", "Aux4"];
    string[4] memory symbols = ["AX1", "AX2", "AX3", "AX4"];
    for (uint256 i = 0; i < names.length; ++i) {
      MockERC20 newToken = new MockERC20(names[i], symbols[i], 18);
      PoolKey memory extraKey = PoolKey({
        currency0: Currency.wrap(address(agToken)),
        currency1: Currency.wrap(address(newToken)),
        fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
        tickSpacing: int24(60),
        hooks: spotHook
      });
      vm.prank(owner);
      vault.addPool(extraKey);
    }

    (PoolId[] memory maxPools,) = vault.listActivePools();
    assertEq(maxPools.length, 5, "pool cap reached");

    MockERC20 overflowToken = new MockERC20("Overflow", "OVR", 18);
    PoolKey memory overflowKey = PoolKey({
      currency0: Currency.wrap(address(agToken)),
      currency1: Currency.wrap(address(overflowToken)),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: int24(60),
      hooks: spotHook
    });

    vm.startPrank(owner);
    vm.expectRevert(IAegisErrors.MaxPoolsExceeded.selector);
    vault.addPool(overflowKey);
    vm.stopPrank();

    vm.prank(owner);
    vault.removePool(enginePid, false);
    (PoolId[] memory reducedPools,) = vault.listActivePools();
    assertEq(reducedPools.length, 4, "pool removed");

    vm.prank(owner);
    (PoolId newPid,) = vault.addPool(overflowKey);
    assertTrue(PoolId.unwrap(newPid) != 0, "overflow pool added");

    (PoolId[] memory finalPools,) = vault.listActivePools();
    assertEq(finalPools.length, 5, "pool cap restored");
  }
}
