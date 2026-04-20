# Heirloom

> A Dead Man's Switch smart-contract wallet built on ERC-4337

![Solidity](https://img.shields.io/badge/Solidity-0.8.30-363636?logo=solidity)
![Foundry](https://img.shields.io/badge/Built%20with-Foundry-FFDB1C?logo=ethereum)
![ERC-4337](https://img.shields.io/badge/ERC--4337-v0.7-blue)
![License](https://img.shields.io/badge/License-MIT-green)

---

## About

Crypto assets are permanently lost when an owner dies, becomes incapacitated, or simply forgets
their keys. Traditional solutions (multisig, social recovery) require active co-signers. Heirloom
takes a different approach: **do nothing, and your heir eventually takes over automatically.**

Heirloom is an ERC-4337 smart-contract wallet with a built-in **Dead Man's Switch (DMS)**. Every
time the owner signs a UserOperation, the contract records the timestamp on-chain. If no UserOp
is signed for a configurable inactivity window, a designated heir can call `claimOwnership()` and
take full control of the account — no court orders, no seed phrase, no off-chain automation needed.

**How it works in plain terms:**

1. Owner deploys `HeirloomAccount`, sets a heir address and an inactivity timeout (e.g. 365 days).
2. Normal usage: owner sends transactions as UserOps through any ERC-4337 bundler. Each valid
   UserOp silently updates `lastActivity = block.timestamp` inside `validateUserOp`.
3. If the owner goes quiet for longer than `inactivityTimeout`, the account enters a **Claimable**
   state — anyone can read this from the contract.
4. The heir calls `claimOwnership()`. The contract verifies the timeout has elapsed and transfers
   `Ownable` ownership to the heir. The heir now controls the smart account.
5. If the owner is alive and resumes activity, any new UserOp resets the timer — even while the
   account is Claimable, as long as the heir hasn't claimed yet.

**Design constraints (learning artifact):**

- No off-chain keeper or oracle is required for the transfer itself — the heir pulls, not pushed.
- Single heir only — asset splitting is out of scope.
- This repo is a **learning artifact** to understand DMS + Account Abstraction composability.
  The contracts are not audited and are not intended for mainnet use.

---

## How it Works (Simply)

> Full analogy walkthrough in [EXPLAINER.md](EXPLAINER.md).

| Technical Term | Plain English |
|----------------|--------------|
| Normal wallet (EOA) | A plain locked box — one key, no rules |
| Smart Account | A programmable vending machine with custom rules |
| Bundler | A delivery person who carries your signed note to the machine |
| EntryPoint | A neutral referee who checks every note is legitimate |
| Paymaster | A sponsor who covers the delivery fee, gets paid back in USDC |
| `HeirloomAccount` | A vending machine that writes today's date on a sticky note every time you use it |
| `lastActivity` | The sticky note — updated on every valid transaction |
| `inactivityTimeout` | The rule: "if nobody visits for 365 days, let my heir in" |
| `claimOwnership()` | The heir walking up and saying "it's been too long, I'm taking over" |

The key insight: on Ethereum, a normal wallet is just a locked box — if you lose the key or disappear, everything inside is gone. Heirloom upgrades the box into a programmable machine that automatically hands the keys to a trusted person if you go quiet long enough.

---

## Stack

See [STACK.md](STACK.md) for the full breakdown. Summary:

| Layer | Technology |
|-------|-----------|
| Smart contracts | Solidity 0.8.30 |
| Build & test | Foundry (forge, cast, anvil) |
| ERC-4337 runtime | `account-abstraction` v0.7 (EntryPoint, IAccount) |
| Access control | OpenZeppelin Ownable, ECDSA, MessageHashUtils |
| ERC-20 gas payment | Custom `Erc20Paymaster` + Chainlink price feeds |
| Bundler (testnet) | Pimlico (Sepolia) |
| Testing helpers | forge-std, ERC20Mock, MockV3Aggregator |

---

## Architecture

### State Machine

The account moves through three states based on on-chain activity:

```
                    [owner signs UserOp]
                    ┌──────────────────┐
                    │                  │
                    ▼                  │
┌──────────┐  timeout elapsed  ┌───────────┐  heir calls claimOwnership()  ┌─────────────┐
│  Active  │ ────────────────► │ Claimable │ ────────────────────────────► │ Transferred │
└──────────┘                   └───────────┘                               └─────────────┘
```

- **Active** — Owner is signing UserOps. `lastActivity` is refreshed on every valid UserOp.
- **Claimable** — `block.timestamp > lastActivity + inactivityTimeout`. Heir can claim. Owner
  can still reset back to Active by signing a new UserOp before the heir claims.
- **Transferred** — Heir has called `claimOwnership()`. Ownable ownership now belongs to the heir.

---

### Contract: HeirloomAccount.sol

Extends `SmartAccount.sol` (the base ERC-4337 account in this repo). Adds DMS storage and logic
on top of the existing signature validation and execution flow.

**New storage:**

| Variable | Type | Description |
|----------|------|-------------|
| `heir` | `address` | Designated successor |
| `inactivityTimeout` | `uint256` | Seconds of silence before heir can claim |
| `lastActivity` | `uint256` | `block.timestamp` of last valid UserOp |

**Key functions:**

| Function | Access | Description |
|----------|--------|-------------|
| `designateHeir(address)` | owner only | Set or update the heir address |
| `setInactivityTimeout(uint256)` | owner only | Configure the inactivity window |
| `validateUserOp(...)` | EntryPoint only | Validates sig; on success sets `lastActivity = block.timestamp` |
| `claimOwnership()` | heir only | Claims ownership after timeout; calls `transferOwnership(heir)` |

**Custom errors:**

| Error | Thrown when |
|-------|-------------|
| `HeirloomAccount__NotHeir()` | `claimOwnership()` called by non-heir |
| `HeirloomAccount__OwnerStillActive()` | Timeout has not elapsed yet |
| `HeirloomAccount__HeirNotSet()` | Heir is address(0) at claim time |

---

### ERC-4337 Flow with Dead Man's Switch

**Normal operation (owner active):**

```
Owner (in-app key)
  │  signs UserOp hash
  ▼
Bundler (Pimlico / Anvil) ──► EntryPoint.handleOps()
                                      │
                                      ├─► HeirloomAccount.validateUserOp()
                                      │         ├── recover signer from ECDSA sig
                                      │         ├── signer == owner  →  lastActivity = block.timestamp
                                      │         └── return SIG_VALIDATION_SUCCESS (0)
                                      │
                                      └─► HeirloomAccount.execute()  (user's intended action)
```

**Ownership transfer (owner inactive):**

```
[block.timestamp > lastActivity + inactivityTimeout]

Heir EOA ──► HeirloomAccount.claimOwnership()
                  ├── require msg.sender == heir
                  ├── require block.timestamp > lastActivity + inactivityTimeout
                  ├── require heir != address(0)
                  ├── _transferOwnership(heir)        [Ownable]
                  └── emit OwnershipClaimed(heir, block.timestamp)
```

---

### File Layout

```
src/
  ethereum/
    SmartAccount.sol          ← base ERC-4337 account
    Erc20Paymaster.sol        ← ERC-20 gas payment paymaster
    HeirloomAccount.sol       ← Dead Man's Switch account

test/
  Base.t.sol                  ← shared paymaster fixtures
  SmartAccountTest.t.sol      ← base account tests
  ERC20PaymasterSecurity.t.sol← paymaster security tests
  HeirloomAccount.t.sol       ← DMS unit + integration tests (21 tests)

script/
  DeploySmartAccount.s.sol    ← base account deployment
  DeployHeirloom.s.sol        ← Heirloom deployment
  HelperConfig.s.sol          ← network config
  SendPackedUserOp.s.sol      ← UserOp builder
```

---

## Getting Started

```bash
# Install dependencies
make install

# Build
make build

# Run tests
make test

# Run only Heirloom tests
forge test --match-contract HeirloomAccountTest -vv

# Start local node
make anvil
```

Requires [Foundry](https://book.getfoundry.sh/) installed.

---

## Operating Guide

This guide covers every action an owner and heir need to perform. Commands use
[cast](https://book.getfoundry.sh/cast/) (Foundry's CLI) against a local Anvil node or Sepolia.

Set these shell variables once before running any command:

```bash
export HEIRLOOM=<deployed HeirloomAccount address>
export RPC=http://127.0.0.1:8545          # or your Sepolia RPC URL
export OWNER_KEY=<owner private key>
export HEIR_KEY=<heir private key>
export HEIR_ADDR=<heir address>
```

---

### 1. Deploy

```bash
forge script script/DeployHeirloom.s.sol:DeployHeirloom \
  --rpc-url $RPC \
  --private-key $OWNER_KEY \
  --broadcast
```

The script deploys `HeirloomAccount` and transfers ownership to the deployer.
The `inactivityTimeout` is set to **365 days** by default.

---

### 2. Owner: Designate a Heir

```bash
cast send $HEIRLOOM \
  "designateHeir(address)" $HEIR_ADDR \
  --rpc-url $RPC \
  --private-key $OWNER_KEY
```

To remove the heir (disable the switch):

```bash
cast send $HEIRLOOM \
  "designateHeir(address)" 0x0000000000000000000000000000000000000000 \
  --rpc-url $RPC \
  --private-key $OWNER_KEY
```

---

### 3. Owner: Set the Inactivity Timeout

The timeout is in seconds. Common values:

| Period | Seconds |
|--------|---------|
| 90 days | `7776000` |
| 180 days | `15552000` |
| 365 days | `31536000` (default) |

```bash
cast send $HEIRLOOM \
  "setInactivityTimeout(uint256)" 15552000 \
  --rpc-url $RPC \
  --private-key $OWNER_KEY
```

---

### 4. Owner: Normal Usage (Keeps the Timer Alive)

Any UserOperation signed by the owner resets `lastActivity`. You do not need to do anything
special — ordinary transactions through the ERC-4337 bundler are sufficient.

If you want to send a minimal "heartbeat" UserOp without doing anything else, execute a no-op
call to your own account:

```bash
# Execute a zero-value call to self — purely a heartbeat
cast send $HEIRLOOM \
  "execute(address,uint256,bytes)" $HEIRLOOM 0 0x \
  --rpc-url $RPC \
  --private-key $OWNER_KEY
```

> Note: calling `execute` directly (not via EntryPoint) does NOT update `lastActivity`.
> The timer only resets through `validateUserOp`, which is called by the EntryPoint during
> the UserOp flow. Direct owner calls bypass that path.

---

### 5. Monitor: Check Account State

```bash
# Who is the current owner?
cast call $HEIRLOOM "owner()" --rpc-url $RPC

# Who is the designated heir?
cast call $HEIRLOOM "heir()" --rpc-url $RPC

# When did the owner last sign a UserOp? (Unix timestamp)
cast call $HEIRLOOM "lastActivity()" --rpc-url $RPC

# What is the inactivity timeout? (seconds)
cast call $HEIRLOOM "inactivityTimeout()" --rpc-url $RPC

# Is the account currently claimable?
cast call $HEIRLOOM "isClaimable()" --rpc-url $RPC
```

To compute the claim deadline in a human-readable form:

```bash
LAST=$(cast call $HEIRLOOM "lastActivity()" --rpc-url $RPC | cast to-dec)
TIMEOUT=$(cast call $HEIRLOOM "inactivityTimeout()" --rpc-url $RPC | cast to-dec)
DEADLINE=$(( LAST + TIMEOUT ))
date -d "@$DEADLINE"   # Linux
# date -r $DEADLINE    # macOS
```

---

### 6. Heir: Claim Ownership

First verify the account is claimable:

```bash
cast call $HEIRLOOM "isClaimable()" --rpc-url $RPC
# must return 0x0000...0001 (true) before proceeding
```

Then claim:

```bash
cast send $HEIRLOOM \
  "claimOwnership()" \
  --rpc-url $RPC \
  --private-key $HEIR_KEY
```

Verify the transfer succeeded:

```bash
cast call $HEIRLOOM "owner()" --rpc-url $RPC
# should return the heir address
```

**Reverts and what they mean:**

| Revert | Cause | Fix |
|--------|-------|-----|
| `HeirloomAccount__HeirNotSet` | No heir was designated by the owner | Owner must call `designateHeir` first |
| `HeirloomAccount__NotHeir` | Caller is not the designated heir | Use the correct heir account |
| `HeirloomAccount__OwnerStillActive` | Timeout has not elapsed yet | Wait until `lastActivity + inactivityTimeout` passes |

---

### 7. Owner: Reclaim After Going Quiet (Before Heir Claims)

If the owner resumes activity before the heir calls `claimOwnership()`, a new valid UserOp
resets `lastActivity` and the account returns to **Active** state automatically.

```bash
# Send any UserOp through the EntryPoint to reset the timer
# (example: use SendPackedUserOp.s.sol or your bundler client)
```

Once `lastActivity` is updated, `isClaimable()` returns `false` again and the heir can no longer claim.
