# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability in any contract, policy module, or recovery script in this repository, **please do not open a public issue**.

Report it privately via one of:

- **GitHub Security Advisories:** https://github.com/setova-xyz/trust-boundary/security/advisories/new
- **Email:** `security@setova.xyz`

Please include:
- The affected contract or module path (and chain/address if applicable)
- A concise description of the issue and impact
- Reproduction steps or a Foundry proof-of-concept test

## Scope

In scope:
- `contracts/zerodev-dca/` — deployed ERC-7579 session-key guardrail hook and ERC-1967 proxy
- `contracts/launchpad-v4/` — immutable Stage A Uniswap V4 launch coordinator and creator-fee hook
- `policy/` — deterministic DCA spend-window and policy validation modules
- `recovery/` — zero-backend emergency balance recovery scripts

Out of scope:
- Third-party dependencies (`lib/kernel/`, OpenZeppelin, Uniswap v4-core/periphery, viem, ZeroDev SDK)
- Theoretical attacks requiring compromise of a user's own owner key
- Deployed prototype contracts not referenced in `deployments.json`

## Response Expectations

- Acknowledgement within **48 hours**
- Initial triage and severity assessment within **5 business days**
- Coordinated disclosure after a fix or mitigation is deployed

## Safe Harbor

Good-faith security research conducted on local forks or testnets without accessing user funds or disrupting production services is welcomed and protected.
