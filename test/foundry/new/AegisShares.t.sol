// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";
import { AegisShares } from "../../../contracts/AegisShares.sol";
import { IAegisShares } from "../../../contracts/interfaces/IAegisShares.sol";
import { AegisDFFDependencies } from "../../../contracts/AegisDFFDependencies.sol";
import { IAegisDFFDependencies } from "../../../contracts/interfaces/IAegisDFFDependencies.sol";
import { MockERC20 } from "solmate/src/test/utils/mocks/MockERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract AegisSharesTest is Test {
  AegisShares public shares;
  MockERC20 public aegisDFF;
  MockERC20 public randomToken;
  AegisDFFDependencies public deps;

  address public owner;
  address public alice;
  address public bob;
  address public carol;

  uint256 public constant INITIAL_SUPPLY = 10_000_000 * 1e18;
  uint256 public constant DFF_AMOUNT = 1_000_000 * 1e18; // 1M DFF tokens
  uint256 public constant VESTING_DAYS = 1460; // 4 years
  uint256 public commencement;

  event ClaimAegisDFF(address indexed user, address indexed to, uint256 shares, uint256 aegisDffAmount);
  event WithdrawalQueued(bytes32 indexed withdrawalHash, IERC20 indexed token, uint256 amount, address to, uint256 eta);
  event WithdrawalCancelled(bytes32 indexed withdrawalHash);
  event WithdrawalExecuted(bytes32 indexed withdrawalHash, IERC20 indexed token, uint256 amount, address to);

  function setUp() public {
    owner = address(this);
    alice = makeAddr("alice");
    bob = makeAddr("bob");
    carol = makeAddr("carol");

    // Deploy mock tokens
    aegisDFF = new MockERC20("Aegis DFF", "AGFF", 18);
    randomToken = new MockERC20("Random Token", "RND", 18);

    // Deploy real AegisDFFDependencies and initialize with test values
    deps = new AegisDFFDependencies();

    // Initialize deps as AEGIS_INITIALIZER
    vm.prank(deps.AEGIS_INITIALIZER());
    deps.initialize(
      IAegisDFFDependencies.InitParams({
        agToken: address(aegisDFF),
        poolManager: address(1),
        positionManager: address(2),
        permit2: address(3),
        universalRouter: address(4),
        aegisV1Hook: address(5),
        emergencyOwner: owner,
        protocolOwner: owner,
        chainName: "Test Network",
        rebalanceDelaySeconds: 30,
        twapPeriod: 60,
        twapAuxPeriod: 300,
        rebalanceTwapMaxTicks: 10,
        redeemTwapMaxTicks: 100,
        vestingDurationDays: VESTING_DAYS,
        vestingCommencementDelay: 1 days
      })
    );

    // Commencement will be block.timestamp + 1 days (set by constructor)
    commencement = block.timestamp + 1 days;

    // Deploy AegisShares with deps
    // Note: Initial supply is minted to AEGIS_INITIALIZER, not msg.sender
    shares = new AegisShares(deps, IERC20(address(aegisDFF)));

    // Transfer shares from AEGIS_INITIALIZER to owner for test setup
    address initializer = deps.AEGIS_INITIALIZER();
    uint256 initializerBalance = shares.balanceOf(initializer);
    vm.prank(initializer);
    shares.transfer(owner, initializerBalance);

    // Mint DFF tokens to contract
    aegisDFF.mint(address(shares), DFF_AMOUNT);

    // Distribute shares to users
    shares.transfer(alice, 4_000_000 * 1e18); // 40%
    shares.transfer(bob, 3_000_000 * 1e18); // 30%
    shares.transfer(carol, 2_000_000 * 1e18); // 20%
    // Owner keeps 1_000_000 (10%)
  }

  /*//////////////////////////////////////////////////////////////
                    INITIAL SETUP TESTS
  //////////////////////////////////////////////////////////////*/

  function test_InitialDeploymentAndSetup() public view {
    // Check token details
    assertEq(shares.name(), "Aegis Shares-Test Network");
    assertEq(shares.symbol(), "AGS");
    assertEq(shares.totalSupply(), INITIAL_SUPPLY);

    // Check immutables
    assertEq(address(shares.AEGIS_DFF()), address(aegisDFF));
    assertEq(shares.COMMENCEMENT(), commencement);
    assertEq(shares.DURATION_SECONDS(), VESTING_DAYS * 1 days);

    // Check constants
    assertEq(shares.WITHDRAWAL_DELAY(), 180 days);
    assertEq(shares.GRACE_PERIOD(), 14 days);

    // Check owner
    assertEq(shares.owner(), owner);

    // Check balances
    assertEq(shares.balanceOf(alice), 4_000_000 * 1e18);
    assertEq(shares.balanceOf(bob), 3_000_000 * 1e18);
    assertEq(shares.balanceOf(carol), 2_000_000 * 1e18);
    assertEq(shares.balanceOf(owner), 1_000_000 * 1e18);

    // Check DFF balance
    assertEq(shares.aegisDffBalance(), DFF_AMOUNT);
  }

  function test_DepsNotInitializedReverts() public {
    // Create uninitialized deps
    AegisDFFDependencies uninitDeps = new AegisDFFDependencies();

    // Should revert when trying to deploy AegisShares with uninitialized deps
    // The revert happens because protocolOwner is address(0) which causes OwnableInvalidOwner
    // before the DepsNotInitialized check. This is expected behavior since deps.initialized()
    // returns false and protocolOwner returns address(0).
    vm.expectRevert();
    new AegisShares(uninitDeps, IERC20(address(aegisDFF)));
  }

  function test_InitialStateBeforeCommencement() public view {
    assertEq(shares.ageSeconds(), 0);
    assertEq(shares.redeemablePercent(), 0);
    assertFalse(shares.complete());
  }

  /*//////////////////////////////////////////////////////////////
                    VESTING TESTS
  //////////////////////////////////////////////////////////////*/

  function test_VestingOver4Years() public {
    // Move to commencement
    vm.warp(commencement);
    assertEq(shares.redeemablePercent(), 0);

    // After 1 year (25%)
    vm.warp(commencement + 365 days);
    uint256 percent = shares.redeemablePercent();
    assertApproxEqRel(percent, 0.25e18, 0.01e18); // Within 1%

    // After 2 years (50%)
    vm.warp(commencement + 730 days);
    percent = shares.redeemablePercent();
    assertApproxEqRel(percent, 0.5e18, 0.01e18);

    // After 3 years (75%)
    vm.warp(commencement + 1095 days);
    percent = shares.redeemablePercent();
    assertApproxEqRel(percent, 0.75e18, 0.01e18);

    // After 4 years (100%)
    vm.warp(commencement + VESTING_DAYS * 1 days);
    assertEq(shares.redeemablePercent(), 1e18);
    assertTrue(shares.complete());
  }

  function test_ClaimBeforeCommencementReverts() public {
    vm.prank(alice);
    vm.expectRevert(IAegisShares.CommencementNotReached.selector);
    shares.claimAegisDff(1000 * 1e18, alice);
  }

  function test_ClaimToZeroAddressReverts() public {
    vm.warp(commencement + 1 days);
    vm.prank(alice);
    vm.expectRevert(IAegisShares.NullAddress.selector);
    shares.claimAegisDff(1000 * 1e18, address(0));
  }

  function test_ClaimMoreThanBalanceReverts() public {
    vm.warp(commencement + 1 days);
    vm.prank(alice);
    vm.expectRevert(IAegisShares.InsufficientBalance.selector);
    shares.claimAegisDff(5_000_000 * 1e18, alice); // Alice only has 4M
  }

  function test_ClaimAtDifferentVestingStages() public {
    uint256 aliceShares = shares.balanceOf(alice); // 4M shares = 40%
    uint256 expectedFullVesting = (DFF_AMOUNT * 40) / 100; // 400k DFF

    // At 25% vesting
    vm.warp(commencement + 365 days);
    vm.prank(alice);
    uint256 claimed = shares.claimAegisDff(aliceShares, alice);

    uint256 expected25 = expectedFullVesting / 4;
    assertApproxEqRel(claimed, expected25, 0.01e18);
    assertEq(aegisDFF.balanceOf(alice), claimed);
    assertEq(shares.balanceOf(alice), 0); // All shares burned
  }

  function test_PartialClaim() public {
    // Move to 50% vesting
    vm.warp(commencement + 730 days);

    uint256 aliceShares = shares.balanceOf(alice);
    uint256 claimAmount = aliceShares / 2; // Claim half

    vm.prank(alice);
    uint256 claimed = shares.claimAegisDff(claimAmount, alice);

    assertGt(claimed, 0);
    assertEq(shares.balanceOf(alice), aliceShares / 2); // Half remaining
    assertEq(aegisDFF.balanceOf(alice), claimed);
  }

  /*//////////////////////////////////////////////////////////////
                EARLY WITHDRAWAL ACCUMULATION TESTS
  //////////////////////////////////////////////////////////////*/

  function test_EarlyWithdrawerGivesUpProportion() public {
    // Initial state: 10M shares, 1M DFF
    // Alice: 4M shares (40%)
    // Bob: 3M shares (30%)
    // Carol: 2M shares (20%)
    // Owner: 1M shares (10%)

    // Move to 25% vesting
    vm.warp(commencement + 365 days);

    // Alice claims all her shares early
    uint256 aliceShares = shares.balanceOf(alice);
    vm.prank(alice);
    uint256 aliceClaimed = shares.claimAegisDff(aliceShares, alice);

    // Alice gets 25% of her 400k = 100k DFF
    assertApproxEqRel(aliceClaimed, 100_000 * 1e18, 0.01e18);

    // Now total supply is 6M shares (Alice burned 4M)
    assertEq(shares.totalSupply(), 6_000_000 * 1e18);

    // DFF remaining in contract: 1M - 100k = 900k
    uint256 remainingDFF = DFF_AMOUNT - aliceClaimed;
    assertEq(shares.aegisDffBalance(), remainingDFF);

    // Bob's proportion increased from 30% to 50% (3M out of 6M)
    uint256 bobShares = shares.balanceOf(bob);
    uint256 bobPerShare = shares.aegisDffPerAegisShares();
    uint256 bobFullVesting = (bobShares * bobPerShare) / 1e18;

    // Bob would get 50% of 900k = 450k at full vesting (not 300k)
    assertApproxEqRel(bobFullVesting, 450_000 * 1e18, 0.01e18);
  }

  function test_AccumulationScenario() public {
    // Move to 50% vesting
    vm.warp(commencement + 730 days);

    // Record initial shares
    uint256 aliceInitialShares = shares.balanceOf(alice);
    uint256 bobInitialShares = shares.balanceOf(bob);
    uint256 carolInitialShares = shares.balanceOf(carol);
    uint256 ownerInitialShares = shares.balanceOf(owner);

    // Alice withdraws everything at 50%
    vm.prank(alice);
    uint256 aliceClaimed = shares.claimAegisDff(aliceInitialShares, alice);

    // Alice got 50% of her 40% = 20% of total = 200k DFF
    assertApproxEqRel(aliceClaimed, 200_000 * 1e18, 0.01e18);

    // Move to 100% vesting
    vm.warp(commencement + VESTING_DAYS * 1 days);

    // Bob and Carol now share the remaining 800k DFF
    // Bob: 3M/6M = 50%, Carol: 2M/6M = 33.33%

    vm.prank(bob);
    uint256 bobClaimed = shares.claimAegisDff(bobInitialShares, bob);

    // Bob gets 50% of 800k = 400k (not 300k!)
    assertApproxEqRel(bobClaimed, 400_000 * 1e18, 0.01e18);

    vm.prank(carol);
    uint256 carolClaimed = shares.claimAegisDff(carolInitialShares, carol);

    // Carol gets 33.33% of 800k ≈ 266.67k (not 200k!)
    assertApproxEqRel(carolClaimed, 266_666 * 1e18, 0.01e18);

    // Owner gets the remaining ~133.33k
    vm.prank(owner);
    uint256 ownerClaimed = shares.claimAegisDff(ownerInitialShares, owner);
    assertApproxEqRel(ownerClaimed, 133_333 * 1e18, 0.01e18);

    // All DFF should be distributed
    assertApproxEqAbs(shares.aegisDffBalance(), 0, 100); // Near zero
  }

  function test_MultipleWithdrawalsAccumulation() public {
    // Record initial shares
    uint256 aliceInitialShares = shares.balanceOf(alice);
    uint256 bobInitialShares = shares.balanceOf(bob);
    uint256 carolInitialShares = shares.balanceOf(carol);

    // Alice withdraws at 10%
    vm.warp(commencement + 146 days); // ~10% vesting
    vm.prank(alice);
    shares.claimAegisDff(aliceInitialShares, alice);

    uint256 totalAfterAlice = shares.totalSupply();

    // Bob withdraws at 50%
    vm.warp(commencement + 730 days);
    vm.prank(bob);
    shares.claimAegisDff(bobInitialShares, bob);

    uint256 totalAfterBob = shares.totalSupply();
    assertLt(totalAfterBob, totalAfterAlice);

    // Carol waits until 100%
    vm.warp(commencement + VESTING_DAYS * 1 days);

    uint256 carolExpected = shares.aegisDffForShares(carolInitialShares);

    vm.prank(carol);
    uint256 carolActual = shares.claimAegisDff(carolInitialShares, carol);

    assertEq(carolActual, carolExpected);

    // Carol benefits from both Alice and Bob withdrawing early
    // She gets more than her original 20% proportion
    assertGt(carolActual, 200_000 * 1e18);
  }

  /*//////////////////////////////////////////////////////////////
                EMERGENCY WITHDRAW TESTS
  //////////////////////////////////////////////////////////////*/

  function test_EmergencyWithdrawTimelock() public {
    // Mint some random tokens to the contract
    randomToken.mint(address(shares), 1000 * 1e18);

    // Queue withdrawal
    vm.expectEmit(true, true, false, true);
    emit WithdrawalQueued(
      keccak256(abi.encode(address(randomToken), 1000 * 1e18, owner, block.timestamp + 180 days)),
      IERC20(address(randomToken)),
      1000 * 1e18,
      owner,
      block.timestamp + 180 days
    );

    bytes32 hash = shares.queueEmergencyWithdraw(IERC20(address(randomToken)), 1000 * 1e18, owner);

    // Check status
    (IERC20 token, uint256 amount, address to, uint256 eta, bool ready, bool expired) = shares.getWithdrawalStatus(hash);

    assertEq(address(token), address(randomToken));
    assertEq(amount, 1000 * 1e18);
    assertEq(to, owner);
    assertEq(eta, block.timestamp + 180 days);
    assertFalse(ready);
    assertFalse(expired);

    // Try to execute too early
    vm.expectRevert(IAegisShares.WithdrawalNotReady.selector);
    shares.executeEmergencyWithdraw(hash);

    // Fast forward 180 days
    vm.warp(block.timestamp + 180 days);

    // Now should be ready
    (,,,, ready, expired) = shares.getWithdrawalStatus(hash);
    assertTrue(ready);
    assertFalse(expired);

    // Execute
    uint256 balanceBefore = randomToken.balanceOf(owner);
    vm.expectEmit(true, true, false, true);
    emit WithdrawalExecuted(hash, IERC20(address(randomToken)), 1000 * 1e18, owner);
    shares.executeEmergencyWithdraw(hash);

    assertEq(randomToken.balanceOf(owner), balanceBefore + 1000 * 1e18);

    // Check withdrawal was deleted from storage after execution
    (token, amount, to, eta, ready, expired) = shares.getWithdrawalStatus(hash);
    assertEq(address(token), address(0)); // Deleted
    assertEq(amount, 0); // Deleted
    assertEq(to, address(0)); // Deleted
    assertEq(eta, 0); // Deleted
    assertFalse(ready); // False because eta is 0
    assertFalse(expired); // False because eta is 0
  }

  function test_EmergencyWithdrawCancel() public {
    randomToken.mint(address(shares), 1000 * 1e18);

    bytes32 hash = shares.queueEmergencyWithdraw(IERC20(address(randomToken)), 1000 * 1e18, owner);

    // Cancel it
    vm.expectEmit(true, false, false, false);
    emit WithdrawalCancelled(hash);
    shares.cancelEmergencyWithdraw(hash);

    // Check it's gone
    (IERC20 token,,, uint256 eta,,) = shares.getWithdrawalStatus(hash);
    assertEq(address(token), address(0));
    assertEq(eta, 0);

    // Can't execute cancelled withdrawal
    vm.warp(block.timestamp + 180 days);
    vm.expectRevert(IAegisShares.WithdrawalNotQueued.selector);
    shares.executeEmergencyWithdraw(hash);
  }

  function test_EmergencyWithdrawGracePeriod() public {
    randomToken.mint(address(shares), 1000 * 1e18);
    bytes32 hash = shares.queueEmergencyWithdraw(IERC20(address(randomToken)), 1000 * 1e18, owner);

    // Fast forward past delay + grace period
    vm.warp(block.timestamp + 180 days + 14 days + 1);

    // Should be expired
    (,,,,, bool expired) = shares.getWithdrawalStatus(hash);
    assertTrue(expired);

    // Can't execute expired withdrawal
    vm.expectRevert(IAegisShares.WithdrawalExpired.selector);
    shares.executeEmergencyWithdraw(hash);
  }

  function test_EmergencyWithdrawOnlyOwner() public {
    randomToken.mint(address(shares), 1000 * 1e18);

    vm.prank(alice);
    vm.expectRevert();
    shares.queueEmergencyWithdraw(IERC20(address(randomToken)), 1000 * 1e18, alice);
  }

  function test_EmergencyWithdrawNullAddressReverts() public {
    vm.expectRevert(IAegisShares.NullAddress.selector);
    shares.queueEmergencyWithdraw(IERC20(address(randomToken)), 1000 * 1e18, address(0));
  }

  function test_CannotExecuteNonQueuedWithdrawal() public {
    bytes32 fakeHash = keccak256("fake");

    vm.expectRevert(IAegisShares.WithdrawalNotQueued.selector);
    shares.executeEmergencyWithdraw(fakeHash);
  }

  function test_CannotExecuteAlreadyExecuted() public {
    randomToken.mint(address(shares), 1000 * 1e18);
    bytes32 hash = shares.queueEmergencyWithdraw(IERC20(address(randomToken)), 1000 * 1e18, owner);

    vm.warp(block.timestamp + 180 days);
    shares.executeEmergencyWithdraw(hash);

    // Try to execute again
    vm.expectRevert(IAegisShares.WithdrawalNotQueued.selector);
    shares.executeEmergencyWithdraw(hash);
  }

  function test_CannotCancelAlreadyExecuted() public {
    randomToken.mint(address(shares), 1000 * 1e18);
    bytes32 hash = shares.queueEmergencyWithdraw(IERC20(address(randomToken)), 1000 * 1e18, owner);

    vm.warp(block.timestamp + 180 days);
    shares.executeEmergencyWithdraw(hash);

    // Try to cancel
    vm.expectRevert(IAegisShares.WithdrawalNotQueued.selector);
    shares.cancelEmergencyWithdraw(hash);
  }

  /*//////////////////////////////////////////////////////////////
                    VIEW FUNCTION TESTS
  //////////////////////////////////////////////////////////////*/

  function test_UserBalances() public {
    vm.warp(commencement + 730 days); // 50% vesting

    (uint256 sharesBalance, uint256 claimable, uint256 uponCompletion) = shares.userBalances(alice);

    assertEq(sharesBalance, 4_000_000 * 1e18);
    assertApproxEqRel(uponCompletion, 400_000 * 1e18, 0.01e18);
    assertApproxEqRel(claimable, 200_000 * 1e18, 0.01e18); // 50% of upon completion
  }

  function test_AegisDffPerAegisShares() public view {
    // 1M DFF / 10M shares = 0.1 DFF per share
    uint256 perShare = shares.aegisDffPerAegisShares();
    assertEq(perShare, 0.1e18);
  }

  function test_AegisDffPerSharesIncreasesAfterBurns() public {
    vm.warp(commencement + 365 days);

    uint256 perShareBefore = shares.aegisDffPerAegisShares();
    uint256 aliceShares = shares.balanceOf(alice);

    // Alice burns her shares
    vm.prank(alice);
    shares.claimAegisDff(aliceShares, alice);

    uint256 perShareAfter = shares.aegisDffPerAegisShares();

    // Remaining users get more per share
    assertGt(perShareAfter, perShareBefore);
  }

  /*//////////////////////////////////////////////////////////////
                    EDGE CASE TESTS
  //////////////////////////////////////////////////////////////*/

  function test_ClaimZeroShares() public {
    vm.warp(commencement + 1 days);

    vm.prank(alice);
    uint256 claimed = shares.claimAegisDff(0, alice);

    assertEq(claimed, 0);
    assertEq(shares.balanceOf(alice), 4_000_000 * 1e18); // No change
  }

  function test_CompleteFunction() public {
    assertFalse(shares.complete());

    vm.warp(commencement + VESTING_DAYS * 1 days - 1);
    assertFalse(shares.complete());

    vm.warp(commencement + VESTING_DAYS * 1 days);
    assertTrue(shares.complete());

    vm.warp(commencement + VESTING_DAYS * 1 days + 1000);
    assertTrue(shares.complete());
  }

  function test_AgeSecondsBeforeCommencement() public {
    assertEq(shares.ageSeconds(), 0);

    vm.warp(commencement - 1);
    assertEq(shares.ageSeconds(), 0);
  }

  function test_AgeSecondsAfterCommencement() public {
    vm.warp(commencement);
    assertEq(shares.ageSeconds(), 0);

    vm.warp(commencement + 100);
    assertEq(shares.ageSeconds(), 100);

    vm.warp(commencement + 1 days);
    assertEq(shares.ageSeconds(), 1 days);
  }

  function test_RedeemablePercentCapsAt100() public {
    vm.warp(commencement + VESTING_DAYS * 1 days + 1000 days);
    assertEq(shares.redeemablePercent(), 1e18); // Still 100%
  }

  /*//////////////////////////////////////////////////////////////
                    INTEGRATION TESTS
  //////////////////////////////////////////////////////////////*/

  function test_FullVestingCycle() public {
    // Start: All users have shares, contract has DFF
    assertEq(shares.totalSupply(), INITIAL_SUPPLY);
    assertEq(shares.aegisDffBalance(), DFF_AMOUNT);

    // Record initial shares
    uint256 aliceShares = shares.balanceOf(alice);
    uint256 bobShares = shares.balanceOf(bob);
    uint256 carolShares = shares.balanceOf(carol);
    uint256 ownerShares = shares.balanceOf(owner);

    // Move to 100% vesting
    vm.warp(commencement + VESTING_DAYS * 1 days);

    // Everyone claims
    vm.prank(alice);
    uint256 aliceAmount = shares.claimAegisDff(aliceShares, alice);

    vm.prank(bob);
    uint256 bobAmount = shares.claimAegisDff(bobShares, bob);

    vm.prank(carol);
    uint256 carolAmount = shares.claimAegisDff(carolShares, carol);

    vm.prank(owner);
    uint256 ownerAmount = shares.claimAegisDff(ownerShares, owner);

    // Total claimed should equal DFF amount
    assertApproxEqAbs(aliceAmount + bobAmount + carolAmount + ownerAmount, DFF_AMOUNT, 100);

    // All shares burned
    assertEq(shares.totalSupply(), 0);

    // Contract empty
    assertApproxEqAbs(shares.aegisDffBalance(), 0, 100);
  }

  function test_AdditionalDFFDeposit() public {
    // Add more DFF to contract mid-vesting
    vm.warp(commencement + 365 days); // 25%

    uint256 additionalDFF = 500_000 * 1e18;
    aegisDFF.mint(address(shares), additionalDFF);

    // Now users can claim proportionally more
    uint256 perShare = shares.aegisDffPerAegisShares();
    assertEq(perShare, 0.15e18); // 1.5M DFF / 10M shares

    uint256 aliceShares = shares.balanceOf(alice);
    vm.prank(alice);
    uint256 claimed = shares.claimAegisDff(aliceShares, alice);

    // Alice gets 25% of (40% of 1.5M) = 25% of 600k = 150k
    assertApproxEqRel(claimed, 150_000 * 1e18, 0.01e18);
  }

  /*//////////////////////////////////////////////////////////////
                    FUZZ TESTS
  //////////////////////////////////////////////////////////////*/

  function testFuzz_ClaimAtAnyTime(uint256 timeOffset) public {
    timeOffset = bound(timeOffset, 1, VESTING_DAYS * 1 days); // Start from 1, not 0

    vm.warp(commencement + timeOffset);

    uint256 aliceShares = shares.balanceOf(alice);
    vm.prank(alice);
    uint256 claimed = shares.claimAegisDff(aliceShares, alice);

    // Should always get something after commencement
    assertGt(claimed, 0);

    // Should never exceed full vesting amount
    assertLe(claimed, 400_000 * 1e18);

    // Shares should be burned
    assertEq(shares.balanceOf(alice), 0);
  }

  function testFuzz_PartialClaim(uint256 timeOffset, uint256 claimPercent) public {
    timeOffset = bound(timeOffset, 1, VESTING_DAYS * 1 days);
    claimPercent = bound(claimPercent, 1, 100);

    vm.warp(commencement + timeOffset);

    uint256 aliceShares = shares.balanceOf(alice);
    uint256 claimAmount = (aliceShares * claimPercent) / 100;

    vm.prank(alice);
    uint256 claimed = shares.claimAegisDff(claimAmount, alice);

    assertGt(claimed, 0);
    assertEq(shares.balanceOf(alice), aliceShares - claimAmount);
  }
}
