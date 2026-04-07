// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20PaymasterBase} from "test/Base.t.sol";
import {ERC20Paymaster} from "src/ethereum/Erc20Paymaster.sol";
import {PackedUserOperation} from "@account-abstraction/interfaces/PackedUserOperation.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";

contract ERC20PaymasterSecurityTest is ERC20PaymasterBase {
    uint256 constant SIG_FAILED_MASK = uint256(uint160(1));

    function _defaultCallData() internal pure returns (bytes memory) {
        return hex"";
    }

    function _validate(
        PackedUserOperation memory userOp
    ) internal returns (uint256 validationData) {
        vm.prank(address(entryPoint));
        (, validationData) = paymaster.validatePaymasterUserOp(
            userOp,
            bytes32(0),
            0
        );
    }

    // ---------- signature validation ----------

    function testValidSignerPasses() public {
        uint256 nonce = entryPoint.getNonce(address(smartAccount), 0);
        bytes memory sig = _signPaymasterApproval(
            address(smartAccount),
            nonce,
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL
        );
        bytes memory pmd = _buildPaymasterAndData(
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL,
            sig
        );
        PackedUserOperation memory userOp = _buildUserOp(
            _defaultCallData(),
            pmd
        );

        uint256 validationData = _validate(userOp);
        assertEq(validationData & SIG_FAILED_MASK, 0);
    }

    function testWrongSignerFails() public {
        uint256 nonce = entryPoint.getNonce(address(smartAccount), 0);
        bytes32 hash = keccak256(
            abi.encode(
                address(smartAccount),
                nonce,
                address(usdc),
                MAX_TOKEN_COST,
                VALID_UNTIL,
                block.chainid,
                address(paymaster)
            )
        );
        bytes32 ethSigned = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n32", hash)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBADBAD, ethSigned);
        bytes memory sig = abi.encodePacked(r, s, v);

        bytes memory pmd = _buildPaymasterAndData(
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL,
            sig
        );
        PackedUserOperation memory userOp = _buildUserOp(
            _defaultCallData(),
            pmd
        );

        uint256 validationData = _validate(userOp);
        assertEq(validationData & SIG_FAILED_MASK, 1);
    }

    function testTamperedMaxCostFailsSignature() public {
        uint256 nonce = entryPoint.getNonce(address(smartAccount), 0);
        // Sign for MAX_TOKEN_COST, but encode a different value
        bytes memory sig = _signPaymasterApproval(
            address(smartAccount),
            nonce,
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL
        );
        bytes memory pmd = _buildPaymasterAndData(
            address(usdc),
            MAX_TOKEN_COST + 1,
            VALID_UNTIL,
            sig
        );
        PackedUserOperation memory userOp = _buildUserOp(
            _defaultCallData(),
            pmd
        );

        uint256 validationData = _validate(userOp);
        assertEq(validationData & SIG_FAILED_MASK, 1);
    }

    // ---------- token gating ----------

    function testUnsupportedTokenReverts() public {
        ERC20Mock dai = new ERC20Mock();
        uint256 nonce = entryPoint.getNonce(address(smartAccount), 0);
        bytes memory sig = _signPaymasterApproval(
            address(smartAccount),
            nonce,
            address(dai),
            MAX_TOKEN_COST,
            VALID_UNTIL
        );
        bytes memory pmd = _buildPaymasterAndData(
            address(dai),
            MAX_TOKEN_COST,
            VALID_UNTIL,
            sig
        );
        PackedUserOperation memory userOp = _buildUserOp(
            _defaultCallData(),
            pmd
        );

        vm.prank(address(entryPoint));
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC20Paymaster.ERC20Paymaster__UnsupportedToken.selector,
                address(dai)
            )
        );
        paymaster.validatePaymasterUserOp(userOp, bytes32(0), 0);
    }

    function testRemovedTokenReverts() public {
        vm.prank(paymaster.owner());
        paymaster.removeToken(address(usdc));

        uint256 nonce = entryPoint.getNonce(address(smartAccount), 0);
        bytes memory sig = _signPaymasterApproval(
            address(smartAccount),
            nonce,
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL
        );
        bytes memory pmd = _buildPaymasterAndData(
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL,
            sig
        );
        PackedUserOperation memory userOp = _buildUserOp(
            _defaultCallData(),
            pmd
        );

        vm.prank(address(entryPoint));
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC20Paymaster.ERC20Paymaster__UnsupportedToken.selector,
                address(usdc)
            )
        );
        paymaster.validatePaymasterUserOp(userOp, bytes32(0), 0);
    }

    // ---------- gas limit abuse ----------

    function _userOpWithGasLimits(
        uint128 verificationGasLimit,
        uint128 callGasLimit
    ) internal view returns (PackedUserOperation memory) {
        uint256 nonce = entryPoint.getNonce(address(smartAccount), 0);
        bytes memory sig = _signPaymasterApproval(
            address(smartAccount),
            nonce,
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL
        );
        bytes memory pmd = _buildPaymasterAndData(
            address(usdc),
            MAX_TOKEN_COST,
            VALID_UNTIL,
            sig
        );
        PackedUserOperation memory userOp = _buildUserOp(
            _defaultCallData(),
            pmd
        );
        userOp.accountGasLimits = bytes32(
            (uint256(verificationGasLimit) << 128) | uint256(callGasLimit)
        );
        return userOp;
    }

    function testCallGasLimitTooHighReverts() public {
        PackedUserOperation memory userOp = _userOpWithGasLimits(
            400_000,
            1_000_000
        );

        vm.prank(address(entryPoint));
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC20Paymaster.ERC20Paymaster__GasTooHigh.selector,
                uint128(1_000_000),
                uint128(400_000)
            )
        );
        paymaster.validatePaymasterUserOp(userOp, bytes32(0), 0);
    }

    function testVerificationGasLimitTooHighReverts() public {
        PackedUserOperation memory userOp = _userOpWithGasLimits(
            500_000,
            400_000
        );

        vm.prank(address(entryPoint));
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC20Paymaster.ERC20Paymaster__GasTooHigh.selector,
                uint128(400_000),
                uint128(500_000)
            )
        );
        paymaster.validatePaymasterUserOp(userOp, bytes32(0), 0);
    }

    function testGasLimitsJustUnderPasses() public {
        PackedUserOperation memory userOp = _userOpWithGasLimits(
            499_999,
            999_999
        );

        uint256 validationData = _validate(userOp);
        assertEq(validationData & SIG_FAILED_MASK, 0);
    }
}
