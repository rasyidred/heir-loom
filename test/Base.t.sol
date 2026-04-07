// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ERC20Paymaster} from "src/ethereum/Erc20Paymaster.sol";
import {SmartAccount} from "src/ethereum/SmartAccount.sol";
import {HelperConfig} from "script/HelperConfig.s.sol";
import {IEntryPoint} from "@account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "@account-abstraction/interfaces/PackedUserOperation.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {MockV3Aggregator} from "lib/chainlink-brownie-contracts/contracts/src/v0.8/tests/MockV3Aggregator.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

abstract contract ERC20PaymasterBase is Test {
    using MessageHashUtils for bytes32;

    HelperConfig helperConfig;
    IEntryPoint entryPoint;
    ERC20Paymaster paymaster;
    SmartAccount smartAccount;

    ERC20Mock usdc;
    ERC20Mock usdt;
    MockV3Aggregator usdcPriceFeed;
    MockV3Aggregator usdtPriceFeed;

    // ETH/USD price: $2000 with 8 decimals
    int256 constant ETH_USD_PRICE = 2000e8;
    uint8 constant FEED_DECIMALS = 8;
    uint8 constant TOKEN_DECIMALS = 6;

    // Signer keypair for paymaster signature
    uint256 constant SIGNER_KEY = 0xA11CE;
    address signer;

    // Test user
    address user = makeAddr("user");
    address randomUser = makeAddr("randomUser");

    // Default amounts
    uint256 constant MAX_TOKEN_COST = 100e6; // 100 USDC/USDT
    uint48 constant VALID_UNTIL = type(uint48).max; // no expiry for base tests

    function setUp() public virtual {
        // Deploy EntryPoint via HelperConfig
        helperConfig = new HelperConfig();
        HelperConfig.NetworkConfig memory config = helperConfig.getConfig();
        entryPoint = IEntryPoint(config.entryPoint);

        // Derive signer address from key
        signer = vm.addr(SIGNER_KEY);

        // Deploy paymaster
        vm.startPrank(config.account);
        paymaster = new ERC20Paymaster(entryPoint);
        paymaster.setVerifyingSigner(signer);
        vm.stopPrank();

        // Deploy SmartAccount owned by config.account
        vm.startPrank(config.account);
        smartAccount = new SmartAccount(address(entryPoint));
        vm.stopPrank();

        // Deploy mock tokens
        usdc = new ERC20Mock();
        usdt = new ERC20Mock();

        // Deploy mock price feeds (ETH/USD, 8 decimals)
        usdcPriceFeed = new MockV3Aggregator(FEED_DECIMALS, ETH_USD_PRICE);
        usdtPriceFeed = new MockV3Aggregator(FEED_DECIMALS, ETH_USD_PRICE);

        // Register tokens on paymaster (owner is config.account from deployment)
        vm.startPrank(paymaster.owner());
        paymaster.addToken(
            address(usdc),
            address(usdcPriceFeed),
            TOKEN_DECIMALS
        );
        paymaster.addToken(
            address(usdt),
            address(usdtPriceFeed),
            TOKEN_DECIMALS
        );
        vm.stopPrank();

        // Fund paymaster with ETH deposit + stake on EntryPoint
        vm.deal(paymaster.owner(), 10 ether);
        vm.startPrank(paymaster.owner());
        paymaster.deposit{value: 5 ether}();
        paymaster.addStake{value: 1 ether}(1 days);
        vm.stopPrank();

        // Mint tokens to the SmartAccount and approve paymaster
        usdc.mint(address(smartAccount), 10_000e6);
        usdt.mint(address(smartAccount), 10_000e6);

        // Approve paymaster to spend tokens from SmartAccount
        // (done via execute since only owner/entrypoint can call)
        vm.startPrank(smartAccount.owner());
        smartAccount.execute(
            address(usdc),
            0,
            abi.encodeWithSelector(
                usdc.approve.selector,
                address(paymaster),
                type(uint256).max
            )
        );
        smartAccount.execute(
            address(usdt),
            0,
            abi.encodeWithSelector(
                usdt.approve.selector,
                address(paymaster),
                type(uint256).max
            )
        );
        vm.stopPrank();
    }

    // ---------- helpers ----------

    /// @notice Signs a paymaster approval for the given parameters
    function _signPaymasterApproval(
        address sender,
        uint256 nonce,
        address tokenAddress,
        uint256 maxTokenCost,
        uint48 validUntil
    ) internal view returns (bytes memory signature) {
        bytes32 hash = keccak256(
            abi.encode(
                sender,
                nonce,
                tokenAddress,
                maxTokenCost,
                validUntil,
                block.chainid,
                address(paymaster)
            )
        );
        bytes32 ethSignedHash = hash.toEthSignedMessageHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_KEY, ethSignedHash);
        signature = abi.encodePacked(r, s, v);
    }

    /// @notice Builds paymasterAndData with the paymaster address + gas limits + custom data
    function _buildPaymasterAndData(
        address tokenAddress,
        uint256 maxTokenCost,
        uint48 validUntil,
        bytes memory signature
    ) internal view returns (bytes memory) {
        uint128 paymasterVerificationGasLimit = 100_000;
        uint128 paymasterPostOpGasLimit = 100_000;
        bytes memory customData = abi.encode(
            tokenAddress,
            maxTokenCost,
            validUntil,
            signature
        );
        return
            abi.encodePacked(
                address(paymaster),
                paymasterVerificationGasLimit,
                paymasterPostOpGasLimit,
                customData
            );
    }

    /// @notice Builds a minimal PackedUserOperation for the SmartAccount
    function _buildUserOp(
        bytes memory callData,
        bytes memory paymasterAndData
    ) internal view returns (PackedUserOperation memory) {
        uint256 nonce = entryPoint.getNonce(address(smartAccount), 0);
        uint128 verificationGasLimit = 400_000;
        uint128 callGasLimit = 400_000;
        uint128 maxPriorityFeePerGas = 256;
        uint128 maxFeePerGas = maxPriorityFeePerGas;
        return
            PackedUserOperation({
                sender: address(smartAccount),
                nonce: nonce,
                initCode: hex"",
                callData: callData,
                accountGasLimits: bytes32(
                    (uint256(verificationGasLimit) << 128) | callGasLimit
                ),
                preVerificationGas: verificationGasLimit,
                gasFees: bytes32(
                    (uint256(maxPriorityFeePerGas) << 128) | maxFeePerGas
                ),
                paymasterAndData: paymasterAndData,
                signature: hex""
            });
    }

    /// @notice Signs a UserOp with the Anvil default key (SmartAccount owner)
    function _signUserOp(
        PackedUserOperation memory userOp
    ) internal view returns (PackedUserOperation memory) {
        bytes32 userOpHash = entryPoint.getUserOpHash(userOp);
        bytes32 ethSignedHash = userOpHash.toEthSignedMessageHash();
        uint256 ANVIL_DEFAULT_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            ANVIL_DEFAULT_KEY,
            ethSignedHash
        );
        userOp.signature = abi.encodePacked(r, s, v);
        return userOp;
    }
}
