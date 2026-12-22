# Mainnet test

The script takes a `TradeVault` through its whole life with a small amount of real money. It has been rehearsed on local forks and has not been run on mainnet yet.

It uses the production `TradeVault` and `PerpslyFactory`. `ReturnVault` stands in for `FeeVault`, so the funds go back to the tester instead of buying a token. No token is launched.

## Prerequisites

- 0.6 HYPE on HyperEVM (chain id 999)
- 2 USDC on a Hyperliquid account
- A wallet you control to receive the funds, not an exchange address
- Foundry and Node.js, as described in the [README](../README.md#development)

## Running it

Build once, then run the same command until the test is complete. It remembers its progress and asks before each step that spends money.

```sh
cd contracts
forge build
forge build mainnet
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
| 3. Gas on Elysium | script | |
| 4. Deploy | script | Same addresses on both chains, return path leads to the tester |
| 5. Activate the account with 1 USDC | tester | |
| 6. Isolated margin and leverage | script | Settings visible to the contract, key dropped |
| 7. Small transfer | script | HYPE can leave the exchange before the rest goes in |
| 8. Fund and convert to USDC | script | Spot order placed by the contract |
| 9. Open HYPE 5x and NVDA 3x, about $12 each | script | Perp orders placed by the contract |
| 10. Close and return | script | Closing, and the way back to Elysium |
| 11. Claim from the official bridge, next day | script | Bridge duration |

Steps 1 to 10 take 20 to 30 minutes, including a 10 minute wait.

## Cost and risk

- Expected cost is $2 to $4: account activation, trading fees and slippage, dust left on the exchange, and gas.
- The worst case is the whole amount. The code has not been audited.
- Most of the funds return on Elysium, not on HyperEVM.
- The script never needs your own private key or seed phrase.
- The throwaway bot key is stored unencrypted in `contracts/mainnet/data/state.json`, which git ignores. Keep the file until the test is complete, and do not share it.
- USDC on the exchange has to be converted to HYPE before it can return. An amount below the $10 minimum order stays there.

## Rehearsal

```sh
node mainnet/rehearse.mjs [full | rescue-early | rescue-open | stuck-orders]
```

This runs the script on local forks with a stand-in exchange, including three recovery scenarios. It shows that the script and the contracts work together. It does not show that the real exchange behaves like the stand-in.
