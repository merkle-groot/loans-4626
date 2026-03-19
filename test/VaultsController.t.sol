// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {VaultsController} from "../src/VaultsController.sol";
import {Vault} from "../src/Vault.sol";

contract VaultsControllerTest is Test {
    VaultsController public controllerImpl;
    Vault public vaultImpl;
    ERC1967Proxy public controllerProxy;
    VaultsController public controller;

    address public admin = address(0x1);
    address public whitelister = address(0x2);
    address public approver = address(0x3);
    address public borrower = address(0x4);
    address public lp = address(0x5);

    MockERC20 public token;

    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 public constant APPROVER_ROLE = keccak256("APPROVER_ROLE");
    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");

    function setUp() public {
        controllerImpl = new VaultsController();
        vaultImpl = new Vault();
        token = new MockERC20("USDC", "USDC", 18);

        controllerProxy = new ERC1967Proxy(
            address(controllerImpl),
            abi.encodeWithSelector(VaultsController.initialize.selector, admin, address(vaultImpl))
        );

        controller = VaultsController(address(controllerProxy));

        token.mint(lp, type(uint256).max);
    }

    // ======== Setup Tests ========

    function test_InitialState_AdminHasRoles() public view {
        assertTrue(controller.hasRole(DEFAULT_ADMIN_ROLE, admin));
        assertTrue(controller.hasRole(APPROVER_ROLE, admin));
        assertTrue(controller.hasRole(WHITELISTER_ROLE, admin));
    }

    // ======== Borrow Request Tests ========

    function test_RequestBorrow_WhitelistedUser() public {
        vm.prank(admin);
        controller.grantRole(WHITELISTER_ROLE, admin);
        vm.prank(admin);
        controller.setWhitelist(borrower, true);

        VaultsController.BorrowRequest memory request = VaultsController.BorrowRequest({
            token: token,
            principal: 1000e18,
            borrowRate: 0.01e27,
            penaltyRate: 0.001e27,
            tenure: 12
        });

        vm.prank(borrower);
        controller.requestBorrow(request);
    }

    function test_RequestBorrow_NonWhitelistedReverts() public {
        VaultsController.BorrowRequest memory request = VaultsController.BorrowRequest({
            token: token,
            principal: 1000e18,
            borrowRate: 0.01e27,
            penaltyRate: 0.001e27,
            tenure: 12
        });

        vm.prank(borrower);
        vm.expectRevert("VC: Unauthorized");
        controller.requestBorrow(request);
    }

    // ======== Borrow Approval Tests ========

    function test_ApproveBorrow_DeploysVault() public {
        vm.prank(admin);
        controller.grantRole(WHITELISTER_ROLE, admin);
        vm.prank(admin);
        controller.grantRole(APPROVER_ROLE, approver);
        vm.prank(admin);
        controller.setWhitelist(borrower, true);

        VaultsController.BorrowRequest memory request = VaultsController.BorrowRequest({
            token: token,
            principal: 1000e18,
            borrowRate: 0.01e27,
            penaltyRate: 0.001e27,
            tenure: 12
        });

        vm.prank(borrower);
        controller.requestBorrow(request);

        uint256 vaultIndex = 0;

        vm.prank(approver);
        controller.approveBorrow(borrower, vaultIndex);

        // Check vault was created
        VaultsController.VaultInfo memory vaultInfo = controller.getVault(vaultIndex);
        assertEq(vaultInfo.borrower, borrower);
        assertTrue(vaultInfo.vault != address(0));
    }

    function test_ApproveBorrow_OnlyApprover() public {
        vm.prank(borrower);
        vm.expectRevert();
        controller.approveBorrow(borrower, 0);
    }

    function test_DeployedVault_IsInitializedCorrectly() public {
        vm.prank(admin);
        controller.grantRole(WHITELISTER_ROLE, admin);
        vm.prank(admin);
        controller.grantRole(APPROVER_ROLE, admin);
        vm.prank(admin);
        controller.setWhitelist(borrower, true);

        VaultsController.BorrowRequest memory request = VaultsController.BorrowRequest({
            token: token,
            principal: 1000e18,
            borrowRate: 0.01e27,
            penaltyRate: 0.001e27,
            tenure: 12
        });

        vm.prank(borrower);
        controller.requestBorrow(request);

        vm.prank(admin);
        controller.approveBorrow(borrower, 0);

        VaultsController.VaultInfo memory vaultInfo = controller.getVault(0);
        Vault vault = Vault(vaultInfo.vault);

        // Check vault initialization
        assertEq(uint256(vault.vaultState()), uint256(0)); // VAULT_STATE.DEPLOYED
        assertEq(vault.vaultsIndex(), 0);
        assertEq(vault.borrower(), borrower);
        assertEq(vault.principal(), 1000e18);
        assertEq(vault.borrowRate(), 0.01e27);
        assertEq(vault.penaltyRate(), 0.001e27);
        assertEq(vault.tenure(), 12);
    }
}
