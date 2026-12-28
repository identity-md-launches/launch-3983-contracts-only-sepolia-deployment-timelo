// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH11} from "src/TimeLockMerkleDropH11.sol";
import {WalletGas} from "./utils/WalletGas.sol";

contract SweepCallbackProbe {
    TimeLockMerkleDropH11 public immutable vault;
    bool public refusing;
    uint256 public refund;
    uint256 public receipts;
    uint256 public received;

    event Received(uint256 amount, uint256 refunded);

    constructor(TimeLockMerkleDropH11 vault_) {
        vault = vault_;
    }

    function configure(bool refusing_, uint256 refund_) external {
        refusing = refusing_;
        refund = refund_;
    }

    receive() external payable {
        require(msg.sender == address(vault), "unexpected sender");
        ++receipts;
        received += msg.value;
        // Write and emit before reverting, so rollback is tested across the external call.
        emit Received(msg.value, refund);
        require(!refusing, "recipient refuses");
        if (refund != 0) {
            (bool ok,) = address(vault).call{value: refund}("");
            require(ok, "refund failed");
        }
    }
}

/// @dev Installed at owner() only in a local test; the real vault bytecode is never changed.
contract RefundingReentrantOwner {
    TimeLockMerkleDropH11 public vault;
    address payable public destination;
    bool public nestedSucceeded;
    bytes public nestedResult;
    uint256 public callbacks;

    function arm(TimeLockMerkleDropH11 vault_, address payable destination_) external {
        vault = vault_;
        destination = destination_;
    }

    function execute() external {
        vault.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        ++callbacks;
        // Make the nested sweep otherwise eligible: owner, expired, valid recipient, nonzero balance.
        (bool funded,) = address(vault).call{value: 1}("");
        require(funded, "callback deposit failed");
        (nestedSucceeded, nestedResult) =
            address(vault).call(abi.encodeCall(TimeLockMerkleDropH11.sweepAfterExpiry, (destination)));
    }
}

contract ContractClaimant {
    function submit(TimeLockMerkleDropH11 vault, uint256 index, bytes32 leaf) external {
        vault.claim(index, leaf, new bytes32[](0));
    }

    receive() external payable {
        revert("claims must not send ETH");
    }
}

/// @notice Additional tests against the unmodified production contract.
/// @dev Root + empty proof is the specified OZ verifier's identity case, not a recipient proof.
/// forge-config: default.fuzz.runs = 1000
contract TimeLockMerkleDropH11AdversarialTest is WalletGas {
    uint256 private constant OPEN = 1_798_689_600;
    uint256 private constant CLOSE = 1_798_776_000;
    bytes32 private constant ROOT = 0xf75b3251e8ff9ec54892e1ad8b7e55ee0d4a084c62b66999cd003db3fac6101a;

    TimeLockMerkleDropH11 private vault;
    address private owner;
    address private alice;
    address payable private treasury;

    function setUp() public {
        vault = new TimeLockMerkleDropH11();
        owner = vault.owner();
        alice = makeAddr("adversarial claimant");
        treasury = payable(makeAddr("adversarial treasury"));
    }

    function _fund(uint256 amount) private {
        vm.deal(alice, amount);
        vm.prank(alice);
        (bool ok,) = address(vault).call{value: amount}("");
        assertTrue(ok, "deposit must succeed");
    }

    function _claim(uint256 index, address caller) private {
        vm.prank(caller);
        vault.claim(index, ROOT, new bytes32[](0));
    }

    function _assertRecord(uint256 index, address claimant, uint256 time) private view {
        assertTrue(vault.isClaimed(index));
        (address actualClaimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
        assertEq(actualClaimant, claimant);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, time);
    }

    function test_walletGasSweepToEOA() public {
        _fund(1 ether);
        vm.warp(CLOSE);
        assertSameAtWalletGas(owner, address(vault), abi.encodeCall(vault.sweepAfterExpiry, (treasury)));
        // The helper restores both balance and guard state after its estimation probes.
        assertEq(address(vault).balance, 1 ether);
        assertEq(treasury.balance, 0);
        vm.prank(owner);
        vault.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_walletGasSweepMustCompleteRecipientStorageAndEvents() public {
        SweepCallbackProbe receiver = new SweepCallbackProbe(vault);
        _fund(3 ether);
        vm.warp(CLOSE);
        assertSameAtWalletGas(
            owner, address(vault), abi.encodeCall(vault.sweepAfterExpiry, (payable(address(receiver))))
        );
        assertEq(receiver.receipts(), 0);
        vm.prank(owner);
        vault.sweepAfterExpiry(payable(address(receiver)));
        assertEq(receiver.receipts(), 1);
        assertEq(receiver.received(), 3 ether);
        assertEq(address(receiver).balance, 3 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_walletGasSweepWithCallbackDeposit() public {
        SweepCallbackProbe receiver = new SweepCallbackProbe(vault);
        receiver.configure(false, 1 wei);
        _fund(1 ether);
        vm.warp(CLOSE);
        assertSameAtWalletGas(
            owner, address(vault), abi.encodeCall(vault.sweepAfterExpiry, (payable(address(receiver))))
        );
        vm.prank(owner);
        vault.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(vault).balance, 1);
        assertEq(address(receiver).balance, 1 ether - 1);
    }

    function test_walletGasClaimAtUnlockAndLastSecond() public {
        vm.warp(OPEN);
        bytes memory data = abi.encodeCall(vault.claim, (255, ROOT, new bytes32[](0)));
        assertSameAtWalletGas(alice, address(vault), data);
        assertFalse(vault.isClaimed(255));
        _claim(255, alice);
        _assertRecord(255, alice, OPEN);
        vm.warp(CLOSE - 1);
        data = abi.encodeCall(vault.claim, (256, ROOT, new bytes32[](0)));
        assertSameAtWalletGas(alice, address(vault), data);
        _claim(256, alice);
        _assertRecord(256, alice, CLOSE - 1);
    }

    function test_walletGasReceive() public {
        vm.deal(alice, 1 ether);
        assertSameAtWalletGas(alice, address(vault), 1 ether, bytes(""));
        assertEq(address(vault).balance, 0);
        assertEq(alice.balance, 1 ether);
    }

    function test_revertingCallbackRollsBackItsStorageAndVaultBalanceThenCanRetry() public {
        SweepCallbackProbe receiver = new SweepCallbackProbe(vault);
        receiver.configure(true, 0);
        _fund(7 ether);
        vm.warp(CLOSE);
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropH11.SweepFailed.selector);
        vault.sweepAfterExpiry(payable(address(receiver)));
        assertEq(receiver.receipts(), 0);
        assertEq(receiver.received(), 0);
        assertEq(address(receiver).balance, 0);
        assertEq(address(vault).balance, 7 ether);
        receiver.configure(false, 0);
        assertSameAtWalletGas(
            owner, address(vault), abi.encodeCall(vault.sweepAfterExpiry, (payable(address(receiver))))
        );
        vm.prank(owner);
        vault.sweepAfterExpiry(payable(address(receiver)));
        assertEq(receiver.receipts(), 1);
        assertEq(receiver.received(), 7 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_reentryStillFailsWhenOwnerRefundsEnoughForAnotherSweep() public {
        RefundingReentrantOwner implementation = new RefundingReentrantOwner();
        vm.etch(owner, address(implementation).code);
        RefundingReentrantOwner receiver = RefundingReentrantOwner(payable(owner));
        receiver.arm(vault, treasury);
        _fund(1 ether);
        vm.warp(CLOSE);
        receiver.execute();
        assertEq(receiver.callbacks(), 1);
        assertFalse(receiver.nestedSucceeded());
        assertEq(receiver.nestedResult(), abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector));
        assertEq(treasury.balance, 0);
        assertEq(address(vault).balance, 1);
        assertEq(owner.balance, 1 ether - 1);
        // A later top-level call works: the guard is not left locked by the nested rejection.
        vm.prank(owner);
        vault.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1);
        assertEq(address(vault).balance, 0);
    }

    function testFuzz_callbackRefundIsPreservedForNextSweep(uint96 rawAmount, uint96 rawRefund) public {
        uint256 amount = bound(rawAmount, 1, type(uint96).max);
        uint256 refund = bound(rawRefund, 0, amount);
        SweepCallbackProbe receiver = new SweepCallbackProbe(vault);
        receiver.configure(false, refund);
        _fund(amount);
        vm.warp(CLOSE);
        vm.prank(owner);
        vault.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(receiver).balance, amount - refund);
        assertEq(address(vault).balance, refund);
        if (refund != 0) {
            vm.prank(owner);
            vault.sweepAfterExpiry(treasury);
            assertEq(treasury.balance, refund);
        }
        assertEq(address(vault).balance, 0);
        assertEq(address(receiver).balance + treasury.balance, amount);
    }

    function test_txOriginCannotAuthorizeASweep() public {
        _fund(1 ether);
        vm.warp(CLOSE);
        vm.prank(alice, owner);
        vm.expectRevert(TimeLockMerkleDropH11.NotOwner.selector);
        vault.sweepAfterExpiry(treasury);
        assertEq(address(vault).balance, 1 ether);
        assertEq(treasury.balance, 0);
    }

    function test_contractClaimantIsRecordedInsteadOfTxOriginWithoutReceivingETH() public {
        ContractClaimant claimant = new ContractClaimant();
        _fund(1 ether);
        vm.warp(OPEN);
        vm.prank(alice, alice);
        claimant.submit(vault, 256, ROOT);
        _assertRecord(256, address(claimant), OPEN);
        assertEq(address(vault).balance, 1 ether);
        assertEq(address(claimant).balance, 0);
    }

    function test_sweepRejectsAttachedETHAndStillAllowsTheNextCall() public {
        _fund(2 ether);
        vm.deal(owner, 1);
        vm.warp(CLOSE);
        vm.prank(owner);
        (bool ok,) = address(vault).call{value: 1}(abi.encodeCall(vault.sweepAfterExpiry, (treasury)));
        assertFalse(ok, "sweep must be nonpayable");
        assertEq(owner.balance, 1);
        assertEq(address(vault).balance, 2 ether);
        assertEq(treasury.balance, 0);
        vm.prank(owner);
        vault.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 2 ether);
    }

    function test_failedProofDoesNotConsumeIndexAndSuccessEmitsExactlyOneCanonicalEvent() public {
        vm.warp(OPEN);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        vault.claim(type(uint256).max, bytes32(0), new bytes32[](0));
        assertFalse(vault.isClaimed(type(uint256).max));
        (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(type(uint256).max);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
        vm.recordLogs();
        _claim(type(uint256).max, alice);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(vault));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(logs[0].topics[1], bytes32(uint256(11)));
        assertEq(logs[0].topics[2], bytes32(type(uint256).max));
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(alice))));
        assertEq(logs[0].data, abi.encode(ROOT, uint64(OPEN)));
        _assertRecord(type(uint256).max, alice, OPEN);
    }

    function testFuzz_bitmapIndicesSeparatedBy256NeverAlias(uint256 index, uint8 bit) public {
        // Toggle a high bit without changing the low byte, then cover the neighbouring low bit.
        uint256 other = index ^ (uint256(1) << (uint256(bit) % 248 + 8));
        uint256 neighbour = index ^ 1;
        vm.warp(OPEN);
        _claim(index, alice);
        assertFalse(vault.isClaimed(other));
        assertFalse(vault.isClaimed(neighbour));
        vm.warp(CLOSE - 1);
        _claim(other, treasury);
        _claim(neighbour, owner);
        _assertRecord(index, alice, OPEN);
        _assertRecord(other, treasury, CLOSE - 1);
        _assertRecord(neighbour, owner, CLOSE - 1);
    }

    function test_all256BitsOfHighestBitmapWordRemainIndependent() public {
        uint256 base = type(uint256).max - 255;
        vm.warp(OPEN);
        for (uint256 i; i < 256; ++i) {
            // Odd multiplication permutes every bit of a byte; the order is deliberately nonsequential.
            uint256 index = base + ((i * 73) % 256);
            assertFalse(vault.isClaimed(index));
            _claim(index, alice);
        }
        assertFalse(vault.isClaimed(base - 1));
        assertFalse(vault.isClaimed(0));
        for (uint256 i; i < 256; ++i) {
            _assertRecord(base + i, alice, OPEN);
            vm.expectRevert(TimeLockMerkleDropH11.AlreadyClaimed.selector);
            vault.claim(base + i, ROOT, new bytes32[](0));
        }
    }

    function test_oneWeiAndZeroDepositsAroundExpiry() public {
        vm.warp(CLOSE - 1);
        _fund(0);
        _fund(1);
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropH11.NotYetExpired.selector);
        vault.sweepAfterExpiry(treasury);
        vm.warp(CLOSE);
        vm.prank(owner);
        vault.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1);
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropH11.NothingToSweep.selector);
        vault.sweepAfterExpiry(treasury);
        _fund(1);
        vm.prank(owner);
        vault.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 2);
        assertEq(vault.totalSupply(), 0);
    }

    function test_maximumTimestampCannotTruncateIntoTheClaimWindow() public {
        vm.warp(type(uint256).max);
        TimeLockMerkleDropH11 late = new TimeLockMerkleDropH11();
        assertFalse(late.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH11.DropExpired.selector);
        late.claim(0, ROOT, new bytes32[](0));
        assertFalse(late.isClaimed(0));
        vm.deal(address(late), 1);
        vm.prank(late.owner());
        late.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1);
    }
}
