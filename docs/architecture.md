# Architecture

## Vault pair

A `Config` fixes everything a token's vaults are bound to: creator, token, the creator's share, the markets, the strategy, and a salt. A market has a side, a leverage and a share of new trading money. The shares are whole percents that make 100. The strategy says how much new money is kept for dips, how often a dip is bought and in what way, and when how much profit is taken. `PerpslyFactory` is deployed with the same init code on Elysium and HyperEVM, so it has the [same address](deployments.md) on both. Each vault is an EIP-1167 clone whose CREATE2 salt is the hash of its config.

Three properties follow:

- Both addresses are known before anything is deployed, so a token can name its `FeeVault` as fee recipient at launch.
- Nobody can put a vault with other terms at that address.
- Each vault computes its counterpart's address on the other chain. No party is trusted to supply it.

Anyone may call `deploy`. The factory's `VaultDeployed` event carries the full config, so the bot and anyone else can read a vault's terms from the chain and check them against its address with `addressesOf`.

The factory validates a config the same way on both chains, and `addressesOf` reverts for one that could not be deployed. A token therefore cannot be pointed at an address where no vault can ever exist. `TradeVault` asks HyperCore nothing when it deploys: a market that has become unavailable stops setup, not the return of funds.

How money moves between the contracts:

```mermaid
flowchart LR
  M[Montra creator fees] --> F[FeeVault<br/>Elysium]
  F -- "the rest, by Relay in seconds" --> C[HyperCore account<br/>owned by TradeVault]
  F -. "official bridge, fallback" .-> T[TradeVault<br/>HyperEVM]
  T <--> C
  T -- inbox --> F
  F --> B[Buyback and burn]
  F -- 10% --> P[PerpslyBurner<br/>buys and burns PLY]
  F -- 0 to 90% of fees<br/>20% of profit --> K[Token creator]
```

## Fee split

At a 3% trading fee, Montra credits 2.6% of volume to the `FeeVault`. `collect` divides it:

| Part | Share | Destination |
| --- | --- | --- |
| PLY | 10%, fixed in the code | `PerpslyBurner`, sent at once |
| Creator | 0 to 90%, fixed at launch, 0 by default on the site | Held until the creator calls `claimCreator` |
| Positions | The rest | Sent to the trading account |

No part of the fees buys the token back. Buyback money is only what comes home from the positions.

## Profit

Real profit, after losses are made up, is divided too: 20% to the creator, 80% to buy the token back and burn it. Perpsly takes nothing.

Money comes home as plain HYPE, so the `FeeVault` cannot tell profit from returned margin. The bot works out the profit off chain and calls `rewardCreator`. The contract holds the total of these rewards to a fifth of all money that ever came home, and pays them only out of buyback money that is still there. The creator collects them with `claimCreator`.

## PLY buyback

PLY is the token of the launchpad itself. Comments in the contracts call it PERPSLY, its working name when they were deployed.

The factory creates `PerpslyBurner` in its own constructor on Elysium. Neither contract has a setter for the other. The burner's HYPE has one way out: buying PLY, which is burned.

PLY's address follows from its launching wallet, salt and shape on Montra, so it is known and fixed before the token exists. Money that arrives earlier waits. That wallet and salt must be kept: nobody else can launch at the address.

`FeeVault` and `PerpslyBurner` share their buyback code in `Buyback`.

## Silence

The bot calls `beat` on the Elysium factory at least daily. After 30 days without a beat:

- A creator can call `reclaimStream`. It collects and splits what was earned, then makes the creator the fee recipient on Montra. This is final.
- Any plain wallet can call `buyback`, for at most 0.25 HYPE per hour and vault, under the same price checks. The pause switch no longer applies.
- `relay` and `bridge` are refused, and money waiting to be sent joins the buybacks.

The next beat ends this state. `TradeVault` keeps its own clock: after 14 days without a bot action, anyone can close positions and send the funds home.

## Life of a fee

1. Montra credits creator fees to the `FeeVault`.
2. Anyone calls `collect`. The vault claims the fees and splits them as above.
3. The bot calls `relay` with a quote from Relay. The positions' share becomes USDC and arrives on the vault's HyperCore account, usually within seconds.
4. If Relay is not available, the bot calls `bridge` instead. The official bridge carries HYPE to the `TradeVault` in about a day, and the bot moves it on with `toCore` and `convert`.
5. The bot calls `open` and `close`. The contract checks each order and submits it through CoreWriter.
6. Funds return with `homeFromCore` and `homeToElysium`, and arrive in the `FeeVault` as buyback money.
7. For real profit, the bot credits the creator's fifth with `rewardCreator`.
8. The bot calls `buyback`, within a daily budget. The vault buys the token through Montra's router and burns it.

## Relay

Relay delivers to HyperCore from its own funds and is repaid from a deposit on Elysium. Its deposit contract stores no recipient. It knows an order only by its id, which is the EIP-712 hash of the order's terms.

A contract that deposits under an id from outside cannot tell who will be paid. `RelayRoute` therefore computes the id itself:

- The bot supplies a salt, the USDC amount, the minimum and expected output, and a deadline.
- The route fills in the rest: the token's own HyperCore account as the only recipient, the `FeeVault` and that same account for refunds, Relay's solver, and no fees to third parties.
- Relay looks the order up by its id. If the bot asked Relay for an order with another recipient, the ids differ and the order is never filled.

Relay accepts USDC on Elysium, so the route first buys the exact amount in the USDC/WHYPE pool. It may cost at most 2% more than the pool's own ten minute average, fee included. HYPE that was not needed goes back to the vault. USDC that Relay refunds is used by the next order.

Vaults cannot be changed, but Relay may change its order format. The factory's owner can therefore name another route, three days after announcing it on chain. The official bridge does not depend on the route.

## Account setup

CoreWriter has no action for leverage or isolated margin, so an API key has to set them once. It has none for adding margin to a position either: to strengthen one, the bot closes a part and opens the same size again at once, which binds more margin and moves liquidation away.

1. A small first transfer through Relay activates the account. Hyperliquid keeps 1 USDC of it. The bot sends no more until step 5.
2. `startSetup` registers a throwaway key on the account.
3. The key sets isolated margin and leverage for each market.
4. `finishSetup` reads the result back through a precompile, reverts on any mismatch, and replaces the key with an address nobody holds a key for.
5. Orders and HYPE transfers are possible only after a further ten minutes. The vault can never return to setup.

`open` checks margin mode and leverage again on every order.

## CoreWriter semantics

CoreWriter does not revert when HyperCore refuses an action. Every write in `Core` is a request, and callers read the outcome back later. The contracts never record a fill or a transfer as done because the call succeeded.

## Market numbering

| Market | Precompile index | Order asset |
| --- | --- | --- |
| Main dex | `index` | `index` |
| HIP-3 dex | `dex * 10000 + index` | `100000 + dex * 10000 + index` |

`TradeVault` accepts the main dex and the `xyz` dex only.
