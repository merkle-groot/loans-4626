// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {VaultsController} from "../src/VaultsController.sol";
import {Vault} from "../src/Vault.sol";
import {VAULT_STATE} from "../src/types/VaultTypes.sol";

contract VaultsControllerTest is Test {
    VaultsController public controller;
    Vault public vaultImpl;
    MockERC20 public token;
    MockERC20 public token2;

    address public admin = address(0x1);
    address public borrower1 = address(0x2);
    address public borrower2 = address(0x3);
    address public approver = address(0x4);
    address public whitelister = address(0x5);
    address public nobody = address(0x6);

    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant APPROVER_ROLE = keccak256("APPROVER_ROLE");
    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");

    function setUp() public {
        vaultImpl = new Vault();
        token = new MockERC20("USDC", "USDC", 18);
        token2 = new MockERC20("DAI", "DAI", 18);

        VaultsController controllerImpl = new VaultsController();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(controllerImpl),
            abi.encodeWithSelector(VaultsController.initialize.selector, admin, address(vaultImpl))
        );
        controller = VaultsController(address(proxy));
    }

    // ──────────────────────────────────────────────────────────────
    //  HELPERS
    // ──────────────────────────────────────────────────────────────

    function _defaultRequest() internal view returns (VaultsController.BorrowRequest memory) {
        return VaultsController.BorrowRequest({
            token: token, principal: 1000e18, borrowRate: 0.01e27, penaltyRate: 0.001e27, tenure: 12
        });
    }

    function _whitelistAndRequest(address borrower, VaultsController.BorrowRequest memory req) internal {
        vm.prank(admin);
        controller.setWhitelist(borrower, true);
        vm.prank(borrower);
        controller.requestBorrow(req);
    }

    // ──────────────────────────────────────────────────────────────
    //  1. INITIALIZATION & ROLES
    // ──────────────────────────────────────────────────────────────

    function test_Initialize_GrantsAllRolesToAdmin() public view {
        assertTrue(controller.hasRole(DEFAULT_ADMIN_ROLE, admin));
        assertTrue(controller.hasRole(UPGRADER_ROLE, admin));
        assertTrue(controller.hasRole(APPROVER_ROLE, admin));
        assertTrue(controller.hasRole(WHITELISTER_ROLE, admin));
    }

    function test_Initialize_NoRolesForOthers() public view {
        assertFalse(controller.hasRole(DEFAULT_ADMIN_ROLE, nobody));
        assertFalse(controller.hasRole(APPROVER_ROLE, nobody));
        assertFalse(controller.hasRole(WHITELISTER_ROLE, nobody));
    }

    function test_Initialize_CannotReinitialize() public {
        vm.expectRevert();
        controller.initialize(nobody, address(vaultImpl));
    }

    function test_Roles_AdminCanGrantApproverRole() public {
        assertFalse(controller.hasRole(APPROVER_ROLE, approver));

        vm.prank(admin);
        controller.grantRole(APPROVER_ROLE, approver);

        assertTrue(controller.hasRole(APPROVER_ROLE, approver));
    }

    function test_Roles_AdminCanGrantWhitelisterRole() public {
        vm.prank(admin);
        controller.grantRole(WHITELISTER_ROLE, whitelister);

        assertTrue(controller.hasRole(WHITELISTER_ROLE, whitelister));
    }

    function test_Roles_NonAdminCannotGrantRoles() public {
        vm.prank(nobody);
        vm.expectRevert();
        controller.grantRole(APPROVER_ROLE, nobody);
    }

    // ──────────────────────────────────────────────────────────────
    //  2. WHITELISTING
    // ──────────────────────────────────────────────────────────────

    function test_Whitelist_WhitelisterCanAdd() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);
        // If not whitelisted, requestBorrow would revert — so use it as the check
        vm.prank(borrower1);
        controller.requestBorrow(_defaultRequest());
    }

    function test_Whitelist_WhitelisterCanRemove() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        vm.prank(admin);
        controller.setWhitelist(borrower1, false);

        vm.prank(borrower1);
        vm.expectRevert("VC: Unauthorized");
        controller.requestBorrow(_defaultRequest());
    }

    function test_Whitelist_DelegatedWhitelisterCanAdd() public {
        vm.prank(admin);
        controller.grantRole(WHITELISTER_ROLE, whitelister);

        vm.prank(whitelister);
        controller.setWhitelist(borrower1, true);

        // Verify it works
        vm.prank(borrower1);
        controller.requestBorrow(_defaultRequest());
    }

    function test_Whitelist_NonWhitelisterReverts() public {
        vm.prank(nobody);
        vm.expectRevert();
        controller.setWhitelist(borrower1, true);
    }

    // ──────────────────────────────────────────────────────────────
    //  3. BORROW REQUESTS
    // ──────────────────────────────────────────────────────────────

    function test_RequestBorrow_Success() public {
        _whitelistAndRequest(borrower1, _defaultRequest());
        // No revert = success. Vault count still 0 (not approved yet).
        assertEq(controller.getVaultsLength(), 0);
    }

    function test_RequestBorrow_NotWhitelisted_Reverts() public {
        vm.prank(nobody);
        vm.expectRevert("VC: Unauthorized");
        controller.requestBorrow(_defaultRequest());
    }

    function test_RequestBorrow_ZeroPrincipal_Reverts() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        VaultsController.BorrowRequest memory req = _defaultRequest();
        req.principal = 0;

        vm.prank(borrower1);
        vm.expectRevert("VC: Invalid principal");
        controller.requestBorrow(req);
    }

    function test_RequestBorrow_ZeroBorrowRate_Reverts() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        VaultsController.BorrowRequest memory req = _defaultRequest();
        req.borrowRate = 0;

        vm.prank(borrower1);
        vm.expectRevert("VC: Invalid borrow rate");
        controller.requestBorrow(req);
    }

    function test_RequestBorrow_ZeroToken_Reverts() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        VaultsController.BorrowRequest memory req = VaultsController.BorrowRequest({
            token: MockERC20(address(0)), principal: 1000e18, borrowRate: 0.01e27, penaltyRate: 0.001e27, tenure: 12
        });

        vm.prank(borrower1);
        vm.expectRevert("VC: Invalid token");
        controller.requestBorrow(req);
    }

    function test_RequestBorrow_ZeroTenure_Reverts() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        VaultsController.BorrowRequest memory req = _defaultRequest();
        req.tenure = 0;

        vm.prank(borrower1);
        vm.expectRevert("VC: Invalid tenure");
        controller.requestBorrow(req);
    }

    function test_RequestBorrow_ZeroPenaltyRate_Reverts() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        VaultsController.BorrowRequest memory req = _defaultRequest();
        req.penaltyRate = 0;

        vm.prank(borrower1);
        vm.expectRevert("VC: Invalid penalty rate");
        controller.requestBorrow(req);
    }

    function test_RequestBorrow_MultipleBySameBorrower() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        VaultsController.BorrowRequest memory req1 = _defaultRequest();
        VaultsController.BorrowRequest memory req2 = _defaultRequest();
        req2.principal = 500e18;
        req2.tenure = 6;

        vm.prank(borrower1);
        controller.requestBorrow(req1);
        vm.prank(borrower1);
        controller.requestBorrow(req2);

        // Both can be approved separately
        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);
        vm.prank(admin);
        controller.approveBorrow(borrower1, 1);

        assertEq(controller.getVaultsLength(), 2);
    }

    // ──────────────────────────────────────────────────────────────
    //  4. APPROVE BORROW (VAULT DEPLOYMENT)
    // ──────────────────────────────────────────────────────────────

    function test_ApproveBorrow_DeploysVault() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);

        assertEq(controller.getVaultsLength(), 1);

        VaultsController.VaultInfo memory info = controller.getVault(0);
        assertEq(info.borrower, borrower1);
        assertTrue(info.vault != address(0), "Vault address should be non-zero");
        assertEq(uint256(info.state), uint256(VAULT_STATE.DEPLOYED));
    }

    function test_ApproveBorrow_VaultHasCorrectParams() public {
        VaultsController.BorrowRequest memory req = VaultsController.BorrowRequest({
            token: token, principal: 2000e18, borrowRate: 0.02e27, penaltyRate: 0.005e27, tenure: 24
        });
        _whitelistAndRequest(borrower1, req);

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);

        VaultsController.VaultInfo memory info = controller.getVault(0);
        Vault vault = Vault(info.vault);

        assertEq(vault.borrower(), borrower1);
        assertEq(vault.principal(), 2000e18);
        assertEq(vault.borrowRate(), 0.02e27);
        assertEq(vault.penaltyRate(), 0.005e27);
        assertEq(vault.tenure(), 24);
        assertEq(vault.asset(), address(token));
        assertEq(vault.vaultsIndex(), 0);
    }

    function test_ApproveBorrow_OnlyApproverCanCall() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(nobody);
        vm.expectRevert();
        controller.approveBorrow(borrower1, 0);
    }

    function test_ApproveBorrow_DelegatedApprover() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(admin);
        controller.grantRole(APPROVER_ROLE, approver);

        vm.prank(approver);
        controller.approveBorrow(borrower1, 0);

        assertEq(controller.getVaultsLength(), 1);
    }

    function test_ApproveBorrow_InvalidIndex_Reverts() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(admin);
        vm.expectRevert("CV: Invalid index");
        controller.approveBorrow(borrower1, 5);
    }

    function test_ApproveBorrow_EmptyRequests_Reverts() public {
        vm.prank(admin);
        vm.expectRevert(); // index out of bounds
        controller.approveBorrow(borrower1, 0);
    }

    function test_ApproveBorrow_VaultIndexIncrementsCorrectly() public {
        _whitelistAndRequest(borrower1, _defaultRequest());
        _whitelistAndRequest(borrower2, _defaultRequest());

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);
        vm.prank(admin);
        controller.approveBorrow(borrower2, 0);

        assertEq(controller.getVaultsLength(), 2);

        Vault v0 = Vault(controller.getVault(0).vault);
        Vault v1 = Vault(controller.getVault(1).vault);

        assertEq(v0.vaultsIndex(), 0);
        assertEq(v1.vaultsIndex(), 1);
    }

    function test_ApproveBorrow_MultipleBorrowers_SeparateVaults() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        VaultsController.BorrowRequest memory req2 = VaultsController.BorrowRequest({
            token: token2, principal: 500e18, borrowRate: 0.02e27, penaltyRate: 0.003e27, tenure: 6
        });
        _whitelistAndRequest(borrower2, req2);

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);
        vm.prank(admin);
        controller.approveBorrow(borrower2, 0);

        VaultsController.VaultInfo memory info1 = controller.getVault(0);
        VaultsController.VaultInfo memory info2 = controller.getVault(1);

        assertEq(info1.borrower, borrower1);
        assertEq(info2.borrower, borrower2);
        assertTrue(info1.vault != info2.vault, "Each borrower gets a separate vault");

        assertEq(Vault(info1.vault).asset(), address(token));
        assertEq(Vault(info2.vault).asset(), address(token2));
    }

    // ──────────────────────────────────────────────────────────────
    //  5. VAULT STATE UPDATES
    // ──────────────────────────────────────────────────────────────

    function test_UpdateVaultState_FromVaultOnClose() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);

        VaultsController.VaultInfo memory info = controller.getVault(0);
        address vaultAddr = info.vault;
        Vault vault = Vault(vaultAddr);

        // Fund and borrow
        token.mint(vaultAddr, 1000e18);
        vm.prank(borrower1);
        vault.borrow(borrower1);

        // Repay all 12 months
        token.mint(borrower1, 200e18);
        uint256 startTime = block.timestamp;
        vm.startPrank(borrower1);
        token.approve(vaultAddr, type(uint256).max);
        for (uint16 i = 0; i < 12; i++) {
            vm.warp(startTime + 2592000 * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        // Controller state should be updated by the vault
        VaultsController.VaultInfo memory updated = controller.getVault(0);
        assertEq(uint256(updated.state), uint256(VAULT_STATE.CLOSED));
    }

    function test_UpdateVaultState_OnlyVaultCanCall() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);

        // Random address tries to update state
        vm.prank(nobody);
        vm.expectRevert("CV: Unauthorized Call");
        controller.updateVaultState(0, VAULT_STATE.ACTIVE, VAULT_STATE.CLOSED);

        // Even admin can't call it directly
        vm.prank(admin);
        vm.expectRevert("CV: Unauthorized Call");
        controller.updateVaultState(0, VAULT_STATE.ACTIVE, VAULT_STATE.CLOSED);
    }

    // ──────────────────────────────────────────────────────────────
    //  6. VIEW FUNCTIONS
    // ──────────────────────────────────────────────────────────────

    function test_GetVaultsLength_InitiallyZero() public view {
        assertEq(controller.getVaultsLength(), 0);
    }

    function test_GetVaultsLength_IncreasesOnApproval() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);

        assertEq(controller.getVaultsLength(), 1);

        // Second request + approval
        vm.prank(borrower1);
        controller.requestBorrow(_defaultRequest());
        vm.prank(admin);
        controller.approveBorrow(borrower1, 1);

        assertEq(controller.getVaultsLength(), 2);
    }

    function test_GetVault_ReturnsCorrectInfo() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);

        VaultsController.VaultInfo memory info = controller.getVault(0);
        assertEq(info.borrower, borrower1);
        assertTrue(info.vault != address(0));
        assertEq(uint256(info.state), uint256(VAULT_STATE.DEPLOYED));
    }

    function test_GetVault_OutOfBounds_Reverts() public {
        vm.expectRevert();
        controller.getVault(0);
    }

    // ──────────────────────────────────────────────────────────────
    //  7. EVENTS
    // ──────────────────────────────────────────────────────────────

    function test_Event_BorrowRequestCreated() public {
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        VaultsController.BorrowRequest memory req = _defaultRequest();

        vm.expectEmit(true, false, false, true);
        emit VaultsController.BorrowRequestCreated(borrower1, req);

        vm.prank(borrower1);
        controller.requestBorrow(req);
    }

    function test_Event_VaultCreated() public {
        _whitelistAndRequest(borrower1, _defaultRequest());

        // We can check indexed params; vault address is dynamic so we just check it emits
        vm.expectEmit(true, true, false, false);
        emit VaultsController.VaultCreated(
            0,
            borrower1,
            VaultsController.VaultInfo(borrower1, address(0), VAULT_STATE.DEPLOYED) // vault addr is unknown
        );

        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);
    }

    function test_Event_VaultStateChanged() public {
        _whitelistAndRequest(borrower1, _defaultRequest());
        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);

        VaultsController.VaultInfo memory info = controller.getVault(0);
        address vaultAddr = info.vault;
        Vault vault = Vault(vaultAddr);

        // Fund, borrow, and fully repay to trigger state change event
        token.mint(vaultAddr, 1000e18);
        vm.prank(borrower1);
        vault.borrow(borrower1);

        token.mint(borrower1, 200e18);
        uint256 startTime = block.timestamp;
        vm.startPrank(borrower1);
        token.approve(vaultAddr, type(uint256).max);

        // Repay first 11 months
        for (uint16 i = 0; i < 11; i++) {
            vm.warp(startTime + 2592000 * (i + 1) + 1);
            vault.repayEmi();
        }

        // Expect event on final payment
        vm.expectEmit(true, false, false, true);
        emit VaultsController.VaultStateChanged(0, VAULT_STATE.ACTIVE, VAULT_STATE.CLOSED);

        vm.warp(startTime + 2592000 * 12 + 1);
        vault.repayEmi();
        vm.stopPrank();
    }

    // ──────────────────────────────────────────────────────────────
    //  8. E2E: CONTROLLER → VAULT INTEGRATION
    // ──────────────────────────────────────────────────────────────

    function test_E2E_FullFlow_ThroughController() public {
        // 1. Whitelist
        vm.prank(admin);
        controller.setWhitelist(borrower1, true);

        // 2. Request
        vm.prank(borrower1);
        controller.requestBorrow(_defaultRequest());
        assertEq(controller.getVaultsLength(), 0, "No vaults before approval");

        // 3. Approve → vault deployed
        vm.prank(admin);
        controller.approveBorrow(borrower1, 0);
        assertEq(controller.getVaultsLength(), 1);

        VaultsController.VaultInfo memory info = controller.getVault(0);
        Vault vault = Vault(info.vault);
        assertEq(uint256(info.state), uint256(VAULT_STATE.DEPLOYED));

        // 4. Fund + borrow
        token.mint(info.vault, 1000e18);
        vm.prank(borrower1);
        vault.borrow(borrower1);
        assertEq(uint256(vault.vaultState()), uint256(VAULT_STATE.ACTIVE));

        // 5. Full repayment
        token.mint(borrower1, 200e18);
        uint256 startTime = block.timestamp;
        vm.startPrank(borrower1);
        token.approve(info.vault, type(uint256).max);
        for (uint16 i = 0; i < 12; i++) {
            vm.warp(startTime + 2592000 * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        // 6. Verify final state in both vault and controller
        assertEq(uint256(vault.vaultState()), uint256(VAULT_STATE.CLOSED));
        VaultsController.VaultInfo memory finalInfo = controller.getVault(0);
        assertEq(uint256(finalInfo.state), uint256(VAULT_STATE.CLOSED));
    }
}
