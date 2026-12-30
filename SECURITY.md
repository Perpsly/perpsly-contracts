# Security policy

## Reporting a vulnerability

Report it privately through **Security > Report a vulnerability** in this repository. Please do not open a public issue.

Include the affected contract or script, the impact, and the steps or a test that reproduces it.

## Scope

In scope: everything in `contracts/src`.

Out of scope: `contracts/test`, `contracts/dryrun` and `contracts/mainnet`, which are not deployed for use, and issues in Montra, Elysium or Hyperliquid themselves.

## Status

The contracts are [deployed on mainnet](docs/deployments.md). They have not been independently audited. The team's findings are in the [internal review](docs/internal-review.md), known risks and open questions in the [security model](docs/security.md).
