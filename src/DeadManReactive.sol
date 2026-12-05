// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";

/// @title DeadManReactive — a dead-man's switch for crypto inheritance.
/// @notice Deployed on Lasna (Reactive testnet). Subscribes to Pinged events
/// from the Heartbeat contract on Base Sepolia plus Cron100 ticks from the
/// legacy system contract. Each tick compares the Lasna block time with the
/// last-seen ping; once the owner-configured timeout passes with no ping, it
/// requests a callback to Vault.release() on Base Sepolia and the funds go to
/// the beneficiary. No bot, no server, no lawyer.
///
/// Design notes (all from the Reactive docs, dev.reactive.network):
/// - react() never reverts as a filter: unmatched logs fall through silently.
/// - The callback payload reserves its first argument as an address, which
///   the network overwrites with this contract's address; the Vault checks it
///   with onlyCallbackSender. The payload therefore carries address(0) as a
///   placeholder for that slot and the real beneficiary second.
/// - Callbacks are billed to the Vault on Base Sepolia, not to this contract.
/// - Deployment order: deploy this contract first, then the Vault (passing
///   this address), then set the Vault here via setVault(). The Vault address
///   starts unset and react() requests nothing until it is set.
/// - Timestamps, not block numbers: Base Sepolia has ~200 ms blocks since the
///   Denim upgrade, and the ping time comes from Base Sepolia while the
///   comparison runs on Lasna time, so short timeouts are sensitive to
///   cross-chain clock skew. The demo uses minutes; real use is months.
contract DeadManReactive is AbstractReactive {
    /// @notice Legacy system contract on Lasna, the Cron event emitter.
    address internal constant LEGACY_SYSTEM_ADDR = 0x0000000000000000000000000000000000fffFfF;

    /// @notice Topic0 of the Heartbeat Pinged(address,uint256) event.
    uint256 internal constant PING_TOPIC0 = uint256(keccak256("Pinged(address,uint256)"));

    /// @notice Topic0 of the Cron100 event (every 100 Lasna blocks, ~2 min).
    uint256 internal constant CRON100_TOPIC0 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;

    /// @notice Gas limit requested for the Vault.release callback on Base Sepolia.
    uint64 internal constant CALLBACK_GAS_LIMIT = 1_000_000;

    /// @notice Shortest timeout the owner may set (60 s). Guards against an
    /// accidental instant release from a fat-fingered zero timeout.
    uint256 public constant MIN_TIMEOUT = 60;

    /// @notice Vault owner (the person whose silence triggers the release).
    address public immutable owner;

    /// @notice Origin chain of the Heartbeat contract (Base Sepolia: 84532).
    uint256 public immutable originChainId;

    /// @notice Heartbeat contract on the origin chain.
    address public immutable heartbeat;

    /// @notice Destination chain of the Vault (Base Sepolia: 84532).
    uint256 public immutable destChainId;

    /// @notice Inactivity period after which the vault releases, in seconds.
    uint256 public timeout;

    /// @notice Current beneficiary.
    address public beneficiary;

    /// @notice Vault contract on the destination chain. Unset (address(0))
    /// until the owner sets it; react() requests no callback until then.
    address public vault;

    /// @notice Last ping time seen (Base Sepolia block time). Starts at the
    /// deployment time: deploying is itself proof of life.
    uint256 public lastPing;

    /// @notice True once a release callback has been requested. Once-only.
    bool public released;

    /// @notice True once the owner cancels. A cancelled switch never fires.
    bool public cancelled;

    event PingSeen(address indexed owner, uint256 timestamp);
    event ReleaseRequested(address indexed beneficiary, uint256 timestamp);
    event BeneficiaryChanged(address indexed oldBeneficiary, address indexed newBeneficiary);
    event TimeoutChanged(uint256 oldTimeout, uint256 newTimeout);
    event VaultChanged(address indexed oldVault, address indexed newVault);
    event Cancelled();

    error NotOwner();
    error AlreadyReleased();
    error AlreadyCancelled();
    error ZeroAddress();
    error TimeoutTooShort(uint256 timeout);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param originChainId_ Origin chain id (Base Sepolia: 84532).
    /// @param heartbeat_ Heartbeat contract on the origin chain.
    /// @param owner_ Vault owner whose pings reset the clock.
    /// @param timeout_ Inactivity timeout in seconds (>= MIN_TIMEOUT).
    /// @param beneficiary_ Initial beneficiary.
    /// @param destChainId_ Destination chain id (Base Sepolia: 84532).
    constructor(
        uint256 originChainId_,
        address heartbeat_,
        address owner_,
        uint256 timeout_,
        address beneficiary_,
        uint256 destChainId_
    ) payable {
        if (heartbeat_ == address(0)) revert ZeroAddress();
        if (owner_ == address(0)) revert ZeroAddress();
        if (beneficiary_ == address(0)) revert ZeroAddress();
        if (timeout_ < MIN_TIMEOUT) revert TimeoutTooShort(timeout_);

        originChainId = originChainId_;
        heartbeat = heartbeat_;
        owner = owner_;
        timeout = timeout_;
        beneficiary = beneficiary_;
        destChainId = destChainId_;
        lastPing = block.timestamp;

        SYSTEM.subscribe(originChainId_, heartbeat_, PING_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(
            block.chainid, LEGACY_SYSTEM_ADDR, CRON100_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    /// @notice Change the beneficiary. Owner only, before release/cancel.
    function setBeneficiary(address newBeneficiary) external onlyOwner {
        if (released) revert AlreadyReleased();
        if (cancelled) revert AlreadyCancelled();
        if (newBeneficiary == address(0)) revert ZeroAddress();
        address oldBeneficiary = beneficiary;
        beneficiary = newBeneficiary;
        emit BeneficiaryChanged(oldBeneficiary, newBeneficiary);
    }

    /// @notice Change the inactivity timeout. Owner only, before release/cancel.
    function setTimeout(uint256 newTimeout) external onlyOwner {
        if (released) revert AlreadyReleased();
        if (cancelled) revert AlreadyCancelled();
        if (newTimeout < MIN_TIMEOUT) revert TimeoutTooShort(newTimeout);
        uint256 oldTimeout = timeout;
        timeout = newTimeout;
        emit TimeoutChanged(oldTimeout, newTimeout);
    }

    /// @notice Set (or clear) the Vault to call back. Owner only, before
    /// release/cancel. Setting address(0) disables callbacks until set again.
    function setVault(address newVault) external onlyOwner {
        if (released) revert AlreadyReleased();
        if (cancelled) revert AlreadyCancelled();
        address oldVault = vault;
        vault = newVault;
        emit VaultChanged(oldVault, newVault);
    }

    /// @notice Permanently cancel the switch. Owner only, before release.
    /// Unsubscribes from both Pinged and Cron100 so no further reactive
    /// transactions are billed.
    function cancel() external onlyOwner {
        if (released) revert AlreadyReleased();
        if (cancelled) revert AlreadyCancelled();
        cancelled = true;
        SYSTEM.unsubscribe(originChainId, heartbeat, PING_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.unsubscribe(
            block.chainid, LEGACY_SYSTEM_ADDR, CRON100_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
        emit Cancelled();
    }

    /// @notice Settles outstanding reactive-transaction debt from this
    /// contract's balance. Exposed so anyone can fund and restart it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice True when a release is due right now: configured, not
    /// released, not cancelled, and the timeout has passed since the last
    /// ping. Guards against cross-chain clock skew: if Lasna time is behind
    /// the last Base Sepolia ping time, the switch is not due.
    function isDue() public view returns (bool) {
        if (released || cancelled || vault == address(0)) return false;
        if (block.timestamp < lastPing) return false;
        return block.timestamp - lastPing >= timeout;
    }

    /// @notice Seconds until the switch fires (0 when due, disabled, or
    /// already fired/cancelled).
    function timeRemaining() external view returns (uint256) {
        if (released || cancelled || vault == address(0)) return 0;
        if (block.timestamp < lastPing) return timeout;
        uint256 elapsed = block.timestamp - lastPing;
        if (elapsed >= timeout) return 0;
        return timeout - elapsed;
    }

    /// @inheritdoc IReactive
    /// @notice Routes on topic0. Pinged: only the owner's pings from the
    /// Heartbeat contract move the clock, and only forward in time.
    /// Cron100: when due, request the Vault.release callback exactly once.
    /// Anything else falls through silently — never revert as a filter.
    function react(LogRecord calldata log_) external onlySystem {
        if (log_.topic0 == PING_TOPIC0) {
            _onPing(log_);
        } else if (log_.topic0 == CRON100_TOPIC0) {
            _onCron(log_);
        }
    }

    function _onPing(LogRecord calldata log_) internal {
        if (log_.chainId != originChainId) return;
        if (log_.contractAddress != heartbeat) return;
        // Pinged(address,uint256): 2 topics (signature + indexed owner),
        // timestamp is the single non-indexed value in data.
        if (log_.opCode != 2) return;
        if (log_.data.length != 32) return;
        // topic1 holds an indexed address, zero-extended to 256 bits by the EVM.
        // forge-lint: disable-next-line(unsafe-typecast)
        address pinger = address(uint160(log_.topic1));
        if (pinger != owner) return;
        uint256 pingTime = abi.decode(log_.data, (uint256));
        // Monotonic guard: out-of-order delivery must not rewind the clock.
        if (pingTime > lastPing) {
            lastPing = pingTime;
            emit PingSeen(pinger, pingTime);
        }
    }

    function _onCron(LogRecord calldata log_) internal {
        if (log_.chainId != block.chainid) return;
        if (log_.contractAddress != LEGACY_SYSTEM_ADDR) return;
        if (!isDue()) return;

        released = true;
        emit ReleaseRequested(beneficiary, block.timestamp);

        bytes memory payload = abi.encodeWithSignature("release(address,address)", address(0), beneficiary);
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: destChainId, recipient: vault, gasLimit: CALLBACK_GAS_LIMIT, payload: payload
            })
        );
    }
}
