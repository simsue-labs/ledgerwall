# Ledgerwall — video transcript (captioned walkthrough, 2:04)

The demo video https://youtu.be/CGZ85fB7Wyo runs 2:04 with burned-in captions and no voice-over.
This is the full text on screen, in order, with the time each caption appears.

| time | on screen | text |
| --- | --- | --- |
| 0:00–0:05 | title card | Ledgerwall — policy-enforced, non-custodial USDC payments for AI agents. Live on Arc Testnet (chain 5042002) — USDC is the gas token. github.com/simsue-labs/ledgerwall. vault 0x4e5747f04FF4236E6756B3FD08825D2505252Fb9. MIT · 14 contract tests · 1 live payment, 4 live reverts |
| 0:05–0:15 | The problem: an agent needs to spend, but must not hold the money | Giving an agent a key or a funded balance turns every prompt injection into a bank transfer. Custody: the agent holds a balance, so the operator's loss is unbounded and unrecoverable. No limits: a raw key can send anything, anywhere, to any address, at any moment. No audit: payments leave no policy record a human can read after the fact. |
| 0:15–0:28 | How a payment works | The payer signs off-chain. The agent submits. The contract checks the owner's policy, then moves USDC payer → merchant in the same transaction. Payer (human) holds USDC and signs EIP-3009 → Agent pays gas in USDC, cannot withdraw → LedgerwallVault checks policy, holds nothing → Merchant receives USDC directly. Policy set by the human owner, never reachable by the agent: payer match · merchant allowlist · per-payment cap · daily cap · expiry · nonce · pause · revoke. The token call is transferWithAuthorization(payer → merchant): no balance ever enters the vault, so there is nothing to steal and no withdrawal path to abuse. |
| 0:28–0:39 | The only spending path, and every rule it enforces | Each rule is its own custom error, so a refusal tells the operator exactly which limit stopped it. (Source: contracts/src/LedgerwallVault.sol, pay(), lines 158–196.) |
| 0:39–0:48 | Nothing to drain: the funds never enter the contract | canPay() answers the same question without spending gas, so a UI can show the limit before anything is signed. Receipts are written on chain: agent, payer, merchant, value, memo hash, timestamp. |
| 0:48–1:09 | A real run against Arc Testnet — no mocks, no local chain | One payment succeeds; four policy violations revert. The agent pays gas in USDC and never holds the payer's funds. (Terminal output of scripts/arc_demo.py, captured 2026-12-10 23:12 KST; block 76608061–76608063.) |
| 1:09–1:21 | The same run, readable on the explorer | Every step is a public transaction on Arc Testnet: deployment, policy, allowlist, one payment, revoke. explorer.testnet.arc.io · receipts: receiptCount / getReceipt reconcile what the merchant received. |
| 1:21–1:29 | 14 contract tests, run today | Caps, daily rollover, replay, expiry, revoke, pause, allowlist, receipts, EIP-3009 path, relayer pays gas. |
| 1:29–1:40 | What this is not — stated up front | A grant reviewer should be able to trust the rest because the limits are not hidden. Single token, one policy per agent (USDC only, one payer per agent, no per-merchant budgets yet). No audit (the contract is ~230 lines with policy tests, but no third-party review). Testnet only (Arc is on testnet; CCTP funding and x402 in front of the vault are roadmap, not shipped). It trusts EIP-3009 (a token that lied about the capability would not be caught by the vault). |
| 1:40–2:04 | closing card | An agent that can pay, and still cannot take. github.com/simsue-labs/ledgerwall · deploy + demo: docs/DEPLOY.md · captured run: docs/run-2026-12-10-2310.txt · vault 0x4e5747f04FF4236E6756B3FD08825D2505252Fb9 · Arc Testnet 5042002 |

## Source of every number in the video

- contract source and test names: `contracts/src/LedgerwallVault.sol`, `contracts/test/LedgerwallVault.t.sol`, `forge test` (14 passed, re-run 2026-12-10 23:07 KST)
- run output: `docs/run-2026-12-10-2310.txt` (live run against public testnet only)
- transaction hashes: read back through Arc RPC `eth_getTransactionReceipt` (status 1 for each listed tx)
