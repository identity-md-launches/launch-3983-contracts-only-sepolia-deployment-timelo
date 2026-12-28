// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH11} from "../src/TimeLockMerkleDropH11.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {OddTailMerkle} from "./utils/OddTailMerkle.sol";

/// @dev Drives the drop through random sequences of time jumps, claims, deposits and sweeps and
/// records what should never happen.
contract DropHandler is Test {
    uint64 internal constant UNLOCK_AT = 1_798_689_600;
    uint64 internal constant EXPIRES_AT = 1_798_776_000;

    TimeLockMerkleDropH11 public immutable drop;
    address public immutable dropOwner;
    bytes32[] internal leaves;
    address payable[3] internal recipients;

    uint256 public currentTime;
    uint256 public deposited;
    uint256 public swept;
    uint256 public claims;

    bool public claimedOutsideWindow;
    bool public claimedTwice;
    bool public sweptBeforeExpiry;
    bool public sweptByStranger;

    uint256[] public claimedIndexes;
    mapping(uint256 index => address claimant) public ghostClaimant;
    mapping(uint256 index => bytes32 leaf) public ghostLeaf;
    mapping(uint256 index => uint64 claimedAt) public ghostClaimedAt;

    constructor(TimeLockMerkleDropH11 target, bytes32[] memory tree) {
        drop = target;
        dropOwner = target.owner();
        leaves = tree;
        currentTime = UNLOCK_AT - 12 hours;
        recipients[0] = payable(makeAddr("recipient 0"));
        recipients[1] = payable(makeAddr("recipient 1"));
        recipients[2] = payable(makeAddr("recipient 2"));
    }

    modifier atCurrentTime() {
        vm.warp(currentTime);
        _;
    }

    function claimedCount() external view returns (uint256) {
        return claimedIndexes.length;
    }

    function jump(uint256 seconds_) external {
        currentTime += bound(seconds_, 0, 6 hours);
        vm.warp(currentTime);
    }

    function claim(uint256 index, uint256 pick, address who) external atCurrentTime {
        index = bound(index, 0, 600);
        pick = bound(pick, 0, leaves.length - 1);
        bytes32[] memory proof = OddTailMerkle.proof(leaves, pick);
        bool alreadyClaimed = drop.isClaimed(index);

        vm.prank(who);
        try drop.claim(index, leaves[pick], proof) {
            if (alreadyClaimed) claimedTwice = true;
            if (currentTime < UNLOCK_AT || currentTime >= EXPIRES_AT) claimedOutsideWindow = true;
            ++claims;
            claimedIndexes.push(index);
            ghostClaimant[index] = who;
            ghostLeaf[index] = leaves[pick];
            ghostClaimedAt[index] = uint64(currentTime);
        } catch {}
    }

    function claimWithBadProof(uint256 index, bytes32 leaf) external atCurrentTime {
        index = bound(index, 0, 600);
        bytes32[] memory proof = OddTailMerkle.proof(leaves, 0);
        if (drop.verifyLeaf(leaf, proof)) return;
        try drop.claim(index, leaf, proof) {
            // Recorded as a claim nobody expected: the record invariant then fails.
            claimedIndexes.push(index);
        } catch {}
    }

    function deposit(uint256 amount) external atCurrentTime {
        amount = bound(amount, 0, 10 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        if (ok) deposited += amount;
    }

    function sweepAsOwner(uint256 pick) external atCurrentTime {
        uint256 balance = address(drop).balance;
        vm.prank(dropOwner);
        try drop.sweepAfterExpiry(recipients[pick % 3]) {
            swept += balance;
            if (currentTime < EXPIRES_AT) sweptBeforeExpiry = true;
        } catch {}
    }

    function sweepAsStranger(address who, uint256 pick) external atCurrentTime {
        if (who == dropOwner) return;
        uint256 balance = address(drop).balance;
        vm.prank(who);
        try drop.sweepAfterExpiry(recipients[pick % 3]) {
            swept += balance;
            sweptByStranger = true;
        } catch {}
    }

    function recipientsBalance() external view returns (uint256) {
        return recipients[0].balance + recipients[1].balance + recipients[2].balance;
    }
}

contract TimeLockMerkleDropH11InvariantTest is DropFixture {
    DropHandler internal handler;

    function setUp() public {
        _deployFixture();
        handler = new DropHandler(drop, leaves);
        targetContract(address(handler));
    }

    /// @dev A fixed walk through the handler, so the invariants are known not to hold vacuously:
    /// it reaches a refused early claim, a claim, a duplicate, a refused early sweep, a refused
    /// stranger's sweep and a sweep.
    function test_handlerReachesEveryStateTheInvariantsCover() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");

        handler.claim(1, 0, alice);
        assertEq(handler.claims(), 0, "claimed before unlock");

        handler.jump(6 hours);
        handler.jump(6 hours);
        assertEq(handler.currentTime(), UNLOCK_AT);
        handler.claim(1, 0, alice);
        handler.claim(1, 1, bob);
        handler.claimWithBadProof(2, keccak256("stranger"));
        assertEq(handler.claims(), 1);
        assertEq(handler.claimedCount(), 1);

        handler.deposit(1 ether);
        handler.sweepAsOwner(0);
        assertEq(handler.swept(), 0, "swept before expiry");

        for (uint256 i; i < 4; ++i) {
            handler.jump(6 hours);
        }
        assertEq(handler.currentTime(), EXPIRES_AT);
        handler.claim(3, 2, bob);
        assertEq(handler.claims(), 1, "claimed after expiry");
        handler.sweepAsStranger(bob, 0);
        assertEq(handler.swept(), 0, "swept by a stranger");
        handler.sweepAsOwner(0);
        assertEq(handler.swept(), 1 ether);

        invariant_ethIsConserved();
        invariant_nothingLeavesBeforeExpiryOrToAStranger();
        invariant_claimsOnlyInsideTheWindowAndOncePerIndex();
        invariant_claimRecordsNeverChange();
        invariant_noTokenEverExists();
    }

    function invariant_ethIsConserved() public view {
        assertEq(address(drop).balance, handler.deposited() - handler.swept());
        assertEq(handler.recipientsBalance(), handler.swept());
    }

    function invariant_nothingLeavesBeforeExpiryOrToAStranger() public view {
        assertFalse(handler.sweptBeforeExpiry());
        assertFalse(handler.sweptByStranger());
        if (handler.currentTime() < EXPIRES_AT) assertEq(handler.swept(), 0);
    }

    function invariant_claimsOnlyInsideTheWindowAndOncePerIndex() public view {
        assertFalse(handler.claimedOutsideWindow());
        assertFalse(handler.claimedTwice());
        assertEq(handler.claimedCount(), handler.claims());
    }

    function invariant_claimRecordsNeverChange() public view {
        uint256 count = handler.claimedCount();
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.claimedIndexes(i);
            assertTrue(drop.isClaimed(index));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(claimant, handler.ghostClaimant(index));
            assertEq(leaf, handler.ghostLeaf(index));
            assertEq(claimedAt, handler.ghostClaimedAt(index));
            assertGe(claimedAt, UNLOCK_AT);
            assertLt(claimedAt, EXPIRES_AT);
        }
    }

    function invariant_noTokenEverExists() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD11");
        assertEq(drop.owner(), LAUNCH_OWNER);
        assertEq(drop.MERKLE_ROOT(), testRoot);
    }
}
