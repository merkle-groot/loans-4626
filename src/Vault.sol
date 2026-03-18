// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {WadRayMath} from "./utils/WadRayMath.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

contract Vault is Initializable, UUPSUpgradeable, AccessControlUpgradeable, ERC4626Upgradeable {
    using WadRayMath for uint256;

    /// Constants
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    /// Storage
    address vaultsController;
    address borrower;
    IERC20 token;
    uint256 principal;
    uint256 borrowRate;
    uint256 penaltyRate;
    uint8 tenure;
    uint8 numOfPayments;
    VAULT_STATE vaultState;

    enum VAULT_STATE {
        DEPLOYED,
        ACTIVE,
        CLOSED,
        NPA
    }

    /// Constructor
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// Initializers
    function initialize(
        address admin,
        uint256 _index,
        address _vaultsController,
        address _borrower,
        address _token,
        uint256 _principal,
        uint256 _borrowRate,
        uint256 _penaltyRate,
        uint8 _tenure
    ) public initializer {
        __AccessControl_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);

        vaultsController = _vaultsController;
        borrower = _borrower;
        token = IERC20(_token);
        principal = _principal;
        borrowRate = _borrowRate;
        penaltyRate = _penaltyRate;
        tenure = _tenure;
        vaultState = VAULT_STATE.DEPLOYED;

        __ERC20_init(
            string.concat("Vault Share #", Strings.toString(_index)), string.concat("vSHARE-", Strings.toString(_index))
        );
        __ERC4626_init(token);
    }

    /// External fns
    function repayEMI() external {
        require(vaultState == VAULT_STATE.ACTIVE, "Vault: Invalid state");

        uint256 emi = _calculateEMI();

        token.transferFrom(msg.sender, address(this), emi);

        if (numOfPayments + 1 == tenure) {
            vaultState = VAULT_STATE.CLOSED;
        }

        numOfPayments++;
    }

    function mint(uint256 shares, address receiver) public override returns (uint256) {
        require(vaultState == VAULT_STATE.DEPLOYED, "Vault: Invalid state");

        return super.mint(shares, receiver);
    }

    function deposit(uint256 assets, address receiver) public override returns (uint256) {
        require(vaultState == VAULT_STATE.DEPLOYED, "Vault: Invalid state");

        return super.deposit(assets, receiver);
    }

    function maxDeposit(address) public view override returns (uint256) {
        return _deposit_max();
    }

    function maxMint(address) public view override returns (uint256) {
        return _deposit_max();
    }

    /// Internal fns
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}

    function _deposit_max() internal view returns (uint256) {
        return (principal - totalAssets());
    }

    function _calculateEMI() public view returns (uint256 emi) {
        uint256 compoundedRate = WadRayMath.rayPow(WadRayMath.ray() + borrowRate, tenure);

        uint256 numerator = compoundedRate.rayMul(borrowRate);
        uint256 denominator = compoundedRate - WadRayMath.ray();

        uint256 multiplier = numerator.rayDiv(denominator);

        emi = principal.rayMul(multiplier);
    }
}
