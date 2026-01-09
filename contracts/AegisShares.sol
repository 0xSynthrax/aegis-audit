// SPDX-License-Identifier: BUSL-1.1

pragma solidity ^0.8.20;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC20Burnable } from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { IAegisShares } from "./interfaces/IAegisShares.sol";
import { IAegisDFFDependencies } from "./interfaces/IAegisDFFDependencies.sol";

contract AegisShares is IAegisShares, ERC20Burnable, Ownable {
  using SafeERC20 for IERC20;

  IERC20 public immutable AEGIS_DFF;

  string private constant NAME_ = "Aegis Shares ";
  string private constant SYMBOL_ = "AGS";
  uint256 private constant INITIAL_SUPPLY_ = 10000000 * 1e18;
  uint256 private constant PRECISION = 1e18;
  uint256 private constant SIX_MONTHS = 180 days;

  // Timelock constants
  uint256 public constant WITHDRAWAL_DELAY = 180 days;
  uint256 public constant GRACE_PERIOD = 14 days;

  // Start time and duration are immutable

  uint256 public immutable COMMENCEMENT;
  uint256 public immutable DURATION_SECONDS;

  // Timelock state for emergency withdrawals
  mapping(bytes32 => IAegisShares.QueuedWithdrawal) private _queuedWithdrawals;

  function queuedWithdrawals(bytes32 withdrawalHash)
    external
    view
    override
    returns (IAegisShares.QueuedWithdrawal memory)
  {
    return _queuedWithdrawals[withdrawalHash];
  }

  /// @notice following the airdrop, the deployer is required to burn any surplus Aegis Shares
  /// (because totalSupply() is used in calculations) and send AegisDFF to the contract.

  error DepsNotInitialized();

  constructor(IAegisDFFDependencies deps_, IERC20 aegisDFF_)
    ERC20(deps_.sharesName(), deps_.sharesSymbol())
    Ownable(deps_.protocolOwner())
  {
    if (!deps_.initialized()) revert DepsNotInitialized();

    uint256 commencement_ = block.timestamp + deps_.vestingCommencementDelay();
    uint256 durationDays_ = deps_.vestingDurationDays();

    AEGIS_DFF = aegisDFF_;
    COMMENCEMENT = commencement_;
    DURATION_SECONDS = durationDays_ * 1 days;
    // Mint to AEGIS_INITIALIZER (not msg.sender, which is the CREATE2 factory)
    address initializer = deps_.AEGIS_INITIALIZER();
    _mint(initializer, INITIAL_SUPPLY_);
    emit Deployed(initializer, aegisDFF_, commencement_, durationDays_);
  }

  // Redeem AegisDFF from this contract by burning AegisShares

  function claimAegisDff(uint256 amountShares, address to) external override returns (uint256 amountAegisDff) {
    if (COMMENCEMENT >= block.timestamp) revert CommencementNotReached();
    if (to == address(0)) revert NullAddress();
    if (amountShares > balanceOf(msg.sender)) revert InsufficientBalance();
    amountAegisDff = aegisDffForShares(amountShares);
    _burn(msg.sender, amountShares);
    AEGIS_DFF.transfer(to, amountAegisDff);
    emit ClaimAegisDFF(msg.sender, to, amountShares, amountAegisDff);
  }

  // Owner may withdraw non AegisDFF tokens from this contract and AegisDFF 6 months after commencement period ends.
  // Emergency withdrawals use a 180 day timelock with 14 day grace period

  function queueEmergencyWithdraw(IERC20 token, uint256 amount, address to)
    external
    override
    onlyOwner
    returns (bytes32)
  {
    if (to == address(0)) revert NullAddress();

    uint256 eta = block.timestamp + WITHDRAWAL_DELAY;
    bytes32 withdrawalHash = keccak256(abi.encode(token, amount, to, eta));

    _queuedWithdrawals[withdrawalHash] =
      IAegisShares.QueuedWithdrawal({ token: token, amount: amount, to: to, eta: eta });

    emit WithdrawalQueued(withdrawalHash, token, amount, to, eta);
    return withdrawalHash;
  }

  function cancelEmergencyWithdraw(bytes32 withdrawalHash) external override onlyOwner {
    IAegisShares.QueuedWithdrawal storage withdrawal = _queuedWithdrawals[withdrawalHash];
    if (withdrawal.eta == 0) revert WithdrawalNotQueued();

    delete _queuedWithdrawals[withdrawalHash];
    emit WithdrawalCancelled(withdrawalHash);
  }

  function executeEmergencyWithdraw(bytes32 withdrawalHash) external override onlyOwner {
    IAegisShares.QueuedWithdrawal memory withdrawal = _queuedWithdrawals[withdrawalHash];

    if (withdrawal.eta == 0) revert WithdrawalNotQueued();
    if (block.timestamp < withdrawal.eta) revert WithdrawalNotReady();
    if (block.timestamp > withdrawal.eta + GRACE_PERIOD) revert WithdrawalExpired();

    // Delete to get gas refund
    delete _queuedWithdrawals[withdrawalHash];

    withdrawal.token.safeTransfer(withdrawal.to, withdrawal.amount);
    emit WithdrawalExecuted(withdrawalHash, withdrawal.token, withdrawal.amount, withdrawal.to);
  }

  function getWithdrawalStatus(bytes32 withdrawalHash)
    external
    view
    override
    returns (IERC20 token, uint256 amount, address to, uint256 eta, bool ready, bool expired)
  {
    IAegisShares.QueuedWithdrawal memory withdrawal = _queuedWithdrawals[withdrawalHash];
    token = withdrawal.token;
    amount = withdrawal.amount;
    to = withdrawal.to;
    eta = withdrawal.eta;
    ready = block.timestamp >= eta && eta != 0;
    expired = block.timestamp > eta + GRACE_PERIOD && eta != 0;
  }

  // Duration period is complete

  function complete() public view override returns (bool isComplete) {
    isComplete = ageSeconds() >= DURATION_SECONDS;
  }

  // Seconds completed in full

  function ageSeconds() public view override returns (uint256 elapsedSeconds) {
    if (block.timestamp <= COMMENCEMENT) return 0;
    elapsedSeconds = block.timestamp - COMMENCEMENT;
  }

  // 1e18 = 1.00 = 100%

  function redeemablePercent() public view override returns (uint256 p18) {
    if (complete()) return PRECISION;
    p18 = Math.mulDiv(ageSeconds(), PRECISION, DURATION_SECONDS);
  }

  // At completion, based on current AegisDFF balance and unredeemed AegisShares token supply
  // It is permissible to send more AegisDFF to this contract for proportional, time-based distribution

  function aegisDffPerAegisShares() public view override returns (uint256 p18) {
    uint256 circulatingAegisShares = totalSupply();
    p18 = Math.mulDiv(aegisDffBalance(), PRECISION, circulatingAegisShares);
  }

  // Present value, based on AegisShares to redeem, value at completion and redeemable percent

  function aegisDffForShares(uint256 amountAegisShares) public view override returns (uint256 amountAegisDff) {
    uint256 dffAmountIfFullyVested = Math.mulDiv(amountAegisShares, aegisDffPerAegisShares(), PRECISION);
    amountAegisDff = Math.mulDiv(dffAmountIfFullyVested, redeemablePercent(), PRECISION);
  }

  // View Functions

  function aegisDffBalance() public view override returns (uint256 aegisDffOnHand) {
    aegisDffOnHand = AEGIS_DFF.balanceOf(address(this));
  }

  function userBalances(address user)
    public
    view
    override
    returns (uint256 sharesBalance, uint256 claimable, uint256 uponCompletion)
  {
    sharesBalance = balanceOf(user);
    uponCompletion = Math.mulDiv(sharesBalance, aegisDffPerAegisShares(), PRECISION);
    claimable = Math.mulDiv(uponCompletion, redeemablePercent(), PRECISION);
  }
}
