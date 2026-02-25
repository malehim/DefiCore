# DefiCore

Core AMM providing generalized Bitcoin DeFi liquidity primitives on Stacks. The foundational bridge layer for BTC-native on-chain finance.

---

## Overview

DefiCore is a constant-product automated market maker (AMM) smart contract written in Clarity for the Stacks blockchain. It enables permissionless creation of liquidity pools for any pair of SIP-010 fungible tokens, providing the core primitives for BTC-native decentralized finance: token swaps, liquidity provision, flash loans, and on-chain price feeds via TWAP accumulators.

---

## Features

- **Constant-Product AMM** — Pool reserves maintain the invariant `x * y = k`, ensuring continuous liquidity at any trade size.
- **Permissionless Pool Creation** — Any caller can create a pool for any SIP-010 token pair.
- **Configurable Swap Fees** — Per-pool swap fees set in basis points (0–100 bps; default 30 bps / 0.30%).
- **Protocol Fee** — Optional protocol fee (1/6 of the swap fee) that accrues separately and can be collected by a designated recipient.
- **LP Tokens** — Fungible liquidity provider shares tracked internally; transferable between principals.
- **Slippage Protection** — All swap and liquidity functions accept minimum output / maximum input parameters and a block deadline.
- **Flash Loans** — Single-transaction borrowing from any pool with a fixed 0.09% (9 bps) fee, enforced by a re-entrancy guard and k-invariant check.
- **TWAP Price Accumulators** — Cumulative price-time products updated on every pool interaction for off-chain time-weighted average price computation.
- **Exact-Output Swaps** — Callers can specify a desired output amount and receive the required input amount.
- **Price Impact Estimation** — Read-only function returns price impact in basis points for a given trade before execution.
- **Admin Controls** — Owner can pause the contract, activate/deactivate individual pools, adjust fees, and manage protocol fee settings.
- **Inflation Attack Prevention** — Minimum liquidity (`MIN_LIQUIDITY = 1000`) is permanently locked on first deposit.

---

## Contract Architecture

### Constants

| Constant | Value | Description |
|---|---|---|
| `MIN-LIQUIDITY` | `1000` | LP tokens permanently locked on pool creation |
| `DEFAULT-SWAP-FEE-BPS` | `30` | Default swap fee (0.30%) |
| `PROTOCOL-FEE-DENOMINATOR` | `6` | Protocol receives 1/6 of the swap fee |
| `BPS-DENOMINATOR` | `10000` | Basis point divisor |
| `PRECISION` | `1000000` | Multiplier for price calculations |

### Error Codes

| Code | Constant | Description |
|---|---|---|
| `u100` | `ERR-NOT-AUTHORIZED` | Caller is not the contract owner |
| `u101` | `ERR-POOL-NOT-FOUND` | Pool ID does not exist or is inactive |
| `u102` | `ERR-POOL-ALREADY-EXISTS` | A pool for this token pair already exists |
| `u103` | `ERR-ZERO-AMOUNT` | Amount parameter is zero |
| `u104` | `ERR-INSUFFICIENT-BALANCE` | Caller has insufficient LP balance |
| `u105` | `ERR-SLIPPAGE-TOO-HIGH` | Output below minimum or input above maximum |
| `u106` | `ERR-INSUFFICIENT-LIQUIDITY` | Pool reserves cannot satisfy the trade |
| `u107` | `ERR-DEADLINE-PASSED` | Current block exceeds the transaction deadline |
| `u108` | `ERR-INVALID-PAIR` | Invalid token pair |
| `u109` | `ERR-SAME-TOKEN` | token-x and token-y are identical |
| `u110` | `ERR-MIN-LIQUIDITY` | Initial LP supply does not exceed minimum liquidity |
| `u111` | `ERR-CONTRACT-PAUSED` | Contract is paused |
| `u112` | `ERR-INVALID-FEE` | Fee exceeds the 100 bps maximum |
| `u113` | `ERR-OVERFLOW` | Arithmetic overflow |
| `u114` | `ERR-FLASH-LOAN-ACTIVE` | Re-entrant flash loan attempt |
| `u115` | `ERR-FLASH-LOAN-NOT-REPAID` | Flash loan not repaid with required fee |
| `u116` | `ERR-INVALID-TOKEN` | Invalid token operation (e.g., self-transfer) |

---

## Public Functions

### Pool Management

#### `create-pool`

```
(create-pool (token-x principal) (token-y principal) (initial-x uint) (initial-y uint) (swap-fee-bps uint))
```

Creates a new liquidity pool for a SIP-010 token pair. The caller provides the initial reserves, which determine the starting price. An initial LP supply is computed as the geometric mean (`sqrt(initial-x * initial-y)`). `MIN-LIQUIDITY` LP tokens are permanently locked to the contract; remaining tokens are minted to the caller.

**Parameters**
- `token-x` — Principal of the first SIP-010 token contract.
- `token-y` — Principal of the second SIP-010 token contract (must differ from `token-x`).
- `initial-x` — Initial deposit amount of token X.
- `initial-y` — Initial deposit amount of token Y.
- `swap-fee-bps` — Swap fee in basis points (0–100).

**Returns** `(ok uint)` — The new pool ID.

---

### Liquidity Provision

#### `add-liquidity`

```
(add-liquidity (pool-id uint) (amount-x-desired uint) (amount-y-desired uint) (amount-x-min uint) (amount-y-min uint) (deadline uint))
```

Deposits tokens into an existing pool at the current reserve ratio. LP tokens are minted proportionally to the smaller of the two deposit shares. Excess over the optimal ratio is not consumed.

**Parameters**
- `pool-id` — Target pool ID.
- `amount-x-desired` — Maximum token X to deposit.
- `amount-y-desired` — Maximum token Y to deposit.
- `amount-x-min` — Minimum token X that must be deposited (slippage guard).
- `amount-y-min` — Minimum token Y that must be deposited (slippage guard).
- `deadline` — Block height after which the transaction reverts.

**Returns** `(ok { lp-minted: uint, amount-x: uint, amount-y: uint })`

---

#### `remove-liquidity`

```
(remove-liquidity (pool-id uint) (lp-amount uint) (amount-x-min uint) (amount-y-min uint) (deadline uint))
```

Burns LP tokens and returns a proportional share of pool reserves to the caller.

**Parameters**
- `pool-id` — Target pool ID.
- `lp-amount` — Number of LP tokens to burn.
- `amount-x-min` — Minimum token X to receive (slippage guard).
- `amount-y-min` — Minimum token Y to receive (slippage guard).
- `deadline` — Block height after which the transaction reverts.

**Returns** `(ok { amount-x: uint, amount-y: uint, lp-burned: uint })`

---

### Swaps

#### `swap-exact-x-for-y`

```
(swap-exact-x-for-y (pool-id uint) (amount-x-in uint) (amount-y-min uint) (deadline uint))
```

Swaps an exact amount of token X for token Y. The output is determined by the constant-product formula after deducting the swap fee.

**Parameters**
- `pool-id` — Target pool ID.
- `amount-x-in` — Exact amount of token X to swap.
- `amount-y-min` — Minimum token Y to receive (slippage guard).
- `deadline` — Block height deadline.

**Returns** `(ok { amount-y-out: uint, fee-x: uint })`

---

#### `swap-exact-y-for-x`

```
(swap-exact-y-for-x (pool-id uint) (amount-y-in uint) (amount-x-min uint) (deadline uint))
```

Swaps an exact amount of token Y for token X.

**Parameters**
- `pool-id` — Target pool ID.
- `amount-y-in` — Exact amount of token Y to swap.
- `amount-x-min` — Minimum token X to receive (slippage guard).
- `deadline` — Block height deadline.

**Returns** `(ok { amount-x-out: uint, fee-y: uint })`

---

#### `swap-for-exact-out`

```
(swap-for-exact-out (pool-id uint) (amount-out uint) (amount-in-max uint) (direction bool) (deadline uint))
```

Swaps the minimum required input to receive an exact output amount.

**Parameters**
- `pool-id` — Target pool ID.
- `amount-out` — Exact output amount desired.
- `amount-in-max` — Maximum input the caller will provide (slippage guard).
- `direction` — `true` for X→Y, `false` for Y→X.
- `deadline` — Block height deadline.

**Returns** `(ok { amount-in: uint, amount-out: uint })`

---

### Flash Loans

#### `flash-loan`

```
(flash-loan (pool-id uint) (borrow-x uint) (borrow-y uint) (repay-x uint) (repay-y uint))
```

Borrows tokens from a pool within a single transaction. The caller must specify repayment amounts that cover the principal plus a 0.09% fee. The pool invariant `k` is verified after repayment to ensure solvency.

**Parameters**
- `pool-id` — Target pool ID.
- `borrow-x` — Amount of token X to borrow.
- `borrow-y` — Amount of token Y to borrow.
- `repay-x` — Amount of token X to repay (must be >= `borrow-x + fee`).
- `repay-y` — Amount of token Y to repay (must be >= `borrow-y + fee`).

**Returns** `(ok { fee-x: uint, fee-y: uint, new-reserve-x: uint, new-reserve-y: uint })`

---

### LP Token Transfer

#### `transfer-lp`

```
(transfer-lp (pool-id uint) (amount uint) (recipient principal))
```

Transfers LP tokens from the caller to a recipient.

**Parameters**
- `pool-id` — Pool whose LP tokens are being transferred.
- `amount` — Amount of LP tokens to transfer.
- `recipient` — Destination principal (must differ from caller).

**Returns** `(ok true)`

---

### Admin Functions

#### `set-paused`

```
(set-paused (paused bool))
```

Pauses or unpauses the entire contract. When paused, all state-mutating functions revert. Owner only.

---

#### `set-protocol-fee-enabled`

```
(set-protocol-fee-enabled (enabled bool))
```

Enables or disables protocol fee collection globally. Owner only.

---

#### `set-protocol-fee-recipient`

```
(set-protocol-fee-recipient (recipient principal))
```

Updates the address that can collect accrued protocol fees. Owner only.

---

#### `deactivate-pool`

```
(deactivate-pool (pool-id uint))
```

Marks a pool as inactive, preventing new swaps. Existing LP holders can still withdraw liquidity. Owner only.

---

#### `reactivate-pool`

```
(reactivate-pool (pool-id uint))
```

Restores a deactivated pool to active status. Owner only.

---

#### `update-pool-fee`

```
(update-pool-fee (pool-id uint) (new-fee-bps uint))
```

Updates the swap fee for a pool. Fee must be between 0 and 100 bps. Owner only.

---

#### `collect-protocol-fees`

```
(collect-protocol-fees (pool-id uint))
```

Resets the protocol fee accrual counters for a pool and returns the accrued amounts. Callable by the contract owner or the protocol fee recipient.

**Returns** `(ok { collected-fee-x: uint, collected-fee-y: uint })`

---

## Read-Only Functions

| Function | Parameters | Description |
|---|---|---|
| `get-pool` | `pool-id` | Returns the full pool state map entry. |
| `get-pool-id-for-pair` | `token-x, token-y` | Returns the pool ID for a token pair (order-independent). |
| `get-lp-token-balance` | `pool-id, owner` | Returns the LP token balance of an address. |
| `get-spot-price-x-in-y` | `pool-id` | Returns price of token X in token Y units, scaled by `PRECISION` (1,000,000). |
| `get-spot-price-y-in-x` | `pool-id` | Returns price of token Y in token X units, scaled by `PRECISION`. |
| `quote-swap-x-for-y` | `pool-id, amount-x-in` | Returns expected token Y output for a given token X input. |
| `quote-swap-y-for-x` | `pool-id, amount-y-in` | Returns expected token X output for a given token Y input. |
| `quote-exact-y-out` | `pool-id, amount-y-out` | Returns required token X input for a desired token Y output. |
| `quote-exact-x-out` | `pool-id, amount-x-out` | Returns required token Y input for a desired token X output. |
| `get-price-accumulators` | `pool-id` | Returns cumulative price accumulators and last-block for TWAP computation. |
| `get-user-position` | `owner, pool-id` | Returns the tracked LP position for a user. |
| `get-protocol-fee-accruals` | `pool-id` | Returns uncollected protocol fees for a pool. |
| `get-pool-count` | — | Returns the total number of pools created. |
| `is-paused` | — | Returns whether the contract is currently paused. |
| `is-protocol-fee-enabled` | — | Returns whether the protocol fee is active. |
| `get-protocol-fee-recipient` | — | Returns the current protocol fee recipient principal. |
| `estimate-lp-tokens` | `pool-id, amount-x, amount-y` | Estimates LP tokens minted for a hypothetical deposit. |
| `get-invariant` | `pool-id` | Returns the current pool invariant `k = reserve-x * reserve-y`. |
| `get-price-impact-bps` | `pool-id, amount-in, direction` | Returns estimated price impact in basis points for a trade. |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.x or later
- Node.js v18+ (optional, for test scripts)

### Clone and Initialize

```bash
git clone https://github.com/your-org/defi-core.git
cd defi-core
clarinet check
```

### Project Structure

```
defi-core/
├── contracts/
│   └── DefiCore.clar
├── tests/
│   └── defi-core.test.ts
├── settings/
│   ├── Devnet.toml
│   ├── Testnet.toml
│   └── Mainnet.toml
└── Clarinet.toml
```

### Run Tests

```bash
clarinet test
```

### Open the REPL

```bash
clarinet console
```

---

## Deployment

### Devnet (Local)

Start a local Stacks devnet and deploy all contracts:

```bash
clarinet integrate
```

This spins up a local Bitcoin node, Stacks node, and API server with the contract pre-deployed using the deployer account defined in `settings/Devnet.toml`.

### Testnet

1. Configure your deployer account mnemonic in `settings/Testnet.toml`.
2. Ensure the account is funded with STX from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).
3. Deploy:

```bash
clarinet deployments apply --testnet
```

### Mainnet

1. Configure your deployer account in `settings/Mainnet.toml`.
2. Review the generated deployment plan:

```bash
clarinet deployments generate --mainnet
```

3. Apply after confirming the plan:

```bash
clarinet deployments apply --mainnet
```

The contract deployer address becomes `CONTRACT-OWNER` and holds initial admin privileges.

---

## Usage Example

The following illustrates the core workflow in a Clarinet console session or test.

**Create a pool**
```clarity
(contract-call? .DefiCore create-pool
  .token-a .token-b
  u1000000 u2000000
  u30
)
;; => (ok u0)
```

**Add liquidity**
```clarity
(contract-call? .DefiCore add-liquidity
  u0
  u500000 u1000000
  u490000 u980000
  u1000
)
;; => (ok { lp-minted: ..., amount-x: ..., amount-y: ... })
```

**Swap X for Y**
```clarity
(contract-call? .DefiCore swap-exact-x-for-y
  u0
  u10000
  u19000
  u1000
)
;; => (ok { amount-y-out: ..., fee-x: ... })
```

**Quote before swapping**
```clarity
(contract-call? .DefiCore quote-swap-x-for-y u0 u10000)
;; => u19940 (example)
```

**Remove liquidity**
```clarity
(contract-call? .DefiCore remove-liquidity
  u0
  u100000
  u0 u0
  u1000
)
;; => (ok { amount-x: ..., amount-y: ..., lp-burned: u100000 })
```

---

## Security Considerations

- **Inflation attack prevention** — `MIN-LIQUIDITY` tokens are permanently locked on pool creation, making share-price manipulation on first deposit economically infeasible.
- **Re-entrancy guard** — Flash loans use a per-pool boolean guard (`flash-loan-guard`) to prevent nested calls on the same pool.
- **k-invariant enforcement** — Flash loan repayment is validated against the product of reserves, ensuring the pool cannot be drained.
- **Deadline checks** — All state-mutating user functions revert if the current block height exceeds the caller-specified deadline, protecting against transaction reordering.
- **Owner privileges** — The contract owner can pause the system, deactivate pools, and update fees, but cannot directly access user funds. Protocol fee collection requires the fee recipient address.
- **Integer precision** — Clarity uses unsigned 128-bit integers. Division truncates toward zero; callers should account for rounding when computing exact inputs/outputs off-chain using the provided quote functions.

---

## License

MIT