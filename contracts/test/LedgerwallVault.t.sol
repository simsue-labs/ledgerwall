// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/LedgerwallVault.sol";
import "./MockUSD8.sol";

contract LedgerwallVaultTest is Test {
    LedgerwallVault vault;
    MockUSD8 token;

    address ownerAddr = address(0xA11CE);      // the human owner of the policy
    address payerKeyAddr;                      // the human's wallet key (signs EIP-3009)
    uint256 payerPk = 0xB0B;
    address agentAddr = address(0xA6E47);      // the AI agent key (submits, pays gas)
    address merchantA = address(0x4E11);
    address merchantB = address(0x4E22);       // not allowlisted
    address relayer = address(0xFEED);

    uint256 constant U = 1e6; // one tUSD8

    function setUp() public {
        payerKeyAddr = vm.addr(payerPk);
        token = new MockUSD8();
        vm.prank(ownerAddr);
        vault = new LedgerwallVault(address(token));
        token.mint(payerKeyAddr, 1_000 * U);
    }

    // helpers ------------------------------------------------------------

    function _policy(uint96 perCap, uint96 dailyCap, uint64 expiresAt) internal {
        vm.prank(ownerAddr);
        vault.setPolicy(agentAddr, payerKeyAddr, perCap, dailyCap, expiresAt);
        vm.prank(ownerAddr);
        vault.setMerchant(agentAddr, merchantA, true);
    }

    function _sign(address to, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            token.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(token.TRANSFER_TYPEHASH(), payerKeyAddr, to, value, validAfter, validBefore, nonce))
        ));
        (v, r, s) = vm.sign(payerPk, digest);
    }

    function _pay(address caller, address to, uint256 value, bytes32 nonce, string memory memo) internal returns (uint256) {
        (uint8 v, bytes32 r, bytes32 s) = _sign(to, value, 0, block.timestamp + 1 hours, nonce);
        vm.prank(caller);
        return vault.pay(agentAddr, payerKeyAddr, to, value, 0, block.timestamp + 1 hours, nonce, v, r, s, memo);
    }

    // tests --------------------------------------------------------------

    function test_paysAllowlistedMerchantAndRecordsReceipt() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        bytes32 nonce = keccak256("n1");
        uint256 before = token.balanceOf(merchantA);

        uint256 id = _pay(agentAddr, merchantA, 7 * U, nonce, "invoice: acme-cloud, january");

        assertEq(token.balanceOf(merchantA) - before, 7 * U, "merchant paid");
        assertEq(vault.receiptCount(), 1, "one receipt");
        LedgerwallVault.Receipt memory r = vault.getReceipt(id);
        address agent = r.agent;
        address payer = r.payer;
        address merchant = r.merchant;
        uint256 value = r.value;
        bytes32 memoHash = r.memoHash;
        uint64 at = r.at;
        assertEq(agent, agentAddr);
        assertEq(payer, payerKeyAddr);
        assertEq(merchant, merchantA);
        assertEq(value, 7 * U);
        assertEq(memoHash, keccak256("invoice: acme-cloud, january"));
        assertGt(at, 0);
        // the contract never holds funds: non-custodial by construction
        assertEq(token.balanceOf(address(vault)), 0);
    }

    function test_relayerPaysGasNotTheAgentOrPayer() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        uint256 agentBalance = agentAddr.balance;
        _pay(relayer, merchantA, 1 * U, keccak256("n2"), "relayed invoice");
        assertEq(agentAddr.balance, agentBalance, "agent spent no native gas in this hop");
        assertEq(token.balanceOf(merchantA), 1 * U);
    }

    function test_blocksMerchantThatIsNotAllowlisted() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantB, 1 * U, 0, block.timestamp + 1 hours, keccak256("n3"));
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.MerchantNotAllowed.selector);
        vault.pay(agentAddr, payerKeyAddr, merchantB, 1 * U, 0, block.timestamp + 1 hours, keccak256("n3"), v, r, s, "attacker invoice");
    }

    function test_blocksOverPerPaymentCap() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantA, 11 * U, 0, block.timestamp + 1 hours, keccak256("n4"));
        vm.prank(agentAddr);
        vm.expectRevert(abi.encodeWithSelector(LedgerwallVault.PerPaymentCapExceeded.selector, 11 * U, 10 * U));
        vault.pay(agentAddr, payerKeyAddr, merchantA, 11 * U, 0, block.timestamp + 1 hours, keccak256("n4"), v, r, s, "big invoice");
    }

    function test_enforcesDailyCap() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        _pay(agentAddr, merchantA, 10 * U, keccak256("d1"), "day 1");
        _pay(agentAddr, merchantA, 10 * U, keccak256("d2"), "day 2");
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantA, 6 * U, 0, block.timestamp + 1 hours, keccak256("d3"));
        vm.prank(agentAddr);
        vm.expectRevert(abi.encodeWithSelector(LedgerwallVault.DailyCapExceeded.selector, 6 * U, 5 * U));
        vault.pay(agentAddr, payerKeyAddr, merchantA, 6 * U, 0, block.timestamp + 1 hours, keccak256("d3"), v, r, s, "day 3");

        // next day the budget resets
        vm.warp(block.timestamp + 1 days);
        _pay(agentAddr, merchantA, 10 * U, keccak256("d4"), "next day");
    }

    function test_rejectsExpiredPolicy() public {
        _policy(uint96(10 * U), uint96(25 * U), uint64(block.timestamp + 1 hours));
        vm.warp(block.timestamp + 2 hours);
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("e1"));
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.Expired.selector);
        vault.pay(agentAddr, payerKeyAddr, merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("e1"), v, r, s, "late invoice");
    }

    function test_revokeStopsSpendingImmediately() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        _pay(agentAddr, merchantA, 1 * U, keccak256("r1"), "before revoke");
        vm.prank(ownerAddr);
        vault.revoke(agentAddr);
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("r2"));
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.NotActive.selector);
        vault.pay(agentAddr, payerKeyAddr, merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("r2"), v, r, s, "after revoke");
    }

    function test_pauseStopsEverything() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        vm.prank(ownerAddr);
        vault.setPaused(true);
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("p1"));
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.IsPaused.selector);
        vault.pay(agentAddr, payerKeyAddr, merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("p1"), v, r, s, "paused invoice");
    }

    function test_rejectsReplayedNonce() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        bytes32 nonce = keccak256("dup");
        _pay(agentAddr, merchantA, 1 * U, nonce, "first");
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantA, 1 * U, 0, block.timestamp + 1 hours, nonce);
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.NonceAlreadyUsed.selector);
        vault.pay(agentAddr, payerKeyAddr, merchantA, 1 * U, 0, block.timestamp + 1 hours, nonce, v, r, s, "replay");
    }

    function test_rejectsAuthorizationFromAnotherPayer() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        uint256 strangerPk = 0xC0FFEE;
        address stranger = vm.addr(strangerPk);
        token.mint(stranger, 100 * U);
        bytes32 nonce = keccak256("s1");
        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            token.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(token.TRANSFER_TYPEHASH(), stranger, merchantA, 1 * U, uint256(0), block.timestamp + 1 hours, nonce))
        ));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(strangerPk, digest);
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.PayerMismatch.selector);
        vault.pay(agentAddr, stranger, merchantA, 1 * U, 0, block.timestamp + 1 hours, nonce, v, r, s, "not my money");
    }

    function test_requiresMemo() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        (uint8 v, bytes32 r, bytes32 s) = _sign(merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("m1"));
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.EmptyMemo.selector);
        vault.pay(agentAddr, payerKeyAddr, merchantA, 1 * U, 0, block.timestamp + 1 hours, keccak256("m1"), v, r, s, "");
    }

    function test_canPayReportsReasonAndRemaining() public {
        _policy(uint96(10 * U), uint96(25 * U), 0);
        _pay(agentAddr, merchantA, 10 * U, keccak256("c1"), "first");
        (bool ok, string memory reason, uint256 remaining) = vault.canPay(agentAddr, merchantA, 12 * U);
        assertFalse(ok);
        assertEq(reason, "over per-payment cap");
        (ok, reason, remaining) = vault.canPay(agentAddr, merchantB, 5 * U);
        assertFalse(ok);
        assertEq(reason, "merchant not allowlisted");
        (ok, reason, remaining) = vault.canPay(agentAddr, merchantA, 15 * U);
        assertFalse(ok);
        assertEq(reason, "over per-payment cap");
        (ok, , remaining) = vault.canPay(agentAddr, merchantA, 5 * U);
        assertTrue(ok);
        assertEq(remaining, 15 * U);
    }

    function test_onlyOwnerCanChangePolicy() public {
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.NotOwner.selector);
        vault.setPolicy(agentAddr, payerKeyAddr, uint96(10 * U), uint96(25 * U), 0);
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.NotOwner.selector);
        vault.setMerchant(agentAddr, merchantB, true);
        vm.prank(agentAddr);
        vm.expectRevert(LedgerwallVault.NotOwner.selector);
        vault.revoke(agentAddr);
    }

    function test_ownerTransferIsTwoStep() public {
        vm.prank(ownerAddr);
        vault.startOwnerTransfer(address(0xD00D));
        vm.prank(address(0xBEEF));
        vm.expectRevert(LedgerwallVault.NotPendingOwner.selector);
        vault.acceptOwner();
        vm.prank(address(0xD00D));
        vault.acceptOwner();
        assertEq(vault.owner(), address(0xD00D));
    }
}
