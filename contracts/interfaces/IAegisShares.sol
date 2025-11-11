// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title IAegisShares
/// @notice Interface for the AegisShares vesting contract
/// @dev AegisShares implements a linear vesting mechanism for Aegis DFF tokens over a configurable period.
///      Holders can claim their vested DFF tokens proportionally based on elapsed time. Early claimers forfeit
///      their unvested portion, which is redistributed among remaining holders.
interface IAegisShares {
  // -------------------------------------------------------------------------
  // Errors
  // -------------------------------------------------------------------------

  /// @notice Thrown when attempting to claim before the vesting commencement time
  error CommencementNotReached();

  /// @notice Thrown when deploying with a commencement time in the past
  error CommencementAlreadyPassed();

  /// @notice Thrown when a zero address is provided where a valid address is required
  error NullAddress();

  /// @notice Thrown when attempting to claim more shares than the user holds
  error InsufficientBalance();

  /// @notice Thrown when attempting to withdraw AEGIS_DFF before the 6-month lock period ends
  error EmergencyWithdrawLocked();

  /// @notice Thrown when attempting to execute or cancel a withdrawal that doesn't exist
  error WithdrawalNotQueued();

  /// @notice Thrown when attempting to execute a withdrawal before the timelock delay has passed
  error WithdrawalNotReady();

  /// @notice Thrown when attempting to execute a withdrawal after the grace period has expired
  error WithdrawalExpired();

  // -------------------------------------------------------------------------
  // Events
  // -------------------------------------------------------------------------

  /// @notice Emitted when the contract is deployed
  /// @param deployer Address that deployed the contract
  /// @param aegisDff Address of the Aegis DFF token
  /// @param commencementTime Timestamp when vesting begins
  /// @param durationDays Total vesting duration in days
  event Deployed(address deployer, IERC20 aegisDff, uint256 commencementTime, uint256 durationDays);

  /// @notice Emitted when a user claims their vested Aegis DFF tokens
  /// @param user Address that initiated the claim
  /// @param to Address that receives the DFF tokens
  /// @param shares Amount of Aegis Shares burned
  /// @param aegisDffAmount Amount of DFF tokens transferred
  event ClaimAegisDFF(address indexed user, address indexed to, uint256 shares, uint256 aegisDffAmount);

  /// @notice Emitted when an emergency withdrawal is queued
  /// @param withdrawalHash Unique identifier for the withdrawal
  /// @param token ERC20 token to be withdrawn
  /// @param amount Amount to withdraw
  /// @param to Destination address
  /// @param eta Timestamp when the withdrawal can be executed (estimated time of arrival)
  event WithdrawalQueued(
    bytes32 indexed withdrawalHash, IERC20 indexed token, uint256 amount, address to, uint256 eta
  );

  /// @notice Emitted when a queued withdrawal is cancelled
  /// @param withdrawalHash Unique identifier of the cancelled withdrawal
  event WithdrawalCancelled(bytes32 indexed withdrawalHash);

  /// @notice Emitted when a queued withdrawal is executed
  /// @param withdrawalHash Unique identifier of the executed withdrawal
  /// @param token Token that was withdrawn
  /// @param amount Amount withdrawn
  /// @param to Destination address
  event WithdrawalExecuted(bytes32 indexed withdrawalHash, IERC20 indexed token, uint256 amount, address to);

  // -------------------------------------------------------------------------
  // Structs
  // -------------------------------------------------------------------------

  /// @notice Represents a queued emergency withdrawal
  /// @dev Once executed or cancelled, the withdrawal is deleted from storage for gas refunds
  /// @param token The ERC20 token to withdraw
  /// @param amount The amount to withdraw
  /// @param to The destination address
  /// @param eta The timestamp when the withdrawal becomes executable
  struct QueuedWithdrawal {
    IERC20 token;
    uint256 amount;
    address to;
    uint256 eta;
  }

  // -------------------------------------------------------------------------
  // Constants
  // -------------------------------------------------------------------------

  /// @notice Timelock delay for emergency withdrawals (180 days)
  /// @return The delay in seconds before a queued withdrawal can be executed
  function WITHDRAWAL_DELAY() external view returns (uint256);

  /// @notice Grace period after timelock delay expires (14 days)
  /// @return The window in seconds during which a queued withdrawal must be executed
  function GRACE_PERIOD() external view returns (uint256);

  // -------------------------------------------------------------------------
  // Immutables
  // -------------------------------------------------------------------------

  /// @notice The Aegis DFF token contract
  /// @return The IERC20 interface of the Aegis DFF token
  function AEGIS_DFF() external view returns (IERC20);

  /// @notice The timestamp when vesting begins
  /// @return Vesting commencement timestamp
  function COMMENCEMENT() external view returns (uint256);

  /// @notice The total vesting duration in seconds
  /// @return Vesting duration in seconds
  function DURATION_SECONDS() external view returns (uint256);

  // -------------------------------------------------------------------------
  // State Variables
  // -------------------------------------------------------------------------

  /// @notice Returns details of a queued withdrawal
  /// @param withdrawalHash The unique identifier of the withdrawal
  /// @return withdrawal The QueuedWithdrawal struct containing all withdrawal details
  function queuedWithdrawals(bytes32 withdrawalHash) external view returns (QueuedWithdrawal memory withdrawal);

  // -------------------------------------------------------------------------
  // Claim Functions
  // -------------------------------------------------------------------------

  /// @notice Claim vested Aegis DFF tokens by burning Aegis Shares
  /// @dev The amount received is proportional to the vesting progress and remaining DFF in the contract.
  ///      Early claimers forfeit their unvested portion, increasing the share for remaining holders.
  /// @param amountShares The amount of Aegis Shares to burn
  /// @param to The address to receive the DFF tokens
  /// @return amountAegisDff The amount of DFF tokens transferred
  function claimAegisDff(uint256 amountShares, address to) external returns (uint256 amountAegisDff);

  // -------------------------------------------------------------------------
  // Emergency Withdrawal Functions (Owner Only)
  // -------------------------------------------------------------------------

  /// @notice Queue an emergency withdrawal with a 180-day timelock
  /// @dev Only callable by the contract owner. Withdrawals are subject to a 180-day delay
  ///      and must be executed within a 14-day grace period. Only supports ERC20 tokens.
  /// @param token The ERC20 token to withdraw
  /// @param amount The amount to withdraw
  /// @param to The destination address
  /// @return withdrawalHash The unique identifier for this withdrawal
  function queueEmergencyWithdraw(IERC20 token, uint256 amount, address to) external returns (bytes32 withdrawalHash);

  /// @notice Cancel a queued emergency withdrawal
  /// @dev Only callable by the contract owner before the withdrawal is executed
  /// @param withdrawalHash The unique identifier of the withdrawal to cancel
  function cancelEmergencyWithdraw(bytes32 withdrawalHash) external;

  /// @notice Execute a queued emergency withdrawal after the timelock delay
  /// @dev Only callable by the contract owner. Must be called after the delay but within the grace period.
  /// @param withdrawalHash The unique identifier of the withdrawal to execute
  function executeEmergencyWithdraw(bytes32 withdrawalHash) external;

  /// @notice Get the status of a queued withdrawal
  /// @dev Executed/cancelled withdrawals are deleted from storage.
  /// @param withdrawalHash The unique identifier of the withdrawal
  /// @return token The token being withdrawn (zero address if not queued)
  /// @return amount The amount being withdrawn (zero if not queued)
  /// @return to The destination address (zero address if not queued)
  /// @return eta The timestamp when the withdrawal becomes executable (zero if not queued)
  /// @return ready Whether the withdrawal is currently executable (false if not queued or eta is zero)
  /// @return expired Whether the withdrawal has passed its grace period (false if not queued)
  function getWithdrawalStatus(bytes32 withdrawalHash)
    external
    view
    returns (IERC20 token, uint256 amount, address to, uint256 eta, bool ready, bool expired);

  // -------------------------------------------------------------------------
  // View Functions - Vesting Status
  // -------------------------------------------------------------------------

  /// @notice Check if the vesting period is complete
  /// @return isComplete True if the full vesting duration has elapsed
  function complete() external view returns (bool isComplete);

  /// @notice Get the number of seconds elapsed since commencement
  /// @dev Returns 0 if commencement has not yet occurred
  /// @return elapsedSeconds The seconds elapsed since commencement
  function ageSeconds() external view returns (uint256 elapsedSeconds);

  /// @notice Get the percentage of tokens that are currently redeemable
  /// @dev Returns a value where 1e18 = 100%. Increases linearly from 0 to 1e18 over the vesting period.
  /// @return p18 The redeemable percentage with 18 decimals (1e18 = 100%)
  function redeemablePercent() external view returns (uint256 p18);

  // -------------------------------------------------------------------------
  // View Functions - Token Economics
  // -------------------------------------------------------------------------

  /// @notice Calculate how much DFF each Aegis Share would be worth at full vesting
  /// @dev This value increases as shares are burned (early claimers forfeit their share).
  ///      Based on current DFF balance divided by total share supply.
  /// @return p18 The DFF per share ratio with 18 decimals
  function aegisDffPerAegisShares() external view returns (uint256 p18);

  /// @notice Calculate how much DFF can currently be claimed for a given amount of shares
  /// @dev Accounts for both the full vesting value and the current redeemable percentage
  /// @param amountAegisShares The amount of Aegis Shares to calculate for
  /// @return amountAegisDff The claimable DFF amount at current vesting progress
  function aegisDffForShares(uint256 amountAegisShares) external view returns (uint256 amountAegisDff);

  /// @notice Get the current DFF token balance held by the contract
  /// @return aegisDffOnHand The contract's DFF token balance
  function aegisDffBalance() external view returns (uint256 aegisDffOnHand);

  /// @notice Get comprehensive balance information for a user
  /// @param user The address to query
  /// @return sharesBalance The user's Aegis Shares balance
  /// @return claimable The DFF amount claimable right now (accounting for vesting progress)
  /// @return uponCompletion The DFF amount claimable at full vesting (assuming no other claims)
  function userBalances(address user)
    external
    view
    returns (uint256 sharesBalance, uint256 claimable, uint256 uponCompletion);
}

