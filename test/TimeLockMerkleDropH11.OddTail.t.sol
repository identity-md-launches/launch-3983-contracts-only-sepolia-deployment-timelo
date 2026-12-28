// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH11} from "src/TimeLockMerkleDropH11.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {OddTailMerkle} from "./utils/OddTailMerkle.sol";

/// @notice Synthetic topology vectors, not proofs for the production root.
/// @dev Reuses the existing root-substitution fixture. Explicit tree expressions below do not
/// use its fold loop to determine the expected root or the expected tail proof.
/// forge-config: default.fuzz.runs = 1000
contract TimeLockMerkleDropH11OddTailTest is DropFixture {
    function _pair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return keccak256(a < b ? abi.encodePacked(a, b) : abi.encodePacked(b, a));
    }

    function _tree(uint256 size, bytes32 salt) private pure returns (bytes32[] memory tree) {
        tree = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            tree[i] = keccak256(abi.encode("synthetic topology", salt, i));
        }
    }

    function test_sevenLeafTailIsPromotedThenPairedWithAnInteriorNode() public {
        bytes32[] memory tree = _tree(7, keccak256("seven leaves"));
        bytes32 left = _pair(_pair(tree[0], tree[1]), _pair(tree[2], tree[3]));
        bytes32 pair45 = _pair(tree[4], tree[5]);
        bytes32 expectedRoot = _pair(left, _pair(pair45, tree[6]));
        bytes32[] memory proof = new bytes32[](2);
        proof[0] = pair45;
        proof[1] = left;
        assertEq(OddTailMerkle.root(tree), expectedRoot);
        assertEq(abi.encode(OddTailMerkle.proof(tree, 6)), abi.encode(proof));

        TimeLockMerkleDropH11 synthetic = _deployWithRoot(expectedRoot);
        assertTrue(synthetic.verifyLeaf(tree[6], proof));
        bytes32[] memory duplicated = new bytes32[](3);
        duplicated[0] = tree[6];
        duplicated[1] = pair45;
        duplicated[2] = left;
        assertFalse(synthetic.verifyLeaf(tree[6], duplicated));
        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
        synthetic.claim(6, tree[6], duplicated);
        assertFalse(synthetic.isClaimed(6));
        synthetic.claim(6, tree[6], proof);
        (address claimant, bytes32 leaf, uint64 time) = synthetic.claimRecord(6);
        assertEq(claimant, address(this));
        assertEq(leaf, tree[6]);
        assertEq(time, UNLOCK_AT);
    }

    function test_nineLeafTailSurvivesThreePromotionsWithoutAnySelfHash() public {
        bytes32[] memory tree = _tree(9, keccak256("nine leaves"));
        bytes32 firstFour = _pair(_pair(tree[0], tree[1]), _pair(tree[2], tree[3]));
        bytes32 nextFour = _pair(_pair(tree[4], tree[5]), _pair(tree[6], tree[7]));
        bytes32 firstEight = _pair(firstFour, nextFour);
        bytes32 expectedRoot = _pair(firstEight, tree[8]);
        TimeLockMerkleDropH11 synthetic = _deployWithRoot(expectedRoot);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = firstEight;
        assertEq(OddTailMerkle.root(tree), expectedRoot);
        assertEq(abi.encode(OddTailMerkle.proof(tree, 8)), abi.encode(proof));
        assertTrue(synthetic.verifyLeaf(tree[8], proof));

        // Duplicating the trailing value at one, two, or all three promoted levels changes the root.
        vm.warp(EXPIRES_AT - 1);
        for (uint256 copies = 1; copies <= 3; ++copies) {
            bytes32[] memory bad = new bytes32[](copies + 1);
            bytes32 tail = tree[8];
            for (uint256 j; j < copies; ++j) {
                bad[j] = tail;
                tail = _pair(tail, tail);
            }
            bad[copies] = firstEight;
            assertFalse(synthetic.verifyLeaf(tree[8], bad));
            vm.expectRevert(TimeLockMerkleDropH11.InvalidProof.selector);
            synthetic.claim(8, tree[8], bad);
            assertFalse(synthetic.isClaimed(8));
        }
        synthetic.claim(8, tree[8], proof);
        assertTrue(synthetic.isClaimed(8));
        (, bytes32 leaf, uint64 time) = synthetic.claimRecord(8);
        assertEq(leaf, tree[8]);
        assertEq(time, EXPIRES_AT - 1);
    }

    function testFuzz_lastLeafProofHasOneSiblingPerSetBitOfLastIndex(uint256 rawSize, bytes32 salt) public {
        // A one-leaf tree has an empty proof, which claim refuses; it is tested on its own in
        // test_singleLeafTreeCannotBeClaimed.
        uint256 size = bound(rawSize, 2, 129);
        bytes32[] memory tree = _tree(size, salt);
        bytes32[] memory proof = OddTailMerkle.proof(tree, size - 1);
        // The last index's binary expansion identifies levels with a left sibling. Missing
        // siblings contribute no proof entry, regardless of how many consecutive promotions occur.
        uint256 bits = size - 1;
        uint256 expectedLength;
        while (bits != 0) {
            bits &= bits - 1;
            ++expectedLength;
        }
        assertEq(proof.length, expectedLength);
        TimeLockMerkleDropH11 synthetic = _deployWithRoot(OddTailMerkle.root(tree));
        assertTrue(synthetic.verifyLeaf(tree[size - 1], proof));
        vm.warp(UNLOCK_AT);
        synthetic.claim(size - 1, tree[size - 1], proof);
        assertTrue(synthetic.isClaimed(size - 1));
        (, bytes32 leaf, uint64 time) = synthetic.claimRecord(size - 1);
        assertEq(leaf, tree[size - 1]);
        assertEq(time, UNLOCK_AT);
    }
}
