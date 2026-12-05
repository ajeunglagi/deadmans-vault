// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";

/// @notice Minimal ERC-20 interface, used only for the optional token leg.
interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title Vault — holds the inheritance funds until the dead-man switch fires.
/// @notice Deployed on Base Sepolia. Callback contract for DeadManReactive:
/// the only way funds leave is a single authorised release() call arriving
/// through the Base Sepolia callback proxy from the registered reactive
/// contract. Inherits AbstractCallback, so the proxy can bill this contract
/// for the callback gas: fund it, and keep a small reserve on the proxy via
/// depositTo before the release is due (see README) — the proxy charges
/// after the call, so the release itself must not leave the vault empty of
/// fee cover. Funds are the owner's test ETH plus, optionally, one ERC-20.
contract Vault is AbstractCallback {
    /// @notice The vault owner (the person whose funds these are).
    address public immutable owner;

    /// @notice Optional ERC-20 held alongside ETH. address(0) means ETH only.
    address public immutable token;

    /// @notice Current beneficiary. Changeable by the owner until release.
    address public beneficiary;

    /// @notice True once release() has run. Release is once-only.
    bool public released;

    /// @notice True once the owner cancels. A cancelled vault never releases.
    bool public cancelled;

    event Funded(address indexed from, uint256 amount);
    event BeneficiaryChanged(address indexed oldBeneficiary, address indexed newBeneficiary);
    event Cancelled();
    event Released(address indexed beneficiary, uint256 ethAmount, uint256 tokenAmount);

    error NotOwner();
    error AlreadyReleased();
    error AlreadyCancelled();
    error ZeroAddress();
    error ZeroBeneficiary();
    error BeneficiaryMismatch(address expected, address received);
    // Note: TransferFailed is inherited from AbstractPayer — do not redeclare.

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param callbackProxy_ Base Sepolia callback proxy (0xa6eA49Ed671B8a4dfCDd34E36b7a75Ac79B8A5a6).
    /// @param callbackSender_ DeadManReactive contract address on Lasna.
    /// @param owner_ Vault owner.
    /// @param beneficiary_ Initial beneficiary.
    /// @param token_ Optional ERC-20 token to hold; address(0) for ETH only.
    constructor(IPayable callbackProxy_, address callbackSender_, address owner_, address beneficiary_, address token_)
        payable
        AbstractCallback(callbackProxy_, callbackSender_)
    {
        if (owner_ == address(0)) revert ZeroAddress();
        if (beneficiary_ == address(0)) revert ZeroAddress();
        if (callbackSender_ == address(0)) revert ZeroAddress();
        owner = owner_;
        beneficiary = beneficiary_;
        token = token_;
    }

    /// @notice Accept ETH (the inheritance funds). Emits Funded.
    receive() external payable override {
        emit Funded(msg.sender, msg.value);
    }

    /// @notice Change the beneficiary. Owner only, before release/cancel.
    function setBeneficiary(address newBeneficiary) external onlyOwner {
        if (released) revert AlreadyReleased();
        if (cancelled) revert AlreadyCancelled();
        if (newBeneficiary == address(0)) revert ZeroBeneficiary();
        address oldBeneficiary = beneficiary;
        beneficiary = newBeneficiary;
        emit BeneficiaryChanged(oldBeneficiary, newBeneficiary);
    }

    /// @notice Permanently cancel the arrangement. Owner only, before release.
    /// After cancel, release() always reverts.
    function cancel() external onlyOwner {
        if (released) revert AlreadyReleased();
        if (cancelled) revert AlreadyCancelled();
        cancelled = true;
        emit Cancelled();
    }

    /// @notice Settles outstanding callback debt from this contract's balance.
    /// Exposed so anyone (e.g. the owner) can clear debt and keep the vault
    /// receivable. See the Reactive docs "Settling Debt On Demand" pattern.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Release everything to the beneficiary. Once-only.
    /// @dev Called by the Base Sepolia callback proxy; `reactive_` is the
    /// first payload argument, overwritten by the network with the address of
    /// the reactive contract that requested the callback. Both guards from
    /// AbstractCallback apply: the caller must be the proxy
    /// (onlyServiceProvider) and the injected address must be the registered
    /// reactive contract (onlyCallbackSender). `beneficiary_` must match the
    /// beneficiary stored here, so a stale reactive-side beneficiary can
    /// never redirect funds.
    /// @param reactive_ Injected reactive contract address (first payload arg).
    /// @param beneficiary_ Beneficiary named by the reactive contract.
    function release(address reactive_, address beneficiary_)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        if (released) revert AlreadyReleased();
        if (cancelled) revert AlreadyCancelled();
        if (beneficiary_ != beneficiary) {
            revert BeneficiaryMismatch(beneficiary, beneficiary_);
        }

        released = true;

        uint256 ethAmount = address(this).balance;
        uint256 tokenAmount = 0;
        if (token != address(0)) {
            tokenAmount = IERC20Minimal(token).balanceOf(address(this));
        }

        if (ethAmount > 0) {
            (bool ok,) = payable(beneficiary).call{value: ethAmount}("");
            if (!ok) revert TransferFailed();
        }
        if (tokenAmount > 0) {
            bool ok = IERC20Minimal(token).transfer(beneficiary, tokenAmount);
            if (!ok) revert TransferFailed();
        }

        emit Released(beneficiary, ethAmount, tokenAmount);
    }
}
