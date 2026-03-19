// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {VaultsController} from "../src/VaultsController.sol";
import {Vault} from "../src/Vault.sol";
import {VAULT_STATE} from "../src/types/VaultTypes.sol";

contract VaultTest is Test {
    Vault public vaultImpl;
    Vault public vault;
    MockERC20 public token;
    VaultsController public controller;

    address public admin = address(0x1);
    address public borrower = address(0x2);
    address public lp1 = address(0x3);
    address public lp2 = address(0x4);
    address public lp3 = address(0x5);
    address public vaultAddr;

    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");

    // Mirror the contract constant
    uint256 public constant ONE_MONTH = 2592000;
    uint8 public constant DAYS_BUFFER = 2;

    function setUp() public {
        vaultImpl = new Vault();
        token = new MockERC20("USDC", "USDC", 18);

        // Deploy controller
        VaultsController controllerImpl = new VaultsController();
        ERC1967Proxy controllerProxy = new ERC1967Proxy(
            address(controllerImpl),
            abi.encodeWithSelector(VaultsController.initialize.selector, admin, address(vaultImpl))
        );
        controller = VaultsController(address(controllerProxy));

        // Setup roles and whitelist
        vm.prank(admin);
        controller.grantRole(WHITELISTER_ROLE, admin);
        vm.prank(admin);
        controller.setWhitelist(borrower, true);

        // Borrower requests a loan: 1000 USDC, 1% monthly, 0.1% daily penalty, 12 months
        VaultsController.BorrowRequest memory request = VaultsController.BorrowRequest({
            token: token,
            principal: 1000e18,
            borrowRate: 0.01e27, // 1% per month in ray
            penaltyRate: 0.001e27, // 0.1% per day in ray
            tenure: 12
        });

        vm.prank(borrower);
        controller.requestBorrow(request);

        vm.prank(admin);
        controller.approveBorrow(borrower, 0);

        VaultsController.VaultInfo memory vaultInfo = controller.getVault(0);
        vaultAddr = vaultInfo.vault;
        vault = Vault(vaultAddr);

        // Fund vault via ERC4626 deposits: LP1=500, LP2=300, LP3=200
        token.mint(lp1, 500e18);
        token.mint(lp2, 300e18);
        token.mint(lp3, 200e18);

        vm.startPrank(lp1);
        token.approve(vaultAddr, 500e18);
        vault.deposit(500e18, lp1);
        vm.stopPrank();

        vm.startPrank(lp2);
        token.approve(vaultAddr, 300e18);
        vault.deposit(300e18, lp2);
        vm.stopPrank();

        vm.startPrank(lp3);
        token.approve(vaultAddr, 200e18);
        vault.deposit(200e18, lp3);
        vm.stopPrank();

        // Mint extra tokens to borrower for interest on repayments
        token.mint(borrower, 200e18);
    }

    // ──────────────────────────────────────────────────────────────
    //  1. ERC-4626 DEPOSIT & SHARE ISSUANCE
    // ──────────────────────────────────────────────────────────────

    function test_Deposit_IssuesSharesOneToOne_WhenVaultEmpty() public {
        // Shares are 1:1 with assets when vault has no prior deposits
        // LP1 deposited 500, LP2 deposited 300, LP3 deposited 200
        assertEq(vault.balanceOf(lp1), 500e18, "LP1 should have 500 shares");
        assertEq(vault.balanceOf(lp2), 300e18, "LP2 should have 300 shares");
        assertEq(vault.balanceOf(lp3), 200e18, "LP3 should have 200 shares");
        assertEq(vault.totalSupply(), 1000e18, "Total shares should be 1000");
    }

    function test_Deposit_MaxDepositRespectsRemainingPrincipal() public {
        // Vault is fully funded; maxDeposit should be 0
        assertEq(vault.maxDeposit(lp1), 0, "No more deposits allowed when fully funded");
    }

    function test_Deposit_BlockedAfterBorrow() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        assertEq(vault.maxDeposit(lp1), 0, "maxDeposit must be 0 in ACTIVE state");

        token.mint(lp1, 100e18);
        vm.startPrank(lp1);
        token.approve(vaultAddr, 100e18);
        vm.expectRevert("Vault: Invalid state");
        vault.deposit(100e18, lp1);
        vm.stopPrank();
    }

    function test_Mint_BlockedAfterBorrow() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        vm.prank(lp1);
        vm.expectRevert("Vault: Invalid state");
        vault.mint(100e18, lp1);
    }

    // ──────────────────────────────────────────────────────────────
    //  2. BORROW (LOAN DISBURSEMENT)
    // ──────────────────────────────────────────────────────────────

    function test_Borrow_TransitionsToActive() public {
        assertEq(uint256(vault.vaultState()), uint256(VAULT_STATE.DEPLOYED));

        vm.prank(borrower);
        vault.borrow(borrower);

        assertEq(uint256(vault.vaultState()), uint256(VAULT_STATE.ACTIVE));
        assertEq(vault.outstandingPrincipal(), 1000e18);
    }

    function test_Borrow_TransfersPrincipalToBorrower() public {
        uint256 balBefore = token.balanceOf(borrower);

        vm.prank(borrower);
        vault.borrow(borrower);

        assertEq(token.balanceOf(borrower) - balBefore, 1000e18);
        assertEq(token.balanceOf(vaultAddr), 0, "Vault should have 0 tokens after disbursement");
    }

    function test_Borrow_OnlyBorrowerCanCall() public {
        vm.prank(admin);
        vm.expectRevert("Vault: Unauthorized addr");
        vault.borrow(admin);
    }

    function test_Borrow_CannotBorrowTwice() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        vm.prank(borrower);
        vm.expectRevert("Vault: Invalid state");
        vault.borrow(borrower);
    }

    // ──────────────────────────────────────────────────────────────
    //  3. EMI CALCULATION & MATH
    // ──────────────────────────────────────────────────────────────

    function test_CalculateEmi_IsPositiveAndLessThanPrincipal() public view {
        uint256 emi = vault.calculateEmi();
        assertTrue(emi > 0, "EMI must be positive");
        assertTrue(emi < vault.principal(), "Single EMI must be less than principal");
    }

    function test_CalculateEmi_TotalPaymentsExceedPrincipal() public view {
        uint256 emi = vault.calculateEmi();
        uint256 totalPayments = emi * 12;
        // Total of all EMIs must exceed principal (the excess is interest)
        assertTrue(totalPayments > 1000e18, "Total EMI payments must exceed principal");
    }

    function test_CalculateEmi_MatchesExpectedAmortization() public view {
        // For P=1000, r=1% monthly, n=12:
        //   EMI = P * r * (1+r)^n / ((1+r)^n - 1)
        //       = 1000 * 0.01 * 1.01^12 / (1.01^12 - 1)
        //       ≈ 88.8488
        uint256 emi = vault.calculateEmi();
        // Allow 0.1% tolerance for ray-math rounding
        assertApproxEqRel(emi, 88.8488e18, 0.001e18); // 0.1% tolerance
    }

    function test_CalculateEmi_InterestPrincipalSplitFirstPayment() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 emi = vault.calculateEmi();
        // First month: interest = outstanding * rate = 1000 * 0.01 = 10
        // principalPortion = emi - 10 ≈ 78.85
        uint256 outstandingBefore = vault.outstandingPrincipal();

        vm.warp(block.timestamp + ONE_MONTH + 1);
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        uint256 interestPaid = vault.totalInterestPaid();
        uint256 principalPaid = vault.totalPrincipalPaid();

        // interest = 1000e18 * 0.01 = 10e18
        assertApproxEqRel(interestPaid, 10e18, 0.001e18);
        // principal = emi - interest
        assertApproxEqRel(principalPaid, emi - 10e18, 0.01e18);
        // outstanding reduced by principalPortion
        assertEq(vault.outstandingPrincipal(), outstandingBefore - principalPaid);
    }

    function test_Emi_InterestDecreasesPrincipalIncreasesOverTime() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        uint256 emi = vault.calculateEmi();

        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);

        uint256 prevInterest = type(uint256).max;
        uint256 prevPrincipal = 0;
        uint256 cumulativeInterest;
        uint256 cumulativePrincipal;

        for (uint16 i = 0; i < 12; i++) {
            uint256 interestBefore = vault.totalInterestPaid();
            uint256 principalBefore = vault.totalPrincipalPaid();

            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);
            vault.repayEmi();

            uint256 monthInterest = vault.totalInterestPaid() - interestBefore;
            uint256 monthPrincipal = vault.totalPrincipalPaid() - principalBefore;

            // Interest portion should decrease each month
            if (i > 0) {
                assertTrue(monthInterest < prevInterest, "Interest should decrease over time");
                assertTrue(monthPrincipal > prevPrincipal, "Principal portion should increase over time");
            }

            // Each payment's interest + principal = EMI
            assertApproxEqRel(monthInterest + monthPrincipal, emi, 0.001e18);

            prevInterest = monthInterest;
            prevPrincipal = monthPrincipal;
        }

        vm.stopPrank();
    }

    // ──────────────────────────────────────────────────────────────
    //  4. FULL REPAYMENT LIFECYCLE
    // ──────────────────────────────────────────────────────────────

    function test_FullRepaymentCycle_ClosesVault() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        uint256 emi = vault.calculateEmi();

        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);

        for (uint16 i = 0; i < 12; i++) {
            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        // Final state checks
        assertEq(uint256(vault.vaultState()), uint256(VAULT_STATE.CLOSED), "Vault should be CLOSED");
        assertEq(vault.outstandingPrincipal(), 0, "Outstanding principal should be 0");
        assertEq(vault.noOfPayments(), 12, "Should have 12 payments");

        // Total principal repaid ≈ original principal (small ray-math dust)
        assertApproxEqRel(vault.totalPrincipalPaid(), 1000e18, 0.01e18);

        // Total interest + principal ≈ 12 * emi
        uint256 totalPaid = vault.totalInterestPaid() + vault.totalPrincipalPaid();
        assertApproxEqRel(totalPaid, emi * 12, 0.001e18);

        // Total interest should be positive
        assertTrue(vault.totalInterestPaid() > 0, "Must have earned interest");
    }

    function test_RepayEmi_CannotPayBeforeDueDate() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        vm.prank(borrower);
        vm.expectRevert("Vault: Early Payment");
        vault.repayEmi();
    }

    function test_RepayEmi_RequiresActiveState() public {
        vm.prank(borrower);
        vm.expectRevert("Vault: Invalid state");
        vault.repayEmi();
    }

    // ──────────────────────────────────────────────────────────────
    //  5. PENALTY LOGIC
    // ──────────────────────────────────────────────────────────────

    function test_Penalty_NoPenaltyWithinBufferPeriod() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        // Pay at due date + 1 second (within 2-day buffer)
        vm.warp(startTime + ONE_MONTH + 1);

        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        assertEq(vault.totalPenaltyPaid(), 0, "No penalty within buffer");
    }

    function test_Penalty_NoPenaltyAtEdgeOfBuffer() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        // Pay at due date + exactly 2 days (still within buffer per <= check)
        vm.warp(startTime + ONE_MONTH + 2 days);

        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        assertEq(vault.totalPenaltyPaid(), 0, "No penalty at buffer edge");
    }

    function test_Penalty_AppliedAfterBufferPeriod() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        uint256 emi = vault.calculateEmi();

        // Pay 5 days after due date (3 days past the 2-day buffer)
        // daysLate = (timestamp - dueTimestamp) / 1 days = 5
        vm.warp(startTime + ONE_MONTH + 5 days);

        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        uint256 penalty = vault.totalPenaltyPaid();
        assertTrue(penalty > 0, "Penalty should be applied after buffer");

        // Penalty = emi * (1 + penaltyRate)^daysLate - emi
        // daysLate = 5, penaltyRate = 0.001 (0.1%)
        // penalty ≈ emi * ((1.001)^5 - 1) ≈ emi * 0.005 ≈ 0.44e18
        assertTrue(penalty < emi, "Penalty should be smaller than EMI for small delays");
    }

    function test_Penalty_IncreasesWithMoreDaysLate() public {
        // We'll test two separate vaults: one paid 5 days late, one 10 days late
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;

        // First payment: 5 days late
        vm.warp(startTime + ONE_MONTH + 5 days);
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        uint256 penalty1 = vault.totalPenaltyPaid();

        // Second payment: 10 days late
        vm.warp(startTime + ONE_MONTH * 2 + 10 days);
        vm.prank(borrower);
        vault.repayEmi();

        uint256 penalty2 = vault.totalPenaltyPaid() - penalty1;

        // More days late → higher penalty (even though outstanding is lower,
        // the exponential growth from more days should dominate for small differences)
        assertTrue(penalty2 > penalty1, "More days late should mean larger penalty");
    }

    // ──────────────────────────────────────────────────────────────
    //  6. VAULT ACCOUNTING (totalAssets & SHARE VALUE)
    // ──────────────────────────────────────────────────────────────

    function test_TotalAssets_BeforeBorrow() public view {
        // Before borrow: all tokens are in vault, outstanding = 0
        assertEq(vault.totalAssets(), 1000e18, "totalAssets = token balance before borrow");
    }

    function test_TotalAssets_AfterBorrow() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        // After borrow: tokens = 0, outstanding = 1000e18
        assertEq(token.balanceOf(vaultAddr), 0);
        assertEq(vault.outstandingPrincipal(), 1000e18);
        assertEq(vault.totalAssets(), 1000e18, "totalAssets should remain principal after borrow");
    }

    function test_TotalAssets_IncreasesWithInterestPayments() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 assetsBefore = vault.totalAssets(); // 1000e18

        vm.warp(block.timestamp + ONE_MONTH + 1);
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        uint256 assetsAfter = vault.totalAssets();
        uint256 interestEarned = vault.totalInterestPaid();

        // totalAssets should increase by exactly the interest portion
        // because: assetsAfter = tokenBalance + outstanding
        //        = emi + (1000 - principalPortion)
        //        = 1000 + interestPortion
        assertEq(assetsAfter - assetsBefore, interestEarned, "Asset increase should equal interest earned");
    }

    function test_ShareValue_AppreciatesAfterRepayment() public {
        // Before borrow: 1 share = 1 token (1:1)
        uint256 valueBefore = vault.convertToAssets(1e18);
        assertEq(valueBefore, 1e18, "Share value should be 1:1 initially");

        vm.prank(borrower);
        vault.borrow(borrower);

        // After first repayment
        vm.warp(block.timestamp + ONE_MONTH + 1);
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        uint256 valueAfter = vault.convertToAssets(1e18);
        assertTrue(valueAfter > valueBefore, "Share value must increase after interest is paid");
    }

    function test_ShareValue_AppreciatesFullyCycle() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);

        for (uint16 i = 0; i < 12; i++) {
            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        uint256 finalValue = vault.convertToAssets(1e18);
        uint256 totalInterest = vault.totalInterestPaid();

        // Share value should reflect total interest earned
        // finalValue ≈ (1000 + totalInterest) / 1000
        uint256 expectedValue = 1e18 + (totalInterest * 1e18) / 1000e18;
        assertApproxEqRel(finalValue, expectedValue, 0.001e18);

        // Sanity: share value should be > 1 but reasonable
        assertTrue(finalValue > 1e18, "Final share value must be > 1");
        assertTrue(finalValue < 1.1e18, "Final share value should be reasonable (< 10% yield for 1% monthly)");
    }

    // ──────────────────────────────────────────────────────────────
    //  7. PRO-RATA WITHDRAWALS
    // ──────────────────────────────────────────────────────────────

    function test_MaxWithdraw_ProRataOnAvailableLiquidity() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        // Right after borrow: 0 tokens in vault, so maxWithdraw = 0 for everyone
        assertEq(vault.maxWithdraw(lp1), 0, "No liquidity, no withdrawal");
        assertEq(vault.maxWithdraw(lp2), 0);
        assertEq(vault.maxWithdraw(lp3), 0);

        // First EMI repayment adds liquidity
        vm.warp(block.timestamp + ONE_MONTH + 1);
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        vault.repayEmi();
        vm.stopPrank();

        uint256 available = token.balanceOf(vaultAddr);
        assertTrue(available > 0, "Vault should have liquidity after repayment");

        // Pro-rata: LP1 has 50% of shares, LP2 has 30%, LP3 has 20%
        uint256 maxW1 = vault.maxWithdraw(lp1);
        uint256 maxW2 = vault.maxWithdraw(lp2);
        uint256 maxW3 = vault.maxWithdraw(lp3);

        // Ratios should be 5:3:2
        // Check LP1:LP2 ratio ≈ 5:3
        assertApproxEqRel(maxW1 * 3, maxW2 * 5, 0.01e18);
        // Check LP1:LP3 ratio ≈ 5:2
        assertApproxEqRel(maxW1 * 2, maxW3 * 5, 0.01e18);

        // Total of all maxWithdraws should not exceed available balance
        assertTrue(maxW1 + maxW2 + maxW3 <= available, "Pro-rata sum cannot exceed available");
    }

    function test_MaxWithdraw_FullLiquidityAfterAllRepayments() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        for (uint16 i = 0; i < 12; i++) {
            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        // Vault is closed, all funds are in the vault
        uint256 totalInVault = token.balanceOf(vaultAddr);
        assertEq(totalInVault, vault.totalAssets(), "All assets should be liquid now");

        // Each LP can withdraw their full share of assets
        uint256 maxW1 = vault.maxWithdraw(lp1);
        uint256 maxW2 = vault.maxWithdraw(lp2);
        uint256 maxW3 = vault.maxWithdraw(lp3);

        // LP1 owns 50% of shares → 50% of totalAssets
        assertApproxEqRel(maxW1, vault.totalAssets() / 2, 0.001e18);
        assertApproxEqRel(maxW2, vault.totalAssets() * 3 / 10, 0.001e18);
        assertApproxEqRel(maxW3, vault.totalAssets() / 5, 0.001e18);
    }

    function test_Withdraw_ProRataExample_FromAssignment() public {
        // Assignment example: Vault lent 100, 60 available
        // Investors: A=50%, B=40%, C=10%  → can redeem 30, 24, 6
        //
        // Our setup: principal=1000, LPs = 500, 300, 200 (50%, 30%, 20%)
        // After borrow and some repayments, verify proportional access.

        vm.prank(borrower);
        vault.borrow(borrower);

        // Make a few repayments to create partial liquidity
        uint256 startTime = block.timestamp;
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        for (uint16 i = 0; i < 3; i++) {
            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        uint256 available = token.balanceOf(vaultAddr);
        uint256 supply = vault.totalSupply();

        // Expected pro-rata for LP1 (500 / 1000 = 50%)
        uint256 proRataLp1 = available * vault.balanceOf(lp1) / supply;
        uint256 maxW1 = vault.maxWithdraw(lp1);

        // maxWithdraw should be min(userAssets, proRata)
        // Since capital is deployed, proRata < userAssets, so maxW ≈ proRata
        assertApproxEqRel(maxW1, proRataLp1, 0.01e18);

        // Actually withdraw and verify it works
        vm.prank(lp1);
        vault.withdraw(maxW1, lp1, lp1);
        assertEq(token.balanceOf(lp1), maxW1, "LP1 should receive withdrawn tokens");
    }

    // ──────────────────────────────────────────────────────────────
    //  8. REDEEM FLOW
    // ──────────────────────────────────────────────────────────────

    function test_Redeem_AfterFullRepayment() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        for (uint16 i = 0; i < 12; i++) {
            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        // LP1 redeems all redeemable shares
        // Note: maxRedeem can be balanceOf - 1 due to ERC4626 rounding
        // (convertToShares(convertToAssets(shares)) floors twice)
        uint256 redeemable = vault.maxRedeem(lp1);
        uint256 expectedAssets = vault.convertToAssets(redeemable);

        vm.prank(lp1);
        uint256 assetsReceived = vault.redeem(redeemable, lp1, lp1);

        assertEq(assetsReceived, expectedAssets, "Should receive full asset value");
        assertTrue(assetsReceived > 500e18, "Should receive more than deposited (interest earned)");
        // At most 1 wei of dust shares left from rounding
        assertTrue(vault.balanceOf(lp1) <= 1, "Shares should be burned (dust ok)");
    }

    function test_Redeem_AllLPsGetProfitProportionally() public {
        vm.prank(borrower);
        vault.borrow(borrower);

        uint256 startTime = block.timestamp;
        vm.startPrank(borrower);
        token.approve(vaultAddr, type(uint256).max);
        for (uint16 i = 0; i < 12; i++) {
            vm.warp(startTime + ONE_MONTH * (i + 1) + 1);
            vault.repayEmi();
        }
        vm.stopPrank();

        // All LPs redeem (use maxRedeem to avoid ERC4626 rounding revert)
        // Cache maxRedeem BEFORE vm.prank so the prank applies to redeem()
        uint256 redeemable1 = vault.maxRedeem(lp1);
        vm.prank(lp1);
        uint256 assets1 = vault.redeem(redeemable1, lp1, lp1);

        uint256 redeemable2 = vault.maxRedeem(lp2);
        vm.prank(lp2);
        uint256 assets2 = vault.redeem(redeemable2, lp2, lp2);

        uint256 redeemable3 = vault.maxRedeem(lp3);
        vm.prank(lp3);
        uint256 assets3 = vault.redeem(redeemable3, lp3, lp3);

        // Everyone should profit
        assertTrue(assets1 > 500e18, "LP1 should profit");
        assertTrue(assets2 > 300e18, "LP2 should profit");
        assertTrue(assets3 > 200e18, "LP3 should profit");

        // Profit ratio should match share ratio (5:3:2)
        uint256 profit1 = assets1 - 500e18;
        uint256 profit2 = assets2 - 300e18;
        uint256 profit3 = assets3 - 200e18;

        assertApproxEqRel(profit1 * 3, profit2 * 5, 0.01e18);
        assertApproxEqRel(profit1 * 2, profit3 * 5, 0.01e18);

        // Total redeemed ≈ principal + total interest
        uint256 totalRedeemed = assets1 + assets2 + assets3;
        assertApproxEqRel(totalRedeemed, 1000e18 + vault.totalInterestPaid(), 0.001e18);
    }
}
