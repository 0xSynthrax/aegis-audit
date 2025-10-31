// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency, CurrencyLibrary } from "@uniswap/v4-core/src/types/Currency.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";

import { Base_Test } from "aegis-dfm-test/revamped/Base_Test.sol";
import { Permit2 } from "permit2/src/Permit2.sol";

import { console2 } from "forge-std/console2.sol";

import { AegisDFF } from "../../../contracts/AegisDFF.sol";
import { AegisTypes } from "../../../contracts/libraries/AegisTypes.sol";
import { IAegisErrors } from "../../../contracts/interfaces/IAegisErrors.sol";
import { IAegisHook } from "../../../contracts/interfaces/IAegisHook.sol";
import { IAegisEngine } from "../../../contracts/interfaces/IAegisEngine.sol";
import { IOracleManager } from "../../../contracts/interfaces/IOracleManager.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";

// Mock contract for testing bad engine hooks
contract MockBadEngineHook is IAegisHook {
  function AEGIS_ENGINE() external pure override returns (IAegisEngine) {
    return IAegisEngine(address(0));  // Returns zero - invalid!
  }

  function ORACLE_MANAGER() external pure override returns (IOracleManager) {
    return IOracleManager(address(0));
  }
}

/// @title AegisDFF Pool Management Tests
/// @notice Tests for pool registry, hook configuration, and admin functions using REAL contracts
contract AegisDFFPoolManagementTest is Base_Test {
  using SafeERC20 for IERC20;
  using PoolIdLibrary for PoolKey;
  using CurrencyLibrary for Currency;
  using StateLibrary for IPoolManager;

  Permit2 internal permit2Contract;
  AegisDFF internal vault;
  address internal agToken;
  address internal blueToken;

  function setUp() public virtual override {
    Base_Test.setUp();  // This sets up REAL Uniswap V4 + Spot hook (includes owner)
    agToken = Currency.unwrap(currency0);
    blueToken = Currency.unwrap(currency1);
    permit2Contract = new Permit2();

    // Deploy vault with real PoolManager
    vault = new AegisDFF(
      IERC20Metadata(agToken), 
      "PoolManagement", 
      permit2Contract, 
      block.timestamp, 
      manager  
    );
    
    vault.transferOwnership(owner);
    vm.prank(owner);
    vault.acceptOwnership();
  }

  // ========================================
  // Hook Configuration Tests
  // ========================================

  function testSetSpotHook() public {
    // Spot hook already exists from Base_Test.setUp()
    address spotAddr = address(spot);
    
    // Initially not whitelisted
    (bool allowed,,) = vault.hookConfigs(spotAddr);
    assertFalse(allowed, "spot should start disabled");

    // Owner whitelists the Spot hook
    vm.prank(owner);
    vault.setSpotHook(spotAddr, true);

    (bool nowAllowed, AegisTypes.HookVariant variant, address engine) = vault.hookConfigs(spotAddr);
    assertTrue(nowAllowed, "spot should be enabled");
    assertEq(uint256(variant), uint256(AegisTypes.HookVariant.DFM), "should be DFM variant");
    assertEq(engine, address(0), "DFM has no engine");

    console2.log("[PASS] Spot hook successfully whitelisted");
  }

  function testRemoveSpotHook() public {
    address spotAddr = address(spot);
    
    vm.startPrank(owner);
    vault.setSpotHook(spotAddr, true);
    
    // Verify it's enabled
    (bool allowed,,) = vault.hookConfigs(spotAddr);
    assertTrue(allowed);

    // Remove it
    vault.setSpotHook(spotAddr, false);
    (bool nowAllowed,,) = vault.hookConfigs(spotAddr);
    assertFalse(nowAllowed, "spot should be removed");
    vm.stopPrank();

    console2.log("[PASS] Spot hook successfully removed");
  }

  function testRevertIfNonOwnerTriesToSetHook() public {
    address attacker = makeAddr("attacker");
    
    vm.prank(attacker);
    vm.expectRevert(); // Ownable: caller is not the owner
    vault.setSpotHook(address(spot), true);

    console2.log("[PASS] Non-owner cannot set hooks");
  }

  function testRevertIfSettingZeroAddressHook() public {
    vm.prank(owner);
    vm.expectRevert(IAegisErrors.InvalidHook.selector);
    vault.setSpotHook(address(0), true);

    console2.log("[PASS] Cannot set zero address as hook");
  }

  function testRevertIfEngineHookMissingEngine() public {
    MockBadEngineHook badEngineHook = new MockBadEngineHook();
    
    vm.prank(owner);
    vm.expectRevert(IAegisErrors.EngineMissing.selector);
    vault.setEngineHook(address(badEngineHook), true);

    console2.log("[PASS] Reject engine hook without valid engine");
  }

  // ========================================
  // Pool Addition Tests
  // ========================================

  function testAddPoolSuccessfully() public {
    // First whitelist the hook
    vm.prank(owner);
    vault.setSpotHook(address(spot), true);

    // Now add the pool (using poolKey from Base_Test)
    vm.prank(owner);
    (PoolId pid, uint8 idx) = vault.addPool(poolKey);

    assertEq(idx, 0, "should be first pool");
    assertEq(PoolId.unwrap(pid), PoolId.unwrap(poolKey.toId()), "pool ID matches");
    assertEq(vault.poolCount(), 1, "pool count should be 1");

    // Verify pool is stored correctly
    AegisTypes.PoolSlot memory slot = vault.pools(pid);
    assertTrue(slot.used, "pool should be marked as used");
    assertEq(uint256(slot.variant), uint256(AegisTypes.HookVariant.DFM), "should be DFM");

    console2.log("[PASS] Pool added successfully");
  }

  function testRevertIfHookNotWhitelisted() public {
    // Try to add pool without whitelisting hook first
    vm.prank(owner);
    vm.expectRevert(IAegisErrors.HookNotAllowed.selector);
    vault.addPool(poolKey);

    console2.log("[PASS] Cannot add pool with non-whitelisted hook");
  }

  function testRevertIfPoolHasInvalidHook() public {
    address fakeHook = makeAddr("fakeHook");
    
    PoolKey memory badKey = PoolKey({
      currency0: Currency.wrap(agToken),
      currency1: Currency.wrap(blueToken),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 60,
      hooks: IHooks(fakeHook)
    });

    vm.prank(owner);
    vm.expectRevert(IAegisErrors.HookNotAllowed.selector);
    vault.addPool(badKey);

    console2.log("[PASS] Reject pool with invalid hook address");
  }

  function testRevertIfPoolHasZeroAddressHook() public {
    PoolKey memory zeroHookKey = PoolKey({
      currency0: Currency.wrap(agToken),
      currency1: Currency.wrap(blueToken),
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: 60,
      hooks: IHooks(address(0))
    });

    vm.prank(owner);
    vm.expectRevert(IAegisErrors.HookNotAllowed.selector);
    vault.addPool(zeroHookKey);

    console2.log("[PASS] Reject pool with zero address hook");
  }

  function testCannotAddPoolAfterHookRemoved() public {
    vm.startPrank(owner);
    
    // Whitelist and add pool
    vault.setSpotHook(address(spot), true);
    vault.addPool(poolKey);

    // Remove the hook
    vault.setSpotHook(address(spot), false);

    // Try to add another pool with the same hook
    MockERC20 token2 = new MockERC20("Token2", "TK2", 18);
    PoolKey memory key2 = _createPoolKey(agToken, address(token2), 60);
    
    vm.expectRevert(IAegisErrors.HookNotAllowed.selector);
    vault.addPool(key2);

    vm.stopPrank();

    console2.log("[PASS] Cannot add pool after hook removed");
  }

  function testRevertIfPoolAlreadyExists() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);
    vault.addPool(poolKey);

    // Try to add same pool again
    vm.expectRevert(IAegisErrors.PoolAlreadyExists.selector);
    vault.addPool(poolKey);
    vm.stopPrank();

    console2.log("[PASS] Cannot add duplicate pool");
  }

  function testAddMultiplePools() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);

    // Add first pool
    (PoolId pid1,) = vault.addPool(poolKey);

    // Create more tokens and pools
    MockERC20 weth = new MockERC20("WETH", "WETH", 18);
    MockERC20 usdt = new MockERC20("USDT", "USDT", 6);
    MockERC20 dai = new MockERC20("DAI", "DAI", 18);

    PoolKey memory wethKey = _createPoolKey(agToken, address(weth), 60);
    PoolKey memory usdtKey = _createPoolKey(agToken, address(usdt), 10);
    PoolKey memory daiKey = _createPoolKey(agToken, address(dai), 60);

    (PoolId pid2,) = vault.addPool(wethKey);
    (PoolId pid3,) = vault.addPool(usdtKey);
    (PoolId pid4,) = vault.addPool(daiKey);

    assertEq(vault.poolCount(), 4, "should have 4 pools");

    // Verify listActivePools
    (PoolId[] memory ids, PoolKey[] memory keys) = vault.listActivePools();
    assertEq(ids.length, 4, "list should have 4 pools");
    assertEq(PoolId.unwrap(ids[0]), PoolId.unwrap(pid1));
    assertEq(PoolId.unwrap(ids[1]), PoolId.unwrap(pid2));
    assertEq(PoolId.unwrap(ids[2]), PoolId.unwrap(pid3));
    assertEq(PoolId.unwrap(ids[3]), PoolId.unwrap(pid4));

    vm.stopPrank();

    console2.log("[PASS] Multiple pools added successfully");
  }

  function testRevertIfMaxPoolsExceeded() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);

    // Add 5 pools (the maximum)
    vault.addPool(poolKey);
    
    MockERC20 token2 = new MockERC20("Token2", "TK2", 18);
    MockERC20 token3 = new MockERC20("Token3", "TK3", 18);
    MockERC20 token4 = new MockERC20("Token4", "TK4", 18);
    MockERC20 token5 = new MockERC20("Token5", "TK5", 18);

    vault.addPool(_createPoolKey(agToken, address(token2), 60));
    vault.addPool(_createPoolKey(agToken, address(token3), 60));
    vault.addPool(_createPoolKey(agToken, address(token4), 60));
    vault.addPool(_createPoolKey(agToken, address(token5), 60));

    assertEq(vault.poolCount(), 5, "should have 5 pools");

    // Try to add 6th pool
    MockERC20 token6 = new MockERC20("Token6", "TK6", 18);
    vm.expectRevert(IAegisErrors.MaxPoolsExceeded.selector);
    vault.addPool(_createPoolKey(agToken, address(token6), 60));

    vm.stopPrank();

    console2.log("[PASS] Cannot exceed 5 pools");
  }

  // ========================================
  // Pool Removal Tests
  // ========================================

  function testRemovePoolSuccessfully() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);
    (PoolId pid,) = vault.addPool(poolKey);

    assertEq(vault.poolCount(), 1);

    // Remove pool (force=false since no liquidity)
    vault.removePool(pid, false);

    assertEq(vault.poolCount(), 0, "pool count should be 0");
    
    // Verify pool is removed
    AegisTypes.PoolSlot memory slot = vault.pools(pid);
    assertFalse(slot.used, "pool should not be used");

    vm.stopPrank();

    console2.log("[PASS] Pool removed successfully");
  }

  function testRemovePoolReordersArray() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);

    // Add 3 pools
    (PoolId pid1,) = vault.addPool(poolKey);
    
    MockERC20 token2 = new MockERC20("Token2", "TK2", 18);
    MockERC20 token3 = new MockERC20("Token3", "TK3", 18);
    
    (PoolId pid2,) = vault.addPool(_createPoolKey(agToken, address(token2), 60));
    (PoolId pid3,) = vault.addPool(_createPoolKey(agToken, address(token3), 60));

    // Verify initial state
    assertEq(vault.poolIndex(pid1), 0, "pid1 at index 0");
    assertEq(vault.poolIndex(pid2), 1, "pid2 at index 1");
    assertEq(vault.poolIndex(pid3), 2, "pid3 at index 2");

    // Remove middle pool
    vault.removePool(pid2, false);

    assertEq(vault.poolCount(), 2);
    
    // Verify array reordering
    (PoolId[] memory ids,) = vault.listActivePools();
    assertEq(ids.length, 2);
    assertEq(PoolId.unwrap(ids[0]), PoolId.unwrap(pid1), "first pool unchanged");
    assertEq(PoolId.unwrap(ids[1]), PoolId.unwrap(pid3), "last pool moved to middle");

    // Verify index mapping was updated
    assertEq(vault.poolIndex(pid1), 0, "pid1 index unchanged");
    assertEq(vault.poolIndex(pid3), 1, "pid3 index updated to 1");

    // Verify removed pool slot was deleted
    AegisTypes.PoolSlot memory removedSlot = vault.pools(pid2);
    assertFalse(removedSlot.used, "pid2 slot should be unused");

    // Verify remaining pools are still valid
    AegisTypes.PoolSlot memory slot1 = vault.pools(pid1);
    AegisTypes.PoolSlot memory slot3 = vault.pools(pid3);
    assertTrue(slot1.used, "pid1 still used");
    assertTrue(slot3.used, "pid3 still used");

    vm.stopPrank();

    console2.log("[PASS] Pool array reordered correctly after removal");
  }

  function testRemoveLastPool() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);

    (PoolId pid1,) = vault.addPool(poolKey);
    
    MockERC20 token2 = new MockERC20("Token2", "TK2", 18);
    (PoolId pid2,) = vault.addPool(_createPoolKey(agToken, address(token2), 60));

    vault.removePool(pid2, false);

    assertEq(vault.poolCount(), 1, "one pool remains");
    (PoolId[] memory ids,) = vault.listActivePools();
    assertEq(ids.length, 1, "list has one pool");
    assertEq(PoolId.unwrap(ids[0]), PoolId.unwrap(pid1), "only pid1 remains");

    vm.stopPrank();

    console2.log("[PASS] Last pool removal");
  }

  function testRemoveOnlyPool() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);
    (PoolId pid,) = vault.addPool(poolKey);

    vault.removePool(pid, false);

    assertEq(vault.poolCount(), 0, "no pools remain");
    (PoolId[] memory ids,) = vault.listActivePools();
    assertEq(ids.length, 0, "list is empty");

    vm.stopPrank();

    console2.log("[PASS] Only pool removal");
  }

  function testRevertIfRemovingPoolWithActivePositions() public {
    vm.startPrank(owner);
    vault.setSpotHook(address(spot), true);
    (PoolId pid,) = vault.addPool(poolKey);

    // Add tokens and seed the pool
    MockERC20(agToken).mint(address(vault), 1000e18);
    MockERC20(blueToken).mint(address(vault), 1000e18);
    vault.approvePermit2Token(agToken, type(uint160).max, type(uint48).max);
    vault.approvePermit2Token(blueToken, type(uint160).max, type(uint48).max);

    // Use tick-aligned range for the pool's tick spacing (60)
    int24 tickSpacing = poolKey.tickSpacing;
    int24 tickLower = (TickMath.MIN_TICK / tickSpacing) * tickSpacing;
    int24 tickUpper = (TickMath.MAX_TICK / tickSpacing) * tickSpacing;
    
    uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    vault.seedPool(pid, sqrtPrice, 1e18, tickLower, tickUpper);

    // Try to remove pool with active position (force=false)
    vm.expectRevert(IAegisErrors.ActivePositions.selector);
    vault.removePool(pid, false);

    // Should work with force=true
    vault.removePool(pid, true);
    assertEq(vault.poolCount(), 0, "pool removed with force");

    vm.stopPrank();

    console2.log("[PASS] Active positions check and force removal");
  }

  // ========================================
  // Price Guard Configuration Tests
  // ========================================

  function testSetPriceGuard() public {
    vm.prank(owner);
    vault.setPriceGuard(120, 100); // 120 seconds TWAP, 100 ticks max deviation

    assertEq(vault.twapPeriod(), 120);
    assertEq(vault.twapMaxTicks(), 100);

    console2.log("[PASS] Price guard configured successfully");
  }

  function testRevertIfInvalidPriceGuard() public {
    vm.prank(owner);
    vm.expectRevert(IAegisErrors.InvalidBasisPoints.selector);
    vault.setPriceGuard(60, 10_001); // > MAX_BPS

    console2.log("[PASS] Invalid price guard rejected");
  }

  // ========================================
  // Permit2 Approval Tests
  // ========================================

  function testApprovePermit2Token() public {
    MockERC20 newToken = new MockERC20("NewToken", "NEW", 18);
    
    vm.prank(owner);
    vault.approvePermit2Token(address(newToken), type(uint160).max, type(uint48).max);

    // Cannot easily verify Permit2 approval without querying Permit2 contract
    // But we can verify it doesn't revert
    console2.log("[PASS] Permit2 token approval succeeded");
  }

  // ========================================
  // Helper Functions
  // ========================================

  function _createPoolKey(address token0, address token1, int24 tickSpacing) 
    internal 
    view 
    returns (PoolKey memory) 
  {
    // Ensure correct token ordering
    (Currency c0, Currency c1) = token0 < token1 
      ? (Currency.wrap(token0), Currency.wrap(token1))
      : (Currency.wrap(token1), Currency.wrap(token0));

    return PoolKey({
      currency0: c0,
      currency1: c1,
      fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
      tickSpacing: tickSpacing,
      hooks: IHooks(address(spot))  // Use real Spot hook
    });
  }
}


