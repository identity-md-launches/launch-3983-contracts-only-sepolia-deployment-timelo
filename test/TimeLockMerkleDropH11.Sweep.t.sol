// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH11} from "../src/TimeLockMerkleDropH11.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Refuses every ETH transfer.
contract RefusingRecipient {
    receive() external payable {
        revert("no thanks");
    }
}

/// @dev Placed at the owner's address: tries to sweep again while it is being paid.
contract ReenteringOwner {
    TimeLockMerkleDropH11 public drop;
    uint256 public attempts;
    bool public reentered;
    bytes4 public reentryError;

    function arm(TimeLockMerkleDropH11 target) external {
        drop = target;
    }

    function sweepToSelf() external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        ++attempts;
        try drop.sweepAfterExpiry(payable(address(this))) {
            reentered = true;
        } catch (bytes memory reason) {
            reentryError = bytes4(reason);
        }
    }
}

contract TimeLockMerkleDropH11SweepTest is DropFixture {
    address payable internal treasury = payable(makeAddr("treasury"));
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        _deployFixture();
    }

    function _fund(uint256 amount) internal {
        vm.deal(address(this), amount);
        (bool ok,) = address(real).call{value: amount}("");
        assertTrue(ok, "deposit failed");
    }

    // ───────────────────────────── deposits ─────────────────────────────

    function test_receiveAcceptsEthAtAnyTimeAndLogsIt() public {
        uint256[4] memory times = [uint256(1), UNLOCK_AT, EXPIRES_AT - 1, EXPIRES_AT + 30 days];
        vm.deal(stranger, 4 ether);
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.expectEmit(true, true, true, true, address(real));
            emit TimeLockMerkleDropH11.NativeReceived(stranger, 1 ether);
            vm.prank(stranger);
            (bool ok,) = address(real).call{value: 1 ether}("");
            assertTrue(ok);
        }
        assertEq(address(real).balance, 4 ether);
    }

    function test_ethWithUnknownCalldataIsRefused() public {
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = address(real).call{value: 1 ether}(hex"deadbeef");
        assertFalse(ok);
        assertEq(address(real).balance, 0);
    }

    // ───────────────────────────── time gate ─────────────────────────────

    function test_sweepRevertsOneSecondBeforeExpiry() public {
        _fund(2 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH11.NotYetExpired.selector);
        real.sweepAfterExpiry(treasury);
        assertEq(address(real).balance, 2 ether);
        assertEq(treasury.balance, 0);
    }

    function test_sweepRevertsBeforeAndDuringTheWindow() public {
        _fund(2 ether);
        uint256[4] memory times = [uint256(1), UNLOCK_AT - 1, UNLOCK_AT, UNLOCK_AT + 12 hours];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.prank(LAUNCH_OWNER);
            vm.expectRevert(TimeLockMerkleDropH11.NotYetExpired.selector);
            real.sweepAfterExpiry(treasury);
        }
        assertEq(address(real).balance, 2 ether);
    }

    function testFuzz_sweepRevertsAnyTimeBeforeExpiry(uint256 timestamp, uint96 amount, address payable to) public {
        timestamp = bound(timestamp, 0, EXPIRES_AT - 1);
        _fund(amount);
        vm.warp(timestamp);
        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH11.NotYetExpired.selector);
        real.sweepAfterExpiry(to);
        assertEq(address(real).balance, amount);
    }

    function test_sweepSucceedsExactlyAtExpiry() public {
        _fund(2 ether);
        vm.warp(EXPIRES_AT);

        vm.expectEmit(true, true, true, true, address(real));
        emit TimeLockMerkleDropH11.NativeSwept(treasury, 2 ether);
        vm.prank(LAUNCH_OWNER);
        real.sweepAfterExpiry(treasury);

        assertEq(address(real).balance, 0);
        assertEq(treasury.balance, 2 ether);
    }

    function testFuzz_sweepMovesTheWholeBalanceAnyTimeFromExpiry(uint256 timestamp, uint96 amount) public {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        amount = uint96(bound(amount, 1, type(uint96).max));
        _fund(amount);
        vm.warp(timestamp);

        vm.prank(LAUNCH_OWNER);
        real.sweepAfterExpiry(treasury);

        assertEq(address(real).balance, 0);
        assertEq(treasury.balance, amount, "nothing lost, nothing created");
    }

    function test_sweepCanRunAgainForLaterDeposits() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT + 1 days);
        vm.prank(LAUNCH_OWNER);
        real.sweepAfterExpiry(treasury);

        _fund(3 ether);
        vm.prank(LAUNCH_OWNER);
        real.sweepAfterExpiry(treasury);

        assertEq(treasury.balance, 4 ether);
        assertEq(address(real).balance, 0);
    }

    // ───────────────────────────── owner gate ─────────────────────────────

    function test_sweepByNonOwnerRevertsEvenAfterExpiry() public {
        _fund(2 ether);
        vm.warp(EXPIRES_AT);

        vm.prank(stranger);
        vm.expectRevert(TimeLockMerkleDropH11.NotOwner.selector);
        real.sweepAfterExpiry(payable(stranger));

        // The deployer is not the owner either.
        vm.expectRevert(TimeLockMerkleDropH11.NotOwner.selector);
        real.sweepAfterExpiry(treasury);

        assertEq(address(real).balance, 2 ether);
    }

    function testFuzz_onlyTheOwnerCanSweep(address caller, uint256 timestamp, address payable to) public {
        vm.assume(caller != LAUNCH_OWNER);
        _fund(1 ether);
        vm.warp(timestamp);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH11.NotOwner.selector);
        real.sweepAfterExpiry(to);
        assertEq(address(real).balance, 1 ether);
    }

    // ───────────────────────────── recipients and amounts ─────────────────────────────

    function test_sweepRejectsZeroAndSelfRecipients() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);

        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidRecipient.selector);
        real.sweepAfterExpiry(payable(address(0)));

        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidRecipient.selector);
        real.sweepAfterExpiry(payable(address(real)));

        assertEq(address(real).balance, 1 ether);
    }

    function test_sweepOfAnEmptyVaultReverts() public {
        vm.warp(EXPIRES_AT);
        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH11.NothingToSweep.selector);
        real.sweepAfterExpiry(treasury);
    }

    function test_sweepToARefusingRecipientRevertsAndKeepsTheFunds() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        address payable refusing = payable(address(new RefusingRecipient()));

        vm.prank(LAUNCH_OWNER);
        vm.expectRevert(TimeLockMerkleDropH11.SweepFailed.selector);
        real.sweepAfterExpiry(refusing);
        assertEq(address(real).balance, 1 ether);

        // The owner is not stuck: another recipient works.
        vm.prank(LAUNCH_OWNER);
        real.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
    }

    function test_forceFedEthIsSweepable() public {
        // ETH that arrives without calling receive() (a self-destruct, a block reward).
        vm.deal(address(real), 5 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(LAUNCH_OWNER);
        real.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 5 ether);
    }

    // ───────────────────────────── reentrancy ─────────────────────────────

    function test_ownerCannotReenterTheSweep() public {
        _fund(2 ether);
        vm.warp(EXPIRES_AT);

        // The only caller who passes the owner check is the owner, so the reentrant caller is it.
        vm.etch(LAUNCH_OWNER, address(new ReenteringOwner()).code);
        ReenteringOwner reenteringOwner = ReenteringOwner(payable(LAUNCH_OWNER));
        reenteringOwner.arm(real);

        reenteringOwner.sweepToSelf();

        assertEq(reenteringOwner.attempts(), 1);
        assertFalse(reenteringOwner.reentered(), "sweep was re-entered");
        assertEq(reenteringOwner.reentryError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(LAUNCH_OWNER.balance, 2 ether);
        assertEq(address(real).balance, 0);
    }

    // ───────────────────────────── sweep and claims are independent ─────────────────────────────

    function test_sweepDoesNotTouchClaimRecords() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(UNLOCK_AT);
        vm.prank(stranger);
        drop.claim(0, leaves[0], _proof(0));

        vm.warp(EXPIRES_AT);
        vm.prank(LAUNCH_OWNER);
        drop.sweepAfterExpiry(treasury);

        assertTrue(drop.isClaimed(0));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(0);
        assertEq(claimant, stranger);
        assertEq(leaf, leaves[0]);
        assertEq(claimedAt, UNLOCK_AT);
        assertEq(treasury.balance, 1 ether);
    }
}
