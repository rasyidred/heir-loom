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

All phases build incrementally on the same file: `src/ethereum/Erc20Paymaster.sol`.
No new files are created — the contract grows in place through each phase.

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

Both are already provided by `BasePaymaster` (via `Stakeable`). Call these once after deployment:

```solidity
paymaster.deposit{value: 1 ether}();           // fund ETH deposit
paymaster.addStake{value: 0.1 ether}(1 days);  // add stake, 1 day unstake delay
```

Owner controls (all inherited — no code needed in `ERC20Paymaster`):

| Function                 | Description                   |
| ------------------------ | ----------------------------- |
| `deposit()`              | Add ETH deposit to EntryPoint |
| `withdrawTo(to, amount)` | Withdraw ETH deposit          |
| `addStake(delay)`        | Add ETH stake                 |
| `unlockStake()`          | Begin unstake cooldown        |
| `withdrawStake(to)`      | Withdraw stake after delay    |

---

## Phase 2 — Add Balance Validation

> **Location:** `_validatePaymasterUserOp` — add after the allowance check.

```solidity
require(
    token.balanceOf(userOp.sender) >= maxTokenCost,
    "insufficient balance"
);
```

---

## Phase 3 — Safer Cost Handling (explicit maxCost use)

> **Location:** `_validatePaymasterUserOp` — add before the allowance and balance checks.

```solidity
uint256 maxTokenCost =
    (maxCost * tokenPricePerEth) / PRICE_DENOMINATOR;

require(maxTokenCost > 0, "invalid cost");
```

---

## Phase 4 — Safe postOp Handling

> **Location:** `_postOp` — replace the bare `token.transferFrom` call.

```solidity
bool success = token.transferFrom(
    sender,
    address(this),
    actualTokenCost
);

require(success, "token transfer failed");
```

---

## Phase 5 — Skipped

Redundant — Phase 6 enforces token validity via `supportedTokens` mapping,
which is stricter than a single immutable address.

---

## Phase 6 — Multi-Token Support (USDC + USDT)

> **Location:** Contract-level storage + new functions. Update `_validatePaymasterUserOp`
> and `_postOp` to use `getTokenCost(token, cost)` instead of the single-token formula.
> Remove `tokenPricePerEth` and `PRICE_DENOMINATOR` — replaced by per-token Chainlink feeds.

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

> **Location:** `_validatePaymasterUserOp` — replace direct `userOp.sender` / `maxCost`
> usage with decoded values from `userOp.paymasterAndData[84:]`.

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

> **Location:** Add `verifyingSigner` storage at contract level. Inside
> `_validatePaymasterUserOp`, decode the signature from `paymasterAndData[84:]` and
> verify it. Update the return to use `_packValidationData(false, validUntil, 0)`
> instead of a bare `0`.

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

> **Location:** `_validatePaymasterUserOp` — add at the top before cost calculations.
> In v0.7 the gas fields are packed inside `accountGasLimits` (bytes32) — unpack first:

```solidity
uint128 verificationGasLimit = uint128(uint256(userOp.accountGasLimits) >> 128);
uint128 callGasLimit = uint128(uint256(userOp.accountGasLimits));

require(callGasLimit < 1_000_000, "gas too high");
require(verificationGasLimit < 500_000, "verification gas too high");
```

### Owner Controls

> **Location:** New top-level functions on `ERC20Paymaster`. `withdrawToken` replaces
> the single-token version from Phase 6 — already added there.

```solidity
function addToken(address token, address feed, uint8 decimals) external onlyOwner { ... }
function removeToken(address token) external onlyOwner { ... }
function withdrawToken(address token, address to, uint256 amount) external onlyOwner { ... }
```

These are already defined in Phase 6. No additional owner controls needed.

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

Test file: `test/ERC20PaymasterTest.t.sol`

## Tier 1 — Security-critical

**Signature validation (`_validateSignature`)**
- Valid signer → `validationData` has `sigFailed = false`
- Wrong signer → `validationData` has `sigFailed = true`
- Tampered fields (change `maxTokenCost` after signing) → sig fails
- Expired `validUntil` → EntryPoint rejects (test via `handleOps`)
- Replay: same signature, different nonce → sig fails (nonce bound)

**Token gating**
- Unsupported token → reverts `UnsupportedToken`
- Removed token (was supported, then `removeToken`) → reverts

**Gas limit abuse**
- `callGasLimit >= 1_000_000` → reverts `GasTooHigh`
- `verificationGasLimit >= 500_000` → reverts `GasTooHigh`
- Both just under limits → passes

## Tier 2 — Financial correctness

**Price feed (`getTokenCost`)**
- Correct math: known ETH cost + known ETH/USD price → expected USDC amount (with 110% buffer)
- Stale price (>1 hour) → reverts `stale price`
- Zero / negative price → reverts `invalid price`

**postOp charging**
- `opSucceeded` → `transferFrom` called with correct `actualTokenCost`
- `opReverted` → still charges (gas was spent)
- `postOpReverted` → returns early, no charge (prevents infinite loop)
- Insufficient allowance at postOp time → reverts `TransferFailed`

**Balance / Allowance checks in validation**
- Insufficient allowance → reverts `InsufficientAllowance`
- Insufficient balance → reverts `InsufficientBalance`
- `maxTokenCost = 0` → reverts `InvalidCost`

## Tier 3 — Access control

- `addToken` / `removeToken` / `setVerifyingSigner` / `withdrawToken` — only owner
- Non-owner calls → reverts
- `withdrawToken` transfers correct amount to correct address

## Tier 4 — Integration (end-to-end)

- SmartAccount executes a mint via EntryPoint, paymaster sponsors gas, USDC deducted from user
- Same flow with USDT — both tokens work

## Mocks

- `ERC20Mock` — from OpenZeppelin (`@openzeppelin/contracts/mocks/token/ERC20Mock.sol`)
- `MockV3Aggregator` — from Chainlink (`lib/chainlink-brownie-contracts/contracts/src/v0.8/tests/MockV3Aggregator.sol`)
- Signer keypair — use `vm.sign()` with test private key

---

# Verification

```bash
forge test --match-path test/ERC20PaymasterTest.t.sol -vvv
forge test -vvv
```
