// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { PoolId } from "@uniswap/v4-core/src/types/PoolId.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";

interface IAegisEngine {
  function initialize(PoolKey calldata key) external;

  function modifyLiquidity(PoolId poolId, int128 deltaLiquidity, address recipientOrOwner)
    external
    returns (uint256 deltaShares, BalanceDelta modifyFullRangeDelta);

  function flushPositiveDelta(Currency currency, address to) external returns (uint256 amountFlushed);

  function balanceOf(address account, uint256 id) external view returns (uint256);
}
