// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {SmartAccount} from "./SmartAccount.sol";
import {PackedUserOperation} from "@account-abstraction/interfaces/PackedUserOperation.sol";
import {SIG_VALIDATION_SUCCESS} from "@account-abstraction/core/Helpers.sol";

/// @title HeirloomAccount
/// @notice An ERC-4337 smart account with a built-in Dead Man's Switch (DMS). If the owner
/// stops signing UserOperations for longer than `inactivityTimeout`, a designated heir can
/// call `claimOwnership()` to take full control of the account.
/// @dev Extends SmartAccount. The DMS is triggered entirely on-chain — no keeper or oracle is
/// required for the transfer. The heir pulls ownership; nothing is pushed automatically.
/// This is a learning artifact and is not audited for production use.
contract HeirloomAccount is SmartAccount {
    /// @notice Thrown when `claimOwnership` is called by an address other than the designated heir.
    error HeirloomAccount__NotHeir();

    /// @notice Thrown when `claimOwnership` is called before the inactivity timeout has elapsed.
    error HeirloomAccount__OwnerStillActive();

    /// @notice Thrown when `claimOwnership` is called but no heir has been designated.
    error HeirloomAccount__HeirNotSet();

    /// @notice Emitted when the designated heir is updated.
    /// @param previousHeir The address of the previous heir (or address(0) if none was set).
    /// @param newHeir The address of the new heir (or address(0) to unset).
    event HeirDesignated(address indexed previousHeir, address indexed newHeir);

    /// @notice Emitted when the heir successfully claims ownership after the inactivity timeout.
    /// @param heir The address that claimed ownership.
    /// @param timestamp The block timestamp at which the claim occurred.
    event OwnershipClaimed(address indexed heir, uint256 timestamp);

    /// @notice Emitted when the owner updates the inactivity timeout.
    /// @param oldTimeout The previous timeout in seconds.
    /// @param newTimeout The new timeout in seconds.
    event InactivityTimeoutUpdated(uint256 oldTimeout, uint256 newTimeout);

    /// @notice The address designated to inherit this account if the owner becomes inactive.
    address public heir;

    /// @notice The duration of inactivity (in seconds) required before the heir can claim.
    /// @dev Defaults to 365 days at deployment.
    uint256 public inactivityTimeout;

    /// @notice The block timestamp of the last valid UserOperation signed by the owner.
    /// @dev Set to `block.timestamp` in `validateUserOp` whenever the owner's signature is valid.
    uint256 public lastActivity;

    /// @notice Deploys the account, sets the EntryPoint, and initialises the inactivity timeout.
    /// @param entryPoint The address of the ERC-4337 EntryPoint contract.
    constructor(address entryPoint) SmartAccount(entryPoint) {
        inactivityTimeout = 365 days;
        lastActivity = block.timestamp;
    }

    /// @notice Sets the heir that will inherit this account after the inactivity timeout.
    /// @dev Only callable by the owner. Pass address(0) to unset the heir.
    /// @param newHeir The address to designate as heir.
    function designateHeir(address newHeir) external onlyOwner {
        address previousHeir = heir;
        heir = newHeir;
        emit HeirDesignated(previousHeir, newHeir);
    }

    /// @notice Updates the inactivity timeout.
    /// @dev Only callable by the owner.
    /// @param newTimeout The new inactivity window in seconds.
    function setInactivityTimeout(uint256 newTimeout) external onlyOwner {
        uint256 oldTimeout = inactivityTimeout;
        inactivityTimeout = newTimeout;
        emit InactivityTimeoutUpdated(oldTimeout, newTimeout);
    }

    /// @notice Validates a UserOperation and updates `lastActivity` on a valid owner signature.
    /// @dev Overrides SmartAccount.validateUserOp. Reuses `_validateSignature` and `_payPrefund`
    /// from the parent. If the signature is valid, the inactivity timer is reset.
    /// @param userOp The packed UserOperation to validate.
    /// @param userOpHash The hash of the UserOperation as computed by the EntryPoint.
    /// @param missingAccountFunds The ETH amount this account must deposit to the EntryPoint.
    /// @return validationData 0 if the signature is valid, 1 if invalid (per ERC-4337 spec).
    function validateUserOp(
        PackedUserOperation calldata userOp,
        bytes32 userOpHash,
        uint256 missingAccountFunds
    ) external override requireFromEntryPoint returns (uint256 validationData) {
        validationData = _validateSignature(userOp, userOpHash);
        if (validationData == SIG_VALIDATION_SUCCESS) {
            lastActivity = block.timestamp;
        }
        _payPrefund(missingAccountFunds);
    }

    /// @notice Transfers ownership to the heir after the inactivity timeout has elapsed.
    /// @dev Anyone can call this, but the check `msg.sender == heir` ensures only the heir benefits.
    /// Uses OZ's `_transferOwnership` to update the Ownable owner slot.
    function claimOwnership() external {
        if (heir == address(0)) revert HeirloomAccount__HeirNotSet();
        if (msg.sender != heir) revert HeirloomAccount__NotHeir();
        if (block.timestamp <= lastActivity + inactivityTimeout) {
            revert HeirloomAccount__OwnerStillActive();
        }
        _transferOwnership(heir);
        emit OwnershipClaimed(heir, block.timestamp);
    }

    /// @notice Returns whether the account is currently in a claimable state.
    /// @dev True when a heir is set and the inactivity timeout has elapsed. Does not mean
    /// the heir has claimed — use `owner()` to check current ownership.
    /// @return True if the heir can currently call `claimOwnership()`.
    function isClaimable() external view returns (bool) {
        return heir != address(0) && block.timestamp > lastActivity + inactivityTimeout;
    }
}
