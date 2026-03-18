// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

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
        uint8 tenure;
    }

    struct VaultInfo {
        address borrower;
        // ToDo: Convert it to interface wrapper
        address vault;
        IERC20 token;
        uint256 amount;
        uint256 borrowRate;
        uint8 tenure;
        VAULT_STATE state;
    }

    enum VAULT_STATE {
        DEPLOYED,
        ACTIVE,
        CLOSED,
        NPA
    }

    /// Storage
    uint8 npaMonths;
    address vaultImplementation;
    mapping(address => bool) whitelist;
    mapping(address => BorrowRequest[]) borrowRequests;
    VaultInfo[] vaults;

    /// Modifiers
    modifier isWhiteListed() {
        require(whitelist[msg.sender], "VC: Unauthorized");
        _;
    }

    /// Events
    event BorrowRequestCreated(address indexed borrower, BorrowRequest borrowRequest);
    event VaultCreated(uint256 indexed index, address indexed borrower, VaultInfo vaultInfo);

    /// Constructor
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// Initializers
    function initialize(address admin, address _vaultImplementation) public initializer {
        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);
        _grantRole(APPROVER_ROLE, admin);
        _grantRole(WHITELISTER_ROLE, admin);

        vaultImplementation = _vaultImplementation;
    }

    /// External fns
    function requestBorrow(BorrowRequest calldata borrowRequest) external isWhiteListed {
        require(borrowRequest.amount != 0, "VC: Invalid amount");
        require(borrowRequest.borrowRate != 0, "VC: Invalid borrow rate");
        require(address(borrowRequest.token) != address(0), "VC: Invalid token");
        require(borrowRequest.tenure != 0, "VC: Invalid tenure");
        require(borrowRequest.penaltyRate != 0, "VC: Invalid penalty rate");

        borrowRequests[msg.sender].push(borrowRequest);
        emit BorrowRequestCreated(msg.sender, borrowRequest);
    }

    function approveBorrow(address borrower, uint256 index) external onlyRole(APPROVER_ROLE) {
        require(index < borrowRequests[borrower].length, "CV: Invalid index");
        BorrowRequest storage borrowRequest = borrowRequests[borrower][index];

        // deploys a new proxy contract and set it's implementation to the Vault
        ERC1967Proxy vault = _deployVault();
        VaultInfo memory vaultInfo = VaultInfo(
            borrower,
            address(vault),
            borrowRequest.token,
            borrowRequest.amount,
            borrowRequest.borrowRate,
            borrowRequest.tenure,
            VAULT_STATE.DEPLOYED
        );
        vaults.push(vaultInfo);
        emit VaultCreated(vaults.length, borrower, vaultInfo);
    }

    /// Internal fns
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}

    function removeBorrowRequest(address borrower, uint256 index) internal {
        BorrowRequest[] storage requests = borrowRequests[borrower];
        uint256 arrayLength = requests.length;

        if (arrayLength > 1) {
            requests[index] = requests[arrayLength - 1];
        }
        requests.pop();
    }

    function _deployVault() internal returns (ERC1967Proxy) {
        bytes memory initData = abi.encodeWithSignature("initialize(address)", address(this));
        ERC1967Proxy proxy = new ERC1967Proxy(vaultImplementation, initData);

        return proxy;
    }
}
