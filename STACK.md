# Stack Reference — Heirloom / Account Abstraction

Full breakdown of every technology layer in this repo.

---

## Language & Toolchain

| Tool | Version | Purpose |
|------|---------|---------|
| Solidity | 0.8.30 | Smart contract language |
| Foundry (`forge`) | Latest | Compile, test, deploy |
| Foundry (`cast`) | Latest | On-chain reads and writes from CLI |
| Foundry (`anvil`) | Latest | Local EVM node for development |

Config: [foundry.toml](foundry.toml)
Build output: `out/` (compiled artifacts)

---

## ERC-4337 Components

| Component | Source | Role |
|-----------|--------|------|
| `EntryPoint` | `account-abstraction` v0.7 | Singleton that orchestrates UserOp validation and execution |
| `IAccount` | `account-abstraction` v0.7 | Interface `SmartAccount` / `HeirloomAccount` implements |
| `BasePaymaster` | `account-abstraction` v0.7 | Base class for `Erc20Paymaster`; handles deposit/stake |
| `PackedUserOperation` | `account-abstraction` v0.7 | Packed UserOp struct (v0.7 format) |

Submodule path: `lib/account-abstraction/`
Import alias: `@account-abstraction/` (see [remappings.txt](remappings.txt))

---

## Smart Contracts (this repo)

| Contract | Path | Description |
|----------|------|-------------|
| `SmartAccount` | `src/ethereum/SmartAccount.sol` | Minimal ERC-4337 account. ECDSA validation, `execute()`, EntryPoint integration |
| `Erc20Paymaster` | `src/ethereum/Erc20Paymaster.sol` | Paymaster that accepts ERC-20 tokens for gas. Multi-token, Chainlink pricing, backend-signed approvals |
| `HeirloomAccount` | `src/ethereum/HeirloomAccount.sol` | Dead Man's Switch account. Extends `SmartAccount`, adds heir designation and inactivity-based ownership transfer |

---

## Libraries

### OpenZeppelin Contracts
Submodule: `lib/openzeppelin-contracts/`
Import alias: `@openzeppelin/contracts/`

| Module | Used for |
|--------|---------|
| `Ownable` | Owner access control on `SmartAccount`, `Erc20Paymaster`, `HeirloomAccount` |
| `ECDSA` | Signature recovery in `validateUserOp` |
| `MessageHashUtils` | EIP-191 hash wrapping (`toEthSignedMessageHash`) |
| `ERC20Mock` | Test token deployments (USDC, USDT mocks) |

### Chainlink Brownie Contracts
Submodule: `lib/chainlink-brownie-contracts/`
Import alias: `@chainlink/contracts/`

| Interface | Used for |
|-----------|---------|
| `AggregatorV3Interface` | Live ETH/USD price reads in `Erc20Paymaster` |
| `MockV3Aggregator` | Deterministic price feed in tests |

### forge-std
Submodule: `lib/forge-std/`
Import alias: `forge-std/`

| Module | Used for |
|--------|---------|
| `Test` | Base class for all test contracts |
| `Vm` | Cheatcodes (`vm.prank`, `vm.warp`, `vm.sign`, `vm.deal`) |
| `console` | Debug logging in tests |

---

## Testing

| Aspect | Detail |
|--------|--------|
| Framework | Foundry (`forge test`) |
| Test files | `test/*.t.sol` |
| Base fixtures | `test/Base.t.sol` — shared EntryPoint, paymaster, accounts, mocks |
| Coverage | `make coverage` (requires `RPC_ETH` env var for fork) |
| Static analysis | `make aderyn` (Aderyn) |
| Gas snapshots | `make snapshot` |

**Mock contracts used in tests:**

| Mock | Source | Simulates |
|------|--------|-----------|
| `ERC20Mock` | OpenZeppelin | USDC / USDT (6 decimal) |
| `MockV3Aggregator` | Chainlink | ETH/USD price feed ($2,000 in tests) |

---

## Deployment & Scripting

| Script | Purpose |
|--------|---------|
| `script/DeploySmartAccount.s.sol` | Deploy `SmartAccount` to target network |
| `script/DeployHeirloom.s.sol` | Deploy `HeirloomAccount` (planned) |
| `script/HelperConfig.s.sol` | Network-aware config — returns EntryPoint address and mock/real price feeds |
| `script/SendPackedUserOp.s.sol` | Build, sign, and send a `PackedUserOperation` |

---

## Dev Tooling

| Tool | Command | Notes |
|------|---------|-------|
| Build | `make build` | Compiles all contracts |
| Test | `make test` | Runs full test suite |
| Format | `make format` | Solidity formatter |
| Local node | `make anvil` | Runs Anvil with a fixed test mnemonic |
| Deploy | `make deploy` | Deploys to `RPC_ETH` network |
| Gas snapshot | `make snapshot` | Generates `.gas-snapshot` |
| Static analysis | `make aderyn` | Runs Aderyn vulnerability scanner |
| Coverage | `make coverage` | Fork-mode coverage report |

---

## Networks

| Network | Use |
|---------|-----|
| Anvil (local) | Development and unit tests |
| Ethereum Sepolia | Integration and bundler testing |
| Ethereum Mainnet | Target (production — not yet deployed) |

**Bundler (testnet):** Pimlico — single API key covers bundler + ERC-20 paymaster (Option A from INFRA_DECISIONS).

---

## Import Remappings

Defined in [remappings.txt](remappings.txt):

```
@openzeppelin/contracts/  →  lib/openzeppelin-contracts/contracts/
@account-abstraction/     →  lib/account-abstraction/contracts/
@chainlink/contracts/     →  lib/chainlink-brownie-contracts/contracts/
@src/                     →  src/
@test/                    →  test/
@script/                  →  script/
forge-std/                →  lib/forge-std/src/
```
