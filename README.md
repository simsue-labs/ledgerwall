# Ledgerwall

**Policy-enforced, non-custodial USDC payments for AI agents — live on Arc Testnet.**

An agent can pay merchants with USDC without ever holding the money. The human keeps USDC in
their own wallet and signs an [EIP-3009](https://eips.ethereum.org/EIPS/eip-3009)
`TransferWithAuthorization`; the agent (or any relayer) submits it through `LedgerwallVault`,
which checks the owner's policy first and forwards the signed transfer straight from payer to
merchant in the same transaction. A payment outside the policy reverts — the vault holds no
balance to drain and the agent has no function to withdraw, approve, or raise its own limits.

```
payer (human wallet, holds USDC)          owner (human)
        │  signs EIP-3009 off-chain             │ setPolicy / setMerchant / revoke
        ▼                                       ▼
   authorization ──► agent ──► LedgerwallVault ──► USDC.transferWithAuthorization ──► merchant
   (no gas)          (pays gas in USDC)   policy: payer, allowlisted merchant,
                                          per-payment cap, daily cap, expiry, nonce, paused
```

## Live on Arc Testnet

| item | value |
| --- | --- |
| chain | Arc Testnet, chain id `5042002`, RPC `https://rpc.testnet.arc.io` |
| gas asset | **USDC itself** (native, ERC-20 view `0x3600000000000000000000000000000000000000`, 6 dp) |
| vault | [`0x4e5747f04FF4236E6756B3FD08825D2505252Fb9`](https://explorer.testnet.arc.io/address/0x4e5747f04FF4236E6756B3FD08825D2505252Fb9) |
| deployment tx | [`0x327221851e7abc27ff087e36cf6853630aa2787a179609e75efc69c285e7e847`](https://explorer.testnet.arc.io/tx/0x327221851e7abc27ff087e36cf6853630aa2787a179609e75efc69c285e7e847) |
| first live payment (0.40 USDC) | [`0xe9c5ffd84ee98f17fd9d1ff985e54df43c4665498f0a2d792e95c9f238f4493c`](https://explorer.testnet.arc.io/tx/0xe9c5ffd84ee98f17fd9d1ff985e54df43c4665498f0a2d792e95c9f238f4493c) |
| policy set / allowlist / revoke | `0xc946e701…`, `0xdb959a10…`, `0x15f8c0a1…` |
| contract tests | `forge test` → **14/14 pass** |

### What one live run shows (2026-12-10, full log in [`docs/run-2026-12-10.txt`](docs/run-2026-12-10.txt))

| step | who | result |
| --- | --- | --- |
| set policy: 1.00 USDC per payment, 2.50 per UTC day, no expiry | owner | accepted |
| allowlist one merchant | owner | accepted |
| payer signs 0.40 USDC EIP-3009, agent submits | agent | **paid**, payer 5.60 → 5.20, merchant +0.40 |
| same signature scheme for 1.50 USDC (over the 1.00 cap) | agent | **reverted `PerPaymentCapExceeded`** |
| a merchant that is not allowlisted | agent | **reverted `MerchantNotAllowed`** |
| replay an already-spent authorization | agent | **reverted `NonceAlreadyUsed`** |
| payment after the owner calls `revoke(agent)` | agent | **reverted `NotActive`** |
| receipts | anyone | `receiptCount`/`getReceipt` reconcile what the merchant received |

The agent paid gas in USDC and never held a cent of the payer's money; the four failures are
the product. The last column is the reason a human can read, because each rule is its own
custom error and `canPay(agent, merchant, value)` returns the same answer before anything is
signed.

## Policy surface (all set by the owner, none reachable by the agent)

- `setPolicy(agent, payer, perPaymentCap, dailyCap, expiresAt)` — who may spend, whose money,
  the per-payment and per-UTC-day ceiling, optional expiry.
- `setMerchant(agent, merchant, allowed)` — merchant allowlist, per agent.
- `revoke(agent)` — instant kill switch; `setPaused(bool)` — global stop.
- `pay(...)` — the only spending path. It checks pause, policy, expiry, payer match, merchant
  allowlist, per-payment cap, daily cap and nonce replay before calling the token, then writes an
  on-chain `Receipt{agent, payer, merchant, value, memoHash, at}`.
- `canPay(agent, merchant, value)` — the same checks as a read, so a UI or an agent can ask
  "would this be allowed" without paying gas for a revert.

Because the token call is `transferWithAuthorization(payer → merchant)`, the funds never enter
the vault. There is nothing to steal from the contract, and the agent's spending limit is
enforced by a contract the agent cannot modify.

## Why Arc and USDC

- **USDC is the gas token on Arc**, so a payment and its settlement carry one asset and one
  balance — no ETH top-up, no second token in the agent's wallet.
- **EIP-3009 is a USDC capability**: the payer authorises a transfer off-chain and the agent
  submits it, which is exactly the split a delegation needs (the signer stays the owner).
- Fees are denominated in dollars, which is what makes a per-call payment of a few cents
  economically legible for an agent.

## Layout

```
contracts/
  src/LedgerwallVault.sol      one contract, ~230 lines, no dependencies
  test/LedgerwallVault.t.sol   14 tests: caps, daily rollover, replay, expiry, revoke, pause,
                               allowlist, receipt indexing, EIP-3009 path, relayer pays gas
  test/MockUSD8.sol            EIP-3009 token for tests
scripts/arc_demo.py            live demo / e2e check on Arc Testnet (python + web3 + eth-account)
docs/run-2026-12-10.txt         the captured live run in this README
docs/DEPLOY.md                 deploy + demo in five commands
```

## Run it yourself

```bash
# 1. contracts
cd contracts
forge install foundry-rs/forge-std   # if lib/ is not present
forge test                            # 14 passed

# 2. live check against Arc Testnet (testnet keys only)
cp .env.example ../.env               # fill in four testnet keys, then:
cd .. && python3 -m pip install web3 eth-account
python3 scripts/arc_demo.py --status  # read-only
python3 scripts/arc_demo.py           # set policy, pay, and watch four payments revert
```

Testnet USDC comes from <https://faucet.circle.com> (Arc Testnet, no account needed).

## Honest limits

- Single token per vault (USDC here), one policy per agent, one payer per agent.
- No audit. The contract is small and the tests cover the policy paths, but it has not been
  reviewed by a third party.
- `pay` trusts the token to implement EIP-3009; a token that lies about it would not be caught.
- No withdrawal path exists by design — if a payer wants funds back, they never left the wallet.
- Merchant allowlist is per (agent, merchant); per-merchant budgets are the next step.
- Settlement is single-chain (Arc). Cross-chain funding via CCTP and x402/Nanopayments in front
  of the vault are the roadmap, not this version.

## License

MIT — see [LICENSE](LICENSE).
