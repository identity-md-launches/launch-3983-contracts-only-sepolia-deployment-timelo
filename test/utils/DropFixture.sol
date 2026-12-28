// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH11} from "../../src/TimeLockMerkleDropH11.sol";
import {OddTailMerkle} from "./OddTailMerkle.sol";

/// @notice Shared set-up for the drop's tests.
///
/// The preimages behind the production `MERKLE_ROOT` are the requester's and are not in this
/// repository, so no test can build a real multi-level proof for it. Two instances are used:
///
/// - `real`: the contract exactly as it ships, for constants, time gates, the sweep and rejection
///   of proofs that do not fold to the production root.
/// - `drop`: the same creation bytecode with the 32 bytes of the production root swapped for the
///   root of a tree built here, so real odd-tail proofs run through the code that ships.
///   `test_patchedInstanceIsTheShippedBytecodeWithOnlyTheRootSwapped` proves nothing else differs.
abstract contract DropFixture is Test {
    bytes32 internal constant PRODUCTION_ROOT = 0xf75b3251e8ff9ec54892e1ad8b7e55ee0d4a084c62b66999cd003db3fac6101a;
    address internal constant LAUNCH_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    uint64 internal constant UNLOCK_AT = 1_798_689_600;
    uint64 internal constant EXPIRES_AT = 1_798_776_000;

    /// @dev Five leaves: 5 -> 3 -> 2 -> 1, so the last leaf is the unpaired tail on two levels.
    uint256 internal constant LEAF_COUNT = 5;

    TimeLockMerkleDropH11 internal real;
    TimeLockMerkleDropH11 internal drop;
    bytes32[] internal leaves;
    bytes32 internal testRoot;

    function _deployFixture() internal {
        real = new TimeLockMerkleDropH11();
        for (uint256 i; i < LEAF_COUNT; ++i) {
            leaves.push(_leafOf(i, _actor(i)));
        }
        testRoot = OddTailMerkle.root(leaves);
        drop = _deployWithRoot(testRoot);
    }

    function _actor(uint256 i) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("tlmd11 actor", i)))));
    }

    /// @dev The contract treats the leaf as opaque; this encoding only gives the tests distinct leaves.
    function _leafOf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory) {
        return OddTailMerkle.proof(leaves, i);
    }

    function _noProof() internal pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    /// @dev Deploys the shipped creation code with the production root replaced by `root`.
    function _deployWithRoot(bytes32 root) internal returns (TimeLockMerkleDropH11 deployed) {
        bytes memory code = type(TimeLockMerkleDropH11).creationCode;
        uint256 swapped = _swapWord(code, PRODUCTION_ROOT, root);
        require(swapped > 0, "production root not found in creation code");
        assembly ("memory-safe") {
            deployed := create(0, add(code, 0x20), mload(code))
        }
        require(address(deployed) != address(0), "patched deployment failed");
        require(deployed.MERKLE_ROOT() == root, "root not patched");
    }

    /// @dev Replaces every occurrence of the 32-byte word `from` in `code` by `to`.
    function _swapWord(bytes memory code, bytes32 from, bytes32 to) internal pure returns (uint256 swapped) {
        uint256 length = code.length;
        for (uint256 i; i + 32 <= length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 0x20), i))
            }
            if (word == from) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 0x20), i), to)
                }
                ++swapped;
                i += 31;
            }
        }
    }
}
