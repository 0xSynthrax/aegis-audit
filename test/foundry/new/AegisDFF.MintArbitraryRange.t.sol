// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import "./AegisDFF.Seed.t.sol";

contract AegisDFFMintArbitraryRangeTest is AegisDFFSeedTest {
  function testMintArbitraryRangeDfmPool() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    (, int24 spotTickBefore,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 spacing = poolKey.tickSpacing;
    int24 seedLower = _alignTickUp(spotTickBefore, spacing);
    int24 seedUpper = _alignTickDown(TickMath.MAX_TICK, spacing);

    vm.prank(owner);
    vault.seedPool(dfmPid, SQRT_PRICE_1_1, SEED_AMOUNT, seedLower, seedUpper);

    // Ensure the vault has fresh inventories before minting custom ranges.
    MockERC20(agToken).mint(address(vault), 1e24);
    MockERC20(blueToken).mint(address(vault), 1e24);

    int24 baseLower = -3 * spacing;
    int24 baseUpper = 3 * spacing;

    vm.prank(owner);
    (uint128 baseLiq, uint128 limitLiq) =
      vault.mintArbitraryRange(dfmPid, baseLower, baseUpper, 0, 0, 5e23);

    assertGt(baseLiq, 0, "DFM base liquidity should be minted");
    assertEq(limitLiq, 0, "DFM limit liquidity should remain disabled");

    (AegisTypes.PositionInfo memory basePosBefore,) = vault.getPoolPositions(dfmPid);
    assertEq(basePosBefore.tickLower, baseLower, "DFM base lower tick mismatch");
    assertEq(basePosBefore.tickUpper, baseUpper, "DFM base upper tick mismatch");
    assertEq(basePosBefore.liquidity, baseLiq, "DFM base liquidity stored mismatch");

    (, int24 spotTickAfter,,) = StateLibrary.getSlot0(manager, dfmPid);
    int24 limitLower = _alignTickUp(spotTickAfter, spacing);
    int24 limitUpper = limitLower + 4 * spacing;

    MockERC20(agToken).mint(address(vault), 5e23);

    vm.prank(owner);
    (, limitLiq) = vault.mintArbitraryRange(dfmPid, 0, 0, limitLower, limitUpper, 4e23);

    assertGt(limitLiq, 0, "DFM limit liquidity should be minted");

    (, AegisTypes.PositionInfo memory limitPosAfter) = vault.getPoolPositions(dfmPid);
    assertEq(limitPosAfter.tickLower, limitLower, "DFM limit lower tick mismatch");
    assertEq(limitPosAfter.tickUpper, limitUpper, "DFM limit upper tick mismatch");
    assertEq(limitPosAfter.liquidity, limitLiq, "DFM limit liquidity stored mismatch");
  }

  function testMintArbitraryRangeEnginePool() public {
    vm.prank(owner);
    vault.setPriceGuard(0, 0);

    (, int24 spotTickBefore,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 spacing = engineKey.tickSpacing;
    int24 seedLower = _alignTickUp(spotTickBefore, spacing);
    int24 seedUpper = _alignTickDown(TickMath.MAX_TICK, spacing);

    vm.prank(owner);
    vault.seedPool(enginePid, SQRT_PRICE_1_1, SEED_AMOUNT, seedLower, seedUpper);

    MockERC20(agToken).mint(address(vault), 2e24);
    MockERC20(blueToken).mint(address(vault), 2e24);

    vm.prank(owner);
    (uint128 baseLiq, uint128 tailLiq) =
      vault.mintArbitraryRange(enginePid, TickMath.MIN_TICK, TickMath.MAX_TICK, 0, 0, 8e23);

    assertGt(baseLiq, 0, "Engine base liquidity should be minted");
    assertEq(tailLiq, 0, "Engine tail should remain disabled in base-only call");

    (, int24 spotTickAfter,,) = StateLibrary.getSlot0(manager, enginePid);
    int24 tailLower = _alignTickUp(spotTickAfter, spacing);
    int24 tailUpper = tailLower + 50 * spacing;

    MockERC20(agToken).mint(address(vault), 6e23);

    vm.prank(owner);
    (, tailLiq) = vault.mintArbitraryRange(enginePid, 0, 0, tailLower, tailUpper, 6e23);

    assertGt(tailLiq, 0, "Engine tail liquidity should be minted");
  }
}
