// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {Heartbeat} from "../src/Heartbeat.sol";
import {Vault} from "../src/Vault.sol";
import {DeadManReactive} from "../src/DeadManReactive.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {ISubscriptionService} from "@reactive/src/interfaces/ISubscriptionService.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";

/// @notice Stand-in for the Reactive system contract (0x8888...). Etched over
/// the system address in tests so subscribe / callback-request calls hit real
/// code. debt() returns 0, everything else falls through silently.
contract MockSystem {
    receive() external payable {}

    fallback() external {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }
}

/// @notice Minimal mintable ERC-20 for the Vault token-leg test.
contract MockERC20 {
    string public name = "Mock Token";
    string public symbol = "MOCK";
    uint8 public decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;

    event Transfer(address indexed from, address indexed to, uint256 value);

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
        emit Transfer(address(0), to, amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "MockERC20: insufficient balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }
}

contract DeadMansVaultTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint256 constant BASE_SEPOLIA = 84532;
    uint256 constant TIMEOUT = 600; // 10 minutes, the demo timeout
    uint256 constant START_TIME = 1_000_000;
    uint256 constant REACTIVE_IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    uint256 constant PING_TOPIC0 = uint256(keccak256("Pinged(address,uint256)"));
    uint256 constant CRON100_TOPIC0 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;

    address owner = makeAddr("owner");
    address beneficiary = makeAddr("beneficiary");
    address stranger = makeAddr("stranger");
    address payable proxy = payable(makeAddr("proxy")); // stands in for the Base Sepolia callback proxy

    Heartbeat heartbeat;
    Vault vault;
    DeadManReactive reactive;
    MockSystem mockSystem;

    function setUp() public {
        vm.warp(START_TIME);
        mockSystem = new MockSystem();
        vm.etch(SYSTEM, address(mockSystem).code);

        heartbeat = new Heartbeat();
        reactive = new DeadManReactive(BASE_SEPOLIA, address(heartbeat), owner, TIMEOUT, beneficiary, BASE_SEPOLIA);
        vault = new Vault(IPayable(proxy), address(reactive), owner, beneficiary, address(0));
        vm.prank(owner);
        reactive.setVault(address(vault));
        vm.deal(address(vault), 10 ether);
    }

    // ---- helpers ----

    function _pingLog(address pinger, uint256 ts) internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: BASE_SEPOLIA,
            contractAddress: address(heartbeat),
            topic0: PING_TOPIC0,
            topic1: uint256(uint160(pinger)),
            topic2: 0,
            topic3: 0,
            data: abi.encode(ts),
            blockNumber: 1,
            opCode: 2,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _cronLog() internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: block.chainid,
            contractAddress: LEGACY_SYSTEM,
            topic0: CRON100_TOPIC0,
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: abi.encode(block.number),
            blockNumber: block.number,
            opCode: 1,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _reactAsSystem(IReactive.LogRecord memory log) internal {
        vm.prank(SYSTEM);
        reactive.react(log);
    }

    function _expectedCallback() internal view returns (bytes memory) {
        ISystemContract.CallbackConfiguration_V_1_0 memory cfg = ISystemContract.CallbackConfiguration_V_1_0({
            chainId: BASE_SEPOLIA,
            recipient: address(vault),
            gasLimit: 1_000_000,
            payload: abi.encodeWithSignature("release(address,address)", address(0), beneficiary)
        });
        return abi.encodeWithSelector(ISystemContract.requestCallbackV_1_0.selector, cfg);
    }

    function _warpPastTimeout() internal {
        vm.warp(START_TIME + TIMEOUT);
    }

    // ---- Heartbeat ----

    function testHeartbeatPingRecordsAndEmits() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, true, address(heartbeat));
        emit Heartbeat.Pinged(owner, START_TIME);
        heartbeat.ping();
        assertEq(heartbeat.lastPing(owner), START_TIME);
    }

    // ---- Reactive: ping handling ----

    function testPingUpdatesLastPing() public {
        _reactAsSystem(_pingLog(owner, START_TIME + 100));
        assertEq(reactive.lastPing(), START_TIME + 100);
    }

    function testNonOwnerPingIgnored() public {
        _reactAsSystem(_pingLog(stranger, START_TIME + 100));
        assertEq(reactive.lastPing(), START_TIME);
    }

    function testPingFromWrongContractIgnored() public {
        IReactive.LogRecord memory log = _pingLog(owner, START_TIME + 100);
        log.contractAddress = stranger;
        _reactAsSystem(log);
        assertEq(reactive.lastPing(), START_TIME);
    }

    function testPingFromWrongChainIgnored() public {
        IReactive.LogRecord memory log = _pingLog(owner, START_TIME + 100);
        log.chainId = 1;
        _reactAsSystem(log);
        assertEq(reactive.lastPing(), START_TIME);
    }

    function testPingWrongOpCodeIgnored() public {
        IReactive.LogRecord memory log = _pingLog(owner, START_TIME + 100);
        log.opCode = 1; // Pinged is a LOG2 (signature + indexed owner)
        _reactAsSystem(log);
        assertEq(reactive.lastPing(), START_TIME);
    }

    function testMalformedPingDataIgnored() public {
        IReactive.LogRecord memory log = _pingLog(owner, START_TIME + 100);
        log.data = hex"00"; // not 32 bytes; must not revert, must be ignored
        _reactAsSystem(log);
        assertEq(reactive.lastPing(), START_TIME);
    }

    function testPingDoesNotRewindClock() public {
        _reactAsSystem(_pingLog(owner, START_TIME + 500));
        _reactAsSystem(_pingLog(owner, START_TIME + 100)); // stale delivery
        assertEq(reactive.lastPing(), START_TIME + 500);
    }

    // ---- Reactive: timeout math + callback ----

    function testCronBeforeTimeoutDoesNothing() public {
        vm.warp(START_TIME + TIMEOUT - 1);
        vm.expectCall(SYSTEM, _expectedCallback(), 0);
        _reactAsSystem(_cronLog());
        assertFalse(reactive.released());
    }

    function testCronAfterTimeoutRequestsCallbackOnce() public {
        _warpPastTimeout();
        vm.expectCall(SYSTEM, _expectedCallback());
        _reactAsSystem(_cronLog());
        assertTrue(reactive.released());
    }

    function testSecondCronAfterReleaseRequestsNothing() public {
        _warpPastTimeout();
        _reactAsSystem(_cronLog());
        assertTrue(reactive.released());
        vm.expectCall(SYSTEM, _expectedCallback(), 0);
        _reactAsSystem(_cronLog());
        assertTrue(reactive.released());
    }

    function testPingResetsClock() public {
        _reactAsSystem(_pingLog(owner, START_TIME + 300));
        vm.warp(START_TIME + TIMEOUT); // 300 s since the ping: not due
        _reactAsSystem(_cronLog());
        // No callback was requested: released is only set when one is.
        assertFalse(reactive.released());

        vm.warp(START_TIME + 300 + TIMEOUT); // 600 s since the ping: due
        vm.expectCall(SYSTEM, _expectedCallback());
        _reactAsSystem(_cronLog());
        assertTrue(reactive.released());
    }

    function testNoVaultNoCallback() public {
        DeadManReactive unlinked =
            new DeadManReactive(BASE_SEPOLIA, address(heartbeat), owner, TIMEOUT, beneficiary, BASE_SEPOLIA);
        _warpPastTimeout();
        vm.expectCall(SYSTEM, _expectedCallback(), 0);
        vm.prank(SYSTEM);
        unlinked.react(_cronLog());
        assertFalse(unlinked.released());
    }

    function testIsDueAndTimeRemaining() public {
        assertFalse(reactive.isDue());
        assertEq(reactive.timeRemaining(), TIMEOUT);
        vm.warp(START_TIME + TIMEOUT - 1);
        assertFalse(reactive.isDue());
        assertEq(reactive.timeRemaining(), 1);
        _warpPastTimeout();
        assertTrue(reactive.isDue());
        assertEq(reactive.timeRemaining(), 0);
    }

    // ---- Reactive: cancel + owner controls ----

    function testOwnerCanCancel() public {
        vm.expectCall(
            SYSTEM,
            abi.encodeWithSelector(
                ISubscriptionService.unsubscribe.selector,
                BASE_SEPOLIA,
                address(heartbeat),
                PING_TOPIC0,
                REACTIVE_IGNORE,
                REACTIVE_IGNORE,
                REACTIVE_IGNORE
            )
        );
        vm.expectCall(
            SYSTEM,
            abi.encodeWithSelector(
                ISubscriptionService.unsubscribe.selector,
                block.chainid,
                LEGACY_SYSTEM,
                CRON100_TOPIC0,
                REACTIVE_IGNORE,
                REACTIVE_IGNORE,
                REACTIVE_IGNORE
            )
        );
        vm.prank(owner);
        reactive.cancel();
        assertTrue(reactive.cancelled());

        _warpPastTimeout();
        vm.expectCall(SYSTEM, _expectedCallback(), 0);
        _reactAsSystem(_cronLog());
        assertFalse(reactive.released());
    }

    function testCancelAfterReleaseReverts() public {
        _warpPastTimeout();
        _reactAsSystem(_cronLog());
        vm.prank(owner);
        vm.expectRevert(DeadManReactive.AlreadyReleased.selector);
        reactive.cancel();
    }

    function testOwnerOnlySetters() public {
        vm.prank(stranger);
        vm.expectRevert(DeadManReactive.NotOwner.selector);
        reactive.setBeneficiary(stranger);

        vm.prank(stranger);
        vm.expectRevert(DeadManReactive.NotOwner.selector);
        reactive.setTimeout(700);

        vm.prank(stranger);
        vm.expectRevert(DeadManReactive.NotOwner.selector);
        reactive.setVault(stranger);

        vm.prank(stranger);
        vm.expectRevert(DeadManReactive.NotOwner.selector);
        reactive.cancel();
    }

    function testSetTimeoutTooShort() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(DeadManReactive.TimeoutTooShort.selector, 59));
        reactive.setTimeout(59);
    }

    function testConstructorTimeoutTooShort() public {
        vm.expectRevert(abi.encodeWithSelector(DeadManReactive.TimeoutTooShort.selector, 0));
        new DeadManReactive(BASE_SEPOLIA, address(heartbeat), owner, 0, beneficiary, BASE_SEPOLIA);
    }

    function testReactRevertsForNonSystem() public {
        vm.expectRevert(abi.encodeWithSignature("NotAuthorized(address,address)", address(this), SYSTEM));
        reactive.react(_cronLog());
    }

    function testCoverDebtWithZeroDebt() public {
        reactive.coverDebt(); // mock system reports 0 debt: must not revert
    }

    // ---- Vault: callback auth + release ----

    function testVaultReleaseRejectsNonProxy() public {
        vm.expectRevert(abi.encodeWithSignature("NotAuthorized(address,address)", address(this), proxy));
        vault.release(address(reactive), beneficiary);
    }

    function testVaultReleaseRejectsWrongReactive() public {
        vm.prank(proxy);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, stranger, address(reactive))
        );
        vault.release(stranger, beneficiary);
    }

    function testVaultReleasePaysOutOnce() public {
        uint256 before = beneficiary.balance;
        vm.prank(proxy);
        vault.release(address(reactive), beneficiary);
        assertEq(beneficiary.balance - before, 10 ether);
        assertEq(address(vault).balance, 0);
        assertTrue(vault.released());

        vm.prank(proxy);
        vm.expectRevert(Vault.AlreadyReleased.selector);
        vault.release(address(reactive), beneficiary);
    }

    function testVaultReleaseRejectsBeneficiaryMismatch() public {
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(Vault.BeneficiaryMismatch.selector, beneficiary, stranger));
        vault.release(address(reactive), stranger);
    }

    function testVaultCancelBlocksRelease() public {
        vm.prank(owner);
        vault.cancel();
        assertTrue(vault.cancelled());
        vm.prank(proxy);
        vm.expectRevert(Vault.AlreadyCancelled.selector);
        vault.release(address(reactive), beneficiary);
    }

    function testVaultSetBeneficiary() public {
        vm.prank(owner);
        vault.setBeneficiary(stranger);
        assertEq(vault.beneficiary(), stranger);

        vm.prank(stranger);
        vm.expectRevert(Vault.NotOwner.selector);
        vault.setBeneficiary(owner);
    }

    function testVaultTokenLeg() public {
        MockERC20 token = new MockERC20();
        Vault tokenVault = new Vault(IPayable(proxy), address(reactive), owner, beneficiary, address(token));
        vm.deal(address(tokenVault), 1 ether);
        token.mint(address(tokenVault), 5_000 ether);

        uint256 ethBefore = beneficiary.balance;
        uint256 tokenBefore = token.balanceOf(beneficiary);
        vm.prank(proxy);
        tokenVault.release(address(reactive), beneficiary);
        assertEq(beneficiary.balance - ethBefore, 1 ether);
        assertEq(token.balanceOf(beneficiary) - tokenBefore, 5_000 ether);
        assertEq(address(tokenVault).balance, 0);
        assertEq(token.balanceOf(address(tokenVault)), 0);
    }
}
