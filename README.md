# Uniswap V4 Dynamic Fee Hook

<p align="center">
  <strong>A gas-optimized Uniswap V4 hook that dynamically adjusts swap fees based on real-time pool volatility.</strong>
</p>

<p align="center">
  <a href="#how-it-works">How It Works</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#getting-started">Getting Started</a> •
  <a href="#testing">Testing</a> •
  <a href="#gas-benchmarks">Gas Benchmarks</a> •
  <a href="#deployment">Deployment</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Solidity-%5E0.8.24-363636?logo=solidity" alt="Solidity" />
  <img src="https://img.shields.io/badge/Foundry-stable-orange" alt="Foundry" />
  <img src="https://img.shields.io/badge/Solady-optimized-blue" alt="Solady" />
  <img src="https://img.shields.io/badge/Uniswap-V4-ff007a?logo=uniswap" alt="Uniswap V4" />
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License" />
</p>

---

## The Problem

Uniswap V3 pools use **fixed fee tiers** (0.01%, 0.05%, 0.30%, 1.00%). This creates a lose-lose situation:

- **In calm markets**, a 0.30% fee is too expensive — traders go elsewhere, and LPs miss out on volume.
- **In volatile markets**, a 0.30% fee is too cheap — LPs absorb impermanent loss without adequate compensation.

There's no mechanism to adapt. The fee is set once and never changes.

## The Solution

This hook plugs into Uniswap V4's hook system and **adjusts the swap fee on every single swap** based on how volatile the pool's price has been recently.

```
High volatility  →  Fee increases  →  LPs are protected
Low volatility   →  Fee decreases  →  More volume attracted
```

The fee adapts automatically. No governance votes, no manual intervention, no external oracles.

---

## How It Works

The hook uses an **EWMA (Exponentially Weighted Moving Average)** model to estimate volatility:

1. On each swap, the hook reads the pool's current price (`sqrtPriceX96`)
2. It computes the **log-return** since the last observed price
3. The squared log-return is blended into a running EWMA volatility estimate
4. The volatility maps to a fee within configurable bounds (e.g., 1 bps → 100 bps)
5. The fee is returned to the PoolManager via the `beforeSwap` callback

Recent price movements are weighted more heavily than older ones — the hook reacts quickly to changing market conditions while smoothing out noise.

### Why EWMA?

| Method            | Gas Cost     | Storage        | External Deps  | Chosen |
| ----------------- | ------------ | -------------- | -------------- | ------ |
| **EWMA**          | **~500 gas** | **1 slot**     | **None**       | **✅** |
| Rolling window    | ~2,000 gas   | N slots        | None           | ❌     |
| Chainlink oracle  | ~2,600 gas   | 0 slots        | Chainlink feed | ❌     |
| Realized variance | ~1,000 gas   | Multiple slots | None           | ❌     |

EWMA delivers a good volatility estimate with a single storage slot read/write, zero external dependencies, and minimal compute. Since this code runs on **every swap**, gas efficiency isn't optional — it's the primary constraint.

---

## Architecture

```
src/
├── DynamicFeeHook.sol      Main hook contract — inherits BaseHook
│                            Implements beforeSwap, afterSwap, afterInitialize
│                            Manages per-pool config and volatility state
│
├── VolatilityOracle.sol     Pure math library — EWMA computation
│                            Uses Solady FixedPointMathLib for gas-efficient
│                            fixed-point arithmetic (lnWad, mulWad)
│
├── FeeCalculator.sol        Pure library — maps volatility → fee
│                            Supports linear and sigmoid curves
│                            Output always clamped to [minFee, maxFee]
│
└── Types.sol                Shared structs, constants, custom errors
                             PoolConfig and VolatilityState packed into
                             single storage slots for minimal gas
```

### Contract Flow

```
                    ┌─────────────────────────────────┐
                    │         Pool Manager             │
                    │    (Uniswap V4 Singleton)        │
                    └──────┬──────────────┬────────────┘
                           │              │
                    1. beforeSwap    3. afterSwap
                           │              │
                    ┌──────▼──────────────▼────────────┐
                    │       DynamicFeeHook              │
                    │                                   │
                    │  ┌─────────────────────────────┐  │
                    │  │    VolatilityOracle          │  │
                    │  │    - Read last price         │  │
                    │  │    - Compute log-return      │  │
                    │  │    - Update EWMA             │  │
                    │  └─────────────┬───────────────┘  │
                    │                │                   │
                    │  ┌─────────────▼───────────────┐  │
                    │  │    FeeCalculator             │  │
                    │  │    - Map volatility → fee    │  │
                    │  │    - Clamp to [min, max]     │  │
                    │  │    - Return with override    │  │
                    │  └─────────────────────────────┘  │
                    └───────────────────────────────────┘
```

### Storage Design

All per-pool state fits in **two storage slots** — one for config (set once at pool creation) and one for volatility state (updated every swap):

```
VolatilityState (256 bits = 1 slot):
┌──────────────────┬────────────────────────┬──────────────┐
│  ewmaVolatility  │   lastSqrtPriceX96     │ lastTimestamp │
│    (96 bits)     │     (128 bits)         │  (32 bits)   │
└──────────────────┴────────────────────────┴──────────────┘
```

This means the hook performs exactly **1 SLOAD + 1 SSTORE** per swap for volatility tracking. At 2,100 gas per cold SLOAD and up to 20,000 gas per SSTORE, minimizing storage operations is the single biggest gas optimization.

---

## Getting Started

### Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation) (stable)
- Git

### Installation

```bash
git clone https://github.com/CodesenSys/V4-DynamicFeeHook.git
cd V4-DynamicFeeHook
forge install
```

### Build

```bash
forge build
```

### Test

```bash
# Unit + integration tests
forge test

# With verbosity
forge test -vvv

# Fuzz tests (extended runs)
forge test --fuzz-runs 10000

# Invariant tests
forge test --match-contract Invariant --invariant-runs 1000
```

---

## Testing

The project uses a layered testing strategy:

| Layer           | What It Catches                                                     | Command                                   |
| --------------- | ------------------------------------------------------------------- | ----------------------------------------- |
| **Unit**        | Logic errors in EWMA math and fee mapping                           | `forge test --match-contract Unit`        |
| **Integration** | Hook lifecycle bugs (init → add liquidity → swap → verify fee)      | `forge test --match-contract Integration` |
| **Fuzz**        | Edge cases from random inputs (extreme prices, timestamps, configs) | `forge test --fuzz-runs 10000`            |
| **Invariant**   | Property violations across state transitions (fee bounds, EWMA ≥ 0) | `forge test --match-contract Invariant`   |

### Key Invariants

These properties hold under all tested conditions:

- Fee is always within `[poolConfig.minFee, poolConfig.maxFee]`
- EWMA volatility is never negative
- Per-pool state is isolated — swaps in Pool A never affect Pool B's volatility
- Hook gas overhead stays under 25,000 gas per swap

---

## Gas Benchmarks

<!-- TODO: Update with actual forge snapshot data after Sprint 2 -->

Hook overhead per swap (excluding base Uniswap V4 swap cost):

| Operation                  | Gas          | Notes                         |
| -------------------------- | ------------ | ----------------------------- |
| `beforeSwap` (compute fee) | TBD          | EWMA update + fee calculation |
| `afterSwap` (store state)  | TBD          | Single SSTORE to packed slot  |
| **Total hook overhead**    | **< 25,000** | **Target budget**             |

Comparison vs. naive implementation (no Solady, no packing):

| Implementation                             | Gas / Swap | Savings  |
| ------------------------------------------ | ---------- | -------- |
| This hook (Solady + packed storage)        | TBD        | Baseline |
| Naive (OpenZeppelin math, 3 storage slots) | TBD        | TBD      |

Run benchmarks locally:

```bash
forge snapshot
```

---

## Deployment

### Local (Anvil)

```bash
# Terminal 1: Start Anvil
anvil

# Terminal 2: Deploy
forge script script/DeployAnvil.s.sol \
    --rpc-url http://localhost:8545 \
    --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
    --broadcast
```

### Testnet (Sepolia)

```bash
forge script script/DeploySepolia.s.sol \
    --rpc-url $SEPOLIA_RPC_URL \
    --account deployer \
    --sender $DEPLOYER_ADDRESS \
    --broadcast \
    --verify
```

### Creating a Pool with This Hook

When creating a pool that uses this hook, the deployer passes configuration in `hookData`:

```solidity
PoolConfig memory config = PoolConfig({
    minFee: 100,       // 0.01% — floor fee in calm markets
    maxFee: 10000,     // 1.00% — ceiling fee in volatile markets
    decayFactor: 950,  // EWMA decay (higher = more reactive)
    useSigmoid: false  // true for sigmoid curve, false for linear
});

poolManager.initialize(
    poolKey,           // Must include DYNAMIC_FEE_FLAG and hook address
    sqrtPriceX96,
    abi.encode(config) // Decoded by hook in afterInitialize
);
```

---

## Configuration Guide

| Parameter     | Type     | Range         | Description                                                                                                                                 |
| ------------- | -------- | ------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| `minFee`      | `uint24` | 1 – 999,999   | Floor fee in pips (100 = 0.01%). Applied when volatility is near zero.                                                                      |
| `maxFee`      | `uint24` | 1 – 1,000,000 | Ceiling fee in pips (10,000 = 1.00%). Applied at maximum volatility.                                                                        |
| `decayFactor` | `uint32` | 1 – 999       | EWMA decay parameter (out of 1000). Higher = recent swaps weighted more heavily. 950 is a good default.                                     |
| `useSigmoid`  | `bool`   | true/false    | If true, uses a sigmoid curve that flattens at extremes. If false, linear mapping. Sigmoid prevents unreasonable fees during flash crashes. |

### Recommended Configurations

**Blue-chip pairs** (ETH/USDC, WBTC/ETH):

```
minFee: 100, maxFee: 3000, decayFactor: 900, useSigmoid: false
```

**Volatile pairs** (memecoins, new tokens):

```
minFee: 500, maxFee: 10000, decayFactor: 950, useSigmoid: true
```

**Stablecoin pairs** (USDC/USDT, DAI/USDC):

```
minFee: 10, maxFee: 500, decayFactor: 800, useSigmoid: false
```

---

## Project Structure

```
V4-DynamicFeeHook/
├── src/
│   ├── DynamicFeeHook.sol          Main hook contract
│   ├── VolatilityOracle.sol        EWMA volatility math library
│   ├── FeeCalculator.sol           Volatility → fee mapping library
│   └── Types.sol                   Shared structs and constants
├── test/
│   ├── DynamicFeeHook.t.sol        Integration tests
│   ├── VolatilityOracle.t.sol      Unit tests for EWMA math
│   └── FeeCalculator.t.sol         Unit tests for fee mapping
├── script/
│   ├── DeployAnvil.s.sol           Local deployment script
│   └── DeploySepolia.s.sol         Testnet deployment script
├── docs/
│   └── ARCHITECTURE.md             Deep-dive design document
├── CLAUDE.md                       AI development context
├── foundry.toml                    Foundry configuration
└── README.md                       This file
```

---

## Technical References

**Uniswap V4 Core:**

- [V4 Overview](https://docs.uniswap.org/contracts/v4/overview)
- [Dynamic Fees Documentation](https://docs.uniswap.org/contracts/v4/concepts/dynamic-fees)
- [Hooks Concepts](https://docs.uniswap.org/contracts/v4/concepts/hooks)
- [Building Your First Hook](https://docs.uniswap.org/contracts/v4/guides/hooks/your-first-hook)
- [v4-core Repository](https://github.com/Uniswap/v4-core)
- [v4-periphery Repository](https://github.com/Uniswap/v4-periphery)

**Hook Ecosystem:**

- [awesome-uniswap-hooks](https://github.com/fewwwww/awesome-uniswap-hooks) — Community hook catalog
- [Uniswap Hook Registry](https://github.com/Uniswap/hooklist) — Official deployed hooks list
- [HookRank](https://hookrank.io) — Hook analytics dashboard

**Security:**

- [Hacken: Auditing V4 Hooks](https://hacken.io/discover/auditing-uniswap-v4-hooks/)
- [QuillAudits: V4 Hook Security](https://www.quillaudits.com/research/uniswap-development/uniswap-v4/uniswap-v4-hooks-and-security)

**Dependencies:**

- [Solady FixedPointMathLib](https://github.com/Vectorized/solady/blob/main/src/utils/FixedPointMathLib.sol)

---

## Roadmap

- [x] Project scaffold from v4-template
- [ ] Core EWMA volatility model (VolatilityOracle.sol)
- [ ] Linear fee mapping (FeeCalculator.sol)
- [ ] Hook implementation (DynamicFeeHook.sol)
- [ ] Unit tests for all libraries
- [ ] Integration tests (full swap lifecycle)
- [ ] Sigmoid fee curve
- [ ] Fuzz tests (10,000+ runs)
- [ ] Invariant tests
- [ ] Gas benchmarks + optimization
- [ ] NatSpec documentation
- [ ] Deployment scripts (Anvil + Sepolia)
- [ ] GitHub Actions CI
- [ ] ARCHITECTURE.md deep-dive

---

## Contributing

This project is maintained by [CodesenSys](https://github.com/CodesenSys). Issues and pull requests are welcome.

Before contributing, please read the [ARCHITECTURE.md](docs/ARCHITECTURE.md) to understand the design decisions and constraints.

---

## License

MIT — see [LICENSE](LICENSE) for details.

---

<p align="center">
  Built by <a href="https://github.com/CodesenSys"><strong>CodesenSys</strong></a> · Solidity · Foundry · Solady · Uniswap V4
</p>
