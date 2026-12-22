<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/wordmark-on-dark.svg">
    <img src="brand/wordmark-on-light.svg" alt="Perpsly" width="320">
  </picture>
</p>

Perpsly pairs a token on Elysium with perpetual positions on Hyperliquid. The creator fees a token earns on Montra open positions the creator chose at launch. Profit comes home to buy the token back and burn it.

This repository holds the vault contracts that custody those fees, with their tests and test tooling.

> **Status: prototype.** The contracts have not been audited or deployed. Do not use them with real funds.

## How it works

Every token gets two vaults with addresses derived from its terms. Neither vault can send funds anywhere except to the other one, or into a buyback.

```mermaid
flowchart LR
  M[Montra creator fees] --> F[FeeVault<br/>Elysium]
  F -- official bridge --> T[TradeVault<br/>HyperEVM]
  T <--> C[HyperCore account<br/>owned by TradeVault]
  T -- inbox --> F
  F --> B[Buyback and burn]
```

The bot decides when to trade. The contracts decide which markets, which side, how much leverage, how far from the oracle, how much per day, and where the money may go. See [architecture](docs/architecture.md) and [security model](docs/security.md).

## Layout

| Path | Contents |
| --- | --- |
| `contracts/src` | The contracts in scope for review |
| `contracts/test` | Tests against forks of live Elysium and HyperEVM |
| `contracts/dryrun` | Simulation of the full path on live nodes with `eth_call` |
| `contracts/mainnet` | Step by step mainnet test and its local rehearsal |
| `docs` | Architecture, security model and test guide |
| `brand` | Logo files |

| Contract | Chain | Role |
| --- | --- | --- |
| `PerpslyFactory` | both | Deploys vaults, names the bot, holds the pause switch |
| `FeeVault` | Elysium | Collects and splits fees, buys back and burns, bridges to HyperEVM |
| `TradeVault` | HyperEVM | Owns the HyperCore account, places orders within fixed limits |
| `Core` | HyperEVM | Library for HyperCore precompiles and CoreWriter actions |

## Development

Requires [Foundry](https://getfoundry.sh) 1.10 or newer and Node.js 22 or newer. There are no package dependencies.

```sh
cd contracts
forge build
forge test
forge fmt --check src test dryrun mainnet
```

The tests fork public RPC endpoints, so they need a network connection.

To simulate both halves against live nodes, without signing or sending anything:

```sh
forge build dryrun
node dryrun/run.mjs
```

The mainnet test uses real funds. Read [the guide](docs/mainnet-test.md) first.

## Security

Please report vulnerabilities as described in [SECURITY.md](SECURITY.md).

## License

All rights reserved. No license is granted for use, copying or distribution.
