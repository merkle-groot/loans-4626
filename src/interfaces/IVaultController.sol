// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {VAULT_STATE} from "../types/VaultTypes.sol";

interface IVaultController {
    function updateVaultState(uint256 vaultsIndex, VAULT_STATE previousState, VAULT_STATE newState) external;
}
