// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";
import {VaultsController} from "../src/VaultsController.sol";
import {Vault} from "../src/Vault.sol";
import {VAULT_STATE} from "../src/types/VaultTypes.sol";

/// @title Demo — Full Lending Vault Lifecycle
/// @notice Run with: forge script script/Demo.s.sol -vvvv
contract Demo is Script {
    // Actors
    address admin;
    address borrower;
    address lp1;
    address lp2;
    address lp3;

    // Contracts
    MockERC20 token;
    VaultsController controller;
    Vault vault;
    address vaultAddr;

    // Constants (mirror Vault.sol)
    uint256 constant ONE_MONTH = 2592000;
    bytes32 constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");

    function run() external {
        // ─── Setup Actors (deterministic keys for local anvil) ───
        admin = vm.addr(1);
        borrower = vm.addr(2);
        lp1 = vm.addr(3);
        lp2 = vm.addr(4);
        lp3 = vm.addr(5);

        _logHeader("SETUP");
        console.log("Admin   :", admin);
        console.log("Borrower:", borrower);
        console.log("LP1     :", lp1);
        console.log("LP2     :", lp2);
        console.log("LP3     :", lp3);

        // ─── Deploy infrastructure ───
        vm.startBroadcast(admin);

        token = new MockERC20("USD Coin", "USDC", 18);
        console.log("Token deployed:", address(token));

        Vault vaultImpl = new Vault();
        VaultsController controllerImpl = new VaultsController();
        ERC1967Proxy controllerProxy = new ERC1967Proxy(
            address(controllerImpl),
            abi.encodeWithSelector(VaultsController.initialize.selector, admin, address(vaultImpl))
        );
        controller = VaultsController(address(controllerProxy));
        console.log("Controller deployed:", address(controller));

        // Admin grants itself whitelister role
        controller.grantRole(WHITELISTER_ROLE, admin);

        vm.stopBroadcast();

        // ════════════════════════════════════════════════════════════
        //  STEP 1 — Whitelist borrower & create loan request
        // ════════════════════════════════════════════════════════════
        _logHeader("STEP 1: WHITELIST BORROWER & CREATE LOAN");

        vm.broadcast(admin);
        controller.setWhitelist(borrower, true);
        console.log("Borrower whitelisted");

        VaultsController.BorrowRequest memory req = VaultsController.BorrowRequest({
            token: token,
            principal: 1000e18, // 1,000 USDC
            borrowRate: 0.01e27, // 1% per month (ray)
            penaltyRate: 0.001e27, // 0.1% per day (ray)
            tenure: 12 // 12 monthly payments
        });

        vm.broadcast(borrower);
        controller.requestBorrow(req);
        console.log("Loan requested:");
        console.log("  Principal  : 1,000 USDC");
        console.log("  Rate       : 1% / month");
        console.log("  Penalty    : 0.1% / day (after 2-day grace)");
        console.log("  Tenure     : 12 months");

        // ════════════════════════════════════════════════════════════
        //  STEP 2 — Admin approves loan
        // ════════════════════════════════════════════════════════════
        _logHeader("STEP 2: ADMIN APPROVES LOAN");

        vm.broadcast(admin);
        controller.approveBorrow(borrower, 0);

        VaultsController.VaultInfo memory info = controller.getVault(0);
        vaultAddr = info.vault;
        vault = Vault(vaultAddr);
        console.log("Vault deployed at:", vaultAddr);
        console.log("Vault state      : DEPLOYED");

        // ════════════════════════════════════════════════════════════
        //  STEP 3 — LPs deposit tokens & receive shares
        // ════════════════════════════════════════════════════════════
        _logHeader("STEP 3: DEPOSIT TOKENS & ISSUE SHARES");

        // Mint USDC to LPs
        vm.startBroadcast(admin);
        token.mint(lp1, 500e18);
        token.mint(lp2, 300e18);
        token.mint(lp3, 200e18);
        vm.stopBroadcast();

        // LP1 deposits 500
        vm.startBroadcast(lp1);
        token.approve(vaultAddr, 500e18);
        vault.deposit(500e18, lp1);
        vm.stopBroadcast();

        // LP2 deposits 300
        vm.startBroadcast(lp2);
        token.approve(vaultAddr, 300e18);
        vault.deposit(300e18, lp2);
        vm.stopBroadcast();

        // LP3 deposits 200
        vm.startBroadcast(lp3);
        token.approve(vaultAddr, 200e18);
        vault.deposit(200e18, lp3);
        vm.stopBroadcast();

        console.log("Deposits complete:");
        _logShares("  LP1", lp1);
        _logShares("  LP2", lp2);
        _logShares("  LP3", lp3);
        console.log("  Total supply :", _fmtE18(vault.totalSupply()));
        console.log("  Total assets :", _fmtE18(vault.totalAssets()));
        console.log("  Share value  :", _fmtE18(vault.convertToAssets(1e18)));

        // ════════════════════════════════════════════════════════════
        //  STEP 4 — Disburse loan to borrower
        // ════════════════════════════════════════════════════════════
        _logHeader("STEP 4: DISBURSE LOAN");

        vm.broadcast(borrower);
        vault.borrow(borrower);

        console.log("Loan disbursed to borrower");
        console.log("  Borrower balance :", _fmtE18(token.balanceOf(borrower)));
        console.log("  Vault balance    :", _fmtE18(token.balanceOf(vaultAddr)));
        console.log("  Outstanding      :", _fmtE18(vault.outstandingPrincipal()));
        console.log("  Total assets     :", _fmtE18(vault.totalAssets()));
        console.log("  Vault state      : ACTIVE");

        uint256 emi = vault.calculateEmi();
        console.log("  Monthly EMI      :", _fmtE18(emi));

        // ════════════════════════════════════════════════════════════
        //  STEP 5 — Monthly repayments (12 months)
        // ════════════════════════════════════════════════════════════
        _logHeader("STEP 5: MONTHLY REPAYMENTS");

        // Give borrower extra tokens to cover interest payments
        vm.broadcast(admin);
        token.mint(borrower, 200e18);

        vm.startBroadcast(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vm.stopBroadcast();

        uint256 startTime = block.timestamp;

        for (uint16 i = 0; i < 12; i++) {
            uint256 interestBefore = vault.totalInterestPaid();
            uint256 principalBefore = vault.totalPrincipalPaid();

            // Warp to just after due date
            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);

            vm.broadcast(borrower);
            vault.repayEmi();

            uint256 monthInterest = vault.totalInterestPaid() - interestBefore;
            uint256 monthPrincipal = vault.totalPrincipalPaid() - principalBefore;

            console.log("");
            console.log(string.concat("  --- Month ", vm.toString(i + 1), " ---"));
            console.log("    Interest portion  :", _fmtE18(monthInterest));
            console.log("    Principal portion  :", _fmtE18(monthPrincipal));
            console.log("    Outstanding after :", _fmtE18(vault.outstandingPrincipal()));
            console.log("    Vault balance     :", _fmtE18(token.balanceOf(vaultAddr)));
            console.log("    Total assets      :", _fmtE18(vault.totalAssets()));
            console.log("    Share value (1e18):", _fmtE18(vault.convertToAssets(1e18)));
        }

        // ════════════════════════════════════════════════════════════
        //  STEP 6 — Final summary & LP redemption
        // ════════════════════════════════════════════════════════════
        _logHeader("STEP 6: FINAL SUMMARY");

        console.log("Vault state        : CLOSED");
        console.log("Total interest paid:", _fmtE18(vault.totalInterestPaid()));
        console.log("Total principal paid:", _fmtE18(vault.totalPrincipalPaid()));
        console.log("Total penalty paid :", _fmtE18(vault.totalPenaltyPaid()));
        console.log("Outstanding        :", _fmtE18(vault.outstandingPrincipal()));
        console.log("Total assets       :", _fmtE18(vault.totalAssets()));
        console.log("Final share value  :", _fmtE18(vault.convertToAssets(1e18)));

        _logHeader("LP REDEMPTIONS");

        // LP1 redeems (use maxRedeem to handle ERC4626 rounding)
        uint256 shares1 = vault.maxRedeem(lp1);
        vm.broadcast(lp1);
        uint256 assets1 = vault.redeem(shares1, lp1, lp1);
        console.log("LP1: deposited 500, redeemed", _fmtE18(assets1), "  profit:", _fmtE18(assets1 - 500e18));

        // LP2 redeems
        uint256 shares2 = vault.maxRedeem(lp2);
        vm.broadcast(lp2);
        uint256 assets2 = vault.redeem(shares2, lp2, lp2);
        console.log("LP2: deposited 300, redeemed", _fmtE18(assets2), "  profit:", _fmtE18(assets2 - 300e18));

        // LP3 redeems
        uint256 shares3 = vault.maxRedeem(lp3);
        vm.broadcast(lp3);
        uint256 assets3 = vault.redeem(shares3, lp3, lp3);
        console.log("LP3: deposited 200, redeemed", _fmtE18(assets3), "  profit:", _fmtE18(assets3 - 200e18));

        console.log("");
        console.log("Total redeemed     :", _fmtE18(assets1 + assets2 + assets3));
        console.log("Vault balance after:", _fmtE18(token.balanceOf(vaultAddr)));
    }

    // ─── Helpers ─────────────────────────────────────────────────

    function _logHeader(string memory title) internal pure {
        console.log("");
        console.log("================================================================");
        console.log(string.concat("  ", title));
        console.log("================================================================");
    }

    function _logShares(string memory label, address who) internal view {
        console.log(string.concat(label, " shares:"), _fmtE18(vault.balanceOf(who)));
    }

    /// @dev Formats a uint256 with 18 decimals into a human-readable string.
    ///      e.g. 88848800000000000000 → "88.848800000000000000"
    function _fmtE18(uint256 value) internal pure returns (string memory) {
        uint256 whole = value / 1e18;
        uint256 frac = value % 1e18;

        // Pad fractional part to 18 digits
        string memory fracStr = vm.toString(frac);
        bytes memory padded = new bytes(18);
        bytes memory fracBytes = bytes(fracStr);
        uint256 padLen = 18 - fracBytes.length;
        for (uint256 i = 0; i < 18; i++) {
            if (i < padLen) {
                padded[i] = "0";
            } else {
                padded[i] = fracBytes[i - padLen];
            }
        }

        return string.concat(vm.toString(whole), ".", string(padded));
    }
}
