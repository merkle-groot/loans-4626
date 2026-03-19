// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {WadRayMath} from "./utils/WadRayMath.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IVaultController} from "./interfaces/IVaultController.sol";
import {VAULT_STATE} from "./types/VaultTypes.sol";

contract Vault is Initializable, UUPSUpgradeable, AccessControlUpgradeable, ERC4626Upgradeable {
    using WadRayMath for uint256;
    using Math for uint256;

    /// Constants
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    //  60 * 60 * 24 * 30
    uint256 public constant ONE_MONTH = 2592000;
    uint8 public constant DAYS_BUFFER = 2;

    /// Storage
    IVaultController vaultsController;
    uint256 public vaultsIndex;
    address public borrower;
    uint256 public principal;
    uint256 public borrowRate;
    uint256 public penaltyRate;
    uint256 startTimestamp;
    uint256 public outstandingPrincipal;
    uint256 public totalInterestPaid;
    uint256 public totalPrincipalPaid;
    uint256 public totalPenaltyPaid;
    uint16 public tenure;
    uint16 public noOfPayments;
    VAULT_STATE public vaultState;

    /// Events
    event Borrowed(address borrower, uint256 startTimestamp, uint256 principal);
    event StateChanged(VAULT_STATE previousState, VAULT_STATE newState);
    event EmiRepaid(
        address indexed repayer,
        uint256 indexed timestamp,
        uint256 indexed emiPaid,
        uint256 penaltyPaid,
        uint256 interestPortion,
        uint256 principalPortion
    );

    /// Constructor
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// Initializers
    /// @notice Initializes the vault with borrower and loan parameters
    /// @param admin The admin address
    /// @param _vaultsIndex The vault index in controller
    /// @param _vaultsController The vault controller address
    /// @param _borrower The borrower address
    /// @param _token The loan token address
    /// @param _principal The loan principal amount
    /// @param _borrowRate The borrow rate
    /// @param _penaltyRate The penalty rate
    /// @param _tenure The loan tenure in months
    function initialize(
        address admin,
        uint256 _vaultsIndex,
        address _vaultsController,
        address _borrower,
        address _token,
        uint256 _principal,
        uint256 _borrowRate,
        uint256 _penaltyRate,
        uint16 _tenure
    ) public initializer {
        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);

        vaultsController = IVaultController(_vaultsController);
        borrower = _borrower;
        principal = _principal;
        borrowRate = _borrowRate;
        penaltyRate = _penaltyRate;
        tenure = _tenure;
        vaultState = VAULT_STATE.DEPLOYED;
        vaultsIndex = _vaultsIndex;

        __ERC20_init(
            string.concat("Vault Share #", Strings.toString(_vaultsIndex)),
            string.concat("vSHARE-", Strings.toString(_vaultsIndex))
        );
        __ERC4626_init(IERC20(_token));
    }

    /// External fns
    /// @notice Borrows principal to the specified address
    /// @param to The recipient address
    function borrow(address to) external {
        require(msg.sender == borrower, "Vault: Unauthorized addr");
        require(vaultState == VAULT_STATE.DEPLOYED, "Vault: Invalid state");
        require(IERC20(asset()).balanceOf(address(this)) == principal, "Vault: Insufficient amount");

        startTimestamp = block.timestamp;
        SafeERC20.safeTransfer(IERC20(asset()), to, principal);
        vaultState = VAULT_STATE.ACTIVE;

        outstandingPrincipal = principal;
        emit StateChanged(VAULT_STATE.DEPLOYED, VAULT_STATE.ACTIVE);
        emit Borrowed(borrower, block.timestamp, principal);
    }

    /// @notice Repays the next EMI payment
    function repayEmi() external {
        require(vaultState == VAULT_STATE.ACTIVE, "Vault: Invalid state");
        require(block.timestamp >= nextEmiPayment(), "Vault: Early Payment");

        uint256 emi = calculateEmi();

        uint256 interestPortion = outstandingPrincipal.rayMul(borrowRate);
        uint256 principalPortion = emi - interestPortion;

        outstandingPrincipal -= principalPortion;
        totalInterestPaid += interestPortion;
        totalPrincipalPaid += principalPortion;

        uint256 penaltyAmount = 0;
        (bool isPenalty, uint256 daysSince) = _isPenaltyApplicable();
        if (isPenalty) {
            uint256 multiplier = WadRayMath.rayPow(WadRayMath.ray() + penaltyRate, daysSince);
            penaltyAmount = emi.rayMul(multiplier) - emi;
            totalPenaltyPaid += penaltyAmount;
        }

        SafeERC20.safeTransferFrom(IERC20(asset()), msg.sender, address(this), emi + penaltyAmount);

        noOfPayments++;
        if (noOfPayments == tenure) {
            // dust amounts
            outstandingPrincipal = 0;
            vaultState = VAULT_STATE.CLOSED;

            vaultsController.updateVaultState(vaultsIndex, VAULT_STATE.ACTIVE, VAULT_STATE.CLOSED);
            emit StateChanged(VAULT_STATE.ACTIVE, VAULT_STATE.CLOSED);
        }

        emit EmiRepaid(msg.sender, block.timestamp, emi, penaltyAmount, interestPortion, principalPortion);
    }

    /// @notice Mints shares for the receiver
    /// @param shares The number of shares to mint
    /// @param receiver The receiver address
    /// @return The amount of assets deposited
    function mint(uint256 shares, address receiver) public override returns (uint256) {
        require(vaultState == VAULT_STATE.DEPLOYED, "Vault: Invalid state");

        return super.mint(shares, receiver);
    }

    /// @notice Deposits assets for shares
    /// @param assets The amount of assets to deposit
    /// @param receiver The receiver address
    /// @return The number of shares minted
    function deposit(uint256 assets, address receiver) public override returns (uint256) {
        require(vaultState == VAULT_STATE.DEPLOYED, "Vault: Invalid state");

        return super.deposit(assets, receiver);
    }

    /// @notice Returns the maximum deposit amount
    /// @return The maximum depositable assets
    function maxDeposit(address) public view override returns (uint256) {
        return _depositMax();
    }

    /// @notice Returns the maximum mintable shares
    /// @return The maximum mintable shares
    function maxMint(address) public view override returns (uint256) {
        return _depositMax();
    }

    /// @notice Returns the maximum withdrawable assets
    /// @param owner The share owner address
    /// @return The maximum withdrawable assets
    function maxWithdraw(address owner) public view override returns (uint256) {
        // What the user's shares are worth in assets
        uint256 userAssets = convertToAssets(balanceOf(owner));

        // What's actually available in the vault
        uint256 available = IERC20(asset()).balanceOf(address(this));

        // Pro-rata share of available liquidity
        uint256 proRata = available * balanceOf(owner) / totalSupply();

        // Can't withdraw more than either limit
        return Math.min(userAssets, proRata);
    }

    /// @notice Returns the maximum redeemable shares
    /// @param owner The share owner address
    /// @return The maximum redeemable shares
    function maxRedeem(address owner) public view override returns (uint256) {
        return convertToShares(maxWithdraw(owner));
    }

    /// @notice Returns total assets including outstanding principal
    /// @return The total assets
    function totalAssets() public view override returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) + outstandingPrincipal;
    }

    /// @notice Calculates the EMI amount
    /// @return emi The EMI amount
    function calculateEmi() public view returns (uint256 emi) {
        uint256 compoundedRate = WadRayMath.rayPow(WadRayMath.ray() + borrowRate, tenure);

        uint256 numerator = compoundedRate.rayMul(borrowRate);
        uint256 denominator = compoundedRate - WadRayMath.ray();

        uint256 multiplier = numerator.rayDiv(denominator);

        emi = principal.rayMul(multiplier);
    }

    /// @notice Returns the next EMI payment timestamp
    /// @return timestamp The payment timestamp
    function nextEmiPayment() public view returns (uint256 timestamp) {
        return startTimestamp + (ONE_MONTH * (noOfPayments + 1));
    }

    /// Internal fns
    /// @notice Checks if penalty is applicable
    /// @return isPenalty Whether penalty is applicable
    /// @return daysLate Number of days late
    function _isPenaltyApplicable() internal view returns (bool, uint256) {
        uint256 dueTimestamp = startTimestamp + (ONE_MONTH * (noOfPayments + 1));
        if (block.timestamp <= dueTimestamp + (DAYS_BUFFER * 1 days)) {
            return (false, 0);
        }
        uint256 daysLate = (block.timestamp - dueTimestamp) / 1 days;
        return (true, daysLate);
    }

    /// @notice Authorizes contract upgrade
    /// @param newImplementation The new implementation address
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}

    /// @notice Returns the maximum depositable assets
    /// @return The maximum depositable assets
    function _depositMax() internal view returns (uint256) {
        if (vaultState != VAULT_STATE.DEPLOYED) return 0;
        return principal - IERC20(asset()).balanceOf(address(this));
    }
}
