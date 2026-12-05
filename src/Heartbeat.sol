// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Heartbeat — proof-of-life beacon for DeadMan's Vault.
/// @notice Deployed on Base Sepolia. The owner calls ping() whenever they are
/// alive; each call emits Pinged, which the DeadManReactive contract on Lasna
/// watches. Any address may ping, but only the vault owner's pings reset the
/// dead-man clock — the reactive contract filters on the indexed owner.
contract Heartbeat {
    /// @notice Emitted on every ping. `owner` is indexed so the reactive
    /// contract can filter on it (topic1); `timestamp` is the Base Sepolia
    /// block time at the moment of the ping.
    event Pinged(address indexed owner, uint256 timestamp);

    /// @notice Last ping time per address.
    mapping(address => uint256) public lastPing;

    /// @notice Record proof of life for the caller.
    function ping() external {
        lastPing[msg.sender] = block.timestamp;
        emit Pinged(msg.sender, block.timestamp);
    }
}
