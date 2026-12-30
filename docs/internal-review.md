# Internal review

First round: 2026-12-22. Second round: 2026-12-30, before the deployment. Scope: every contract in `contracts/src`. What was added after the first round is covered in its own sections.

This review was done by the team that wrote the contracts. It is not an independent audit, and it does not replace one: authors tend to miss what they already assumed. At the time of the first round, nothing had been tested on the live HyperCore. The [mainnet test](mainnet-test.md) of 2026-12-30 did that later.

## Method

- Line by line reading of the contracts, and of Montra's published rules for fee recipients, claims and splits
- Attack scenarios on forks of live Elysium, against Montra's own contracts
- Static analysis with `forge lint`
- Fuzzing of the fee split over random terms and volumes
- Fifteen deliberate mistakes put into copies of the contracts, to see whether a test fails
- Read-only calls to the live precompiles for delisted and unknown markets

## Findings

| # | Severity | Finding | Status |
| --- | --- | --- | --- |
| 1 | High | A stolen bot key could take a large part of a buyback pot | Fixed |
| 2 | High | A config that cannot be deployed still had an address fees could be sent to | Fixed |
| 3 | Medium | A changed market limit could trap HYPE bridged to a vault not yet deployed | Fixed |
| 4 | Medium | An EIP-7702 wallet passed the check that a buyback caller is a plain wallet | Fixed |
| 5 | Medium | Without the bot, buyback money could never leave the `FeeVault` | Fixed |
| 6 | Medium | Fees of a token with a Montra fee split cannot be collected by a vault | Must be refused by the site |
| 7 | Low | No test proved that closing orders are reduce-only | Test added |
| 8 | Low | The first step of an ownership handover emitted no event | Fixed |

### 1. Stolen bot key and the buyback pot

`buyback` compares the price with a reading anyone can record. A thief with the bot key could pump the pool, record that price, wait five minutes, spend the pot at it and sell. On a fork, one buyback out of a 20 HYPE pot earned the thief between 2.5 and 7.5 HYPE, and it could be repeated every five minutes.

The bot now has a daily budget per vault: a quarter of the day's money, or 1 HYPE if that is more. A theft is slowed down enough for the owner to replace the key. `PerpslyBurner` has the same limit.

### 2. Configs that cannot be deployed

`addressesOf` accepted any config. A token launched with invalid terms would have paid its fees for good to an address where no vault could ever exist. The factory now applies the same checks on both chains, before it returns an address.

### 3. Changed market limits

`TradeVault` read a market's maximum leverage while deploying. Had Hyperliquid lowered it after a token launched, the vault could not have been deployed and HYPE already bridged to its address would have been out of reach. The check now happens in `startSetup`, and funds can be sent home without it.

### 4. EIP-7702 wallets

Such a wallet is its own `tx.origin` but can run code, so it could have moved the price, bought back and sold in one transaction. Callers with code are now refused.

### 5. Missing bot

Only the bot could buy back. After 30 days of silence anyone may now do so in small portions, and creators can take their fee stream back.

### 6. Fee splits

A split token pays a `FeeSplitter`, not the pool's recipient. A creator could hand their slot to a vault, but the vault has no call to collect from a splitter, so those fees would stay there. The contracts cannot prevent the handover. The site must only connect tokens whose whole creator fee belongs to one ordinary recipient.

## Relay route

Depositing into Relay under an id supplied by the bot would have let a stolen key send trading fees to any address. The route builds the id itself, so the recipient is not the bot's choice. Reviewed and tested:

- Ids match those Relay returned for four real quotes, for new and active accounts
- Wrong output, deadline, size and repeated orders are refused
- A pool moved far from its average is refused, and moving it slightly costs the attacker more than it earns
- Unused HYPE and refunded USDC return to the vault's trading money and to no other pot
- A stranger can no longer force money onto the slow bridge

What remains is listed under known risks in the [security model](security.md).

## Creator's part of profit

`rewardCreator` was added after the first round. It moves money from the buyback pot to the creator, so it was checked for ways to take more than intended:

- The total of all rewards cannot pass a fifth of the money that came home, also across buybacks and repeated calls
- Trading fees that join the pot during silence do not count as money that came home
- Only the bot can call it, not while the vault is paused or the bot counts as silent

The contract relies on the bot to tell profit from returned margin. The consequence is listed under known risks in the [security model](security.md).

## Second round

The contracts were read again in full before the deployment, with the split of fees and profit, the fixed strategy and the share of each market that came after the first round. It found no further bug in them.

It did find one in how the bot used them. Anyone can deploy a vault for any address that claims to be a token. The bot would have called that address and paid for whatever its code did. It now serves only vaults whose token is a genuine Montra token that pays its fees to that vault, and it refuses transactions that need unusually much gas.

## Accepted risks

- **Trading with a stolen key.** About 3% of exposure per day, or 15% of capital at 5x leverage. The team decided to keep this limit.
- **Day limit and closing.** The bot's closing orders count towards the daily volume. If the limit is used up, the owner has to pause before the bot can close more that day.
- **Owner.** The owner cannot withdraw, but can freeze buybacks and new positions for as long as the bot keeps beating. The owner should be a multisig. For now it is a single wallet.
- **Setup key.** `finishSetup` asks HyperCore to drop the setup key, but a contract cannot read whether it did. The key could trade outside the limits, though not withdraw. The operator must verify this off chain before funds move, and anyone can repeat the request with `revokeAgent`.
- **Montra.** Buybacks need Montra's hook, router and lens. If one of them stopped working, buyback money would stay locked.

## Checked and found sound

- Only the pool's recipient can claim on Montra, so nobody can push fees into a vault past the split.
- Refund addresses of the return bridge hold no code on HyperEVM, so they are not aliased. An expired ticket pays the `FeeVault`.
- Delisted markets still answer position, price and market queries, so they do not block a vault's other positions.
- Vault implementations cannot be initialised, and clones only once.
- The creator's payout cannot block the collection of fees.

## Still open

- Finish the [mainnet test](mainnet-test.md) with the claim from the official bridge
- Have someone who did not write the code review it, especially `Buyback` and `TradeVault`
