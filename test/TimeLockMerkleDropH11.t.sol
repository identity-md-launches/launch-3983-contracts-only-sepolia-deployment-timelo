// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH11} from "../src/TimeLockMerkleDropH11.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {OddTailMerkle} from "./utils/OddTailMerkle.sol";

/// @dev Deploys init code with CREATE2, as the launch factory does.
contract Create2Deployer {
    function deploy(bytes memory code, bytes32 salt) external returns (address created) {
        assembly ("memory-safe") {
            created := create2(0, add(code, 0x20), mload(code), salt)
        }
    }
}

/// @dev Exposes the library call the brief names, to compare the contract against it.
contract MerkleReference {
    function verify(bytes32[] calldata proof, bytes32 root, bytes32 leaf) external pure returns (bool) {
        return MerkleProof.verify(proof, root, leaf);
    }
}

contract TimeLockMerkleDropH11Test is DropFixture {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        _deployFixture();
    }

    function _claimAs(address who, uint256 index, uint256 leafNumber) internal {
        vm.prank(who);
        drop.claim(index, leaves[leafNumber], _proof(leafNumber));
    }

    // ───────────────────────────── constants and deployment ─────────────────────────────

    function test_constantsMatchTheBrief() public view {
        assertEq(real.DROP_HOUR(), 11);
        assertEq(real.UNLOCK_AT(), 1_798_689_600);
        assertEq(real.EXPIRES_AT(), 1_798_776_000);
        assertEq(real.EXPIRES_AT() - real.UNLOCK_AT(), 86_400, "window is exactly 24 hours");
        assertEq(real.MERKLE_ROOT(), 0xf75b3251e8ff9ec54892e1ad8b7e55ee0d4a084c62b66999cd003db3fac6101a);
        assertEq(real.symbol(), "TLMD11");
        assertEq(real.totalSupply(), 0);
    }

    function test_ownerIsTheLaunchOwnerNotTheDeployer() public view {
        assertEq(real.owner(), LAUNCH_OWNER);
        assertEq(real.OWNER(), LAUNCH_OWNER);
        assertTrue(real.owner() != address(this));
        assertTrue(real.owner() != address(0));
    }

    function test_patchedInstanceIsTheShippedBytecodeWithOnlyTheRootSwapped() public view {
        bytes memory shipped = address(real).code;
        bytes memory patched = address(drop).code;
        assertEq(patched.length, shipped.length);
        assertTrue(keccak256(patched) != keccak256(shipped));
        uint256 swapped = _swapWord(patched, testRoot, PRODUCTION_ROOT);
        assertGt(swapped, 0);
        assertEq(keccak256(patched), keccak256(shipped), "only the root differs");
        assertEq(drop.MERKLE_ROOT(), testRoot);
        assertEq(drop.owner(), LAUNCH_OWNER);
    }

    function testFuzz_constructorNeverRevertsWhateverTheTimeOrDeployer(uint256 timestamp, address deployer) public {
        vm.assume(deployer != LAUNCH_OWNER);
        vm.warp(timestamp);
        vm.prank(deployer);
        TimeLockMerkleDropH11 fresh = new TimeLockMerkleDropH11();
        assertEq(fresh.owner(), LAUNCH_OWNER);
        assertTrue(fresh.owner() != deployer);
        assertEq(fresh.totalSupply(), 0);
        assertFalse(fresh.isClaimed(0));
    }

    function test_constructorSucceedsBeforeDuringAndAfterTheWindow() public {
        uint256[5] memory times = [uint256(0), UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertEq(new TimeLockMerkleDropH11().owner(), LAUNCH_OWNER);
        }
    }

    /// @dev The launch deploys the creation code as built, with no argument, through CREATE2.
    function test_factoryStyleCreate2DeploymentAndRuntimeLimits() public {
        Create2Deployer factory = new Create2Deployer();
        address created = factory.deploy(type(TimeLockMerkleDropH11).creationCode, keccak256("tlmd11"));
        assertTrue(created != address(0), "constructor failed");
        assertEq(TimeLockMerkleDropH11(payable(created)).owner(), LAUNCH_OWNER, "factory must not own it");

        bytes memory code = created.code;
        assertGt(code.length, 0);
        assertLe(code.length, 24_576, "EIP-170");
        // No reachable DELEGATECALL, CALLCODE or SELFDESTRUCT.
        bool reachable = true;
        for (uint256 j; j < code.length; ++j) {
            uint8 op = uint8(code[j]);
            if (op == 0x5b) reachable = true;
            if (op >= 0x60 && op <= 0x7f) {
                j += op - 0x5f;
                continue;
            }
            if (reachable) assertTrue(op != 0xf4 && op != 0xf2 && op != 0xff, "forbidden opcode");
            if (op == 0x00 || op == 0x56 || op == 0xf3 || op == 0xfd || op == 0xfe || op == 0xff) reachable = false;
        }
    }

    function test_noPauseUpgradeTokenOrOwnershipSurface() public {
        vm.warp(UNLOCK_AT);
        bytes[10] memory calls = [
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("unpause()"),
            abi.encodeWithSignature("transferOwnership(address)", alice),
            abi.encodeWithSignature("renounceOwnership()"),
            abi.encodeWithSignature("upgradeTo(address)", alice),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", alice, ""),
            abi.encodeWithSignature("mint(address,uint256)", alice, 1),
            abi.encodeWithSignature("transfer(address,uint256)", alice, 0),
            abi.encodeWithSignature("balanceOf(address)", alice),
            abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(0))
        ];
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(LAUNCH_OWNER);
            (bool ok,) = address(real).call(calls[i]);
            assertFalse(ok, "unexpected function");
        }
    }

    // ───────────────────────────── window view ─────────────────────────────

    function test_isWindowOpenBoundaries() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(real.isWindowOpen());
        vm.warp(UNLOCK_AT);
        assertTrue(real.isWindowOpen());
        vm.warp(EXPIRES_AT - 1);
        assertTrue(real.isWindowOpen());
        vm.warp(EXPIRES_AT);
        assertFalse(real.isWindowOpen());
    }

    function testFuzz_isWindowOpenMatchesTheDefinition(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(real.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    // ───────────────────────────── claim: time lock ─────────────────────────────

    function test_claimRevertsOneSecondBeforeUnlock() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory proof = _proof(0);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH11.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], proof);
        assertFalse(drop.isClaimed(0));

        // The shipped instance, with input that verifies against the production root.
        vm.expectRevert(TimeLockMerkleDropH11.NotYetUnlocked.selector);
        real.claim(0, PRODUCTION_ROOT, _noProof());
    }

    function testFuzz_claimRevertsAnyTimeBeforeUnlock(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, 0, UNLOCK_AT - 1);
        vm.warp(timestamp);
        bytes32[] memory proof = _proof(1);
        vm.expectRevert(TimeLockMerkleDropH11.NotYetUnlocked.selector);
        drop.claim(index, leaves[1], proof);
        assertFalse(drop.isClaimed(index));
    }

    function test_claimSucceedsAtUnlock() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proof(0);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH11.DropClaimed(11, 7, alice, leaves[0], UNLOCK_AT);
        vm.prank(alice);
        drop.claim(7, leaves[0], proof);

        assertTrue(drop.isClaimed(7));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(7);
        assertEq(claimant, alice);
        assertEq(leaf, leaves[0]);
        assertEq(claimedAt, UNLOCK_AT);
    }

    function test_claimSucceedsOneSecondBeforeExpiry() public {
        vm.warp(EXPIRES_AT - 1);
        bytes32[] memory proof = _proof(4);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH11.DropClaimed(11, 4, bob, leaves[4], EXPIRES_AT - 1);
        vm.prank(bob);
        drop.claim(4, leaves[4], proof);

        assertTrue(drop.isClaimed(4));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(4);
        assertEq(claimant, bob);
        assertEq(leaf, leaves[4]);
        assertEq(claimedAt, EXPIRES_AT - 1);
    }

    function test_claimRevertsAtExpiry() public {
        vm.warp(EXPIRES_AT);
        bytes32[] memory proof = _proof(0);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH11.DropExpired.selector);
        drop.claim(0, leaves[0], proof);
        assertFalse(drop.isClaimed(0));

        vm.expectRevert(TimeLockMerkleDropH11.DropExpired.selector);
        real.claim(0, PRODUCTION_ROOT, _noProof());
    }

    function testFuzz_claimRevertsAnyTimeFromExpiry(uint256 timestamp, uint256 index) public {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        vm.warp(timestamp);
        bytes32[] memory proof = _proof(2);
        vm.expectRevert(TimeLockMerkleDropH11.DropExpired.selector);
        drop.claim(index, leaves[2], proof);
        assertFalse(drop.isClaimed(index));
    }

    function testFuzz_claimSucceedsAnywhereInTheWindow(uint256 timestamp, uint256 index, address who, uint256 pick)
        public
    {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        pick = bound(pick, 0, LEAF_COUNT - 1);
        vm.warp(timestamp);
        _claimAs(who, index, pick);

        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, who);
        assertEq(leaf, leaves[pick]);
        assertEq(claimedAt, timestamp);
    }

    // ───────────────────────────── claim: duplicates ─────────────────────────────

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3, 3);
        bytes32[] memory proof = _proof(3);

        // Same caller, same input.
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH11.AlreadyClaimed.selector);
        drop.claim(3, leaves[3], proof);

        // Another caller, later in the window.
        vm.warp(EXPIRES_AT - 1);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH11.AlreadyClaimed.selector);
        drop.claim(3, leaves[3], proof);

        // Another valid leaf for the same index.
        bytes32[] memory otherProof = _proof(0);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH11.AlreadyClaimed.selector);
        drop.claim(3, leaves[0], otherProof);

        // The first record stands.
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(3);
        assertEq(claimant, alice);
        assertEq(leaf, leaves[3]);
        assertEq(claimedAt, UNLOCK_AT);
    }

    function testFuzz_secondClaimOfAnIndexAlwaysReverts(uint256 index, address first, address second, uint256 gap)
        public
    {
        gap = bound(gap, 0, 86_399);
        vm.warp(UNLOCK_AT);
        _claimAs(first, index, 0);

        vm.warp(UNLOCK_AT + gap);
        bytes32[] memory proof = _proof(1);
        vm.prank(second);
        vm.expectRevert(TimeLockMerkleDropH11.AlreadyClaimed.selector);
        drop.claim(index, leaves[1], proof);

        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, first);
        assertEq(leaf, leaves[0]);
        assertEq(claimedAt, UNLOCK_AT);
    }

    // ───────────────────────────── claim: proofs ─────────────────────────────

    function test_everyLeafOfTheOddTailTreeClaims() public {
        vm.warp(UNLOCK_AT + 1 hours);
        for (uint256 i; i < LEAF_COUNT; ++i) {
            assertTrue(drop.verifyLeaf(leaves[i], _proof(i)));
            _claimAs(_actor(i), i, i);
            assertTrue(drop.isClaimed(i));
        }
        // The unpaired tail is promoted twice, so its path is one hash long, not three.
        assertEq(_proof(4).length, 1);
        assertEq(_proof(0).length, 3);
    }

    /// @dev "No trailing leaf ever duplicated": pairing the tail with itself is a different tree.
    function test_trailingLeafDuplicatedWithItselfDoesNotVerify() public view {
        bytes32 left = OddTailMerkle.hashPair(
            OddTailMerkle.hashPair(leaves[0], leaves[1]), OddTailMerkle.hashPair(leaves[2], leaves[3])
        );
        bytes32 selfPairedTail = OddTailMerkle.hashPair(leaves[4], leaves[4]);
        assertTrue(OddTailMerkle.hashPair(left, selfPairedTail) != testRoot);
        assertEq(OddTailMerkle.hashPair(left, leaves[4]), testRoot);

        bytes32[] memory duplicated = new bytes32[](2);
        duplicated[0] = leaves[4];
        duplicated[1] = left;
        assertFalse(drop.verifyLeaf(leaves[4], duplicated));
    }

    function test_invalidProofReverts() public {
        vm.warp(UNLOCK_AT);

        // A leaf that is not in the tree.
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(0, keccak256("stranger"), proof);

        // A real leaf with another leaf's proof.
        bytes32[] memory wrongProof = _proof(2);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(0, leaves[0], wrongProof);

        // A truncated proof.
        bytes32[] memory truncated = new bytes32[](2);
        truncated[0] = proof[0];
        truncated[1] = proof[1];
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(0, leaves[0], truncated);

        // A proof with one hash too many.
        bytes32[] memory extended = new bytes32[](4);
        for (uint256 i; i < 3; ++i) {
            extended[i] = proof[i];
        }
        extended[3] = bytes32(uint256(1));
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(0, leaves[0], extended);

        // No proof at all.
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(0, leaves[0], _noProof());

        // A proof for the test tree means nothing to the shipped root.
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        real.claim(0, leaves[0], proof);

        assertFalse(drop.isClaimed(0));
        assertFalse(real.isClaimed(0));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(0);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function testFuzz_arbitraryLeafAndProofAreRejectedByTheShippedRoot(
        uint256 index,
        bytes32 leaf,
        bytes32[] calldata proof,
        uint256 timestamp
    ) public {
        // The one input known here that folds to the production root is the root itself, alone.
        vm.assume(proof.length != 0 || leaf != PRODUCTION_ROOT);
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        assertFalse(real.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        real.claim(index, leaf, proof);
        assertFalse(real.isClaimed(index));
    }

    function testFuzz_tamperedProofIsRejected(uint256 pick, uint256 position, bytes32 replacement) public {
        pick = bound(pick, 0, LEAF_COUNT - 1);
        bytes32[] memory proof = _proof(pick);
        position = bound(position, 0, proof.length - 1);
        vm.assume(replacement != proof[position]);
        proof[position] = replacement;

        vm.warp(UNLOCK_AT);
        assertFalse(drop.verifyLeaf(leaves[pick], proof));
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(pick, leaves[pick], proof);
    }

    function testFuzz_verifyLeafIsOpenZeppelinMerkleProofVerify(bytes32 leaf, bytes32[] calldata proof) public {
        MerkleReference oracle = new MerkleReference();
        assertEq(real.verifyLeaf(leaf, proof), oracle.verify(proof, PRODUCTION_ROOT, leaf));
        assertEq(drop.verifyLeaf(leaf, proof), oracle.verify(proof, testRoot, leaf));
    }

    function testFuzz_oddTailTreesOfAnySizeVerifyAndClaim(uint256 size, uint256 pick, uint256 salt, uint256 index)
        public
    {
        // claim() needs a non-empty proof, so a claimable tree has at least two leaves.
        size = bound(size, 2, 33);
        pick = bound(pick, 0, size - 1);
        bytes32[] memory tree = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            tree[i] = keccak256(abi.encode("fuzzed leaf", salt, i));
        }
        TimeLockMerkleDropH11 fuzzed = _deployWithRoot(OddTailMerkle.root(tree));
        bytes32[] memory proof = OddTailMerkle.proof(tree, pick);

        assertTrue(fuzzed.verifyLeaf(tree[pick], proof));
        assertFalse(fuzzed.verifyLeaf(keccak256(abi.encode("stranger", salt)), proof));

        vm.warp(UNLOCK_AT);
        vm.prank(alice);
        fuzzed.claim(index, tree[pick], proof);
        assertTrue(fuzzed.isClaimed(index));
        (address claimant, bytes32 leaf,) = fuzzed.claimRecord(index);
        assertEq(claimant, alice);
        assertEq(leaf, tree[pick]);
    }

    // ───────────────────────────── claim: order of checks ─────────────────────────────

    function test_timeChecksComeBeforeProofAndDuplicateChecks() public {
        // Invalid proof before unlock: the time lock answers first.
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH11.NotYetUnlocked.selector);
        drop.claim(0, keccak256("stranger"), _noProof());

        vm.warp(UNLOCK_AT);
        _claimAs(alice, 0, 0);

        // Claimed index with an invalid proof: the duplicate answers before the proof.
        vm.expectRevert(TimeLockMerkleDropH11.AlreadyClaimed.selector);
        drop.claim(0, keccak256("stranger"), _noProof());

        // Claimed index after expiry: expiry answers first.
        vm.warp(EXPIRES_AT);
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH11.DropExpired.selector);
        drop.claim(0, leaves[0], proof);
    }

    // ───────────────────────────── claim: bitmap and records ─────────────────────────────

    function test_bitmapPacks256IndexesPerWordAndRecordPacksClaimantWithTime() public {
        vm.warp(UNLOCK_AT + 5);
        _claimAs(alice, 0, 0);
        _claimAs(alice, 1, 1);
        _claimAs(bob, 255, 2);
        _claimAs(bob, 256, 3);
        _claimAs(bob, type(uint256).max, 4);

        // `_claimed` is storage slot 0: word n holds indexes 256n .. 256n + 255.
        bytes32 word0 = vm.load(address(drop), keccak256(abi.encode(uint256(0), uint256(0))));
        bytes32 word1 = vm.load(address(drop), keccak256(abi.encode(uint256(1), uint256(0))));
        bytes32 wordMax = vm.load(address(drop), keccak256(abi.encode(type(uint256).max >> 8, uint256(0))));
        assertEq(uint256(word0), (1 << 0) | (1 << 1) | (1 << 255));
        assertEq(uint256(word1), 1);
        assertEq(uint256(wordMax), 1 << 255);

        // `_records` is storage slot 1: claimant and claimedAt share the first slot of a record.
        bytes32 recordSlot = keccak256(abi.encode(uint256(255), uint256(1)));
        assertEq(uint256(vm.load(address(drop), recordSlot)), uint256(uint160(bob)) | (uint256(UNLOCK_AT + 5) << 160));
        assertEq(vm.load(address(drop), bytes32(uint256(recordSlot) + 1)), leaves[2]);

        assertFalse(drop.isClaimed(2));
        assertFalse(drop.isClaimed(254));
        assertFalse(drop.isClaimed(257));
        assertFalse(drop.isClaimed(type(uint256).max - 1));
    }

    function testFuzz_claimingOneIndexLeavesEveryOtherUntouched(uint256 claimed, uint256 other) public {
        vm.assume(claimed != other);
        vm.warp(UNLOCK_AT);
        _claimAs(alice, claimed, 0);

        assertTrue(drop.isClaimed(claimed));
        assertFalse(drop.isClaimed(other));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(other);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);

        // And the other index is still claimable.
        _claimAs(bob, other, 1);
        assertTrue(drop.isClaimed(other));
        (claimant,,) = drop.claimRecord(claimed);
        assertEq(claimant, alice);
    }

    function test_claimIsNotPayableAndMovesNoEth() public {
        vm.warp(UNLOCK_AT);
        vm.deal(address(drop), 3 ether);
        vm.deal(alice, 1 ether);

        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1 wei}(abi.encodeCall(drop.claim, (0, leaves[0], _proof(0))));
        assertFalse(ok, "claim must not take ETH");

        _claimAs(alice, 0, 0);
        assertEq(address(drop).balance, 3 ether, "claims pay nothing out");
        assertEq(alice.balance, 1 ether);
        assertEq(drop.totalSupply(), 0);
    }

    // ───────────── properties of the specified proof check (see README) ─────────────

    /// @dev `MerkleProof.verify` (and so `verifyLeaf`) accepts the root itself with an empty proof,
    /// but `claim` refuses every empty proof, so the public root takes no index.
    function test_rootWithEmptyProofVerifiesButCannotClaim() public {
        assertTrue(real.verifyLeaf(PRODUCTION_ROOT, _noProof()));

        vm.warp(UNLOCK_AT);
        for (uint256 i; i < 4; ++i) {
            vm.prank(alice);
            vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
            real.claim(i, PRODUCTION_ROOT, _noProof());
            assertFalse(real.isClaimed(i));
        }
        vm.warp(EXPIRES_AT - 1);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        real.claim(type(uint256).max, PRODUCTION_ROOT, _noProof());
        assertFalse(real.isLeafUsed(PRODUCTION_ROOT));
    }

    /// @dev An empty proof is refused for any leaf and any index, including on the test tree.
    function testFuzz_emptyProofNeverClaims(uint256 index, bytes32 leaf, address who) public {
        vm.warp(UNLOCK_AT);
        vm.prank(who);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(index, leaf, _noProof());
        vm.prank(who);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        drop.claim(index, testRoot, _noProof());
        assertFalse(drop.isClaimed(index));
    }

    /// @dev A one-leaf tree's root is its leaf, so its only proof is empty: it cannot be claimed.
    function test_singleLeafTreeCannotBeClaimed() public {
        bytes32[] memory tree = new bytes32[](1);
        tree[0] = keccak256("only leaf");
        TimeLockMerkleDropH11 single = _deployWithRoot(OddTailMerkle.root(tree));
        assertTrue(single.verifyLeaf(tree[0], _noProof()));
        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        single.claim(0, tree[0], _noProof());
    }

    /// @dev An interior node of the tree verifies as a "leaf" with the rest of the path.
    function test_documentedProperty_interiorNodeVerifiesAsLeaf() public {
        bytes32 interior = OddTailMerkle.hashPair(leaves[0], leaves[1]);
        bytes32[] memory fullProof = _proof(0);
        bytes32[] memory rest = new bytes32[](2);
        rest[0] = fullProof[1];
        rest[1] = fullProof[2];
        assertTrue(drop.verifyLeaf(interior, rest));

        vm.warp(UNLOCK_AT);
        drop.claim(9, interior, rest);
        (, bytes32 leaf,) = drop.claimRecord(9);
        assertEq(leaf, interior);
    }

    /// @dev A leaf claims at most one index: a published (leaf, proof) cannot take any other.
    function test_usedLeafCannotTakeAnotherIndex() public {
        vm.warp(UNLOCK_AT);
        assertFalse(drop.isLeafUsed(leaves[0]));
        _claimAs(alice, 100, 0);
        assertTrue(drop.isLeafUsed(leaves[0]));

        bytes32[] memory proof = _proof(0);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropH11.LeafAlreadyUsed.selector);
        drop.claim(101, leaves[0], proof);
        assertFalse(drop.isClaimed(101));

        // Another leaf still claims index 101, and the first record is untouched.
        _claimAs(bob, 101, 1);
        (address first, bytes32 firstLeaf,) = drop.claimRecord(100);
        assertEq(first, alice);
        assertEq(firstLeaf, leaves[0]);
    }

    /// @dev Fuzz: once a leaf is used, no caller can use it again at any index in the window.
    function testFuzz_usedLeafNeverClaimsAgain(uint256 first, uint256 second, address who, uint256 pick) public {
        vm.assume(first != second);
        pick = bound(pick, 0, leaves.length - 1);
        vm.warp(UNLOCK_AT);
        _claimAs(alice, first, pick);
        bytes32[] memory proof = _proof(pick);
        vm.prank(who);
        vm.expectRevert(TimeLockMerkleDropH11.LeafAlreadyUsed.selector);
        drop.claim(second, leaves[pick], proof);
        assertFalse(drop.isClaimed(second));
    }

    /// @dev Still true: the leaf is not bound to the caller. Whoever presents an unused leaf first
    /// is recorded as its claimant (see README).
    function test_documentedProperty_leafIsNotBoundToCaller() public {
        vm.warp(UNLOCK_AT);
        _claimAs(bob, 100, 0);
        (address claimant, bytes32 leaf,) = drop.claimRecord(100);
        assertEq(claimant, bob);
        assertEq(leaf, leaves[0]);
    }
}
