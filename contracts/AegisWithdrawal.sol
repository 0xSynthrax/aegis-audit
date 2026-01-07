// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";

import { IAegisShares } from "./interfaces/IAegisShares.sol";
import { IAegisDFF } from "./interfaces/IAegisDFF.sol";
import { IAegisDFFDependencies } from "./interfaces/IAegisDFFDependencies.sol";

/// @title AegisWithdrawal
/// @notice Helper that burns vested AegisShares and redeems the resulting DFF via the vault
contract AegisWithdrawal is ReentrancyGuard, Ownable {
  using SafeERC20 for IERC20;

  error NullAddress();
  error ZeroShareAmount();
  error NoDffClaimed();
  error DepsNotInitialized();

  IAegisShares public immutable aegisShares;
  IAegisDFF public immutable aegisDff;

  /// @notice Initializes the AegisWithdrawal contract
  /// @param deps_ The AegisDFFDependencies contract for configuration
  /// @param shares_ The AegisShares contract address
  /// @param aegisDff_ The AegisDFF vault contract address
  constructor(IAegisDFFDependencies deps_, IAegisShares shares_, IAegisDFF aegisDff_) Ownable(deps_.protocolOwner()) {
    if (!deps_.initialized()) revert DepsNotInitialized();
    if (address(shares_) == address(0)) revert NullAddress();
    if (address(aegisDff_) == address(0)) revert NullAddress();
    aegisShares = shares_;
    aegisDff = aegisDff_;
  }

  /// @notice Burns vested AegisShares and redeems the resulting DFF for AG tokens
  /// @param shareAmount The amount of AegisShares to burn and redeem
  /// @param minAmountOut The minimum amount of AG tokens to receive (slippage protection)
  /// @return agOut The amount of AG tokens received
  /// @return dffClaimed The amount of DFF claimed from burning the shares
  function redeemToAg(uint256 shareAmount, uint256 minAmountOut)
    external
    nonReentrant
    returns (uint256 agOut, uint256 dffClaimed)
  {
    dffClaimed = _claimVestedDff(msg.sender, shareAmount);
    agOut = aegisDff.redeem(dffClaimed, msg.sender, address(this), minAmountOut);
  }

  /// @notice Burns vested AegisShares and redeems the resulting DFF for a target currency
  /// @param shareAmount The amount of AegisShares to burn and redeem
  /// @param targetCurrency The target currency to receive (can be any supported token)
  /// @param minAmountOut The minimum amount of target currency to receive (slippage protection)
  /// @return amountOut The amount of target currency received
  /// @return dffClaimed The amount of DFF claimed from burning the shares
  function redeemToOther(uint256 shareAmount, Currency targetCurrency, uint256 minAmountOut)
    external
    nonReentrant
    returns (uint256 amountOut, uint256 dffClaimed)
  {
    dffClaimed = _claimVestedDff(msg.sender, shareAmount);
    amountOut = aegisDff.redeemToOther(dffClaimed, msg.sender, address(this), targetCurrency, minAmountOut);
  }

  /// @notice Burns vested AegisShares and redeems the resulting DFF proportionally from all positions
  /// @param shareAmount The amount of AegisShares to burn and redeem
  /// @param minAmountsOut The minimum amounts for each token to receive (slippage protection)
  /// @return tokens The array of tokens received
  /// @return amounts The array of amounts received for each token
  /// @return dffClaimed The amount of DFF claimed from burning the shares
  function redeemFromPositions(uint256 shareAmount, uint256[] calldata minAmountsOut)
    external
    nonReentrant
    returns (Currency[] memory tokens, uint256[] memory amounts, uint256 dffClaimed)
  {
    dffClaimed = _claimVestedDff(msg.sender, shareAmount);
    (tokens, amounts) = aegisDff.redeemFromPositions(dffClaimed, msg.sender, address(this), minAmountsOut);
  }

  /// @notice Emergency function to withdraw any ERC20 token stuck in the contract
  /// @dev Only callable by the owner. Use this to recover tokens that may have been accidentally sent to the contract.
  /// @param token The token address to withdraw
  /// @param to The address to send the tokens to
  /// @param amount The amount to withdraw (0 for full balance)
  function emergencyWithdraw(address token, address to, uint256 amount) external onlyOwner {
    if (token == address(0)) revert NullAddress();
    if (to == address(0)) revert NullAddress();

    uint256 balance = IERC20(token).balanceOf(address(this));
    uint256 withdrawAmount = amount == 0 ? balance : amount;
    if (withdrawAmount > balance) revert();
    IERC20(token).safeTransfer(to, withdrawAmount);
  }

  /// @notice Internal function to transfer shares from owner, burn them, and claim DFF
  /// @param owner The address that owns the shares
  /// @param shareAmount The amount of shares to burn
  /// @return dffClaimed The amount of DFF claimed from burning the shares
  function _claimVestedDff(address owner, uint256 shareAmount) private returns (uint256 dffClaimed) {
    if (shareAmount == 0) revert ZeroShareAmount();
    IERC20(address(aegisShares)).safeTransferFrom(owner, address(this), shareAmount);
    dffClaimed = aegisShares.claimAegisDff(shareAmount, address(this));
    if (dffClaimed == 0) revert NoDffClaimed();
  }
}
