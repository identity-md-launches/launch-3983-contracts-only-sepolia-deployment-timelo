// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Test-side Merkle builder with the odd-tail fold of the Hour 11 drop: pairs are hashed
/// sorted (as OpenZeppelin `MerkleProof` folds them) and a level's unpaired trailing node moves up
/// unchanged. It is never duplicated and never hashed with itself.
library OddTailMerkle {
    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        require(leaves.length > 0, "no leaves");
        bytes32[] memory level = _copy(leaves);
        uint256 width = level.length;
        while (width > 1) {
            width = _fold(level, width);
        }
        return level[0];
    }

    function proof(bytes32[] memory leaves, uint256 index) internal pure returns (bytes32[] memory) {
        require(index < leaves.length, "no such leaf");
        bytes32[] memory level = _copy(leaves);
        bytes32[] memory path = new bytes32[](256);
        uint256 width = level.length;
        uint256 depth;
        while (width > 1) {
            uint256 sibling = index ^ 1;
            // The promoted trailing node has no sibling on this level and adds nothing to the path.
            if (sibling < width) path[depth++] = level[sibling];
            index /= 2;
            width = _fold(level, width);
        }
        bytes32[] memory trimmed = new bytes32[](depth);
        for (uint256 i; i < depth; ++i) {
            trimmed[i] = path[i];
        }
        return trimmed;
    }

    /// @dev Folds the first `width` entries of `level` in place and returns the new width.
    function _fold(bytes32[] memory level, uint256 width) private pure returns (uint256 next) {
        for (uint256 i; i + 1 < width; i += 2) {
            level[next++] = hashPair(level[i], level[i + 1]);
        }
        if (width % 2 == 1) level[next++] = level[width - 1];
    }

    function _copy(bytes32[] memory source) private pure returns (bytes32[] memory target) {
        target = new bytes32[](source.length);
        for (uint256 i; i < source.length; ++i) {
            target[i] = source[i];
        }
    }
}
