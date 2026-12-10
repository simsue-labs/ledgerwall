# Deploy and demo Ledgerwall on Arc Testnet

Five commands from a clean checkout. Everything here runs on public testnets only.

## 0. Prerequisites

- [Foundry](https://getfoundry.sh) (`forge`, `cast`)
- Python 3.10+ with `web3` and `eth-account`
- Testnet USDC on Arc from <https://faucet.circle.com> → network **Arc Testnet**, address you
  will use as the **owner** (USDC is also the gas token, so this one drip pays for deployment
  and the demo).

## 1. Contracts

```bash
cd contracts
forge install foundry-rs/forge-std
forge test            # 14 passed
```

## 2. Keys and environment

Four testnet-only roles: `OWNER` (human who sets policy), `PAYER` (human whose USDC is spent),
`AGENT` (pays gas, submits authorisations), `MERCHANT` (receives).

```bash
cp .env.example .env    # then fill in RPC, CHAIN_ID, USDC and four keys
```

## 3. Deploy

```bash
cd contracts
forge create src/LedgerwallVault.sol:LedgerwallVault \
  --broadcast --rpc-url "$RPC" --private-key "$OWNER_PRIVATE_KEY" \
  --constructor-args "$USDC"
```

Put the printed address in `.env` as `VAULT`.

## 4. Fund the demo roles (USDC on Arc)

```bash
cast send "$USDC" "transfer(address,uint256)(bool)" "$PAYER_ADDRESS"  6000000 --rpc-url "$RPC" --private-key "$OWNER_PRIVATE_KEY"
cast send "$USDC" "transfer(address,uint256)(bool)" "$AGENT_ADDRESS"   500000 --rpc-url "$RPC" --private-key "$OWNER_PRIVATE_KEY"
```

## 5. Run

```bash
python3 scripts/arc_demo.py --status   # read-only snapshot
python3 scripts/arc_demo.py            # policy, one real payment, four policy reverts
```

Expected tail:

```
[agent]    PAID     tx 0x…            merchant 0.800000 USDC -> 1.200000 USDC
[agent]    REVERTED  over per-payment cap: PerPaymentCapExceeded
[agent]    REVERTED  merchant not allowlisted: MerchantNotAllowed
[agent]    REVERTED  nonce replay: NonceAlreadyUsed
[agent]    REVERTED  after revoke: NotActive
All expectations held on the live chain.
```

## Reading the result on the explorer

- The vault address opens at <https://explorer.testnet.arc.io/address/…>; the `Paid` events and
  the `receipts`/`getReceipt` views are the merchant-side record.
- A reverted policy call shows as a failed transaction with the custom-error selector; the demo
  script decodes it to the rule name printed above.

## Notes

- `--constructor-args` must come last on `forge create`; anything after it is read as another
  constructor argument.
- On Arc the native balance (18 dp) and the USDC ERC-20 balance (6 dp) are the same pool. Use the
  ERC-20 view for every amount in this project.
