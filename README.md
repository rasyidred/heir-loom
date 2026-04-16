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

## Why the backend only does one thing

The **only hard requirement** for a backend is that the `verifyingSigner` private
key cannot live on the client device. If it did, anyone could extract it, sign
unlimited paymaster approvals, and drain your ETH deposit.

Everything else — building UserOps, estimating gas, submitting to the bundler —
is just JSON-RPC. Flutter can do all of that directly using `web3dart` + `dio`.
You already understand the UserOp layout from building `Erc20Paymaster.sol` from
scratch. No JS SDK needed.

## Architecture

```
┌──────────────────────────────────────────────────────────────┐
│                        USER'S DEVICE                         │
│                                                              │
│  ┌────────────────────────────────────────────────────────┐  │
│  │                    Flutter App                         │  │
│  │                                                        │  │
│  │  web3dart + dio                                        │  │
│  │  ┌──────────────────────────────────────────────────┐  │  │
│  │  │ 1. encode callData                               │  │  │
│  │  │ 2. build PackedUserOperation (v0.7 layout)       │  │  │
│  │  │ 3. POST /sponsor  → get paymasterAndData         │  │  │
│  │  │ 4. sign UserOp hash (via WalletConnect)          │  │  │
│  │  │ 5. POST Pimlico RPC: eth_sendUserOperation       │  │  │
│  │  │ 6. poll eth_getUserOperationReceipt              │  │  │
│  │  └──────────────────────────────────────────────────┘  │  │
│  │                                                        │  │
│  │  walletconnect_flutter_v2                              │  │
│  │  ┌──────────────────────────────────────────────────┐  │  │
│  │  │ WalletConnect v2 session → user's EOA            │  │  │
│  │  │ signs UserOp hash in user's wallet               │  │  │
│  │  └──────────────────────────────────────────────────┘  │  │
│  └────────────────────────────────────────────────────────┘  │
└───────────────────────┬──────────────────────────────────────┘
                        │
          ┌─────────────┴──────────────┐
          │ POST /sponsor              │ direct JSON-RPC
          ▼                            ▼
┌─────────────────────┐     ┌──────────────────────────┐
│  Signer Backend     │     │   Pimlico Bundler (RPC)  │
│  (~50 LOC)          │     │                          │
│                     │     │  eth_sendUserOperation   │
│  ONLY does:         │     │  eth_estimateUserOpGas   │
│  1. check spend cap │     │  eth_getUserOpReceipt    │
│  2. sign hash       │     └────────────┬─────────────┘
│  3. return pmd      │                  │ handleOps()
│                     │                  │
│  verifyingSigner    │                  │
│  key (KMS)          │                  │
└─────────────────────┘                  │
                          ┌──────────────▼──────────────────────────────────┐
                          │           Ethereum L1 Mainnet                   │
                          │                                                 │
                          │  ┌───────────────────────────────────────────┐  │
                          │  │  EntryPoint (singleton)                   │  │
                          │  │  0x0000000071727De22E5E9d8BAf0edAc6f37da032  │
                          │  └────────┬──────────────────┬───────────────┘  │
                          │           │                  │                  │
                          │           ▼                  ▼                  │
                          │  ┌──────────────┐  ┌────────────────────────┐  │
                          │  │    Kernel    │  │   SingletonPaymaster   │  │
                          │  │ SmartAccount │  │   (Pimlico, audited)   │  │
                          │  │              │  │                        │  │
                          │  │ execute()    │  │ validatePaymaster      │  │
                          │  │ executeBatch │  │ UserOp()               │  │
                          │  └──────┬───────┘  │ postOp() → pull USDC  │  │
                          │         │          └──────────┬─────────────┘  │
                          │         │ call               │ transferFrom    │
                          │         ▼                    ▼                 │
                          │  ┌──────────────┐    ┌─────────────┐          │
                          │  │   Target     │    │    USDC     │          │
                          │  │  Contract    │    │   (ERC-20)  │          │
                          │  │ (swap/our    │    └─────────────┘          │
                          │  │   app/etc)   │                             │
                          │  └──────────────┘                             │
                          │                                               │
                          │  ┌───────────────────────────────────────┐   │
                          │  │  Chainlink ETH/USD                    │   │
                          │  │  0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419│
                          │  └───────────────────────────────────────┘   │
                          └───────────────────────────────────────────────┘
```

## Component responsibilities

| Component | Who owns it | Responsibility |
|---|---|---|
| **Flutter app** | Us | UI, build `PackedUserOperation`, call `/sponsor`, sign via WalletConnect, submit to Pimlico, poll receipt |
| **Signer backend** | Us | The only server-side component. Checks spend caps, signs paymaster approval hash, returns `paymasterAndData`. ~50 LOC. |
| **`verifyingSigner` key** | Us | Lives in KMS on the backend. **Never on client.** Compromise = attacker drains deposit. |
| **Pimlico bundler** | Pimlico | JSON-RPC endpoint Flutter calls directly — simulate, batch, submit `handleOps`, pay gas in ETH |
| **EntryPoint** | eth-infinitism | On-chain singleton — validates account + paymaster, executes call, charges deposit |
| **Kernel smart account** | ZeroDev (audited) | User's on-chain wallet — `execute` / `executeBatch`, validates owner ECDSA signature |
| **SingletonPaymaster** | Pimlico (audited) | Holds ETH deposit, validates approval signature, pulls USDC from user in `postOp` |
| **USDC** | Circle | Token user pays with (`0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48`). User approves paymaster once. |
| **Chainlink ETH/USD** | Chainlink | On-chain price feed (`0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419`) — converts gas cost → USDC |

## Data flow: one sponsored UserOp

```
1. Flutter encodes callData
   └─ e.g. executeBatch([approve(paymaster, MAX), swap(...)])

2. Flutter builds PackedUserOperation (v0.7 layout, using web3dart)
   └─ sender=kernelAccount, nonce, callData, gasLimits, paymasterAndData=empty

3. Flutter → GET Pimlico RPC: eth_estimateUserOperationGas
   └─ fill in gas limits

4. Flutter → POST /sponsor  (our backend, ~50 LOC)
   ├─ check: user daily spend < cap, global daily spend < cap
   ├─ sign H(sender, nonce, USDC, maxTokenCost, validUntil, chainid, paymaster)
   └─ return paymasterAndData

5. Flutter injects paymasterAndData into UserOp

6. Flutter → WalletConnect: sign UserOp hash
   └─ user approves in their wallet → signature

7. Flutter → POST Pimlico RPC: eth_sendUserOperation
   └─ fully signed UserOp submitted

8. Pimlico bundles + calls EntryPoint.handleOps() on L1

9. EntryPoint — VALIDATION PHASE
   ├─ Kernel.validateUserOp() — verifies owner ECDSA signature
   └─ SingletonPaymaster.validatePaymasterUserOp()
       ├─ unpack gas limits from accountGasLimits
       ├─ decode (token, maxTokenCost, validUntil, sig) from paymasterAndData[52:]
       ├─ check USDC allowance + balance ≥ maxTokenCost
       └─ verify backend signature (replay-safe: nonce + chainid + paymaster addr)

10. EntryPoint — EXECUTION PHASE
    └─ Kernel.executeBatch() → target contract calls

11. EntryPoint — POSTOP PHASE
    └─ SingletonPaymaster.postOp()
        ├─ getTokenCost(actualGasCost) via Chainlink ETH/USD
        └─ USDC.transferFrom(user → paymaster)

12. Flutter polls eth_getUserOperationReceipt → shows "done"
```

## Locked scope

| Item | Decision | Notes |
|---|---|---|
| **Goal** | Users of our dApp pay gas in USDC | Our own paymaster, our own users — not MetaMask's feature |
| **Target chain** | **Ethereum L1 mainnet** | Test on Sepolia first |
| **ERC-4337 version** | **v0.7** | v0.8 tooling/audits not mature enough for a 2-week ship |
| **Bundler** | **Pimlico free tier** | Direct JSON-RPC from Flutter. No SDK needed. |
| **Paymaster contract** | **Pimlico `SingletonPaymaster`** (audited, v0.7, ERC-20 mode) | Do NOT ship the hand-written one with real money |
| **Smart account** | **Kernel** (ZeroDev, audited) | `execute` + `executeBatch`, most production-deployed |
| **Token at launch** | **USDC only** (`0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48`) | Add USDT post-ship |
| **Chainlink feed** | ETH/USD on mainnet (`0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419`) | |
| **User actions** | Transfer, swap, contract call to own smart contract | `executeBatch` for approve + swap in one UserOp |
| **Auth** | **WalletConnect v2 only at launch** | In-app key generation post-ship (needs recovery story) |
| **Frontend** | **Flutter** + `web3dart` + `dio` + `walletconnect_flutter_v2` | Builds UserOp + calls Pimlico directly |
| **Backend** | Any language, ~50 LOC | **Only** holds `verifyingSigner` key + spend caps. No JS/permissionless.js needed. |
| **Key storage** | Env var (week 1) → AWS KMS / GCP KMS (week 2) | Never in frontend, never in repo |

## L1 mainnet cost reality

| Item | Estimated cost |
|---|---|
| Deploy `SingletonPaymaster` | ~0.02–0.1 ETH ($60–$300) |
| EntryPoint stake | 0.1 ETH ($300) |
| Initial paymaster ETH deposit | 0.5–1 ETH minimum (~$1,500–$3,000) |
| Cost per sponsored UserOp | ~$5–$30 in gas |
| VPS for backend + bundler EOA float | $5–20/mo + ~0.5 ETH working capital |

**Implication:** every bug on mainnet costs real money. Sepolia must be rock solid
before a single mainnet transaction is attempted.

## What to cut for 2 weeks

| Cut | Why it's safe |
|---|---|
| ❌ Hand-written `Erc20Paymaster.sol` for production | Use audited `SingletonPaymaster`. This repo stays as the learning reference. |
| ❌ Hand-written `SmartAccount.sol` for production | Use Kernel (audited). |
| ❌ Self-hosted bundler | Pimlico free tier. Switch later if volume justifies it. |
| ❌ EIP-7702 / v0.8 | Tooling/audits not mature enough. Plan v0.8 migration post-ship. |
| ❌ Contract audit | Not deploying our own contracts → nothing to audit. |
| ❌ USDT at launch | USDC only. Add USDT in follow-up. |
| ❌ In-app key generation | WalletConnect only at launch. In-app keys need secure storage + recovery flow — 2–3 extra days. |
| ❌ Multi-chain | L1 only. Multichain is a separate project. |

## What carries over from this repo

- **Deep understanding of every layer** — when `SingletonPaymaster` reverts on
  Sepolia, you'll know exactly why because you wrote the same logic.
- **Test infrastructure** ([`test/Base.t.sol`](test/Base.t.sol)) — adapt to test
  your integration with `SingletonPaymaster`.
- **Architecture / flow docs** in this README — directly reusable as technical docs.
- **Backend signer design** — the approval hash is essentially the same shape;
  just match `SingletonPaymaster`'s encoding.

## Week 1 — Wire it up on Sepolia

**Day 1–2: Repo + stack setup**

Two repos:
- `signer-backend` — the one server-side component (~50 LOC). Any language you're
  comfortable with (Go, Python, Node — it's just an HTTP server + ECDSA signing).
- `dapp-flutter` — the Flutter app

Flutter dependencies (`pubspec.yaml`):
```yaml
web3dart: ^2.7.3           # ABI encoding, ECDSA, RPC
dio: ^5.0.0                # HTTP client for Pimlico RPC + backend calls
walletconnect_flutter_v2: ^2.x  # WalletConnect session
convert: ^3.1.1            # hex encoding helpers
```

Backend dependencies (example in Node):
```
fastify  ethers (for keccak256 + signMessage)  dotenv
```

Accounts needed:
- Pimlico API key (free tier): https://dashboard.pimlico.io
- Deployer EOA with Sepolia ETH (use a hardware wallet or a fresh key in a safe place)
- Sepolia USDC: mint from Circle's faucet or use a test ERC-20

**Day 3–4: Deploy + fund on Sepolia**

```bash
# install as a Foundry dependency (same as all other libs in this repo)
forge install pimlicolabs/singleton-paymaster

# add to remappings.txt
echo "@singleton-paymaster/=lib/singleton-paymaster/" >> remappings.txt

# deploy to Sepolia
forge script script/Deploy.s.sol --rpc-url $SEPOLIA_RPC --broadcast
```

After deployment:
```solidity
paymaster.deposit{value: 0.5 ether}();
paymaster.addStake{value: 0.1 ether}(1 days);
paymaster.addToken(SEPOLIA_USDC, SEPOLIA_ETH_USD_FEED, 6);
paymaster.setVerifyingSigner(BACKEND_SIGNER_ADDRESS);
```

Smoke test — call `getTokenCost(USDC, 0.01 ether)` and verify the result
is a reasonable USDC amount (~$20–30 range at $2000/ETH). If it returns
garbage, your price feed address is wrong.

**Day 5–7: Signer backend**

`POST /sponsor` — the entire backend:
```
receive: { userOp, token }

1. decode sender + nonce from userOp
2. check: user_daily_spend[sender] < $50
3. check: global_daily_spend < $500
4. compute maxTokenCost = getTokenCost(token, estimatedGas)  ← call on-chain
5. sign: keccak256(abi.encode(sender, nonce, token, maxTokenCost,
                              validUntil, chainid, paymasterAddr))
6. return: paymasterAndData (packed bytes)
```

Deploy to Railway or Fly.io. **Test every case with `curl` before
touching Flutter:**
```bash
# happy path
curl -X POST https://your-backend/sponsor -d '{"userOp": {...}, "token": "0xUSDC"}'

# should reject: user over daily cap
# should reject: global cap hit
# should reject: malformed userOp
```

## Week 2 — Flutter, harden, mainnet

**Day 8–10: Flutter integration**

Step by step — do each in isolation before combining:

1. **WalletConnect session** → get user's EOA address
2. **Derive Kernel account address** from EOA (counterfactual — no deploy tx needed)
   ```dart
   // Kernel account address is deterministic from the EOA owner address
   // Call Kernel factory's getAddress(owner, index) as a staticcall
   ```
3. **Build `PackedUserOperation`** using `web3dart`
   ```dart
   // v0.7 layout — you know this from Erc20Paymaster.sol:
   // accountGasLimits = (verificationGasLimit << 128) | callGasLimit
   // gasFees = (maxPriorityFeePerGas << 128) | maxFeePerGas
   // paymasterAndData = paymaster ++ verifyGasLimit(16b) ++ postOpGasLimit(16b) ++ customData
   ```
4. **Estimate gas** — POST to Pimlico RPC: `eth_estimateUserOperationGas`
5. **Call `/sponsor`** → get back `paymasterAndData`, inject into UserOp
6. **Sign UserOp hash** via WalletConnect (user approves in their wallet)
7. **Submit** — POST to Pimlico RPC: `eth_sendUserOperation`
8. **Poll** `eth_getUserOperationReceipt` until `receipt != null`

Happy path to validate end-to-end: USDC `approve` + `transfer` in one
`executeBatch` UserOp. If this works, everything works.

**Day 11–12: Harden before mainnet**

Security:
- Move `verifyingSigner` key from env var to AWS KMS / GCP KMS
- Verify the key never touches RAM in plaintext (use KMS sign API directly)
- Add `validUntil = now + 3 minutes` on every approval (short expiry = limited replay window)

Limits:
- Per-user daily cap: $50 USDC equivalent (adjust for your use case)
- Global daily kill switch: $500 total — if hit, `/sponsor` returns 503
- Max `maxTokenCost`: cap at 2× estimated cost so a buggy estimate can't overcharge

Failure modes to test on Sepolia:
- Insufficient USDC balance → backend rejects before signing
- Insufficient USDC allowance → `validatePaymasterUserOp` reverts
- Expired `validUntil` → EntryPoint returns `SIG_VALIDATION_FAILED`
- Gas estimate fails (bad callData) → backend rejects, no signature issued
- User revokes USDC allowance between validation + `postOp` → paymaster eats
  that gas, `postOpReverted` mode, no infinite loop (verify this on Sepolia!)

Monitoring:
- Alert when paymaster ETH deposit < 0.2 ETH
- Alert when backend error rate > 1%
- Log every `/sponsor` call with sender + estimated cost

**Day 13: Mainnet deploy**

Same steps as Sepolia, with real addresses:
```solidity
// mainnet USDC
addToken(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48,
         0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419, 6);
```

Deployment checklist:
- [ ] Deposit **0.1 ETH max** — refill manually as confidence grows
- [ ] Stake 0.1 ETH with 1-day unstake delay
- [ ] Set `verifyingSigner` to KMS-backed address (not a hot key)
- [ ] Per-user cap and global kill switch active on backend
- [ ] Deposit balance alert set up
- [ ] Test one internal UserOp before any public access
- [ ] Soft launch to 2–3 internal users, monitor every transaction manually

**Day 14: Buffer**

You will need this. Something will break — a gas estimate off by 10%,
a WalletConnect quirk, a Pimlico RPC timeout. Budget the full day for it.

## After ship

| Priority | Task |
|---|---|
| 🔴 High | Automate deposit refill alerts + monitoring |
| 🔴 High | Add USDT support |
| 🟡 Medium | In-app key generation (Flutter `flutter_secure_storage` + iCloud/Google Drive backup) |
| 🟡 Medium | Social recovery via Kernel guardians (for in-app keys) |
| 🟢 Low | Self-hosted bundler (`rundler`) when Pimlico costs justify it |
| 🟢 Low | v0.8 / EIP-7702 migration (EOA users get AA without deploying account) |
| 🟢 Low | Multi-chain support (Base, Arbitrum) |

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
