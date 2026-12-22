# Architecture

## Vault pair

A `Config` fixes everything a token's vaults are bound to: creator, token, the creator's share, the buyback share, the markets, and a salt. `PerpslyFactory` is meant to be deployed with the same init code on Elysium and HyperEVM, so it has the same address on both. Each vault is an EIP-1167 clone whose CREATE2 salt is the hash of its config.

Three properties follow:

- Both addresses are known before anything is deployed, so a token can name its `FeeVault` as fee recipient at launch.
- Nobody can put a vault with other terms at that address.
- Each vault computes its counterpart's address on the other chain. No party is trusted to supply it.

Anyone may call `deploy`.

The factory validates a config the same way on both chains, and `addressesOf` reverts for one that could not be deployed. A token therefore cannot be pointed at an address where no vault can ever exist. `TradeVault` asks HyperCore nothing when it deploys: a market that has become unavailable stops setup, not the return of funds.

## Fee split

At a 1% trading fee, Montra credits 0.6% of volume to the `FeeVault`. `collect` divides it:

| Part | Share | Destination |
| --- | --- | --- |
| PERPSLY | 10%, fixed in the code | `PerpslyBurner`, sent at once |
| Creator | 0 to 30%, fixed at launch | Held until the creator calls `claimCreator` |
| Token | The rest | Divided by `buybackBps` into buybacks and trading |

Profit sent home from HyperEVM is not charged. All of it becomes buyback money.

## PERPSLY buyback

The factory creates `PerpslyBurner` in its own constructor on Elysium. Neither contract has a setter for the other. The burner's HYPE has one way out: buying PERPSLY, which is burned.

PERPSLY's address follows from its launching wallet, salt and shape on Montra, so it is known and fixed before the token exists. Money that arrives earlier waits. That wallet and salt must be kept: nobody else can launch at the address.

`FeeVault` and `PerpslyBurner` share their buyback code in `Buyback`.

## Silence

The bot calls `beat` on the Elysium factory at least daily. After 30 days without a beat:

- A creator can call `reclaimStream`. It collects and splits what was earned, then makes the creator the fee recipient on Montra. This is final.
- Any plain wallet can call `buyback`, for at most 0.25 HYPE per hour and vault, under the same price checks. The pause switch no longer applies.
- `bridge` is refused, and money waiting to be bridged joins the buybacks.

The next beat ends this state. `TradeVault` keeps its own clock: after 14 days without a bot action, anyone can close positions and send the funds home.

## Life of a fee

1. Montra credits creator fees to the `FeeVault`.
2. Anyone calls `collect`. The vault claims the fees and splits them as above.
3. Anyone calls `bridge` once the trading share reaches 0.2 HYPE. Elysium's official bridge carries it to the `TradeVault`, which takes about a day.
4. The bot moves HYPE to the vault's HyperCore account with `toCore`, and swaps it for USDC with `convert`.
5. The bot calls `open` and `close`. The contract checks each order and submits it through CoreWriter.
6. Funds return with `homeFromCore` and `homeToElysium`, and arrive in the `FeeVault` as buyback money.
7. The bot calls `buyback`, within a daily budget. The vault buys the token through Montra's router and burns it.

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
