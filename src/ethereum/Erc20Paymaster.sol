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

contract ERC20Paymaster is BasePaymaster {
    uint256 public constant STALENESS_THRESHOLD = 1 hours;
    uint256 public constant BUFFER_BPS = 11000; // 110% buffer

    address public verifyingSigner;

    mapping(address token => bool isSupported) public supportedTokens;
    mapping(address token => AggregatorV3Interface aggregatorInterface)
        public tokenPriceFeeds;
    mapping(address token => uint8 decimals) public tokenDecimals;

    error ERC20Paymaster__UnsupportedToken(address token);
    error ERC20Paymaster__InsufficientAllowance();
    error ERC20Paymaster__InsufficientBalance();
    error ERC20Paymaster__InvalidCost();
    error ERC20Paymaster__GasTooHigh(uint128 callGasLimit, uint128 verificationGasLimit);
    error ERC20Paymaster__TransferFailed(address sender, address recipient, uint256 amount);

    constructor(
        IEntryPoint _entryPoint
    ) BasePaymaster(_entryPoint, msg.sender) {}

    // ---------- owner controls ----------

    function setVerifyingSigner(address signer) external onlyOwner {
        verifyingSigner = signer;
    }

    function addToken(
        address token,
        address feed,
        uint8 decimals
    ) external onlyOwner {
        supportedTokens[token] = true;
        tokenPriceFeeds[token] = AggregatorV3Interface(feed);
        tokenDecimals[token] = decimals;
    }

    function removeToken(address token) external onlyOwner {
        supportedTokens[token] = false;
    }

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

    // ETH/USD feed: 8 decimals. USDC/USDT: 6 decimals.
    // tokenCost = ethCost (wei) * ethPriceUSD / 1e8 / 1e(18 - tokenDecimals)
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

    // v0.7: paymasterAndData layout:
    //   [0:20]  paymaster address
    //   [20:52] paymasterVerificationGasLimit (uint128)
    //   [52:84] paymasterPostOpGasLimit (uint128)
    //   [84:]   abi.encode(tokenAddress, maxTokenCost, validUntil, signature)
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
        // v0.7: accountGasLimits packs verificationGasLimit (high 128 bits) and callGasLimit (low 128 bits)
        uint128 verificationGasLimit = uint128(uint256(userOp.accountGasLimits) >> 128);
        uint128 callGasLimit = uint128(uint256(userOp.accountGasLimits));
        if (callGasLimit >= 1_000_000 || verificationGasLimit >= 500_000) {
            revert ERC20Paymaster__GasTooHigh(callGasLimit, verificationGasLimit);
        }

        (
            address tokenAddress,
            uint256 maxTokenCost,
            uint48 validUntil,
            bytes memory signature
        ) = abi.decode(
                userOp.paymasterAndData[84:],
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

    // mode must be handled — EntryPoint passes one of three states:
    //   opSucceeded    → execution succeeded, charge normally
    //   opReverted     → execution reverted, still charge (gas was spent)
    //   postOpReverted → this postOp itself failed on a previous call; handle carefully
    function _postOp(
        PostOpMode mode,
        bytes calldata context,
        uint256 actualGasCost,
        uint256 /*actualUserOpFeePerGas*/
    ) internal override {
        if (mode == PostOpMode.postOpReverted) {
            // postOp is being retried after a prior failure — skip to avoid infinite revert loop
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
    ///      - nonce       → prevents replay of the same signed approval by the same sender
    ///      - chainid     → prevents cross-chain replay (mainnet sig reused on Sepolia)
    ///      - address(this) → prevents cross-contract replay (sig reused on another paymaster)
    /// @return sigFailed true if the recovered signer does not match verifyingSigner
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
