# Security model

## Roles

| Role | Can | Cannot |
| --- | --- | --- |
| Factory owner | Replace the bot, pause, hand over ownership | Withdraw funds, change a vault's terms |
| Bot | Trade within the limits below, buy back, move funds between the two vaults | Withdraw funds, pick other markets, sides or leverage |
| Creator | Take the fee stream back after 7 days, only if the config allows it | Touch fees already collected |
| Anyone | Deploy, collect, bridge, note the pool price, revoke the setup key | Open positions |
| Anyone, after 14 days without the bot | Close positions, swap USDC to HYPE, send funds home | Open positions |

The owner should be a multisig in production.

## Limits enforced on chain

| Limit | Value |
| --- | --- |
| Markets, side, leverage | Fixed in the config, isolated margin only |
| Order price | Within 1% of the Hyperliquid oracle |
| Daily volume | 3 times the vault's full exposure |
| Buyback price | Within 5% of the pool price, and 10% of a reading 5 to 60 minutes old |
| Buyback frequency | Once every 5 minutes |
| Bridge minimum | 0.2 HYPE |
| Pause | Stops opening, funding and buybacks, never closing or returning funds |

## Known risks

- **Stolen bot key.** The thief cannot withdraw, but can lose money through bad trades. At the prototype limits the worst case is roughly 3% of exposure per day: about 15% of capital at 5x leverage and 30% at 10x. These limits need tightening before launch.
- **Off-chain rules.** Reserve handling and take profit are up to the bot. The contracts do not enforce them.
- **External dependencies.** The system relies on Montra's hook, router and lens, on Elysium's bridge and inbox, and on Hyperliquid's oracle and precompiles.
- **Leverage.** Positions can be liquidated. Fees put into them can be lost entirely.

## Not implemented

- Payouts to holders
- A platform share of fees

## Verified

| Behaviour | Evidence |
| --- | --- |
| The vault collects Montra fees, for new and existing tokens | Fork tests |
| Buyback and burn through Montra's router | Fork tests |
| Creator exit after the delay, and refusal without the right | Fork tests |
| Withdrawal over ArbSys and return through the inbox | Simulation on live nodes |
| Oracle prices for HYPE, NVDA and SP500 | Simulation on live nodes |
| Order encoding, price, volume and margin checks | Fork tests with mocked precompile answers |

A local fork cannot run HyperCore's precompiles, so `TradeVault` tests set their answers by hand.

## Open questions

These need real funds, and the [mainnet test](mainnet-test.md) is designed to answer them:

- Whether Hyperliquid fills orders submitted by the contract
- Whether the throwaway key can set isolated margin and is reliably dropped afterwards
- Whether unified account mode works for a contract account and `xyz` markets
- The actual duration and cost of the bridge in both directions
