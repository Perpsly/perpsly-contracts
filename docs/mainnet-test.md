# Mainnet test

The script takes a `TradeVault` through its whole life with a small amount of real money. It ran on mainnet on 2026-12-30. Steps 1 to 10 passed; the claim from the official bridge follows a day later.

It uses the production `TradeVault`, `RelayRoute` and `PerpslyFactory`. `ReturnVault` stands in for `FeeVault`, so the funds go back to the tester instead of buying a token. No token is launched.

## Results

| Question | Answer on 2026-12-30 |
| --- | --- |
| Does Hyperliquid fill orders placed by the contract? | Yes. All five filled completely, in the second they were sent |
| Can the setup key set isolated margin, and does it stop working? | Yes. HYPE at 5x and `xyz:NVDA` at 3x were isolated, and the key was gone 7 seconds after `finishSetup` |
| Does unified account mode work for a contract account? | Yes, also for the `xyz` market. One USDC balance served both |
| Does Relay fill an order deposited by a contract? | Yes, in 2 seconds, both times |
| What does Relay cost? | 16 USDC arrived as 15.956, about 0.3%. A new account also pays 1 USDC to Hyperliquid once |
| Does money return? | Yes. HYPE reached Elysium in 25 seconds, and only the return address was paid |

Both positions were opened with about $12 and closed after 80 seconds. The trading fee was 0.045% on HYPE and 0.009% on NVDA.

The run stopped twice, because the public HyperEVM endpoint answered from a server that lagged behind. No money was involved. The script now repeats such questions and signs each transaction before it sends it, so a lost answer cannot cause a second payment.

The test covers one account and small orders. It says nothing about large orders, liquidations or a busy exchange.

## Prerequisites

- 0.6 HYPE on HyperEVM (chain id 999)
- A wallet you control to receive the funds, not an exchange address
- Foundry and Node.js, as described in the [README](../README.md#development)

## Running it

Run the same command until the test is complete. It builds the contracts before they are deployed, remembers its progress and asks before each step that spends money.

```sh
cd contracts
node mainnet/test.mjs
```

| Command | Effect |
| --- | --- |
| `node mainnet/test.mjs` | Run the next step |
| `node mainnet/test.mjs status` | Show where the funds are |
| `node mainnet/test.mjs return` | Close positions and send everything back |

## Steps

| Step | Performed by | Checks |
| --- | --- | --- |
| 1. Return address and bot key | tester | |
| 2. Fund the bot with 0.6 HYPE | tester | |
| 3. HYPE to Elysium | script | |
| 4. Deploy | script | Same addresses on both chains, return path leads to the tester |
| 5. Activate the account through Relay | script | Relay fills an order deposited by a contract |
| 6. Isolated margin and leverage | script | Settings visible to the contract, key dropped |
| 7. Small transfer | script | HYPE can leave the exchange before the rest goes in |
| 8. Margin through Relay | script | Duration and cost of the way fees will travel |
| 9. Open HYPE 5x and NVDA 3x, about $12 each | script | Perp orders placed by the contract |
| 10. Close and return | script | Closing, the swap to HYPE, and the way back to Elysium |
| 11. Claim from the official bridge, next day | script | Bridge duration |

Steps 1 to 10 take 20 to 30 minutes, including a 10 minute wait.

## Cost and risk

- Expected cost is $2 to $4: account activation, Relay, trading fees and slippage, dust left on the exchange, and gas.
- The worst case is the whole amount. The code has not been independently audited.
- Relay's public quotes are rate limited without an API key. If a quote is refused, wait a minute and run the script again, or set `RELAY_API_KEY`.
- Most of the funds return on Elysium, not on HyperEVM.
- The script never needs your own private key or seed phrase.
- The throwaway bot key is stored unencrypted in `contracts/mainnet/data/state.json`, which git ignores. Keep the file until the test is complete, and do not share it.
- USDC on the exchange has to be converted to HYPE before it can return. An amount below the $10 minimum order stays there.

## Rehearsal

```sh
node mainnet/rehearse.mjs [full | rescue-early | rescue-open | stuck-orders | relay-refund]
```

This runs the script on local forks with a stand-in exchange, including four recovery scenarios. The script reaches the forks through a server that returns errors, old nonces and lost answers on purpose. A rehearsal shows that the script and the contracts work together. It does not show that the real exchange behaves like the stand-in.
