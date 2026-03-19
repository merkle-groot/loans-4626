// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {VAULT_STATE} from "./types/VaultTypes.sol";

contract VaultsController is Initializable, UUPSUpgradeable, AccessControlUpgradeable {
    /// Constants
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant APPROVER_ROLE = keccak256("APPROVER_ROLE");
    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");

    /// Structs
    struct BorrowRequest {
        IERC20 token;
        uint256 principal;
        uint256 borrowRate;
        uint256 penaltyRate;
        uint16 tenure;
    }

    struct VaultInfo {
        address borrower;
        address vault;
        VAULT_STATE state;
    }

    /// Storage
    address public vaultImplementation;
    mapping(address => bool) public whitelist;
    mapping(address => BorrowRequest[]) public borrowRequests;
    VaultInfo[] vaults;
    address public admin;

    /// Modifiers
    modifier isWhiteListed() {
        require(whitelist[msg.sender], "VC: Unauthorized");
        _;
    }

    /// Events
    event BorrowRequestCreated(address indexed borrower, BorrowRequest borrowRequest);
    event VaultCreated(uint256 indexed index, address indexed borrower, VaultInfo vaultInfo);
    event VaultStateChanged(uint256 indexed vaultIndex, VAULT_STATE previousState, VAULT_STATE newState);
    event BorrowRequestRejected(address indexed borrower, uint256 indexed index);

    /// Constructor
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// Initializers
    /// @notice Initializes the contract with admin and vault implementation
    /// @param _admin The admin address
    /// @param _vaultImplementation The vault implementation address
    function initialize(address _admin, address _vaultImplementation) public initializer {
        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, _admin);
        _grantRole(UPGRADER_ROLE, _admin);
        _grantRole(APPROVER_ROLE, _admin);
        _grantRole(WHITELISTER_ROLE, _admin);

        vaultImplementation = _vaultImplementation;
        admin = _admin;
    }

    /// External fns
    /// @notice Sets whitelist status for an account
    /// @param account The account address
    /// @param status The whitelist status
    function setWhitelist(address account, bool status) external onlyRole(WHITELISTER_ROLE) {
        whitelist[account] = status;
    }

    /// @notice Returns vault info at given index
    /// @param index The vault index
    /// @return The vault info
    function getVault(uint256 index) external view returns (VaultInfo memory) {
        return vaults[index];
    }

    /// @notice Returns total number of vaults
    /// @return The number of vaults
    function getVaultsLength() external view returns (uint256) {
        return vaults.length;
    }

    /// @notice Creates a new borrow request
    /// @param borrowRequest The borrow request details
    function requestBorrow(BorrowRequest calldata borrowRequest) external isWhiteListed {
        require(borrowRequest.principal != 0, "VC: Invalid principal");
        require(borrowRequest.borrowRate != 0, "VC: Invalid borrow rate");
        require(address(borrowRequest.token) != address(0), "VC: Invalid token");
        require(borrowRequest.tenure != 0, "VC: Invalid tenure");
        require(borrowRequest.penaltyRate != 0, "VC: Invalid penalty rate");

        borrowRequests[msg.sender].push(borrowRequest);
        emit BorrowRequestCreated(msg.sender, borrowRequest);
    }

    /// @notice Approves a borrow request and deploys a new vault
    /// @param borrower The borrower address
    /// @param index The borrow request index
    function approveBorrow(address borrower, uint256 index) external onlyRole(APPROVER_ROLE) {
        require(index < borrowRequests[borrower].length, "CV: Invalid index");
        BorrowRequest storage borrowRequest = borrowRequests[borrower][index];

        // deploys a new proxy contract and set it's implementation to the Vault
        uint256 vaultIndex = vaults.length;
        ERC1967Proxy vault = _deployVault(borrowRequest, borrower, vaultIndex);
        VaultInfo memory vaultInfo = VaultInfo(borrower, address(vault), VAULT_STATE.DEPLOYED);
        vaults.push(vaultInfo);
        _removeBorrowRequest(borrower, index);
        emit VaultCreated(vaultIndex, borrower, vaultInfo);
    }

    /// @notice Rejects a borrow request and removes it
    /// @param borrower The borrower address
    /// @param index The borrow request index
    function rejectBorrow(address borrower, uint256 index) external onlyRole(APPROVER_ROLE) {
        require(index < borrowRequests[borrower].length, "CV: Invalid index");
        _removeBorrowRequest(borrower, index);
        emit BorrowRequestRejected(borrower, index);
    }

    /// @notice Updates vault state, callable only by the vault itself
    /// @param vaultsIndex The vault index
    /// @param previousState The previous vault state
    /// @param newState The new vault state
    function updateVaultState(uint256 vaultsIndex, VAULT_STATE previousState, VAULT_STATE newState) external {
        VaultInfo storage vault = vaults[vaultsIndex];
        require(msg.sender == vault.vault, "CV: Unauthorized Call");

        vault.state = newState;

        emit VaultStateChanged(vaultsIndex, previousState, newState);
    }

    /// Internal fns
    /// @notice Authorizes contract upgrade
    /// @param newImplementation The new implementation address
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}

    /// @notice Removes a borrow request at given index
    /// @param borrower The borrower address
    /// @param index The request index to remove
    function _removeBorrowRequest(address borrower, uint256 index) internal {
        BorrowRequest[] storage requests = borrowRequests[borrower];
        uint256 arrayLength = requests.length;

        if (arrayLength > 1) {
            requests[index] = requests[arrayLength - 1];
        }
        requests.pop();
    }

    /// @notice Deploys a new vault proxy contract
    /// @param borrowRequest The borrow request details
    /// @param borrower The borrower address
    /// @param vaultsIndex The vault index
    /// @return The deployed vault proxy
    function _deployVault(BorrowRequest storage borrowRequest, address borrower, uint256 vaultsIndex)
        internal
        returns (ERC1967Proxy)
    {
        bytes memory initData = abi.encodeWithSignature(
            "initialize(address,uint256,address,address,address,uint256,uint256,uint256,uint16)",
            // params
            admin,
            vaultsIndex,
            address(this),
            borrower,
            borrowRequest.token,
            borrowRequest.principal,
            borrowRequest.borrowRate,
            borrowRequest.penaltyRate,
            borrowRequest.tenure
        );
        ERC1967Proxy proxy = new ERC1967Proxy(vaultImplementation, initData);

        return proxy;
    }
}
