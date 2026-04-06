//  SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {BasePaymaster} from "@account-abstraction/core/BasePaymaster.sol";
import {IEntryPoint} from "@account-abstraction/interfaces/IEntryPoint.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PackedUserOperation} from "@account-abstraction/interfaces/PackedUserOperation.sol";

contract ERC20Paymaster is BasePaymaster {
    IERC20 public immutable token;
    uint256 public tokenPricePerEth;
    uint256 public constant PRICE_DENOMINATOR = 1e18;

    error ERC20Paymaster__InsufficientAllowance();

    constructor(
        IEntryPoint _entryPoint,
        IERC20 _token,
        uint256 _price
    ) BasePaymaster(_entryPoint, msg.sender) {
        token = _token;
        tokenPricePerEth = _price;
    }

    // v0.7 signature: PackedUserOperation, not UserOperation
    function _validatePaymasterUserOp(
        PackedUserOperation calldata userOp,
        bytes32,
        uint256 maxCost
    )
        internal
        view
        override
        returns (bytes memory context, uint256 validationData)
    {
        uint256 maxTokenCost = (maxCost * tokenPricePerEth) / PRICE_DENOMINATOR;

        if (token.allowance(userOp.sender, address(this)) < maxTokenCost) {
            revert ERC20Paymaster__InsufficientAllowance();
        }

        context = abi.encode(userOp.sender, maxTokenCost);
        return (context, 0);
    }

    // mode must be handled — EntryPoint passes one of three states:
    //   opSucceeded     → execution succeeded, charge normally
    //   opReverted      → execution reverted, still charge (gas was spent)
    //   postOpReverted  → this postOp itself failed on a previous call; handle carefully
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

        (address sender, ) = abi.decode(context, (address, uint256));

        uint256 actualTokenCost = (actualGasCost * tokenPricePerEth) /
            PRICE_DENOMINATOR;

        token.transferFrom(sender, address(this), actualTokenCost);
    }
}
