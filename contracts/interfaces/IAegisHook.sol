// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import { IAegisEngine } from "./IAegisEngine.sol";
import { IOracleManager } from "./IOracleManager.sol";

interface IAegisHook {
  function AEGIS_ENGINE() external view returns (IAegisEngine);

  function ORACLE_MANAGER() external view returns (IOracleManager);
}
