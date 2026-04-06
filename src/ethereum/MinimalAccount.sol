//  SPDX-License-Identifier: MIT

pragma solidity 0.8.30;

import {IAccount} from "@account-abstraction/interfaces/IAccount.sol";
import {PackedUserOperation} from "@account-abstraction/interfaces/PackedUserOperation.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SIG_VALIDATION_SUCCESS, SIG_VALIDATION_FAILED} from "@account-abstraction/core/Helpers.sol";
import {IEntryPoint} from "@account-abstraction/interfaces/IEntryPoint.sol";

/// @title MinimalAccount
/// @notice A minimal ERC-4337 smart contract account that supports owner-controlled execution
/// and EntryPoint-driven UserOperation validation.
/// @dev Implements IAccount so it can be used with the ERC-4337 EntryPoint. Only the owner
/// or the EntryPoint can trigger execution. Signature validation uses ECDSA against the owner's address.
contract MinimalAccount is IAccount, Ownable {
    /// @notice Thrown when a function restricted to the EntryPoint is called by another address.
    error MinimalAccount__NotFromEntryPoint();

    /// @notice Thrown when a function restricted to the EntryPoint or owner is called by another address.
    error MinimalAccount__NotFromEntryPointOrOwner();

    /// @notice Thrown when a low-level call inside `execute` fails.
    /// @param result The raw revert data returned by the failed call.
    error MinimalAccount__CallFailed(bytes result);

    /// @notice The ERC-4337 EntryPoint contract that is authorized to call this account.
    IEntryPoint private immutable i_entryPoint;

    /// @notice Restricts a function to only be callable by the EntryPoint.
    modifier requireFromEntryPoint() {
        if (msg.sender != address(i_entryPoint)) {
            revert MinimalAccount__NotFromEntryPoint();
        }
        _;
    }

    /// @notice Restricts a function to only be callable by the EntryPoint or the account owner.
    modifier requireFromEntryPointOrOwner() {
        if (msg.sender != address(i_entryPoint) && msg.sender != owner()) {
            revert MinimalAccount__NotFromEntryPointOrOwner();
        }
        _;
    }

    /// @notice Deploys the account and sets the authorized EntryPoint.
    /// @param entryPoint The address of the ERC-4337 EntryPoint contract.
    constructor(address entryPoint) Ownable(msg.sender) {
        i_entryPoint = IEntryPoint(entryPoint);
    }

    /// @notice Allows this account to receive ETH directly.
    receive() external payable {}

    /// @notice Executes an arbitrary call on behalf of the account.
    /// @dev Can only be called by the EntryPoint or the owner.
    /// @param dest The target address to call.
    /// @param value The amount of ETH (in wei) to send with the call.
    /// @param functionData The calldata to pass to the target.
    function execute(
        address dest,
        uint256 value,
        bytes calldata functionData
    ) external requireFromEntryPointOrOwner {
        (bool success, bytes memory result) = dest.call{value: value}(
            functionData
        );
        if (!success) {
            revert MinimalAccount__CallFailed(result);
        }
    }

    /// @notice Validates a UserOperation before the EntryPoint executes it.
    /// @dev Called by the EntryPoint during the verification phase. Validates the signature
    /// and pays any ETH prefund the EntryPoint requires.
    /// @param userOp The packed UserOperation to validate.
    /// @param userOpHash The hash of the UserOperation as computed by the EntryPoint.
    /// @param missingAccountFunds The ETH amount this account must deposit to the EntryPoint to cover gas.
    /// @return validationData 0 if the signature is valid, 1 if invalid (per ERC-4337 spec).
    function validateUserOp(
        PackedUserOperation calldata userOp,
        bytes32 userOpHash,
        uint256 missingAccountFunds
    ) external requireFromEntryPoint returns (uint256 validationData) {
        validationData = _validateSignature(userOp, userOpHash);

        // _validateNonce()

        _payPrefund(missingAccountFunds);
    }

    /// @notice Deposits the required prefund into the EntryPoint on behalf of this account.
    /// @param missingAccountFunds The amount of ETH to deposit. Skipped if zero.
    function _payPrefund(uint256 missingAccountFunds) internal {
        if (missingAccountFunds != 0) {
            i_entryPoint.depositTo{value: missingAccountFunds}(address(this));
        }
    }

    /// @notice Verifies that the UserOperation was signed by the account owner.
    /// @dev Recovers the signer from the EIP-191 signed message hash and compares it to the owner.
    /// @param userOp The UserOperation containing the signature to verify.
    /// @param userOpHash The raw hash of the UserOperation (before Ethereum signing prefix).
    /// @return validationData SIG_VALIDATION_SUCCESS (0) if the signer is the owner, SIG_VALIDATION_FAILED (1) otherwise.
    function _validateSignature(
        PackedUserOperation calldata userOp,
        bytes32 userOpHash
    ) internal view returns (uint256 validationData) {
        bytes32 ethSignedMessageHash = MessageHashUtils.toEthSignedMessageHash(
            userOpHash
        );
        address signer = ECDSA.recover(ethSignedMessageHash, userOp.signature);
        if (signer != owner()) {
            return SIG_VALIDATION_FAILED;
        }
        return SIG_VALIDATION_SUCCESS;
    }
}
