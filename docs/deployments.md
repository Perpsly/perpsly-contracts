# Deployments

Deployed on 2026-12-30 with `contracts/deploy/deploy.mjs`, through the public CREATE2 deployer `0x4e59b44847b379578588920cA78FbF26c0B4956C`. The code cannot be changed afterwards.

## Contracts

| Contract | Network | Address |
| --- | --- | --- |
| `PerpslyFactory` | Elysium and HyperEVM | `0xef8F26241734E369039755C16dA44deB74CE7C24` |
| `FeeVault`, copied for every token | Elysium | `0x39a58b720c01eD008adce61B93170f476E87e1c0` |
| `TradeVault`, copied for every token | HyperEVM | `0xc068801c2D55867dE2631bfe295dca394cE4341C` |
| `RelayRoute` | Elysium | `0xEc8519B8d496646FFdf7d33cE0CE5F7F66C636C7` |
| `PerpslyBurner` | Elysium | `0xE9d96cca620E3d4F6E5535A4d4400d20742128aC` |

The factory appeared in Elysium block 33570728. `RelayRoute` and `TradeVault` have been in place since the [mainnet test](mainnet-test.md), which used the same code.

## PLY

| What | Network | Address |
| --- | --- | --- |
| Token | Elysium | `0xB585B3976599175867B2e14aa5A457Cdd1CE592f` |
| `FeeVault` | Elysium | `0x56A981561073a55e6403eC789578448229380B8f` |
| `TradeVault` | HyperEVM | `0xdA7dA389F489D4162298aAB7296924AF8a85F7aE` |

Launched on 2026-12-30 at the address fixed in the burner. The vault holds HYPE long at 3x, and the team keeps 30% of its fees.

## Roles

| Role | Address |
| --- | --- |
| Owner | `0x2498ADeF21966497a6f717212F46E125840B1f0B` |
| Bot | `0xAA6cdE7402884C1a9f834754b2095c02240A33AC` |

What each of them can and cannot do is listed in the [security model](security.md). The owner is a single wallet, not a multisig.

## Checking them

An address made by CREATE2 follows from the init code, so the same source and compiler settings lead to the same addresses. The script reads everything back from both networks when it finishes: the roles, the route, the bridge, the burner and that neither factory is paused.

To check that a token's vaults are genuine, call `addressesOf` on the factory with the config from its `VaultDeployed` event. It returns the addresses the vaults must have.
