# Security model

## Roles

| Role | Can | Cannot |
| --- | --- | --- |
| Factory owner | Replace the bot, pause, hand over ownership, replace the route three days after announcing it | Withdraw funds from a vault, change a vault's terms |
| Bot | Trade within the limits below, buy back, credit the creator's part of profit, move funds between the two vaults | Withdraw funds, pick other markets, sides or leverage |
| Creator | Withdraw their own share of fees and profit. Take the fee stream back once the bot has been silent for 30 days | Change the share or the strategy, or touch the token's part |
| Anyone | Deploy, collect, note the pool price, revoke the setup key, use the official bridge if nothing was sent for two days | Open positions |
| Anyone, after 14 days without the bot | Close positions, swap USDC to HYPE, send funds home | Open positions |
| Any plain wallet, after 30 days without a beat | Buy back and burn in small portions | Withdraw funds |

The owner is a single wallet for now. It should become a multisig, which the owner can do with a handover in two steps.

## Limits enforced on chain

| Limit | Value |
| --- | --- |
| PLY share | 10% of collected fees, never of profit |
| Creator share of fees | At most 90%, fixed in the config |
| Creator share of profit | At most 20% of all money that ever came home, credited by the bot |
| Markets, side, leverage | Fixed in the config, at most 5x, isolated margin only |
| Share of each market | Fixed in the config and public. The bot divides new money by it. The contracts do not enforce the division |
| Strategy | Fixed in the config and public, with sane bounds. The bot follows it. The contracts do not enforce it |
| Order price | Within 1% of the Hyperliquid oracle |
| Daily volume | 3 times the vault's full exposure |
| Buyback price | Within 5% of the pool price, and 10% of a reading 5 to 60 minutes old |
| Buyback frequency | Once every 5 minutes |
| Buyback budget | A quarter of the vault's buyback money per day, or 1 HYPE if that is more |
| Public buyback | At most 0.25 HYPE, once an hour, only after 30 days of silence |
| Buyback caller | A wallet without code, which rules out contracts and EIP-7702 wallets |
| Relay recipient | The token's own HyperCore account, built into the order id |
| Relay order | At most 1,000 USDC. The account receives at least 97%, less 1.05 USDC for a possible activation |
| Swap to USDC | At most 2% above the pool's ten minute average, fee included |
| Route change | Three days after it was announced |
| Bridge minimum | 0.2 HYPE |
| Pause | Stops opening, funding and buybacks, never closing or returning funds |

## Known risks

- **Stolen bot key.** The thief cannot withdraw, but can lose money through bad trades. The worst case is roughly 3% of exposure per day, about 15% of capital at 5x leverage, until the owner replaces the key. This is an accepted risk: tighter limits would also hold back honest trading. The thief could also time buybacks against their own trades and take a good part of a day's buyback budget.
- **Reported profit.** The contract cannot tell profit from returned margin. A stolen bot key, or a wrong calculation, could credit the creator with up to a fifth of any money that comes home. It can only reach the token's own creator, and never more than a fifth.
- **High creator share.** A creator may keep up to 90% of fees, which leaves nothing for positions. The share cannot change and the site must show it.
- **Relay.** Money in an order depends on Relay until it is delivered or refunded. A contract has no documented way to recover a refund that failed. With a stolen bot key, someone could deposit under an order Relay never saw, which gains them nothing but could strand up to 1,000 USDC at a time until the owner pauses.
- **Swaps on the way to the exchange.** Whoever could trade right before and after a transfer may push its price by up to 2% against the ten minute average. With the pool's fee at 0.045% that earned them about 0.005 HYPE on a transfer of 1,000 USDC on 2026-12-30, and nothing on one of 100 USDC.
- **Route change.** After three days' notice the owner could name a route that keeps the trading fees passing through it. It cannot reach positions, buyback money or the creator's share. Watch `RouteProposed`.
- **Money during setup.** The contract cannot refuse USDC sent to its account before the setup key is dropped. The bot must send only the activation transfer until then.
- **USDC refunds after silence.** USDC that Relay returns to a `FeeVault` can only leave through `relay`. If the bot never comes back, it stays there.
- **Price readings.** Anyone may call `mark`, also right after moving the price. A reading limits how far a buyback can be pushed, but does not prove a fair price. The bot is expected to check the price itself.
- **Public buybacks.** One public buyback is too small to repay the fees of pumping the pool. Holding a pump through several of them could pay in a pool nobody else trades. This only applies after 30 days of silence.
- **Silence is final for streams.** A bot that fails to beat for 30 days lets every creator leave for good, even if it traded normally. The heartbeat needs its own monitoring.
- **PLY launch wallet.** If the key or salt of the wallet that is to launch PLY is lost, the burner's HYPE has nothing to buy and stays locked.
- **Owner.** The owner cannot withdraw, but can freeze buybacks and new positions while the bot keeps beating.
- **Split fees.** A vault cannot collect from a Montra fee splitter. The site must not connect such tokens.
- **Off-chain rules.** The config fixes the strategy and the share of each market, so anyone can compare them with what the bot does. Following them is up to the bot. The contracts do not enforce them.
- **Stops need the bot.** CoreWriter places no resting stop orders. The bot sells shortly before the liquidation price, so a stop only works while the bot runs and the exchange accepts its order in time.
- **External dependencies.** The system relies on Montra's hook, router and lens, on Relay and the USDC/WHYPE pool, on Elysium's bridge and inbox, and on Hyperliquid's oracle and precompiles.
- **Leverage.** Positions can be liquidated. Fees put into them can be lost entirely.

## Out of scope

The first version has no payouts to holders. Profit buys the token back and burns it, except for the creator's fifth.

## Verified

| Behaviour | Evidence |
| --- | --- |
| The vault collects Montra fees, for new and existing tokens | Fork tests |
| Buyback and burn through Montra's router | Fork tests |
| Fee split, the creator's fifth of profit and its cap, creator payouts and the PLY buyback, including fees that arrive before PLY launches | Fork tests |
| Silence: creators reclaim streams, anyone buys back, and both stop when the bot returns | Fork tests |
| Pumping the pool around one public buyback loses money, at four sizes from 1 to 100 HYPE | Fork tests |
| Order ids equal to those Relay's API returned for four real quotes | Fork tests |
| The Relay deposit names the vault as depositor, and no order can pay another account | Fork tests |
| Moving the USDC pool to exploit a transfer is refused or loses money | Fork tests |
| Swap and Relay deposit, withdrawal over ArbSys and return through the inbox | Simulation on live nodes |
| Oracle prices for HYPE, NVDA and SP500 | Simulation on live nodes |
| Order encoding, price, volume and margin checks | Fork tests with mocked precompile answers |

A local fork cannot run HyperCore's precompiles, so `TradeVault` tests set their answers by hand.

## Answered with real funds

The [mainnet test](mainnet-test.md) of 2026-12-30 confirmed on the live networks:

- Hyperliquid fills orders submitted by the contract, on the main exchange and on `xyz`
- The throwaway key can set isolated margin and is dropped afterwards
- Unified account mode works for a contract account
- Relay fills an order deposited by a contract, within seconds

## Open questions

- How long the official bridge from Elysium takes for a vault's own withdrawal, the last step of the test
- How large orders, liquidations and a busy exchange behave
- The whole path with a real token on Montra: fees, buyback and the creator's part
