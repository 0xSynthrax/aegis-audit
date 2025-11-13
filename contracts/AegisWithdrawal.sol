// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";

import { IAegisShares } from "./interfaces/IAegisShares.sol";
import { IAegisDFF } from "./interfaces/IAegisDFF.sol";

/// @title AegisWithdrawal
/// @notice Helper that burns vested AegisShares and redeems the resulting DFF via the vault
contract AegisWithdrawal is ReentrancyGuard {
  using SafeERC20 for IERC20;

  error NullAddress();
  error ZeroShareAmount();
  error NoDffClaimed();

  IAegisShares public immutable aegisShares;
  IAegisDFF public immutable aegisDff;

  constructor(IAegisShares shares_, IAegisDFF aegisDff_) {
    if (address(shares_) == address(0)) revert NullAddress();
    if (address(aegisDff_) == address(0)) revert NullAddress();
    aegisShares = shares_;
    aegisDff = aegisDff_;
  }

  function redeemToAg(uint256 shareAmount, uint256 minAmountOut)
    external
    nonReentrant
    returns (uint256 agOut, uint256 dffClaimed)
  {
    dffClaimed = _claimVestedDff(msg.sender, shareAmount);
    agOut = aegisDff.redeem(dffClaimed, msg.sender, address(this), minAmountOut);
    _returnResidualDff(msg.sender);
  }

  function redeemToOther(uint256 shareAmount, Currency targetCurrency, uint256 minAmountOut)
    external
    nonReentrant
    returns (uint256 amountOut, uint256 dffClaimed)
  {
    dffClaimed = _claimVestedDff(msg.sender, shareAmount);
    amountOut = aegisDff.redeemToOther(dffClaimed, msg.sender, address(this), targetCurrency, minAmountOut);
    _returnResidualDff(msg.sender);
  }

  function redeemFromPositions(uint256 shareAmount, uint256[] calldata minAmountsOut)
    external
    nonReentrant
    returns (Currency[] memory tokens, uint256[] memory amounts, uint256 dffClaimed)
  {
    dffClaimed = _claimVestedDff(msg.sender, shareAmount);
    (tokens, amounts) = aegisDff.redeemFromPositions(dffClaimed, msg.sender, address(this), minAmountsOut);
    _returnResidualDff(msg.sender);
  }

  function _claimVestedDff(address owner, uint256 shareAmount) private returns (uint256 dffClaimed) {
    if (shareAmount == 0) revert ZeroShareAmount();
    IERC20(address(aegisShares)).safeTransferFrom(owner, address(this), shareAmount);
    dffClaimed = aegisShares.claimAegisDff(shareAmount, address(this));
    if (dffClaimed == 0) revert NoDffClaimed();
  }

  function _returnResidualDff(address receiver) private returns (uint256 residual) {
    residual = IERC20(address(aegisDff)).balanceOf(address(this));
    if (residual > 0) {
      IERC20(address(aegisDff)).safeTransfer(receiver, residual);
    }
  }
}

