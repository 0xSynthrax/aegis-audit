// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { AegisDFFRebalanceFlowTest } from "./AegisDFF.RebalanceFlow.t.sol";
import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";
import { console2 } from "forge-std/console2.sol";

contract AegisDFFComprehensiveRebalanceTest is AegisDFFRebalanceFlowTest {
  uint256 internal constant LOOP_ITERATIONS = 5;
  uint256 internal constant LARGE_SEED_AMOUNT = 5e23;
  uint256 internal constant WARMUP_SWAP_AMOUNT = LARGE_SEED_AMOUNT / 20;
  uint256 internal constant SMALL_SWAP_AMOUNT = WARMUP_SWAP_AMOUNT / 10;

  function test_comprehensiveRebalanceDfM() public {
    vm.warp(vault.REBALANCE_START() + 10);

    vm.startPrank(owner);
    vault.seedPool(dfmPid, LARGE_SEED_AMOUNT);
    vm.stopPrank();

    deal(blueToken, user1, WARMUP_SWAP_AMOUNT + SMALL_SWAP_AMOUNT * LOOP_ITERATIONS * 2);

    // Warm up the pool by buying AG with blue so the seeded limit position
    // converts a portion of its inventory into blue before the rebalance loop
    _swapIntoDfmPosition(WARMUP_SWAP_AMOUNT);

    vm.warp(block.timestamp + 3);
    vm.roll(block.number + 1);

    uint128[] memory baseSnapshots = new uint128[](LOOP_ITERATIONS);
    bool baseMintedAtLeastOnce;

    for (uint256 i = 0; i < LOOP_ITERATIONS; i++) {
      _swapIntoDfmPosition(SMALL_SWAP_AMOUNT);

      vm.warp(block.timestamp + 3);
      vm.roll(block.number + 1);

      vm.prank(owner);
      (uint128 baseMinted,) = vault.rebalanceFullRange(dfmPid, false);
      if (baseMinted > 0) {
        baseMintedAtLeastOnce = true;
      }

      (uint256 baseId,) = vault.getPoolPositions(dfmPid);
      if (baseId != 0) {
        uint128 baseLiquidityOnChain = lpm.getPositionLiquidity(baseId);
        baseSnapshots[i] = baseLiquidityOnChain;

        console2.log("DFM iteration", i);
        console2.log("  base minted", uint256(baseMinted));
        console2.log("  base liquidity", uint256(baseLiquidityOnChain));

        if (i > 0) {
          assertGe(baseSnapshots[i], baseSnapshots[i - 1], "DFM base liquidity should not shrink");
        }
      } else {
        baseSnapshots[i] = 0;
        console2.log("DFM iteration", i);
        console2.log("  base minted", uint256(baseMinted));
        console2.log("  base liquidity", uint256(0));
      }
    }

    assertTrue(baseMintedAtLeastOnce, "DFM cycles never minted base liquidity");

    (uint256 finalBaseId,) = vault.getPoolPositions(dfmPid);
    assertTrue(finalBaseId != 0, "DFM base position missing at end");

    console2.log("DFM base liquidity start", uint256(baseSnapshots[0]));
    console2.log("DFM base liquidity end", uint256(baseSnapshots[LOOP_ITERATIONS - 1]));

    assertGt(baseSnapshots[LOOP_ITERATIONS - 1], baseSnapshots[0], "DFM base liquidity should grow over time");
  }

  function test_comprehensiveRebalanceEngine() public {
    vm.warp(vault.REBALANCE_START() + 10);

    // Remove dfmPid first since we need to use enginePid with the same token pair
    vm.prank(owner);
    vault.removePool(dfmPid);
    
    // Add engine pool (parent setUp only adds dfmPid, which we just removed)
    vm.prank(owner);
    vault.addPool(engineKey);

    vm.startPrank(owner);
    vault.seedPool(enginePid, LARGE_SEED_AMOUNT);
    vm.stopPrank();

    deal(blueToken, user1, SMALL_SWAP_AMOUNT * LOOP_ITERATIONS * 2);

    uint256 engineShareId = _engineShareId();

    uint256[] memory shareSnapshots = new uint256[](LOOP_ITERATIONS);

    for (uint256 i = 0; i < LOOP_ITERATIONS; i++) {
      _swapIntoEnginePosition(SMALL_SWAP_AMOUNT);

      vm.warp(block.timestamp + 3);
      vm.roll(block.number + 1);

      uint256 sharesBefore = engine.balanceOf(address(vault), engineShareId);

      vm.prank(owner);
      (uint128 baseMinted,) = vault.rebalanceFullRange(enginePid, false);
      assertGt(baseMinted, 0, "Engine rebalance should mint base liquidity");

      uint256 sharesAfter = engine.balanceOf(address(vault), engineShareId);
      shareSnapshots[i] = sharesAfter;

      console2.log("Engine iteration", i);
      console2.log("  base minted", uint256(baseMinted));
      console2.log("  shares before", sharesBefore);
      console2.log("  shares after", sharesAfter);

      assertGt(sharesAfter, sharesBefore, "Engine shares should increase each cycle");
    }

    console2.log("Engine shares start", shareSnapshots[0]);
    console2.log("Engine shares end", shareSnapshots[LOOP_ITERATIONS - 1]);

    assertGt(shareSnapshots[LOOP_ITERATIONS - 1], shareSnapshots[0], "Engine shares should grow over time");
  }
}
