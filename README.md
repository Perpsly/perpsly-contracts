<p align="center">
  <img src="docs/images/header.webp" alt="Perpsly contracts. The bot trades. The vault keeps the funds." width="100%">
</p>

<p align="center">
  <a href="../../actions/workflows/contracts.yml"><img src="../../actions/workflows/contracts.yml/badge.svg" alt="Status of the automatic checks"></a>
</p>

<p align="center">
  <a href="docs/architecture.md"><b>Architecture</b></a> &nbsp;·&nbsp;
  <a href="docs/security.md"><b>Security model</b></a> &nbsp;·&nbsp;
  <a href="docs/internal-review.md"><b>Internal review</b></a> &nbsp;·&nbsp;
  <a href="docs/mainnet-test.md"><b>Mainnet test</b></a>
</p>

Perpsly is a leveraged token launchpad. It pairs a token on Elysium with perpetual positions on Hyperliquid. The creator fees a token earns on Montra open positions the creator chose at launch. Profit comes home: 80% buys the token back and burns it, 20% goes to the creator. A tenth of all fees buys back and burns PERPSLY.

This repository holds the vault contracts that custody those fees, with their tests and test tooling.

> **Status: prototype.** The contracts have passed a small [test with real funds](docs/mainnet-test.md), but they are not deployed for use or independently audited. The team's own findings are in the [internal review](docs/internal-review.md). Do not use them with real funds.

## How it works

Every token gets two vaults with addresses derived from its terms. The token's money can only move between the two vaults or into a buyback. The PERPSLY share leaves when fees are collected, and the creator withdraws their own share of fees and profit.

<img src="docs/images/vaults.webp" alt="On Elysium the FeeVault receives creator fees from Montra. It pays the creator up to 90% of fees and 20% of profit, the PERPSLY burner 10% of fees, and buys back and burns the token with the rest of the profit. All other fees go to the HyperCore account through Relay in seconds, or to the TradeVault over the bridge as a fallback. The TradeVault owns the account, checks every order and sends profit and returned funds back to the FeeVault." width="100%">

The bot decides when to trade. The contracts decide which markets, which side, how much leverage, how far from the oracle, how much per day, and where the money may go. See [architecture](docs/architecture.md) and [security model](docs/security.md).

## Layout

| Path | Contents |
| --- | --- |
| `contracts/src` | The contracts in scope for review |
| `contracts/test` | Tests against forks of live Elysium and HyperEVM |
| `contracts/dryrun` | Simulation of the full path on live nodes with `eth_call`, and a launcher for local forks |
| `contracts/mainnet` | Step by step mainnet test and its local rehearsal |
| `docs` | Architecture, security model and test guide |
| `brand` | Logo files |

| Contract | Chain | Role |
| --- | --- | --- |
| `PerpslyFactory` | both | Checks configs, deploys vaults, names the bot and the route, holds the pause switch and the bot's heartbeat |
| `FeeVault` | Elysium | Collects and splits fees, sends the rest to the positions, splits profit, buys back and burns |
| `RelayRoute` | Elysium | Swaps HYPE to USDC and builds a Relay order that can only pay the token's own account |
| `PerpslyBurner` | Elysium | Buys back and burns PERPSLY with its tenth of all fees |
| `Buyback` | Elysium | Shared base of the two contracts above |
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
