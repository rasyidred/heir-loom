// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {HeirloomAccount} from "src/ethereum/HeirloomAccount.sol";
import {DeployHeirloom} from "script/DeployHeirloom.s.sol";
import {HelperConfig} from "script/HelperConfig.s.sol";
import {IEntryPoint} from "@account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "@account-abstraction/interfaces/PackedUserOperation.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

contract HeirloomAccountTest is Test {
    using MessageHashUtils for bytes32;

    HelperConfig helperConfig;
    HeirloomAccount heirloom;
    IEntryPoint entryPoint;

    ERC20Mock usdc;

    address heir = makeAddr("heir");
    address randomUser = makeAddr("randomUser");

    // Anvil default key — same owner used in all other tests in this repo
    uint256 constant OWNER_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    address owner;

    uint256 constant AMOUNT = 1e18;

    function setUp() public {
        DeployHeirloom deployer = new DeployHeirloom();
        (helperConfig, heirloom) = deployer.deployHeirloom();
        entryPoint = IEntryPoint(helperConfig.getConfig().entryPoint);
        owner = heirloom.owner();
        usdc = new ERC20Mock();
    }

    // ─────────────────────────────────────────────
    // Deployment state
    // ─────────────────────────────────────────────

    function testLastActivitySetOnDeploy() public view {
        // lastActivity is initialised to block.timestamp in the constructor
        assertGt(heirloom.lastActivity(), 0);
    }

    function testDefaultInactivityTimeout() public view {
        assertEq(heirloom.inactivityTimeout(), 365 days);
    }

    function testHeirIsUnsetOnDeploy() public view {
        assertEq(heirloom.heir(), address(0));
    }

    // ─────────────────────────────────────────────
    // Heir designation
    // ─────────────────────────────────────────────

    function testOwnerCanDesignateHeir() public {
        // Act
        vm.prank(owner);
        heirloom.designateHeir(heir);

        // Assert
        assertEq(heirloom.heir(), heir);
    }

    function testNonOwnerCannotDesignateHeir() public {
        // Act & Assert
        vm.prank(randomUser);
        vm.expectRevert();
        heirloom.designateHeir(heir);
    }

    function testDesignateHeirEmitsEvent() public {
        vm.prank(owner);
        vm.expectEmit(true, true, false, false);
        emit HeirloomAccount.HeirDesignated(address(0), heir);
        heirloom.designateHeir(heir);
    }

    function testOwnerCanUnsetHeir() public {
        // Arrange
        vm.prank(owner);
        heirloom.designateHeir(heir);

        // Act
        vm.prank(owner);
        heirloom.designateHeir(address(0));

        // Assert
        assertEq(heirloom.heir(), address(0));
    }

    // ─────────────────────────────────────────────
    // Inactivity timeout configuration
    // ─────────────────────────────────────────────

    function testOwnerCanUpdateTimeout() public {
        // Act
        vm.prank(owner);
        heirloom.setInactivityTimeout(180 days);

        // Assert
        assertEq(heirloom.inactivityTimeout(), 180 days);
    }

    function testNonOwnerCannotUpdateTimeout() public {
        // Act & Assert
        vm.prank(randomUser);
        vm.expectRevert();
        heirloom.setInactivityTimeout(180 days);
    }

    function testSetTimeoutEmitsEvent() public {
        uint256 oldTimeout = heirloom.inactivityTimeout();
        uint256 newTimeout = 180 days;

        vm.prank(owner);
        vm.expectEmit(false, false, false, true);
        emit HeirloomAccount.InactivityTimeoutUpdated(oldTimeout, newTimeout);
        heirloom.setInactivityTimeout(newTimeout);
    }

    // ─────────────────────────────────────────────
    // validateUserOp — lastActivity update
    // ─────────────────────────────────────────────

    function testValidUserOpUpdatesLastActivity() public {
        // Arrange — build a UserOp that mints USDC to heirloom
        bytes memory callData = abi.encodeWithSelector(
            heirloom.execute.selector,
            address(usdc),
            0,
            abi.encodeWithSelector(ERC20Mock.mint.selector, address(heirloom), AMOUNT)
        );
        PackedUserOperation memory userOp = _buildAndSignUserOp(callData);
        vm.deal(address(heirloom), 1 ether);

        uint256 before = heirloom.lastActivity();
        vm.warp(block.timestamp + 1 days); // advance time so we can detect the change

        // Act
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = userOp;
        vm.prank(randomUser, randomUser);
        entryPoint.handleOps(ops, payable(randomUser));

        // Assert
        assertGt(heirloom.lastActivity(), before);
        assertEq(heirloom.lastActivity(), block.timestamp);
    }

    function testInvalidSigDoesNotUpdateLastActivity() public {
        // Arrange — sign with wrong key
        uint256 wrongKey = 0xBAD;
        bytes memory callData = abi.encodeWithSelector(
            heirloom.execute.selector,
            address(usdc),
            0,
            abi.encodeWithSelector(ERC20Mock.mint.selector, address(heirloom), AMOUNT)
        );
        PackedUserOperation memory userOp = _buildUserOp(callData);
        userOp = _signUserOpWithKey(userOp, wrongKey);

        uint256 activityBefore = heirloom.lastActivity();

        // Act — call validateUserOp directly via the EntryPoint's prank
        bytes32 userOpHash = entryPoint.getUserOpHash(userOp);
        vm.prank(address(entryPoint));
        uint256 validationData = heirloom.validateUserOp(userOp, userOpHash, 0);

        // Assert — bad sig returns 1, lastActivity unchanged
        assertEq(validationData, 1);
        assertEq(heirloom.lastActivity(), activityBefore);
    }

    // ─────────────────────────────────────────────
    // isClaimable
    // ─────────────────────────────────────────────

    function testIsClaimableFalseWhenActive() public {
        // Arrange
        vm.prank(owner);
        heirloom.designateHeir(heir);

        // Assert — timeout has not elapsed
        assertFalse(heirloom.isClaimable());
    }

    function testIsClaimableTrueAfterTimeout() public {
        // Arrange
        vm.prank(owner);
        heirloom.designateHeir(heir);

        // Act — advance past inactivity window
        vm.warp(block.timestamp + heirloom.inactivityTimeout() + 1);

        // Assert
        assertTrue(heirloom.isClaimable());
    }

    function testIsClaimableFalseIfHeirNotSet() public {
        // Advance past timeout with no heir set
        vm.warp(block.timestamp + heirloom.inactivityTimeout() + 1);
        assertFalse(heirloom.isClaimable());
    }

    // ─────────────────────────────────────────────
    // claimOwnership
    // ─────────────────────────────────────────────

    function testHeirCanClaimAfterTimeout() public {
        // Arrange
        vm.prank(owner);
        heirloom.designateHeir(heir);
        vm.warp(block.timestamp + heirloom.inactivityTimeout() + 1);

        // Act
        vm.prank(heir);
        heirloom.claimOwnership();

        // Assert
        assertEq(heirloom.owner(), heir);
    }

    function testHeirCannotClaimBeforeTimeout() public {
        // Arrange
        vm.prank(owner);
        heirloom.designateHeir(heir);

        // Act & Assert
        vm.prank(heir);
        vm.expectRevert(HeirloomAccount.HeirloomAccount__OwnerStillActive.selector);
        heirloom.claimOwnership();
    }

    function testNonHeirCannotClaim() public {
        // Arrange
        vm.prank(owner);
        heirloom.designateHeir(heir);
        vm.warp(block.timestamp + heirloom.inactivityTimeout() + 1);

        // Act & Assert
        vm.prank(randomUser);
        vm.expectRevert(HeirloomAccount.HeirloomAccount__NotHeir.selector);
        heirloom.claimOwnership();
    }

    function testClaimRevertsIfHeirNotSet() public {
        // Advance past timeout with no heir set
        vm.warp(block.timestamp + heirloom.inactivityTimeout() + 1);

        // Act & Assert
        vm.prank(heir);
        vm.expectRevert(HeirloomAccount.HeirloomAccount__HeirNotSet.selector);
        heirloom.claimOwnership();
    }

    function testClaimEmitsEvent() public {
        // Arrange
        vm.prank(owner);
        heirloom.designateHeir(heir);
        vm.warp(block.timestamp + heirloom.inactivityTimeout() + 1);

        // Act & Assert
        vm.prank(heir);
        vm.expectEmit(true, false, false, true);
        emit HeirloomAccount.OwnershipClaimed(heir, block.timestamp);
        heirloom.claimOwnership();
    }

    function testOwnerActivityResetsTimerWhileClaimable() public {
        // Arrange — warp past timeout so the account is claimable
        vm.prank(owner);
        heirloom.designateHeir(heir);
        vm.warp(block.timestamp + heirloom.inactivityTimeout() + 1);
        assertTrue(heirloom.isClaimable());

        // Act — owner sends a UserOp, resetting lastActivity
        bytes memory callData = abi.encodeWithSelector(
            heirloom.execute.selector,
            address(usdc),
            0,
            abi.encodeWithSelector(ERC20Mock.mint.selector, address(heirloom), AMOUNT)
        );
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = _buildAndSignUserOp(callData);
        vm.deal(address(heirloom), 1 ether);
        vm.prank(randomUser, randomUser);
        entryPoint.handleOps(ops, payable(randomUser));

        // Assert — no longer claimable
        assertFalse(heirloom.isClaimable());
    }

    // ─────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────

    function _buildUserOp(bytes memory callData) internal view returns (PackedUserOperation memory) {
        uint256 nonce = entryPoint.getNonce(address(heirloom), 0);
        uint128 verificationGasLimit = 400_000;
        uint128 callGasLimit = 400_000;
        uint128 maxPriorityFeePerGas = 256;
        uint128 maxFeePerGas = maxPriorityFeePerGas;
        return PackedUserOperation({
            sender: address(heirloom),
            nonce: nonce,
            initCode: hex"",
            callData: callData,
            accountGasLimits: bytes32((uint256(verificationGasLimit) << 128) | callGasLimit),
            preVerificationGas: verificationGasLimit,
            gasFees: bytes32((uint256(maxPriorityFeePerGas) << 128) | maxFeePerGas),
            paymasterAndData: hex"",
            signature: hex""
        });
    }

    function _signUserOpWithKey(
        PackedUserOperation memory userOp,
        uint256 key
    ) internal view returns (PackedUserOperation memory) {
        bytes32 userOpHash = entryPoint.getUserOpHash(userOp);
        bytes32 ethSignedHash = userOpHash.toEthSignedMessageHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, ethSignedHash);
        userOp.signature = abi.encodePacked(r, s, v);
        return userOp;
    }

    function _buildAndSignUserOp(bytes memory callData) internal view returns (PackedUserOperation memory) {
        PackedUserOperation memory userOp = _buildUserOp(callData);
        return _signUserOpWithKey(userOp, OWNER_KEY);
    }
}
