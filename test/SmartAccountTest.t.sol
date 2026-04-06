// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {SmartAccount} from "src/ethereum/SmartAccount.sol";
import {DeploySmartAccount} from "script/DeploySmartAccount.s.sol";
import {HelperConfig} from "script/HelperConfig.s.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {SendPackedUserOp, PackedUserOperation, IEntryPoint} from "script/SendPackedUserOp.s.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

contract SmartAccountTest is Test {
    using MessageHashUtils for bytes32;

    HelperConfig helperConfig;
    SmartAccount smartAccount;
    ERC20Mock usdc;
    SendPackedUserOp sendPackedUserOp;

    address randomUser = makeAddr("randomUser");

    uint256 constant AMOUNT = 1e18;

    function setUp() public {
        DeploySmartAccount deploySmartAccount = new DeploySmartAccount();
        (helperConfig, smartAccount) = deploySmartAccount.deploySmartAccount();
        usdc = new ERC20Mock();
        sendPackedUserOp = new SendPackedUserOp();
    }

    // Steps:
    // USDC Mint
    // msg.sender -> smartAccount (with some ETH for gas)
    // approve some amount
    // USDC contract
    // Come from the entrypoint
    function testOwnerCanExecuteCommands() public {
        // Arrange
        assertEq(usdc.balanceOf(address(smartAccount)), 0);
        address dest = address(usdc);
        uint256 value = 0;
        bytes memory functionData = abi.encodeWithSelector(
            ERC20Mock.mint.selector,
            address(smartAccount),
            AMOUNT
        );
        // Act
        vm.prank(smartAccount.owner());
        smartAccount.execute(dest, value, functionData);

        // Assert
        assertEq(usdc.balanceOf(address(smartAccount)), AMOUNT);
    }

    function testNonOwnerCannotExecuteCommands() public {
        // Arrange
        assertEq(usdc.balanceOf(address(smartAccount)), 0);
        address dest = address(usdc);
        uint256 value = 0;
        bytes memory functionData = abi.encodeWithSelector(
            ERC20Mock.mint.selector,
            address(smartAccount),
            AMOUNT
        );
        // Act & Assert
        vm.prank(randomUser);
        vm.expectRevert(
            SmartAccount.SmartAccount__NotFromEntryPointOrOwner.selector
        );
        smartAccount.execute(dest, value, functionData);
    }

    function testRecoverSignedOp() public {
        // Arrange
        assertEq(usdc.balanceOf(address(smartAccount)), 0);
        address dest = address(usdc);
        uint256 value = 0;
        bytes memory functionData = abi.encodeWithSelector(
            ERC20Mock.mint.selector,
            address(smartAccount),
            AMOUNT
        );
        bytes memory executeCallData = abi.encodeWithSelector(
            SmartAccount.execute.selector,
            dest,
            value,
            functionData
        );
        PackedUserOperation memory packedUserOp = sendPackedUserOp
            .generateSignedUserOperation(
                executeCallData,
                helperConfig.getConfig(),
                address(smartAccount)
            );
        bytes32 userOperationHash = IEntryPoint(
            helperConfig.getConfig().entryPoint
        ).getUserOpHash(packedUserOp);

        // Act
        address actualSigner = ECDSA.recover(
            userOperationHash.toEthSignedMessageHash(),
            packedUserOp.signature
        );
        // Assert
        assertEq(actualSigner, smartAccount.owner());
    }

    // 1. Sign user ops
    // 2. Call validate user ops
    // 3. Assert the return is correct
    function testValidationOfUserOps() public {
        // Arrange
        assertEq(usdc.balanceOf(address(smartAccount)), 0);
        address dest = address(usdc);
        uint256 value = 0;
        bytes memory functionData = abi.encodeWithSelector(
            ERC20Mock.mint.selector,
            address(smartAccount),
            AMOUNT
        );
        bytes memory executeCallData = abi.encodeWithSelector(
            SmartAccount.execute.selector,
            dest,
            value,
            functionData
        );
        PackedUserOperation memory packedUserOp = sendPackedUserOp
            .generateSignedUserOperation(
                executeCallData,
                helperConfig.getConfig(),
                address(smartAccount)
            );
        bytes32 userOperationHash = IEntryPoint(
            helperConfig.getConfig().entryPoint
        ).getUserOpHash(packedUserOp);

        uint256 missingAccountFunds = 1e18; // 1 ETH for testing purposes
        vm.deal(address(smartAccount), missingAccountFunds);

        // Act
        vm.prank(helperConfig.getConfig().entryPoint);
        uint256 validationData = smartAccount.validateUserOp(
            packedUserOp,
            userOperationHash,
            missingAccountFunds
        );

        // Assert
        assertEq(validationData, 0);
    }

    function testEntryPointCanExecuteCommands() public {
        // Arrange
        assertEq(usdc.balanceOf(address(smartAccount)), 0);
        address dest = address(usdc);
        uint256 value = 0;
        bytes memory functionData = abi.encodeWithSelector(
            ERC20Mock.mint.selector,
            address(smartAccount),
            AMOUNT
        );
        bytes memory executeCallData = abi.encodeWithSelector(
            SmartAccount.execute.selector,
            dest,
            value,
            functionData
        );
        PackedUserOperation memory packedUserOp = sendPackedUserOp
            .generateSignedUserOperation(
                executeCallData,
                helperConfig.getConfig(),
                address(smartAccount)
            );

        vm.deal(address(smartAccount), 1e18); // Fund the account with some ETH for gas

        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = packedUserOp;

        // Act
        address entryPoint = helperConfig.getConfig().entryPoint;
        vm.prank(randomUser, randomUser);
        IEntryPoint(entryPoint).handleOps(ops, payable(randomUser));

        // Assert
        assertEq(usdc.balanceOf(address(smartAccount)), AMOUNT);
    }
}
