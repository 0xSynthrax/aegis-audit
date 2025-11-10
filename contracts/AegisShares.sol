// SPDX-License-Identifier: BUSL-1.1

pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

contract AegisShares is ERC20Burnable, Ownable {
  using SafeERC20 for IERC20;

  error CommencementNotReached();
  error CommencementAlreadyPassed();
  error NullAddress();
  error InsufficientBalance();
  error EmergencyWithdrawLocked();

  IERC20 public immutable aegisDFF;

  string private constant NAME_ = "Aegis Shares ";
  string private constant SYMBOL_ = "AGS";
  uint256 private constant INITIAL_SUPPLY_ = 10000000 * 1e18;
  uint256 private constant PRECISION = 1e18;
  uint256 private constant SIX_MONTHS = 180 days;

  // Start time and duration are immutable

  uint256 public immutable COMMENCEMENT;
  uint256 public immutable DURATION_SECONDS;

  event Deployed(address deployer, IERC20 aegisDFF, uint256 commencementTime, uint256 durationDays);
  event ClaimAegisDFF(address user, address to, uint256 shares, uint256 aegisDFFAmount);
  event EmergencyWithdrawal(IERC20 token, uint256 amount, address to);

  /// @notice following the airdrop, the deployer is required to burn any surplus Aegis Shares
  /// (because totalSupply() is used in calculations) and send AegisDFF to the contract.

  constructor(IERC20 aegisDFF_, uint256 commencement_, uint256 durationDays_, string memory networkName)
    ERC20(string.concat(NAME_, networkName), SYMBOL_)
    Ownable(msg.sender)
  {
    if (commencement_ < block.timestamp) revert CommencementAlreadyPassed();
    aegisDFF = aegisDFF_;
    COMMENCEMENT = commencement_;
    DURATION_SECONDS = durationDays_ * 1 days;
    _mint(msg.sender, INITIAL_SUPPLY_);
    emit Deployed(msg.sender, aegisDFF_, commencement_, durationDays_);
  }

  // Redeem AegisDFF from this contract by burning AegisShares

  function claimAegisDFF(uint256 amountShares, address to) external returns (uint256 amountAegisDFF) {
    if (COMMENCEMENT >= block.timestamp) revert CommencementNotReached();
    if (to == address(0)) revert NullAddress();
    if (amountShares > balanceOf(msg.sender)) revert InsufficientBalance();
    amountAegisDFF = aegisDFFForShares(amountShares);
    _burn(msg.sender, amountShares);
    aegisDFF.transfer(to, amountAegisDFF);
    emit ClaimAegisDFF(msg.sender, to, amountShares, amountAegisDFF);
  }

  // Owner may withdraw liquidity from this contract to recover errant tokens or cause an emergency stop.

  // FIXME: do we want to allow withdrawing the DFF?
  function emergencyWithdraw(IERC20 token, uint256 amount, address to) external onlyOwner {
    if (to == address(0)) revert NullAddress();
    if (address(token) == address(aegisDFF)) {
      uint256 unlockTimestamp = COMMENCEMENT + DURATION_SECONDS + SIX_MONTHS;
      if (block.timestamp < unlockTimestamp) revert EmergencyWithdrawLocked();
    }
    token.safeTransfer(to, amount);
    emit EmergencyWithdrawal(token, amount, to);
  }

  // Duration period is complete

  function complete() public view returns (bool isComplete) {
    isComplete = ageSeconds() >= DURATION_SECONDS;
  }

  // Seconds completed in full

  function ageSeconds() public view returns (uint256 elapsedSeconds) {
    if (block.timestamp <= COMMENCEMENT) return 0;
    elapsedSeconds = block.timestamp - COMMENCEMENT;
  }

  // 1e18 = 1.00 = 100%

  function redeemablePercent() public view returns (uint256 p18) {
    if (complete()) return PRECISION;
    p18 = Math.mulDiv(ageSeconds(), PRECISION, DURATION_SECONDS);
  }

  // At completion, based on current AegisDFF balance and unredeemed AegisShares token supply
  // It is permissible to send more AegisDFF to this contract for proportional, time-based distribution

  function aegisDFFPerAegisShares() public view returns (uint256 p18) {
    uint256 circulatingAegisShares = totalSupply();
    p18 = Math.mulDiv(aegisDFFBalance(), PRECISION, circulatingAegisShares);
  }

  // Present value, based on AegisShares to redeem, value at completion and redeemable percent

  function aegisDFFForShares(uint256 amountAegisShares) public view returns (uint256 amountAegisDFF) {
    uint256 dffAmountIfFullyVested = Math.mulDiv(amountAegisShares, aegisDFFPerAegisShares(), PRECISION);
    amountAegisDFF = Math.mulDiv(dffAmountIfFullyVested, redeemablePercent(), PRECISION);
  }

  // View Functions

  function aegisDFFBalance() public view returns (uint256 aegisDFFOnHand) {
    aegisDFFOnHand = aegisDFF.balanceOf(address(this));
  }

  function userBalances(address user)
    public
    view
    returns (uint256 sharesBalance, uint256 claimable, uint256 uponCompletion)
  {
    sharesBalance = balanceOf(user);
    uponCompletion = Math.mulDiv(sharesBalance, aegisDFFPerAegisShares(), PRECISION);
    claimable = Math.mulDiv(uponCompletion, redeemablePercent(), PRECISION);
  }
}
