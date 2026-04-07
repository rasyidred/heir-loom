# Account Abstraction — ERC-4337 Smart Account + ERC-20 Paymaster

An end-to-end ERC-4337 **v0.7** implementation in Foundry: a minimal smart
contract wallet and an ERC-20 paymaster that lets users pay gas in stablecoins
(USDC / USDT) instead of ETH.

This repo serves **two purposes**:

1. **Learning artifact** — a from-scratch paymaster + smart account, written
   incrementally through 9 phases, with full tests and architecture docs. Read
   it to understand exactly what every byte of `paymasterAndData` is doing.
2. **Reference for shipping a real paymaster** — the architecture, backend
   flow, and trade-off analysis are reused unchanged whether you ship the
   contracts in this repo or fork an audited one (recommended).

> **For production**, this README ends with a concrete 2-week ship plan that
> uses **audited contracts** (Pimlico's `SingletonPaymaster`) instead of the
> hand-written ones in `src/`. See [Ship Plan](#ship-plan-2-weeks).

---

## Table of contents

- [What's in here](#whats-in-here)
- [Stack](#stack)
- [Quick start](#quick-start)
- [Architecture & Flow](#architecture--flow)
- [Implementation Phases](#implementation-phases) — the 9-phase incremental build
- [Testing](#testing)
- [Self-Hosting & Cost Analysis](#self-hosting--cost-analysis)
- [Risk Options](#risk-options)
- [Ship Plan (2 weeks)](#ship-plan-2-weeks)
- [References](#references)

---

## What's in here

| Path | Purpose |
|---|---|
| [`src/ethereum/SmartAccount.sol`](src/ethereum/SmartAccount.sol) | Minimal ERC-4337 account — owner-controlled execution, ECDSA signature validation, EntryPoint prefund handling |
| [`src/ethereum/Erc20Paymaster.sol`](src/ethereum/Erc20Paymaster.sol) | Multi-token paymaster — Chainlink-priced gas, backend-signed approvals, replay-safe hash, token allow-list |
| [`test/Base.t.sol`](test/Base.t.sol) | Shared paymaster test setup (EntryPoint, mocks, helpers for signing UserOps) |
| [`test/ERC20PaymasterSecurity.t.sol`](test/ERC20PaymasterSecurity.t.sol) | Tier 1 — security-critical tests (signatures, token gating, gas limits) |
| [`test/SmartAccountTest.t.sol`](test/SmartAccountTest.t.sol) | Smart account validation + execution tests |
| [`script/`](script/) | Deploy + UserOp-building scripts for local Anvil and testnets |

## Stack

- **Solidity** 0.8.30
- **Foundry** (forge, anvil)
- **ERC-4337 v0.7** — `PackedUserOperation`, singleton EntryPoint at
  `0x0000000071727De22E5E9d8BAf0edAc6f37da032`
- **OpenZeppelin** contracts (Ownable, ECDSA, MessageHashUtils, IERC20)
- **Chainlink** price feeds for gas-cost conversion
- **account-abstraction** reference implementation (`BasePaymaster`, `IAccount`)

> **v0.7 only.** This codebase targets ERC-4337 **v0.7** (`PackedUserOperation`).
> Do **not** mix with v0.6 (`UserOperation`) — different function signatures,
> gas-field encoding, and `paymasterAndData` layout. v0.8 is out but ecosystem
> tooling and audited contracts are still catching up — see [Ship Plan](#ship-plan-2-weeks)
> for why a production launch should target v0.7.

## Quick start

```bash
forge install
forge build
forge test -vvv
```

## Goals

1. Build a working ERC-4337 smart account on Ethereum
2. Build a multi-token ERC-20 paymaster with backend-signed sponsorship
3. Deploy and send UserOps through the full stack
   (account → bundler → EntryPoint → paymaster)
4. Document the architecture, backend flow, and cost trade-offs so this repo
   is a reference for shipping a real paymaster — not just a tutorial

---

# Architecture & Flow

## High-level architecture

```
┌──────────────┐         ┌──────────────┐         ┌──────────────────┐
│   Frontend   │◄───────►│   Backend    │◄───────►│  Bundler (RPC)   │
│  (dApp/UI)   │         │  (signer)    │         │  e.g. Pimlico    │
└──────┬───────┘         └──────┬───────┘         └────────┬─────────┘
       │                        │                          │
       │                        │ verifyingSigner          │ eth_sendUserOperation
       │                        │ private key              │
       │                        ▼                          ▼
       │                  ┌──────────┐            ┌─────────────────┐
       │                  │  Price   │            │   EntryPoint    │
       │                  │  Oracle  │            │   (on-chain)    │
       │                  └──────────┘            └────────┬────────┘
       │                                                   │
       │                                          ┌────────┴─────────┐
       │                                          ▼                  ▼
       │                                  ┌──────────────┐  ┌────────────────┐
       │                                  │ SmartAccount │  │  ERC20Paymaster│
       │                                  │ (user's AA)  │  │  (sponsors gas)│
       │                                  └──────────────┘  └────────────────┘
```

## End-to-end UserOp flow (with sponsorship)

```
USER          FRONTEND        BACKEND        BUNDLER       ENTRYPOINT     SMARTACCOUNT    PAYMASTER     USDC
 │               │              │               │               │               │             │          │
 │ click "mint"  │              │               │               │               │             │          │
 ├──────────────►│              │               │               │               │             │          │
 │               │ 1. build callData (execute(target, 0, mintCalldata))         │             │          │
 │               │              │               │               │               │             │          │
 │               │ 2. eth_estimateUserOperationGas               │               │             │          │
 │               ├─────────────────────────────►│               │               │             │          │
 │               │              │               │               │               │             │          │
 │               │ 3. POST /sponsor {userOp, token: USDC}        │               │             │          │
 │               ├─────────────►│               │               │               │             │          │
 │               │              │ 4. read price feed            │               │             │          │
 │               │              │    compute maxTokenCost       │               │             │          │
 │               │              │ 5. sign hash:                 │               │             │          │
 │               │              │  H(sender, nonce, token,      │               │             │          │
 │               │              │    maxTokenCost, validUntil,  │               │             │          │
 │               │              │    chainid, paymasterAddr)    │               │             │          │
 │               │              │               │               │               │             │          │
 │               │ 6. {paymasterAndData, maxTokenCost, validUntil, sig}         │             │          │
 │               │◄─────────────┤               │               │               │             │          │
 │               │              │               │               │               │             │          │
 │               │ 7. user signs UserOp with owner key          │               │             │          │
 │◄──────────────┤              │               │               │               │             │          │
 │ sign popup    │              │               │               │               │             │          │
 ├──────────────►│              │               │               │               │             │          │
 │               │              │               │               │               │             │          │
 │               │ 8. eth_sendUserOperation(signedUserOp)        │               │             │          │
 │               ├─────────────────────────────►│               │               │             │          │
 │               │              │               │ 9. simulate   │               │             │          │
 │               │              │               │    handleOps()│               │             │          │
 │               │              │               ├──────────────►│               │             │          │
 │               │              │               │               │               │             │          │
 │               │              │               │               │ ── VALIDATION PHASE ──     │          │
 │               │              │               │               │ 10. validateUserOp()       │          │
 │               │              │               │               ├──────────────►│             │          │
 │               │              │               │               │               │ check ECDSA │          │
 │               │              │               │               │◄──────────────┤ (owner sig) │          │
 │               │              │               │               │               │             │          │
 │               │              │               │               │ 11. validatePaymasterUserOp()         │
 │               │              │               │               ├────────────────────────────►│ check:   │
 │               │              │               │               │               │             │ -gasLims │
 │               │              │               │               │               │             │ -tokenOK │
 │               │              │               │               │               │             │ -allow   ├─►│
 │               │              │               │               │               │             │ -balance │  │
 │               │              │               │               │               │             │ -sig     │  │
 │               │              │               │               │◄────────────────────────────┤          │  │
 │               │              │               │               │ context, validUntil         │          │  │
 │               │              │               │               │                             │          │  │
 │               │              │               │               │ ── EXECUTION PHASE ──       │          │  │
 │               │              │               │               │ 12. execute(target, 0, mintCalldata)  │  │
 │               │              │               │               ├──────────────►│             │          │  │
 │               │              │               │               │               │ low-level call to NFT │  │
 │               │              │               │               │◄──────────────┤             │          │  │
 │               │              │               │               │                             │          │  │
 │               │              │               │               │ ── POSTOP PHASE ──          │          │  │
 │               │              │               │               │ 13. postOp(mode, ctx, actualGasCost)  │  │
 │               │              │               │               ├────────────────────────────►│          │  │
 │               │              │               │               │               │             │ getTokenCost(actual)
 │               │              │               │               │               │             │ transferFrom──►│
 │               │              │               │               │               │             │ user → pm│  │
 │               │              │               │               │◄────────────────────────────┤          │  │
 │               │              │               │ tx mined      │                             │          │  │
 │               │              │               │◄──────────────┤                             │          │  │
 │               │ 14. userOpHash receipt                       │                             │          │  │
 │               │◄─────────────────────────────┤               │                             │          │  │
 │ "minted!"     │              │               │               │                             │          │  │
 │◄──────────────┤              │               │               │                             │          │  │
```

## What lives where

| Layer | Component | Responsibility |
|---|---|---|
| **Frontend** | dApp UI | Build `callData`, prompt user to sign UserOp with their owner key, send to bundler |
| **Backend** | Sponsorship API | Reads price feed, decides if user is allowed, signs the paymaster approval hash with `verifyingSigner` private key |
| **Backend** | Key management | `verifyingSigner` private key in HSM/KMS — **never** in frontend, never in repo |
| **Bundler** | Pimlico/Alchemy/etc | Simulates UserOp, batches into `handleOps`, submits to EntryPoint, pays gas in ETH |
| **On-chain** | EntryPoint (singleton) | Validates account + paymaster, executes call, charges paymaster's deposit |
| **On-chain** | SmartAccount | User's wallet — owns assets, validates owner signature |
| **On-chain** | ERC20Paymaster | Holds ETH deposit at EntryPoint, charges user in tokens after execution |
| **On-chain** | Chainlink feed | Provides ETH/USD price for cost calculation |

## Pre-flight setup (one-time)

```
Owner deploys paymaster
        ↓
paymaster.deposit{value: X ETH}()         ← funds gas reimbursement
        ↓
paymaster.addStake{value: Y ETH}(1 days)  ← bundler reputation requirement
        ↓
paymaster.addToken(USDC, ETH/USD feed, 6) ← register supported token
        ↓
paymaster.setVerifyingSigner(backendAddr) ← authorize backend signer
        ↓
User one-time: smartAccount.execute(USDC, 0, approve(paymaster, MAX))
```

## Key insight: "Who pays whom"

```
1. Bundler pays ETH gas to miners       ← out of bundler's pocket
2. EntryPoint reimburses bundler in ETH ← from paymaster's deposit
3. Paymaster deposit decreases          ← that's the paymaster's loss
4. Paymaster pulls USDC from user       ← that's the recovery
5. Owner withdraws USDC via withdrawToken ← profit (or break-even)
```

The paymaster is essentially **fronting ETH and accepting USDC** — same business
model as a currency exchange. The 10% `BUFFER_BPS` is the spread / safety margin
against gas price volatility between validation and `postOp`.

---

# Implementation Phases

> **This section documents the from-scratch build of `Erc20Paymaster.sol`.**
> The contract grows incrementally through 9 phases, all in the same file. Use
> this as a reading guide to understand each design decision in isolation.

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

> Register USDC and USDT after deployment by calling `addToken` for each with their
> respective Chainlink ETH/USD (or token/USD) feed addresses and `decimals = 6`.

---

## Phase 7 — Structured paymasterAndData

> **Location:** `_validatePaymasterUserOp` — replace direct `userOp.sender` / `maxCost`
> usage with decoded values from `userOp.paymasterAndData[52:]`.

In v0.7, `paymasterAndData` layout is:

```
[0:20]   paymaster address               (20 bytes)
[20:36]  paymasterVerificationGasLimit   (uint128, 16 bytes)
[36:52]  paymasterPostOpGasLimit         (uint128, 16 bytes)
[52:]    custom data
```

Your custom data starts at offset 52, not 20. (`uint128` packs into 16 bytes,
not 32 — the gas-limit fields are tightly packed, not abi-encoded.)

### Encoding (off-chain)

```solidity
abi.encode(
    address(token),
    uint256 maxTokenCost
);
// prepend to paymasterAndData at offset 52
```

### Decoding (on-chain)

```solidity
(address tokenFromData, uint256 maxTokenCost) =
    abi.decode(userOp.paymasterAndData[52:], (address, uint256));

require(tokenFromData == address(token), "token mismatch");
```

---

## Phase 8 — Signature-Based Authorization (Replay-Safe)

> **Location:** Add `verifyingSigner` storage at contract level. Inside
> `_validatePaymasterUserOp`, decode the signature from `paymasterAndData[52:]` and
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

### Extended Encoding (off-chain, at offset 52)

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
    MessageHashUtils.toEthSignedMessageHash(hash),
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

`addToken`, `removeToken`, `withdrawToken`, `setVerifyingSigner` are all defined
in earlier phases. No additional owner controls needed.

---

# Testing

Tests are organized into tiered files all sharing [`test/Base.t.sol`](test/Base.t.sol)
as setup, so each tier can be run in isolation.

```
test/
  Base.t.sol                          ← shared paymaster fixtures + helpers
  ERC20PaymasterSecurity.t.sol        ← Tier 1 (DONE)
  ERC20PaymasterFinancial.t.sol       ← Tier 2 (TODO)
  ERC20PaymasterAccessControl.t.sol   ← Tier 3 (TODO)
  ERC20PaymasterIntegration.t.sol     ← Tier 4 (TODO)
  SmartAccountTest.t.sol              ← smart account validation + execution
```

## Tier 1 — Security-critical ✅

**Signature validation (`_validateSignature`)**
- Valid signer → `validationData` has `sigFailed = false`
- Wrong signer → `validationData` has `sigFailed = true`
- Tampered fields (change `maxTokenCost` after signing) → sig fails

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
- Expired `validUntil` → EntryPoint rejects (test via `handleOps`)

## Mocks

- `ERC20Mock` — from OpenZeppelin (`@openzeppelin/contracts/mocks/token/ERC20Mock.sol`)
- `MockV3Aggregator` — from Chainlink (`lib/chainlink-brownie-contracts/contracts/src/v0.8/tests/MockV3Aggregator.sol`)
- Signer keypair — use `vm.sign()` with test private key

## Run

```bash
forge test -vvv                                                  # all
forge test --match-path test/ERC20PaymasterSecurity.t.sol -vvv   # tier 1
```

---

# Self-Hosting & Cost Analysis

You can run the entire ERC-4337 stack yourself with **zero SaaS subscriptions**.
The EntryPoint is a singleton already deployed at
`0x0000000071727De22E5E9d8BAf0edAc6f37da032` on every major chain — just use it.

## What you self-host

| Component | Self-host? | Notes |
|---|---|---|
| **Paymaster contract** | Yes (this repo) | Deploy + fund. **For prod, use audited.** |
| **SmartAccount contract** | Yes (this repo) | Deploy per user. **For prod, use audited.** |
| **Backend signer** | Yes — easy | ~200 LOC Node/Go service holding `verifyingSigner` key. Signs approval hashes. |
| **Frontend** | Yes — easy | viem/ethers + `permissionless.js`, or build the UserOp manually. |
| **Bundler** | Yes — harder | Open-source options below. |
| **EntryPoint** | No — singleton | Already deployed everywhere. |

## Open-source bundlers

| Bundler | Lang | Repo |
|---|---|---|
| `rundler` (Alchemy) | Rust | github.com/alchemyplatform/rundler |
| `silius` | Rust | github.com/silius-rs/silius |
| `skandha` (Etherspot) | TypeScript | github.com/etherspot/skandha |
| `voltaire` (Candide) | Python | github.com/candidelabs/voltaire |

All MIT/Apache. Run on your own server, point at your own Ethereum RPC.

## Recurring costs (full self-host)

| Cost | Amount |
|---|---|
| Ethereum RPC (Infura/Alchemy free tier or self-hosted geth) | $0–$50/mo |
| VPS for bundler + backend signer | $5–20/mo |
| Bundler EOA gas float (working capital — gets reimbursed) | ~0.5 ETH |
| Paymaster ETH deposit + stake on EntryPoint | Whatever you sponsor |
| Contract audit | $20k–150k (the real cost) |

The infrastructure is essentially free. The expensive part is **trusting your own
contract code with real money** — which is why most teams self-host the bundler
and backend but use audited contracts.

## Trade-offs

**Self-hosting bundler downsides**
- 24/7 uptime: monitoring, alerting, top-ups
- Single point of failure unless you run multiple
- No public-mempool peering by default
- Handle reorgs, gas spikes, stuck txs yourself

**Self-writing the paymaster contract downsides**
- Bugs = drained ETH deposit
- No audit = unknown attack surface
- Maintenance as ERC-4337 evolves (v0.7 → v0.8 → …)

---

# Risk Options

Ordered from lowest to highest risk:

| # | Option | Contract risk | Ops risk | Vendor risk | $ cost | When to pick |
|---|---|---|---|---|---|---|
| 1 | **Hosted paymaster** (Pimlico Gas Manager, Alchemy, Biconomy, ZeroDev) | None | None | High | Per-tx fees | Validating demand. Smallest team. |
| 2 | **Audited contract + self-host backend + hosted bundler** (Pimlico's `SingletonPaymaster`) | Very low | Medium | Low | Bundler fees | **Recommended for shipping.** Full control of policy, no contract risk. |
| 3 | **Own contract, audited** | Low | Medium | None | $20k–150k audit | Custom business logic that doesn't fit existing paymasters. |
| 4 | **Own contract, unaudited** | High | Medium | None | Free | Testnet / learning only. Don't ship with real money. |

> **MetaMask's "pay gas with USDC"** is a wallet feature operated by ConsenSys.
> No public API, only works inside MetaMask Smart Accounts. It's a competitor /
> reference implementation, **not a building block you can integrate**.

---

# Ship Plan (2 weeks)

> **Premise:** you have 2 weeks, you want to ship to mainnet, and you want to
> minimize risk. Below is a concrete plan that uses **audited contracts**
> (Pimlico's `SingletonPaymaster`) and treats the contracts in this repo as
> reference / learning artifacts only.

## Decision: stay on v0.7

v0.8 is out and brings EIP-7702 + EIP-712 typed signatures, but tooling, audited
paymasters, and bundler infra are still catching up. For a 2-week ship, **v0.7
gives you the most mature stack**. Plan a v0.8 migration as a follow-up.

## What to cut

| Cut | Why it's safe |
|---|---|
| ❌ Hand-written `Erc20Paymaster.sol` | Use audited `SingletonPaymaster`. Keep this repo as docs. |
| ❌ Hand-written `SmartAccount.sol` | Use Kernel / Safe / SimpleAccount (audited). |
| ❌ Self-hosted bundler | Pimlico/Alchemy free tier. Switch later if needed. |
| ❌ EIP-7702 / v0.8 | Tooling not mature enough for a 2-week ship. |
| ❌ Audit | You're not deploying your own contracts → nothing to audit. |
| ❌ Custom price feed logic | `SingletonPaymaster` handles this. |
| ❌ Multi-token at launch | Ship USDC only. Add USDT in a follow-up. |

## What carries over from this repo

- **Deep understanding of every layer** — when `SingletonPaymaster` reverts on
  testnet, you'll know exactly why because you wrote the same logic.
- **Test infrastructure** ([`test/Base.t.sol`](test/Base.t.sol)) — adapt to test
  your integration with `SingletonPaymaster`.
- **Architecture / flow docs** — directly reusable as project documentation.
- **Backend signer design** — the hash you sign is essentially the same; just
  match `SingletonPaymaster`'s expected format.

## Week 1 — Wire it up on testnet

**Day 1–2: Decide scope, pick stack**
- Target chain: pick **one** (Base or Arbitrum — cheap gas, mature AA support)
- Bundler: Pimlico free tier (zero setup)
- Paymaster contract: **fork Pimlico's `SingletonPaymaster`** (audited, v0.7, ERC-20 mode built-in)
- Smart account: Kernel, Safe, or SimpleAccount (audited)
- Frontend SDK: `permissionless.js` (handles UserOp construction, signing, bundler RPC)

**Day 3–4: Deploy + fund on testnet**
- Deploy `SingletonPaymaster` to Sepolia / Base Sepolia
- Fund ETH deposit + stake on EntryPoint
- Configure supported tokens (USDC testnet)
- Set `verifyingSigner` address

**Day 5–7: Backend signer**
- Tiny Express/Fastify service, ~150 LOC
- `POST /sponsor` → reads UserOp, checks policy (rate limit, allowlist), signs the approval hash, returns `paymasterAndData`
- Key in env var for now (move to KMS in week 2)
- Deploy to Railway/Fly.io ($5/mo)

## Week 2 — Frontend, harden, mainnet

**Day 8–10: Frontend integration**
- React + viem + `permissionless.js`
- Connect wallet → derive smart account → build UserOp → call your `/sponsor` → submit via Pimlico bundler
- One end-to-end happy path: user clicks button, transaction lands, USDC deducted

**Day 11–12: Harden**
- Move signer key to AWS KMS / GCP KMS / Turnkey
- Add basic rate limiting + allowlist on backend
- Add monitoring: Sentry on backend, alerts on bundler errors
- Test all failure modes: insufficient balance, expired signature, wrong chain

**Day 13: Mainnet deploy**
- Deploy `SingletonPaymaster` to mainnet
- Fund with **small** initial deposit (0.1 ETH max)
- Cap per-user spend in backend logic
- Soft launch to a few test users

**Day 14: Buffer**
- You will need this. Something will break.

## After ship

- Add USDT support
- Migrate signer key to HSM
- Add alerting on deposit balance + bundler EOA balance
- Investigate self-hosting bundler if costs justify it
- Plan v0.8 / EIP-7702 migration

---

# References

## ERC-4337 v0.7
- Spec: https://eips.ethereum.org/EIPS/eip-4337
- Reference impl: https://github.com/eth-infinitism/account-abstraction
- EntryPoint singleton: `0x0000000071727De22E5E9d8BAf0edAc6f37da032`
- `BasePaymaster`: `lib/account-abstraction/contracts/core/BasePaymaster.sol`

## Audited paymasters & accounts
- Pimlico `SingletonPaymaster`: https://github.com/pimlicolabs/singleton-paymaster
- Kernel (ZeroDev): https://github.com/zerodevapp/kernel
- Safe: https://github.com/safe-global/safe-smart-account
- OpenZeppelin community-contracts (experimental): https://github.com/OpenZeppelin/openzeppelin-community-contracts

## SDKs & infra
- `permissionless.js` (Pimlico SDK): https://github.com/pimlicolabs/permissionless.js
- viem: https://viem.sh
- Pimlico bundler / paymaster: https://www.pimlico.io
- Alchemy Account Kit: https://www.alchemy.com/account-kit
- Bundlers (open-source): `rundler`, `silius`, `skandha`, `voltaire` (links above)

## Standards related to v0.8
- EIP-7702 (EOA → temporary smart account): https://eips.ethereum.org/EIPS/eip-7702
- EIP-712 (typed structured data signing): https://eips.ethereum.org/EIPS/eip-712
