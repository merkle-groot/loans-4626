## Lending Vault Assignment (ERC-4626)

An ERC-4626 compliant lending vault system that allows users to deposit ERC-20 tokens and earn yield from loan repayments. The system follows a **one vault = one borrower = one loan** design with admin-controlled loan approval and EMI-based amortized repayments.

### Steps to Run the Code

#### Prerequisites

```bash
# Install Foundry
foundryup

# Install dependencies
forge install
```

#### Compile Contracts

```bash
forge build
```

#### Run Tests

```bash
forge test
```

#### Run End-to-End Demo Script

```bash
forge script script/Vault.s.sol -vvvv
```

The demo script demonstrates:
1. Token and infrastructure deployment
2. Borrower whitelisting and loan request creation
3. Admin loan approval and vault deployment
4. LP deposits and share issuance
5. Loan disbursement to borrower
6. Monthly EMI repayments with principal/interest breakdown
7. Final redemption showing LP profits

---

## Architecture Overview

The system consists of two main contracts:

| Contract | Description |
|----------|-------------|
| **VaultsController** | Registry and factory for ERC-4626 vaults. Handles borrower whitelisting, loan requests, and vault deployment. |
| **Vault** | ERC-4626 vault implementation managing a single loan with amortized repayments. |

---

## Contract Details

### VaultsController

**Purpose**: Acts as entrypoint to the Lending Vault system

- UUPS upgradeable proxy pattern
- Role-based access control (RBAC)
- Maintains registry of all deployed vaults

**Roles**:
| Role | Permission |
|------|------------|
| `UPGRADER_ROLE` | Permission to upgrade contracts |
| `WHITELISTER_ROLE` | Permission to whitelist borrowers |
| `APPROVER_ROLE` | Permission to approve loan requests |

**Loan Request Parameters** (provided by borrower):
- `token`: The ERC-20 token to borrow
- `principal`: Loan amount
- `borrowRate`: Monthly interest rate (in Ray, 1e27 precision)
- `penaltyRate`: Daily penalty rate for missed EMI payments
- `tenure`: Loan duration in months (equals number of EMI payments)

---

### Vault

**Purpose**: ERC-4626 vault implementation managing a single loan

- Extends ERC4626Upgradeable for standard tokenized vault behavior
- Manages exactly one active loan per vault
- Tracks loan state (DEPLOYED → ACTIVE → CLOSED)
- Implements amortized EMI calculation
- Handles pro-rata withdrawals based on available liquidity

**Vault States**:
| State | Description |
|-------|-------------|
| `DEPLOYED` | Vault created, accepting deposits |
| `ACTIVE` | Loan disbursed, repayments in progress |
| `CLOSED` | Loan fully repaid |

---

## Key Design Decisions and Reasoning

### Vault Controller as Factory Pattern
**Decision**: A separate controller contract manages vault deployment and borrower whitelisting.

**Reasoning**:
- Centralized registry for all vaults
- Consistent loan request/approval workflow
- Upgrading vault implementation is simpler across all vaults
- Keeps borrower management separate from vault logic

### UUPS Upgradeable Pattern
**Decision**: Both contracts use UUPS (Universal Upgradeable Proxy Standard) proxy pattern.

**Reasoning**:
- Future upgrades can be pushed without redeploying contracts
- More gas-efficient than transparent proxies

### Role-Based Access Control (RBAC)
**Decision**: Uses OpenZeppelin's AccessControl with distinct roles for different operations.

**Reasoning**:
- Permission management is flexible
- Delegating specific capabilities like whitelisting vs approval is straightforward
- Multisig wallets (e.g., Gnosis Safe) can hold roles for decentralization

### Ray Math for Precision (1e27)
**Decision**: Uses Aave's WadRayMath library with 27 decimal precision for interest calculations.

**Reasoning**:
- Financial calculations need high precision to avoid errors
- This is the standard approach in DeFi lending (Aave, Compound both use it)
- Rounding errors are minimized, which is critical for interest calculations
- EMI amortization works accurately with Ray math

### 2-Day Grace Period for Penalties
**Decision**: Penalty applies only after a 2-day buffer beyond the due date.

**Reasoning**:
- Small delays due to network congestion won't trigger penalties
- More user-friendly for borrowers
- Reduces disputes over penalty charges

### State Machine Architecture
**Decision**: Vault lifecycle is managed through explicit state transitions (`DEPLOYED` → `ACTIVE` → `CLOSED`).

**Reasoning**:
- Clear, enforceable lifecycle for vault operations
- Invalid state transitions are blocked (like trying to deposit after the loan is disbursed)
- Each state defines exactly what actions are allowed:
  - `DEPLOYED`: Only deposits/mints allowed
  - `ACTIVE`: Only EMI repayments, no new deposits
  - `CLOSED`: Loan is fully paid out, no more EMI payments
- State changes emit events so off-chain systems can track vault status
- Guards against reentrancy and double-spending

### Penalty Calculation Design
**Decision**: Penalty is calculated using compound interest applied over the number of days late.

**Reasoning**:
- Scales fairly with delay length—the later the payment, the higher the penalty
- Uses `multiplier = (1 + penaltyRate)^daysLate` formula
- Encourages on-time repayment while not being overly harsh on minor delays
- The compound structure creates a stronger deterrent for extended delays
- Borrowers can model and predict the penalty in advance

### Deposit Cap at Principal Amount
**Decision**: Deposits are limited to the principal amount requested by the borrower.

**Reasoning**:
- The vault ends up with exactly the amount needed for the loan
- Keeps excess capital from sitting idle
- Investors have a clear capital requirement
- Fits the "one loan per vault" design nicely
- Avoids confusion over which funds are deployed vs what's available for withdrawal

### OpenZeppelin for Safe Code Patterns
**Decision**: Heavily relies on OpenZeppelin contracts (ERC4626Upgradeable, AccessControlUpgradeable, UUPSUpgradeable, SafeERC20).

**Reasoning**:
- Battle-tested code that's been through comprehensive security audits
- SafeERC20 handles token transfers safely and protects against reentrancy
- AccessControl gives secure role management out of the box
- Cuts down on development time and reduces the chance of introducing vulnerabilities

### Open Repayment Access
**Decision**: Anyone can repay EMI on behalf of the borrower; no restriction limiting repayments to only the borrower.

**Reasoning**:
- Allows third parties (like a guarantor or related party) to step in if the borrower can't pay
- Reduces the risk of loan default by lowering the barrier to repayment
- Common pattern in DeFi lending (e.g., Aave allows anyone to repay on behalf)

---

## Tools and Libraries Used

| Library/Tool | Purpose |
|--------------|---------|
| **Foundry** | Testing, deployment, and scripting framework |
| **OpenZeppelin Contracts Upgradeable** | ERC-4626, AccessControl, UUPS, ERC20 utilities |
| **Aave WadRayMath** | High-precision arithmetic for financial calculations |
| **OpenZeppelin SafeERC20** | Safe token transfers |

---

## EMI Calculation

The system uses the standard amortized loan formula to calculate equal monthly installments (EMI):

```
EMI = P × r × (1 + r)^n / [(1 + r)^n - 1]
```

Where:
- `P` = Principal
- `r` = Monthly interest rate (in Ray)
- `n` = Tenure (number of months)

Each EMI payment is split between interest and principal:
- Interest portion = Outstanding Principal × Monthly Rate
- Principal portion = EMI - Interest portion
- Outstanding Principal = Previous Outstanding - Principal portion

---

## Assumptions and Limitations

| Assumption | Description |
|------------|-------------|
| **Single Token per Vault** | Each vault accepts deposits in only one ERC-20 token |
| **No Liquidation Mechanism** | Current implementation does not handle collateral liquidation |
| **No Early Repayment** | Borrowers cannot pay off loans early without EMI schedule modification |
| **Fixed Monthly Payments** | Does not support flexible or irregular repayment schedules |
| **No Interest Accrual During Repayment** | Interest calculated only at EMI payment time |
| **Open Repayment Access** | Anyone can repay EMI on behalf of the borrower; there are no restrictions limiting repayments to the borrower themselves |
| **Oracle Agnostic** | No reliance on external price oracles (single-token vaults) |
| **Admin Trust Model** | Assumes admin/APPROVER_ROLE is honest (can integrate multisig for decentralization) |
| **Block Timestamp Assumptions** | Relies on `block.timestamp` for payment due dates |
| **No Fee Mechanism** | Protocol fees not implemented (could be added as future extension) |
