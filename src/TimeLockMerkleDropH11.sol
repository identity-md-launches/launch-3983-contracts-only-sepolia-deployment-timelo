// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {BitMaps} from "@openzeppelin/contracts/utils/structs/BitMaps.sol";

/// @title TimeLockMerkleDropH11 (TLMD11)
/// @notice Hour 11 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 11 - Odd-Tail Merkle Fold: No Trailing Leaf Ever Duplicated".
///
/// A non-token, time-locked Merkle claim vault. A claim records, once per index, who presented a
/// leaf and proof that fold to `MERKLE_ROOT` while the 24-hour window was open. It mints nothing,
/// transfers nothing, charges nothing, cannot be paused and cannot be upgraded.
///
/// @dev Every parameter is a compile-time constant, so the constructor takes no argument, reads no
/// timestamp and calls nothing: it cannot revert on `block.timestamp`, before, during or after the
/// window. The only privileged function is `sweepAfterExpiry`, and its owner is the fixed address
/// `OWNER`, never the deployer.
///
/// The leaf is an opaque `bytes32` chosen by the caller, as the brief specifies. `claim` refuses an
/// empty proof (so the public root is never a claimable leaf) and lets each leaf claim at most one
/// index. The leaf is still bound on chain neither to `index` nor to `msg.sender`, and an interior
/// node with the rest of its path still verifies. See the README ("What the proof check does and
/// does not prove") before relying on a claim record.
contract TimeLockMerkleDropH11 is ReentrancyGuard {
    using BitMaps for BitMaps.BitMap;

    /// @notice Which of the 24 hourly drops this contract is.
    uint8 public constant DROP_HOUR = 11;

    /// @notice First second at which `claim` succeeds: 2026-12-31T04:00:00Z.
    uint64 public constant UNLOCK_AT = 1_798_689_600;

    /// @notice First second at which `claim` no longer succeeds: 2027-01-01T04:00:00Z,
    /// exactly 86,400 seconds after `UNLOCK_AT`.
    uint64 public constant EXPIRES_AT = 1_798_776_000;

    /// @notice Root every claimed leaf and proof must fold to.
    bytes32 public constant MERKLE_ROOT = 0xf75b3251e8ff9ec54892e1ad8b7e55ee0d4a084c62b66999cd003db3fac6101a;

    /// @notice The launch owner, the only address that may call `sweepAfterExpiry`. Fixed for
    /// good: there is no transfer and no renounce.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev `claimant` and `claimedAt` share one storage slot; `leaf` takes the next.
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    /// @dev One bit per index, 256 indexes per storage word.
    BitMaps.BitMap private _claimed;

    mapping(uint256 index => ClaimRecord record) private _records;

    /// @dev Leaves already used by a claim: each leaf claims at most one index.
    mapping(bytes32 leaf => bool used) private _leafUsed;

    /// @notice An index was claimed.
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH was sent to the vault. It is never paid to claimants.
    event NativeReceived(address indexed from, uint256 amount);

    /// @notice The owner swept the vault's whole native balance after expiry.
    event NativeSwept(address indexed to, uint256 amount);

    /// @notice `claim` was called before `UNLOCK_AT`.
    error NotYetUnlocked();
    /// @notice `claim` was called at or after `EXPIRES_AT`.
    error DropExpired();
    /// @notice The index already has a claim.
    error AlreadyClaimed();
    /// @notice The leaf was already used to claim an index.
    error LeafAlreadyUsed();
    /// @notice The proof is empty, or the leaf and proof do not fold to `MERKLE_ROOT`.
    error InvalidProof();
    /// @notice `sweepAfterExpiry` was called by someone other than `OWNER`.
    error NotOwner();
    /// @notice `sweepAfterExpiry` was called before `EXPIRES_AT`.
    error NotYetExpired();
    /// @notice The sweep recipient is the zero address or the vault itself.
    error InvalidRecipient();
    /// @notice The vault holds no native ETH.
    error NothingToSweep();
    /// @notice The recipient refused the ETH; nothing moved.
    error SweepFailed();

    /// @notice Accepts optional native ETH. Claims never pay it out: it stays here until the owner
    /// sweeps it at or after `EXPIRES_AT`.
    receive() external payable {
        emit NativeReceived(msg.sender, msg.value);
    }

    /// @notice Records the claim of `index` for the caller.
    /// @param index Position being claimed; each can be claimed once.
    /// @param leaf Leaf (already hashed) presented for the claim.
    /// @param proof Sibling hashes from `leaf` up to `MERKLE_ROOT`, sorted-pair keccak256 as in
    /// OpenZeppelin `MerkleProof`.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (_claimed.get(index)) revert AlreadyClaimed();
        if (_leafUsed[leaf]) revert LeafAlreadyUsed();
        // An empty proof would accept the public root itself as a leaf (verify reduces to
        // leaf == MERKLE_ROOT), so a claim needs at least one sibling: a tree of >= 2 leaves.
        if (proof.length == 0 || !MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        _claimed.set(index);
        _leafUsed[leaf] = true;
        // Cannot truncate: block.timestamp < EXPIRES_AT, itself a uint64, was checked above.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 claimedAt = uint64(block.timestamp);
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        // This function makes no external call: MerkleProof.verify is an inlined internal library call.
        // forge-lint: disable-next-line(reentrancy-events)
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Sends the vault's whole native ETH balance to `to`. Owner only, and only at or
    /// after `EXPIRES_AT`.
    /// @param to Recipient of the balance; not the zero address and not this contract.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotYetExpired();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToSweep();

        emit NativeSwept(to, amount);

        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert SweepFailed();
    }

    /// @notice The vault's short identifier. It is a label, not an ERC-20 symbol: there is no token.
    function symbol() external pure returns (string memory) {
        return "TLMD11";
    }

    /// @notice Always zero: the vault mints no token.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice The address allowed to sweep after expiry.
    function owner() external pure returns (address) {
        return OWNER;
    }

    /// @notice True from `UNLOCK_AT` inclusive to `EXPIRES_AT` exclusive.
    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has been claimed.
    function isClaimed(uint256 index) external view returns (bool) {
        return _claimed.get(index);
    }

    /// @notice Who claimed `index`, with which leaf, and when. All zero while unclaimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Whether `leaf` has already been used by a claim.
    function isLeafUsed(bytes32 leaf) external view returns (bool) {
        return _leafUsed[leaf];
    }

    /// @notice Whether `leaf` and `proof` fold to `MERKLE_ROOT`, at any time and for any caller.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }
}
