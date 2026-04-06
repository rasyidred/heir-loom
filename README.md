# About

1. Create a basic AA on Ethereum
2. Create a basic AA on zkSync
3. Deploy and send a userOp/transaction through them

---

# Plan: ERC20 Paymaster (Pay Gas with USDC)

## Context

Replicate MetaMask's Paymaster feature — users pay transaction gas fees in USDC instead of ETH.

> **Note:** This codebase uses ERC-4337 **v0.7** (`PackedUserOperation`). All code below is written for v0.7. Do not use v0.6 (`UserOperation`) — it has a different function signature, gas field encoding, and `paymasterAndData` layout.

---

# Implementation Phases (with Code)

---

## Phase 1 — Minimal Paymaster (Baseline)

### Contract Skeleton

```solidity
contract ERC20Paymaster is BasePaymaster {
    IERC20 public immutable token;
    uint256 public tokenPricePerEth;
    uint256 public constant PRICE_DENOMINATOR = 1e18;

    constructor(
        IEntryPoint _entryPoint,
        IERC20 _token,
        uint256 _price
    ) BasePaymaster(_entryPoint, msg.sender) {
        token = _token;
        tokenPricePerEth = _price;
    }
}
```

### Validation (minimal)

```solidity
// v0.7 signature: PackedUserOperation, not UserOperation
function _validatePaymasterUserOp(
    PackedUserOperation calldata userOp,
    bytes32,
    uint256 maxCost
) internal override returns (bytes memory context, uint256 validationData) {
    uint256 maxTokenCost =
        (maxCost * tokenPricePerEth) / PRICE_DENOMINATOR;

    require(
        token.allowance(userOp.sender, address(this)) >= maxTokenCost,
        "insufficient allowance"
    );

    context = abi.encode(userOp.sender, maxTokenCost);
    return (context, 0);
}
```

### postOp

```solidity
// mode must be handled — EntryPoint passes one of three states:
//   opSucceeded     → execution succeeded, charge normally
//   opReverted      → execution reverted, still charge (gas was spent)
//   postOpReverted  → this postOp itself failed on a previous call; handle carefully
function _postOp(
    PostOpMode mode,
    bytes calldata context,
    uint256 actualGasCost,
    uint256 actualUserOpFeePerGas
) internal override {
    if (mode == PostOpMode.postOpReverted) {
        // postOp is being retried after a prior failure — skip to avoid infinite revert loop
        return;
    }

    (address sender, ) = abi.decode(context, (address, uint256));

    uint256 actualTokenCost =
        (actualGasCost * tokenPricePerEth) / PRICE_DENOMINATOR;

    token.transferFrom(sender, address(this), actualTokenCost);
}
```

### Deposit & Stake (required before any UserOp can be processed)

The EntryPoint will reject all UserOps unless the Paymaster has:
1. **ETH deposit** — covers the actual gas paid to bundlers
2. **ETH stake** — required for bundler reputation (unstake delay applies)

```solidity
// Call once after deployment
entryPoint.depositTo{value: 1 ether}(address(paymaster));
entryPoint.addStake{value: 0.1 ether}(1 days); // 1 day unstake delay
```

Owner controls to manage funds:

```solidity
function withdrawDeposit(address payable to, uint256 amount) external onlyOwner {
    entryPoint.withdrawTo(to, amount);
}
```

---

## Phase 2 — Add Balance Validation

```solidity
require(
    token.balanceOf(userOp.sender) >= maxTokenCost,
    "insufficient balance"
);
```

Add inside `_validatePaymasterUserOp`.

---

## Phase 3 — Safer Cost Handling (explicit maxCost use)

```solidity
uint256 maxTokenCost =
    (maxCost * tokenPricePerEth) / PRICE_DENOMINATOR;

require(maxTokenCost > 0, "invalid cost");
```

---

## Phase 4 — Safe postOp Handling

```solidity
bool success = token.transferFrom(
    sender,
    address(this),
    actualTokenCost
);

require(success, "token transfer failed");
```

Optional soft-fail version:

```solidity
if (!success) {
    emit TokenPaymentFailed(sender, actualTokenCost);
}
```

---

## Phase 5 — Token Restriction

```solidity
address public immutable trustedToken;

constructor(...) {
    trustedToken = address(_token);
}

require(address(token) == trustedToken, "invalid token");
```

---

## Phase 6 — Multi-Token Support (USDC + USDT)

Support USDC and USDT as payment tokens. Each token has its own Chainlink price feed,
allowing accurate pricing even if one stablecoin depegs. A 10% buffer protects the
Paymaster against gas price spikes between validation and `postOp`.

### Storage

```solidity
mapping(address => bool) public supportedTokens;
mapping(address => AggregatorV3Interface) public tokenPriceFeeds;
mapping(address => uint8) public tokenDecimals;

uint256 public constant STALENESS_THRESHOLD = 1 hours;
uint256 public constant BUFFER_BPS = 11000; // 110% buffer
```

### Cost calculation

```solidity
function getTokenCost(address token, uint256 ethCost) public view returns (uint256) {
    require(supportedTokens[token], "unsupported token");
    (, int256 price,, uint256 updatedAt,) = tokenPriceFeeds[token].latestRoundData();
    require(price > 0, "invalid price");
    require(block.timestamp - updatedAt <= STALENESS_THRESHOLD, "stale price");

    // ETH/USD feed: 8 decimals. USDC/USDT: 6 decimals.
    // tokenCost = ethCost (wei) * ethPriceUSD / 1e8 / 1e(18 - tokenDecimals)
    uint256 rawCost = (ethCost * uint256(price)) / 1e8;
    uint256 normalized = rawCost / (10 ** (18 - tokenDecimals[token]));
    return (normalized * BUFFER_BPS) / 10000;
}
```

### Owner controls

```solidity
function addToken(address token, address feed, uint8 decimals) external onlyOwner {
    supportedTokens[token] = true;
    tokenPriceFeeds[token] = AggregatorV3Interface(feed);
    tokenDecimals[token] = decimals;
}

function removeToken(address token) external onlyOwner {
    supportedTokens[token] = false;
}

function withdrawToken(address token, address to, uint256 amount) external onlyOwner {
    IERC20(token).transfer(to, amount);
}
```

> Register USDC and USDT in the constructor by calling `addToken` for each with their
> respective Chainlink ETH/USD (or token/USD) feed addresses and `decimals = 6`.

---

## Phase 7 — Structured paymasterAndData

In v0.7, `paymasterAndData` layout is:
```
[0:20]   paymaster address      (set by EntryPoint)
[20:52]  paymasterVerificationGasLimit (uint128, packed)
[52:84]  paymasterPostOpGasLimit (uint128, packed)
[84:]    custom data
```

Your custom data starts at offset 84, not 20.

### Encoding (off-chain)

```solidity
abi.encode(
    address(token),
    uint256 maxTokenCost
);
// prepend to paymasterAndData at offset 84
```

### Decoding (on-chain)

```solidity
(address tokenFromData, uint256 maxTokenCost) =
    abi.decode(userOp.paymasterAndData[84:], (address, uint256));

require(tokenFromData == address(token), "token mismatch");
```

---

## Phase 8 — Signature-Based Authorization (Replay-Safe)

The backend signs each UserOp approval. The hash must include `chainid` and
`address(this)` — without them, a valid signature on one chain or contract can be
replayed on another. `userOp.nonce` prevents the same signed approval being reused
by the same sender.

### Storage

```solidity
address public verifyingSigner;
```

### Extended Encoding (off-chain, at offset 84)

```solidity
abi.encode(
    address token,        // which token user pays with
    uint256 maxTokenCost, // max tokens the paymaster may charge
    uint256 validUntil,   // expiry timestamp
    bytes signature       // signer's signature over the hash below
);
```

### Hash + Verify

```solidity
bytes32 hash = keccak256(
    abi.encode(
        userOp.sender,
        userOp.nonce,    // prevents same-user replay
        address(token),  // token being used
        maxTokenCost,
        validUntil,
        block.chainid,   // prevents cross-chain replay
        address(this)    // prevents cross-contract replay
    )
);

address recovered = ECDSA.recover(
    ECDSA.toEthSignedMessageHash(hash),
    signature
);

require(recovered == verifyingSigner, "invalid signature");
require(block.timestamp <= validUntil, "expired");
```

---

## Phase 9 — Production Hardening

### Gas Limits

```solidity
require(userOp.callGasLimit < 1_000_000, "gas too high");
require(userOp.verificationGasLimit < 500_000, "verification gas too high");
```

> In v0.7 these are packed inside `accountGasLimits` (bytes32). Unpack them first:
> ```solidity
> uint128 verificationGasLimit = uint128(uint256(userOp.accountGasLimits) >> 128);
> uint128 callGasLimit = uint128(uint256(userOp.accountGasLimits));
> ```

### Owner Controls

```solidity
function setTokenPrice(uint256 newPrice) external onlyOwner {
    tokenPricePerEth = newPrice;
}

function withdrawToken(address to, uint256 amount)
    external
    onlyOwner
{
    token.transfer(to, amount);
}
```

---

# Flow

```text
User approves USDC or USDT to Paymaster
        ↓
Backend signs pricing + expiry + token + chainid + paymaster addr (Phase 8+)
        ↓
UserOp.paymasterAndData populated (paymaster addr + gas limits + custom data at [84:])
        ↓
Bundler checks Paymaster has sufficient ETH deposit + stake
        ↓
validatePaymasterUserOp() — checks token supported, allowance, balance, signature, expiry
        ↓
Execution (swap, transfer, mint, anything)
        ↓
postOp() — pulls USDC or USDT from user, handles all three PostOpMode cases
```

---

# Testing

## Core

- Pay with token
- Insufficient allowance
- Insufficient balance

## Deposit & Stake

- Paymaster has no deposit → bundler rejects
- Paymaster has deposit but no stake → bundler rejects

## Advanced

- Signature validation
- Expiry
- Gas abuse
- `postOpReverted` mode — ensure no infinite revert loop
- ETH price spike — ensure Paymaster doesn't lose money
- Unsupported token rejected
- Stale price feed rejected
- Cross-chain signature replay rejected
- Cross-contract signature replay rejected
- USDC and USDT both accepted end-to-end

---

# Verification

```bash
forge test --match-path test/ERC20PaymasterTest.t.sol -vvv
forge test -vvv
```
