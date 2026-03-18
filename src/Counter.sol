// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract VaultsController is Initializable, UUPSUpgradeable, AccessControlUpgradeable {
    /// Constants
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant APPROVER_ROLE = keccak256("APPROVER_ROLE");
    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");

    /// Structs
    struct BorrowRequest {
        IERC20 token;
        uint256 amount;
        uint256 borrowRate;
        uint256 penaltyRate;
        u8 tenure;
    }

    struct VaultInfo {
        address borrower;
        // ToDo: Convert it to interface wrapper
        address vault;
        IERC20 token;
        uint256 amount;
        uint256 borrowRate;
        u8 tenure;
        VAULT_STATE state;
    }

    enum VAULT_STATE {
        DEPLOYED,
        ACTIVE,
        CLOSED,
        NPA
    }

    /// Storage
    u8 npa_months;
    mapping(address => address) whitelist;
    mapping(address => BorrowRequest[]) borrowRequests;
    VaultInfo[] vaults;

    /// Modifiers
    modifier isWhiteListed() {
        require(whitelist(msg.sender), "VC: Unauthorized");
    }

    /// Constructor
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// Initializers
    function initialize(address admin) public initializer {
        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);
        _grantRole(APPROVER_ROLE, admin);
        _grantRole(WHITELISTER_ROLE, admin);
    }

    /// External fns

    /// Internal fns
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}
}
