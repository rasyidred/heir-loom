//  SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {BasePaymaster} from "@account-abstraction/core/BasePaymaster.sol";
import {IEntryPoint} from "@account-abstraction/interfaces/IEntryPoint.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PackedUserOperation} from "@account-abstraction/interfaces/PackedUserOperation.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {_packValidationData} from "@account-abstraction/core/Helpers.sol";

/// @title ERC20Paymaster
/// @notice An ERC-4337 v0.7 paymaster that lets users pay transaction gas in supported
/// ERC-20 tokens (e.g. USDC, USDT) instead of ETH.
/// @dev Per-token Chainlink price feeds price gas at validation time. A backend "verifying
/// signer" co-signs each approval to bind the user, token, max cost, and expiry — preventing
/// replay across nonces, chains, and contracts. Inherits ETH deposit/stake management from
/// `BasePaymaster`.
contract ERC20Paymaster is BasePaymaster {
    /// @notice Maximum age of a Chainlink price report accepted by `getTokenCost`.
    uint256 public constant STALENESS_THRESHOLD = 1 hours;

    /// @notice Multiplier (in basis points) applied to token cost to absorb gas-price
    /// volatility between validation and `postOp`. 11000 = 110%.
    uint256 public constant BUFFER_BPS = 11000;

    /// @notice Backend-controlled address whose ECDSA signature authorizes paymaster usage.
    address public verifyingSigner;

    /// @notice Whether a token is currently accepted as payment.
    mapping(address token => bool isSupported) public supportedTokens;

    /// @notice Chainlink price feed (TOKEN/USD or ETH/USD) used to price gas in `token`.
    mapping(address token => AggregatorV3Interface aggregatorInterface)
        public tokenPriceFeeds;

    /// @notice ERC-20 decimals for each supported token, used in cost normalization.
    mapping(address token => uint8 decimals) public tokenDecimals;

    /// @notice Thrown when a user attempts to pay with a token the paymaster does not accept.
    /// @param token The unsupported token address.
    error ERC20Paymaster__UnsupportedToken(address token);

    /// @notice Thrown when the user has not approved enough tokens to cover `maxTokenCost`.
    error ERC20Paymaster__InsufficientAllowance();

    /// @notice Thrown when the user's token balance is below `maxTokenCost`.
    error ERC20Paymaster__InsufficientBalance();

    /// @notice Thrown when the decoded `maxTokenCost` is zero.
    error ERC20Paymaster__InvalidCost();

    /// @notice Thrown when the UserOp's gas limits exceed the paymaster's safety caps.
    /// @param callGasLimit The submitted call gas limit.
    /// @param verificationGasLimit The submitted verification gas limit.
    error ERC20Paymaster__GasTooHigh(
        uint128 callGasLimit,
        uint128 verificationGasLimit
    );

    /// @notice Thrown when an ERC-20 transfer (in `withdrawToken` or `_postOp`) returns false.
    /// @param sender The address tokens were pulled from.
    /// @param recipient The intended recipient of the transfer.
    /// @param amount The amount that failed to transfer.
    error ERC20Paymaster__TransferFailed(
        address sender,
        address recipient,
        uint256 amount
    );

    /// @notice Deploys the paymaster, registers the EntryPoint, and sets the deployer as owner.
    /// @param _entryPoint The ERC-4337 EntryPoint this paymaster trusts.
    constructor(
        IEntryPoint _entryPoint
    ) BasePaymaster(_entryPoint, msg.sender) {}

    // ---------- owner controls ----------

    /// @notice Updates the backend address whose signature is required on every UserOp.
    /// @param signer The new verifying signer address.
    function setVerifyingSigner(address signer) external onlyOwner {
        verifyingSigner = signer;
    }

    /// @notice Registers a new ERC-20 token as an accepted gas payment method.
    /// @param token The ERC-20 token address.
    /// @param feed The Chainlink price feed used to price gas in this token.
    /// @param decimals The ERC-20 decimals of `token` (e.g. 6 for USDC/USDT).
    function addToken(
        address token,
        address feed,
        uint8 decimals
    ) external onlyOwner {
        supportedTokens[token] = true;
        tokenPriceFeeds[token] = AggregatorV3Interface(feed);
        tokenDecimals[token] = decimals;
    }

    /// @notice Disables an ERC-20 token from being used as gas payment.
    /// @param token The token address to remove.
    function removeToken(address token) external onlyOwner {
        supportedTokens[token] = false;
    }

    /// @notice Withdraws collected tokens from the paymaster to an arbitrary recipient.
    /// @dev Reverts if the underlying ERC-20 `transfer` returns false.
    /// @param token The token to withdraw.
    /// @param to The recipient address.
    /// @param amount The amount to withdraw.
    function withdrawToken(
        address token,
        address to,
        uint256 amount
    ) external onlyOwner {
        bool success = IERC20(token).transfer(to, amount);
        if (!success)
            revert ERC20Paymaster__TransferFailed(address(this), to, amount);
    }

    // ---------- pricing ----------

    /// @notice Converts an ETH-denominated gas cost into the equivalent amount of `token`.
    /// @dev Reads the latest Chainlink answer, enforces freshness, normalizes from feed
    /// decimals (8) and ETH (18) into `tokenDecimals`, then applies a `BUFFER_BPS` markup.
    /// Formula: `tokenCost = ethCost * price / 1e8 / 1e(18 - tokenDecimals) * BUFFER_BPS / 10000`.
    /// @param token The token to price gas in. Must be supported.
    /// @param ethCost The gas cost in wei to convert.
    /// @return The amount of `token` (in its native decimals) the paymaster will charge.
    function getTokenCost(
        address token,
        uint256 ethCost
    ) public view returns (uint256) {
        if (!supportedTokens[token])
            revert ERC20Paymaster__UnsupportedToken(token);
        (, int256 price, , uint256 updatedAt, ) = tokenPriceFeeds[token]
            .latestRoundData();
        require(price > 0, "invalid price");
        require(
            block.timestamp - updatedAt <= STALENESS_THRESHOLD,
            "stale price"
        );

        uint256 rawCost = (ethCost * uint256(price)) / 1e8;
        uint256 normalized = rawCost / (10 ** (18 - tokenDecimals[token]));
        return (normalized * BUFFER_BPS) / 10000;
    }

    // ---------- ERC-4337 ----------

    /// @notice Validates that this paymaster will sponsor `userOp` and returns context for `_postOp`.
    /// @dev v0.7 `paymasterAndData` layout:
    ///   - [0:20]  paymaster address
    ///   - [20:36] paymasterVerificationGasLimit (uint128, 16 bytes packed)
    ///   - [36:52] paymasterPostOpGasLimit       (uint128, 16 bytes packed)
    ///   - [52:]   abi.encode(tokenAddress, maxTokenCost, validUntil, signature)
    /// `accountGasLimits` packs `verificationGasLimit` in the high 128 bits and `callGasLimit`
    /// in the low 128 bits. Both are capped to keep griefing cheap to detect.
    /// @param userOp The packed UserOp the EntryPoint wants this paymaster to sponsor.
    /// @return context Encoded `(sender, tokenAddress, maxTokenCost)` for `_postOp`.
    /// @return validationData Packed `(sigFailed, validUntil, 0)` for the EntryPoint.
    function _validatePaymasterUserOp(
        PackedUserOperation calldata userOp,
        bytes32,
        uint256
    )
        internal
        view
        override
        returns (bytes memory context, uint256 validationData)
    {
        uint128 verificationGasLimit = uint128(
            uint256(userOp.accountGasLimits) >> 128
        );
        uint128 callGasLimit = uint128(uint256(userOp.accountGasLimits));
        if (callGasLimit >= 1_000_000 || verificationGasLimit >= 500_000) {
            revert ERC20Paymaster__GasTooHigh(
                callGasLimit,
                verificationGasLimit
            );
        }

        (
            address tokenAddress,
            uint256 maxTokenCost,
            uint48 validUntil,
            bytes memory signature
        ) = abi.decode(
                userOp.paymasterAndData[52:],
                (address, uint256, uint48, bytes)
            );

        if (!supportedTokens[tokenAddress])
            revert ERC20Paymaster__UnsupportedToken(tokenAddress);
        if (maxTokenCost < 1) revert ERC20Paymaster__InvalidCost();

        IERC20 selectedToken = IERC20(tokenAddress);

        if (
            selectedToken.allowance(userOp.sender, address(this)) < maxTokenCost
        ) {
            revert ERC20Paymaster__InsufficientAllowance();
        }
        if (selectedToken.balanceOf(userOp.sender) < maxTokenCost) {
            revert ERC20Paymaster__InsufficientBalance();
        }

        bool sigFailed = _validateSignature(
            userOp,
            tokenAddress,
            maxTokenCost,
            validUntil,
            signature
        );

        context = abi.encode(userOp.sender, tokenAddress, maxTokenCost);
        validationData = _packValidationData(sigFailed, validUntil, 0);
    }

    /// @notice Charges the user in tokens after the UserOp has executed.
    /// @dev `mode` distinguishes the three EntryPoint states:
    ///   - `opSucceeded`    → execution succeeded, charge normally
    ///   - `opReverted`     → execution reverted, still charge (gas was spent)
    ///   - `postOpReverted` → this postOp itself failed previously; return early to
    ///                        avoid an infinite revert loop on retry
    /// The `actualUserOpFeePerGas` parameter is unused but required to match the
    /// `BasePaymaster._postOp` override signature.
    /// @param mode The EntryPoint-supplied post-op state.
    /// @param context The context returned by `_validatePaymasterUserOp`.
    /// @param actualGasCost The actual ETH gas cost the EntryPoint paid for this UserOp.
    function _postOp(
        PostOpMode mode,
        bytes calldata context,
        uint256 actualGasCost,
        uint256 /*actualUserOpFeePerGas*/
    ) internal override {
        if (mode == PostOpMode.postOpReverted) {
            return;
        }

        (address sender, address tokenAddress, ) = abi.decode(
            context,
            (address, address, uint256)
        );

        uint256 actualTokenCost = getTokenCost(tokenAddress, actualGasCost);

        bool success = IERC20(tokenAddress).transferFrom(
            sender,
            address(this),
            actualTokenCost
        );
        if (!success) {
            revert ERC20Paymaster__TransferFailed(
                sender,
                address(this),
                actualTokenCost
            );
        }
    }

    // ---------- internals ----------

    /// @notice Verifies the backend-signed approval for this UserOp.
    /// @dev Hash binds: sender, nonce, token, maxCost, expiry, chainid, this contract.
    ///   - `nonce`        → prevents replay of the same signed approval by the same sender
    ///   - `chainid`      → prevents cross-chain replay (mainnet sig reused on Sepolia)
    ///   - `address(this)` → prevents cross-contract replay (sig reused on another paymaster)
    /// @param userOp The UserOp whose sender and nonce are bound into the hash.
    /// @param tokenAddress The token the user is paying with.
    /// @param maxTokenCost The signed cap on tokens the paymaster may charge.
    /// @param validUntil Expiry timestamp for this approval.
    /// @param signature The ECDSA signature produced by `verifyingSigner`.
    /// @return sigFailed True if the recovered signer does not match `verifyingSigner`.
    function _validateSignature(
        PackedUserOperation calldata userOp,
        address tokenAddress,
        uint256 maxTokenCost,
        uint48 validUntil,
        bytes memory signature
    ) internal view returns (bool sigFailed) {
        bytes32 hash = keccak256(
            abi.encode(
                userOp.sender,
                userOp.nonce,
                tokenAddress,
                maxTokenCost,
                validUntil,
                block.chainid,
                address(this)
            )
        );
        address recovered = ECDSA.recover(
            MessageHashUtils.toEthSignedMessageHash(hash),
            signature
        );
        sigFailed = (recovered != verifyingSigner);
    }
}
