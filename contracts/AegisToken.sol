// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { SuperchainERC20 } from "@ethereum-optimism/optimism/packages/contracts-bedrock/src/L2/SuperchainERC20.sol";

/// @title AegisToken
/// @notice AG Aegis Superchain token with fixed 1 billion supply.
contract AegisToken is SuperchainERC20 {
  string private constant _NAME = "Aegis";
  string private constant _SYMBOL = "AG";
  uint8 private constant _DECIMALS = 18;
  uint256 private constant _INITIAL_SUPPLY = 1_000_000_000 * 10 ** _DECIMALS;

  // The address that will mint the initial supply of the token on Unichain.
  address private constant MINT_ADDRESS = 0xAF678e141BC53C821F4e87c90468ee7f2f6a680d;

  constructor() {
    // Only mint initial supply on Unichain (chainId 130)
    if (block.chainid == 130) {
      _mint(MINT_ADDRESS, _INITIAL_SUPPLY);
    }
  }

  function name() public pure override returns (string memory) {
    return _NAME;
  }

  function symbol() public pure override returns (string memory) {
    return _SYMBOL;
  }

  function decimals() public pure override returns (uint8) {
    return _DECIMALS;
  }
}
