// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

uint8 constant MAX_POOLS = 5;
uint256 constant MAX_BPS = 10_000;
uint256 constant POSITIONS_FEE_BPS = 250;
uint256 constant OTHER_FEE_BPS = 500;

// TWAP guard limits
uint32 constant MAX_TWAP_PERIOD = 1200; // 20 minutes max
uint256 constant MAX_TICK_DEVIATION = 200; // Max tick deviation allowed
