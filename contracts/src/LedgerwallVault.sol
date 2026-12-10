// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Ledgerwall — policy-enforced, non-custodial stablecoin payments for AI agents
/// @notice A human owner funds nothing through this contract. They keep tUSD8 in their own
///         wallet and sign EIP-3009 authorizations; the agent can only push those
///         authorizations through a policy the owner set: allowlisted merchant, per-payment
///         cap, daily cap, expiry, instant revoke. Funds move payer -> merchant in one tx.
///         The agent (or any relayer) pays gas.

interface IEIP3009 {
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;

    function balanceOf(address account) external view returns (uint256);
}

contract LedgerwallVault {
    struct Policy {
        address payer;          // the human whose tUSD8 is spent
        uint96 perPaymentCap;   // max value of one payment
        uint96 dailyCap;        // max value per UTC day
        uint64 expiresAt;       // unix seconds; 0 = no expiry
        uint96 spentToday;      // running spend for `day`
        uint64 day;             // block.timestamp / 1 days
        bool active;
        bool exists;
    }

    struct Receipt {
        address agent;
        address payer;
        address merchant;
        uint256 value;
        bytes32 memoHash;
        uint64 at;
    }

    uint256 private constant DAY = 1 days;

    address public owner;
    address public pendingOwner;
    address public token;
    bool public paused;

    mapping(address agent => Policy) public policies;
    mapping(address agent => mapping(address merchant => bool)) public allowedMerchant;
    mapping(bytes32 nonce => bool) public usedNonce;

    Receipt[] public receipts;

    event PolicySet(address indexed agent, address indexed payer, uint96 perPaymentCap, uint96 dailyCap, uint64 expiresAt);
    event PolicyRevoked(address indexed agent);
    event MerchantSet(address indexed agent, address indexed merchant, bool allowed);
    event Paid(
        address indexed agent,
        address indexed payer,
        address indexed merchant,
        uint256 value,
        bytes32 memoHash,
        bytes32 nonce,
        uint256 receiptId
    );
    event Paused(bool paused);
    event OwnerTransferStarted(address indexed to);
    event OwnerTransferred(address indexed to);

    error NotOwner();
    error NotPendingOwner();
    error ZeroAddress();
    error NotActive();
    error Expired();
    error PayerMismatch();
    error MerchantNotAllowed();
    error PerPaymentCapExceeded(uint256 value, uint256 cap);
    error DailyCapExceeded(uint256 value, uint256 remaining);
    error NonceAlreadyUsed();
    error EmptyMemo();
    error IsPaused();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address token_) {
        if (token_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        token = token_;
    }

    // ------------------------------------------------------------------ owner

    function setPolicy(
        address agent,
        address payer,
        uint96 perPaymentCap,
        uint96 dailyCap,
        uint64 expiresAt
    ) external onlyOwner {
        if (agent == address(0) || payer == address(0)) revert ZeroAddress();
        if (perPaymentCap == 0 || dailyCap == 0) revert PerPaymentCapExceeded(0, 0);
        if (expiresAt != 0 && expiresAt <= block.timestamp) revert Expired();
        Policy storage p = policies[agent];
        p.payer = payer;
        p.perPaymentCap = perPaymentCap;
        p.dailyCap = dailyCap;
        p.expiresAt = expiresAt;
        p.active = true;
        p.exists = true;
        emit PolicySet(agent, payer, perPaymentCap, dailyCap, expiresAt);
    }

    function setMerchant(address agent, address merchant, bool allowed) external onlyOwner {
        if (merchant == address(0)) revert ZeroAddress();
        allowedMerchant[agent][merchant] = allowed;
        emit MerchantSet(agent, merchant, allowed);
    }

    /// @notice Kill switch: the agent stops spending immediately. Funds never moved here.
    function revoke(address agent) external onlyOwner {
        policies[agent].active = false;
        emit PolicyRevoked(agent);
    }

    function setPaused(bool value) external onlyOwner {
        paused = value;
        emit Paused(value);
    }

    function startOwnerTransfer(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        pendingOwner = to;
        emit OwnerTransferStarted(to);
    }

    function acceptOwner() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnerTransferred(msg.sender);
    }

    // ------------------------------------------------------------------ agent

    /// @notice Execute a payment the payer signed with EIP-3009, if the agent's policy allows it.
    /// @dev Callable by the agent, a relayer, or anyone holding a valid payer signature —
    ///      the signature is the authority, the policy is the limit, gas is the caller's problem.
    function pay(
        address agent,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s,
        string calldata memo
    ) external returns (uint256 receiptId) {
        if (paused) revert IsPaused();
        Policy storage p = policies[agent];
        if (!p.exists || !p.active) revert NotActive();
        if (p.expiresAt != 0 && block.timestamp > p.expiresAt) revert Expired();
        if (from != p.payer) revert PayerMismatch();
        if (!allowedMerchant[agent][to]) revert MerchantNotAllowed();
        if (value == 0 || value > p.perPaymentCap) revert PerPaymentCapExceeded(value, p.perPaymentCap);
        if (bytes(memo).length == 0) revert EmptyMemo();

        uint64 today = uint64(block.timestamp / DAY);
        if (p.day != today) {
            p.day = today;
            p.spentToday = 0;
        }
        uint256 remaining = p.dailyCap > p.spentToday ? p.dailyCap - p.spentToday : 0;
        if (value > remaining) revert DailyCapExceeded(value, remaining);

        if (usedNonce[nonce]) revert NonceAlreadyUsed();
        usedNonce[nonce] = true;
        p.spentToday += uint96(value);

        IEIP3009(token).transferWithAuthorization(from, to, value, validAfter, validBefore, nonce, v, r, s);

        bytes32 memoHash = keccak256(bytes(memo));
        receipts.push(Receipt({agent: agent, payer: from, merchant: to, value: value, memoHash: memoHash, at: uint64(block.timestamp)}));
        receiptId = receipts.length - 1;
        emit Paid(agent, from, to, value, memoHash, nonce, receiptId);
    }

    // ------------------------------------------------------------------ views

    function receiptCount() external view returns (uint256) {
        return receipts.length;
    }

    function getReceipt(uint256 id) external view returns (Receipt memory) {
        return receipts[id];
    }

    /// @notice What is left for an agent today, and whether it can pay `value` to `merchant` right now.
    function canPay(address agent, address merchant, uint256 value)
        external
        view
        returns (bool allowed, string memory reason, uint256 remainingToday)
    {
        Policy storage p = policies[agent];
        if (paused) return (false, "paused", 0);
        if (!p.exists || !p.active) return (false, "policy inactive", 0);
        if (p.expiresAt != 0 && block.timestamp > p.expiresAt) return (false, "policy expired", 0);
        if (!allowedMerchant[agent][merchant]) return (false, "merchant not allowlisted", 0);
        if (value == 0 || value > p.perPaymentCap) return (false, "over per-payment cap", 0);
        uint64 today = uint64(block.timestamp / DAY);
        uint256 spent = p.day == today ? p.spentToday : 0;
        uint256 remaining = p.dailyCap > spent ? p.dailyCap - spent : 0;
        if (value > remaining) return (false, "over daily cap", remaining);
        return (true, "ok", remaining);
    }
}
