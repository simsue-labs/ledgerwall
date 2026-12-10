#!/usr/bin/env python3
"""Ledgerwall on Arc Testnet — live demo.

An AI agent pays merchants with USDC the human payer signed for (EIP-3009), and the
vault enforces the owner's policy on every call. Everything below runs against the
real Arc Testnet (chain 5042002, where USDC itself is the gas token): no server, no
custodian, and the vault never holds the money — funds move payer -> merchant in one
transaction.

Roles (testnet-only keys in .env):
  OWNER    — human; deploys, sets policy and the merchant allowlist, can revoke
  PAYER    — human; keeps USDC in their own wallet and signs authorisations
  AGENT    — the autonomous spender; pays gas, cannot withdraw or change its limits
  MERCHANT — receives the payment directly

Run:  python3 scripts/arc_demo.py            (full run; idempotent per policy day)
      python3 scripts/arc_demo.py --status   (read-only snapshot)
"""
from __future__ import annotations

import json
import os
import secrets
import sys
import time
from pathlib import Path

from eth_account import Account
from eth_utils import to_checksum_address
from web3 import Web3
from web3.exceptions import ContractLogicError

ROOT = Path(__file__).resolve().parent.parent
ENV = ROOT / ".env"

for line in ENV.read_text().splitlines():
    line = line.strip()
    if line and not line.startswith("#") and "=" in line:
        k, v = line.split("=", 1)
        os.environ.setdefault(k, v)

RPC = os.environ["RPC"]
USDC = to_checksum_address(os.environ["USDC"])
VAULT = to_checksum_address(os.environ["VAULT"])
CHAIN_ID = int(os.environ["CHAIN_ID"])

OWNER = Account.from_key(os.environ["OWNER_PRIVATE_KEY"])
PAYER = Account.from_key(os.environ["PAYER_PRIVATE_KEY"])
AGENT = Account.from_key(os.environ["AGENT_PRIVATE_KEY"])
MERCHANT = Account.from_key(os.environ["MERCHANT_PRIVATE_KEY"])

EIP3009_TYPES = {
    "TransferWithAuthorization": [
        {"name": "from", "type": "address"},
        {"name": "to", "type": "address"},
        {"name": "value", "type": "uint256"},
        {"name": "validAfter", "type": "uint256"},
        {"name": "validBefore", "type": "uint256"},
        {"name": "nonce", "type": "bytes32"},
    ]
}

ERC20_ABI = [
    {"name": "balanceOf", "type": "function", "stateMutability": "view",
     "inputs": [{"name": "a", "type": "address"}], "outputs": [{"name": "", "type": "uint256"}]},
    {"name": "transfer", "type": "function", "stateMutability": "nonpayable",
     "inputs": [{"name": "to", "type": "address"}, {"name": "v", "type": "uint256"}],
     "outputs": [{"name": "", "type": "bool"}]},
    {"name": "authorizationState", "type": "function", "stateMutability": "view",
     "inputs": [{"name": "a", "type": "address"}, {"name": "n", "type": "bytes32"}],
     "outputs": [{"name": "", "type": "bool"}]},
]

VAULT_JSON = json.loads((ROOT / "contracts/out/LedgerwallVault.sol/LedgerwallVault.json").read_text())
VAULT_ABI = VAULT_JSON["abi"]

# selector -> custom error name, so a revert prints as the policy it violated
ERRORS: dict[str, str] = {}
for entry in VAULT_ABI:
    if entry.get("type") == "error":
        sig = f"{entry['name']}({','.join(i['type'] for i in entry['inputs'])})"
        ERRORS["0x" + Web3.keccak(text=sig)[:4].hex()] = entry["name"]

w3 = Web3(Web3.HTTPProvider(RPC, request_kwargs={"timeout": 60}))
vault = w3.eth.contract(address=VAULT, abi=VAULT_ABI)
usdc = w3.eth.contract(address=USDC, abi=ERC20_ABI)


class PolicyRevert(Exception):
    pass


def log(msg: str) -> None:
    print(msg, flush=True)


def usd(x: int) -> str:
    return f"{x / 1_000_000:.6f} USDC"


def reason_of(exc: ContractLogicError) -> str:
    data = getattr(exc, "data", None)
    if isinstance(data, dict):
        data = data.get("data") or data.get("result")
    if isinstance(data, str) and data.startswith("0x") and len(data) >= 10:
        name = ERRORS.get(data[:10])
        if name:
            return name
    return str(exc).splitlines()[0][:140]


def call_first(fn, frm: str):
    """Simulate before sending: this is where a policy violation surfaces."""
    try:
        fn.call({"from": frm})
    except ContractLogicError as e:
        raise PolicyRevert(reason_of(e)) from e


def send(acct, fn, gas: int = 3_000_000) -> tuple[str, dict]:
    call_first(fn, acct.address)
    tx = fn.build_transaction({
        "from": acct.address,
        "nonce": w3.eth.get_transaction_count(acct.address),
        "chainId": CHAIN_ID,
        "gas": gas,
        "maxFeePerGas": w3.eth.gas_price,
        "maxPriorityFeePerGas": 0,  # Arc prices gas in USDC; no tip needed for a demo
    })
    signed = acct.sign_transaction(tx)
    h = w3.eth.send_raw_transaction(signed.raw_transaction)
    r = w3.eth.wait_for_transaction_receipt(h, timeout=180)
    if r["status"] != 1:
        raise PolicyRevert(f"reverted on chain (tx {h.hex()})")
    return h.hex(), r


def expect_revert(label: str, acct, fn) -> None:
    try:
        send(acct, fn)
    except PolicyRevert as e:
        log(f"[agent]    REVERTED  {label}: {e}")
        return
    raise SystemExit(f"[agent]    UNEXPECTED: {label} went through")


def sign_authorization(payer, to: str, value: int, valid_seconds: int = 900):
    nonce_bytes = secrets.token_bytes(32)
    now = int(time.time())
    msg = {
        "from": payer.address,
        "to": to,
        "value": value,
        "validAfter": now - 60,
        "validBefore": now + valid_seconds,
        "nonce": nonce_bytes,
    }
    domain = {"name": "USDC", "version": "2", "chainId": CHAIN_ID, "verifyingContract": USDC}
    signed = Account.sign_typed_data(payer.key, domain, EIP3009_TYPES, msg)
    return {
        "from": payer.address, "to": to, "value": value,
        "validAfter": msg["validAfter"], "validBefore": msg["validBefore"],
        "nonce": nonce_bytes,
        "v": signed.v,
        "r": signed.r.to_bytes(32, "big") if isinstance(signed.r, int) else signed.r,
        "s": signed.s.to_bytes(32, "big") if isinstance(signed.s, int) else signed.s,
    }, "0x" + nonce_bytes.hex()


def pay_fn(agent, auth, memo: str):
    return vault.functions.pay(
        agent.address, auth["from"], auth["to"], auth["value"], auth["validAfter"],
        auth["validBefore"], auth["nonce"], auth["v"], auth["r"], auth["s"], memo)


def balance(addr: str) -> int:
    return usdc.functions.balanceOf(addr).call()


def status() -> None:
    log(f"chain            {CHAIN_ID} (Arc Testnet)  block {w3.eth.block_number}")
    log(f"vault            {VAULT}")
    log(f"usdc             {USDC}  (native gas asset, 6dp)")
    log(f"owner            {vault.functions.owner().call()}")
    log(f"payer balance    {usd(balance(PAYER.address))}")
    log(f"agent balance    {usd(balance(AGENT.address))} (gas only)")
    log(f"merchant balance {usd(balance(MERCHANT.address))}")
    log(f"receipts         {vault.functions.receiptCount().call()}")
    allowed, reason, remaining = vault.functions.canPay(AGENT.address, MERCHANT.address, 400_000).call()
    log(f"canPay(0.4)      allowed={allowed} reason={reason!r} remainingToday={usd(remaining)}")


def main() -> int:
    log("\n=== Ledgerwall on Arc Testnet — live run ===")
    log(f"block {w3.eth.block_number} · agent pays gas in USDC · vault holds nothing")

    cap, daily = 1_000_000, 2_500_000
    h, _ = send(OWNER, vault.functions.setPolicy(AGENT.address, PAYER.address, cap, daily, 0))
    log(f"\n[owner]    policy: per-payment {usd(cap)} · daily {usd(daily)} · no expiry   tx {h}")
    h, _ = send(OWNER, vault.functions.setMerchant(AGENT.address, MERCHANT.address, True))
    log(f"[owner]    allowlist: merchant {MERCHANT.address}                     tx {h}")

    before_m, before_p = balance(MERCHANT.address), balance(PAYER.address)
    n_before = vault.functions.receiptCount().call()

    # 1 — an allowed payment the payer signed for
    auth, nonce = sign_authorization(PAYER, MERCHANT.address, 400_000)
    log(f"\n[agent]    payer signed EIP-3009 for {usd(auth['value'])} (nonce {nonce[:12]}…); agent submits it")
    h, _ = send(AGENT, pay_fn(AGENT, auth, "acme-api: 2,400 tokens"))
    log(f"[agent]    PAID     tx {h}")
    log(f"[agent]    merchant {usd(before_m)} -> {usd(balance(MERCHANT.address))}")
    log(f"[agent]    payer    {usd(before_p)} -> {usd(balance(PAYER.address))}")

    # 2 — over the per-payment cap, with a perfectly valid signature
    over, _ = sign_authorization(PAYER, MERCHANT.address, 1_500_000)
    log("\n[agent]    tries 1.50 USDC against a 1.00 per-payment cap (signature is valid)")
    expect_revert("over per-payment cap", AGENT, pay_fn(AGENT, over, "too much"))
    log(f"[agent]    merchant still {usd(balance(MERCHANT.address))}")

    # 3 — merchant that is not on the allowlist
    stranger = Account.create()
    a2, _ = sign_authorization(PAYER, stranger.address, 100_000)
    log(f"\n[agent]    tries a non-allowlisted merchant {stranger.address[:10]}…")
    expect_revert("merchant not allowlisted", AGENT, pay_fn(AGENT, a2, "stranger"))

    # 4 — replay an authorization that is already spent
    log("\n[agent]    replays the first authorization (same nonce)")
    expect_revert("nonce replay", AGENT, pay_fn(AGENT, auth, "replay"))

    # 5 — the owner's kill switch
    h, _ = send(OWNER, vault.functions.revoke(AGENT.address))
    log(f"\n[owner]    revoke(agent)   tx {h}")
    a3, _ = sign_authorization(PAYER, MERCHANT.address, 50_000)
    expect_revert("after revoke", AGENT, pay_fn(AGENT, a3, "after revoke"))

    # 6 — receipts the merchant can reconcile
    new = vault.functions.receiptCount().call() - n_before
    log(f"\n[ledger]   {new} new receipt(s) on chain")
    for i in range(n_before, n_before + new):
        r = vault.functions.getReceipt(i).call()
        log(f"           #{i} agent={r[0][:10]}… payer={r[1][:10]}… merchant={r[2][:10]}… {usd(r[3])}")
    log(f"[ledger]   merchant received {usd(balance(MERCHANT.address) - before_m)} in {new} payment(s)")
    log("\nAll expectations held on the live chain.")
    return 0


if __name__ == "__main__":
    status()
    if "--status" in sys.argv:
        raise SystemExit(0)
    raise SystemExit(main())
