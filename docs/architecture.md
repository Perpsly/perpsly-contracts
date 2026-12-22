# Architecture

## Vault pair

A `Config` fixes everything a token's vaults are bound to: creator, token, buyback share, whether the creator may leave, the markets, and a salt. `PerpslyFactory` is meant to be deployed with the same init code on Elysium and HyperEVM, so it has the same address on both. Each vault is an EIP-1167 clone whose CREATE2 salt is the hash of its config.

Three properties follow:

- Both addresses are known before anything is deployed, so a token can name its `FeeVault` as fee recipient at launch.
- Nobody can put a vault with other terms at that address.
- Each vault computes its counterpart's address on the other chain. No party is trusted to supply it.

Anyone may call `deploy`.

## Life of a fee

1. Montra credits creator fees to the `FeeVault`. At a 1% trading fee the creator share is 0.6% of volume.
2. Anyone calls `collect`. The vault claims the fees and splits them into a buyback share and a trading share.
3. Anyone calls `bridge` once the trading share reaches 0.2 HYPE. Elysium's official bridge carries it to the `TradeVault`, which takes about a day.
4. The bot moves HYPE to the vault's HyperCore account with `toCore`, and swaps it for USDC with `convert`.
5. The bot calls `open` and `close`. The contract checks each order and submits it through CoreWriter.
6. Funds return with `homeFromCore` and `homeToElysium`, and arrive in the `FeeVault` as buyback money.
7. The bot calls `buyback`. The vault buys the token through Montra's router and burns it.

## Account setup

CoreWriter has no action for leverage or isolated margin, so an API key has to set them once.

1. `startSetup` registers a throwaway key on the vault's HyperCore account. No fee money can reach the account at this stage.
2. The key sets isolated margin and leverage for each market.
3. `finishSetup` reads the result back through a precompile, reverts on any mismatch, and replaces the key with an address nobody holds a key for.
4. Funds can move only after a further ten minutes. The vault can never return to setup.

`open` checks margin mode and leverage again on every order.

## CoreWriter semantics

CoreWriter does not revert when HyperCore refuses an action. Every write in `Core` is a request, and callers read the outcome back later. The contracts never record a fill or a transfer as done because the call succeeded.

## Market numbering

| Market | Precompile index | Order asset |
| --- | --- | --- |
| Main dex | `index` | `index` |
| HIP-3 dex | `dex * 10000 + index` | `100000 + dex * 10000 + index` |

`TradeVault` accepts the main dex and the `xyz` dex only.
