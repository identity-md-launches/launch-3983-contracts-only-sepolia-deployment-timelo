// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH11} from "src/TimeLockMerkleDropH11.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {OddTailMerkle} from "./utils/OddTailMerkle.sol";

contract ModelRejectingRecipient {
    receive() external payable {
        revert("refusing model recipient");
    }
}

/// @notice An independent history of calls against one vault and the leaves of its tree.
/// @dev Expected claim state is never populated by reading isClaimed/isLeafUsed/claimRecord. Call failures
/// are checked for exact reasons, including unexpected reverts on otherwise eligible calls.
/// Sticky failures survive fail_on_revert=false: a handler never asserts and loses the evidence.
contract DropModel is Test {
    uint256 public constant OPEN = 1_798_689_600;
    uint256 public constant CLOSE = 1_798_776_000;
    uint256 public constant INDEX_COUNT = 16;

    struct ExpectedRecord {
        bool used;
        bytes32 leaf;
        address claimant;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH11 public immutable vault;
    address public immutable sweepOwner;
    address payable public immutable refusing;
    address[3] public actors;
    address payable[3] public recipients;
    mapping(uint256 slot => ExpectedRecord record) private expected;
    bytes32[] private leaves;
    mapping(bytes32 leaf => bool used) private leafSpent;

    uint256 public clock;
    uint256 public deposited;
    uint256 public forced;
    uint256 public swept;
    uint256[3] public paid;
    uint256 public successfulClaims;
    uint256 public successfulSweeps;
    mapping(bytes4 selector => uint256 count) public rejected;
    bytes32 public failure;

    constructor(TimeLockMerkleDropH11 vault_, bytes32[] memory leaves_, uint256 start) {
        vault = vault_;
        leaves = leaves_;
        sweepOwner = vault_.owner();
        refusing = payable(address(new ModelRejectingRecipient()));
        clock = start;
        for (uint256 i; i < 3; ++i) {
            actors[i] = makeAddr(string.concat("model donor/claimant ", vm.toString(i)));
            recipients[i] = payable(makeAddr(string.concat("model recipient ", vm.toString(i))));
        }
    }

    function indexAt(uint256 slot) public pure returns (uint256) {
        // Adjacent bits, adjacent words, narrowing boundaries, and the maximum word.
        uint256[16] memory indexes = [
            uint256(0),
            1,
            254,
            255,
            256,
            257,
            511,
            512,
            uint256(type(uint128).max),
            uint256(type(uint128).max) + 1,
            uint256(1) << 248,
            type(uint256).max - 257,
            type(uint256).max - 256,
            type(uint256).max - 255,
            type(uint256).max - 1,
            type(uint256).max
        ];
        return indexes[slot % INDEX_COUNT];
    }

    function advanceTime(uint256 mode, uint256 seconds_) external {
        uint256 next;
        mode %= 4;
        if (mode == 0) next = clock + bound(seconds_, 0, 1 hours);
        else if (mode == 1) next = clock < OPEN ? OPEN - 1 : clock < CLOSE ? CLOSE - 1 : clock + 1;
        else if (mode == 2) next = clock < OPEN ? OPEN : clock < CLOSE ? CLOSE : clock + 1;
        else next = clock + 1;
        // Monotonic, with a finite horizon that still includes post-expiry deposits and sweeps.
        clock = next > CLOSE + 1 days ? CLOSE + 1 days : next;
        vm.warp(clock);
    }

    /// @dev The whole expected history in one call: a campaign reads it after every action.
    function history()
        external
        view
        returns (uint256[] memory indexes, ExpectedRecord[] memory records, bytes32[] memory tree, bool[] memory spent)
    {
        indexes = new uint256[](INDEX_COUNT);
        records = new ExpectedRecord[](INDEX_COUNT);
        for (uint256 slot; slot < INDEX_COUNT; ++slot) {
            indexes[slot] = indexAt(slot);
            records[slot] = expected[slot];
        }
        tree = leaves;
        spent = new bool[](tree.length);
        for (uint256 i; i < tree.length; ++i) {
            spent[i] = leafSpent[tree[i]];
        }
    }

    /// @dev A tree leaf with its own proof. It is eligible once, at one unclaimed index.
    function claimValid(uint256 slot, uint256 pick, uint256 actor) external {
        pick %= leaves.length;
        _claim(slot % INDEX_COUNT, actor % 3, leaves[pick], OddTailMerkle.proof(leaves, pick), true);
    }

    /// @dev Never eligible: a foreign leaf, the root alone, a leaf without its proof, or a leaf
    /// with its neighbour's proof.
    function claimInvalid(uint256 slot, uint256 pick, uint256 actor, uint256 mode) external {
        pick %= leaves.length;
        mode %= 4;
        bytes32 leaf = mode == 0 ? keccak256("stranger") : mode == 1 ? OddTailMerkle.root(leaves) : leaves[pick];
        bytes32[] memory proof;
        if (mode == 0) proof = OddTailMerkle.proof(leaves, pick);
        if (mode == 3) proof = OddTailMerkle.proof(leaves, (pick + 1) % leaves.length);
        _claim(slot % INDEX_COUNT, actor % 3, leaf, proof, false);
    }

    function _claim(uint256 slot, uint256 actor, bytes32 leaf, bytes32[] memory proof, bool valid) private {
        vm.warp(clock);
        bytes4 error;
        if (clock < OPEN) error = TimeLockMerkleDropH11.NotYetUnlocked.selector;
        else if (clock >= CLOSE) error = TimeLockMerkleDropH11.DropExpired.selector;
        else if (expected[slot].used) error = TimeLockMerkleDropH11.AlreadyClaimed.selector;
        else if (leafSpent[leaf]) error = TimeLockMerkleDropH11.LeafAlreadyUsed.selector;
        else if (!valid) error = TimeLockMerkleDropH11.InvalidProof.selector;

        uint256 balance = address(vault).balance;
        uint256 callerBalance = actors[actor].balance;
        vm.prank(actors[actor]);
        (bool ok, bytes memory result) = address(vault).call(abi.encodeCall(vault.claim, (indexAt(slot), leaf, proof)));
        _outcome(ok, result, error);
        _check(address(vault).balance == balance, "claim changed custody");
        _check(actors[actor].balance == callerBalance, "claim charged/paid caller");
        if (ok && error == bytes4(0)) {
            expected[slot] = ExpectedRecord(true, leaf, actors[actor], uint64(clock));
            leafSpent[leaf] = true;
            ++successfulClaims;
        }
    }

    function deposit(uint256 rawAmount, uint256 actor) external {
        vm.warp(clock);
        uint256 amount = bound(rawAmount, 0, 100 ether);
        address from = actors[actor % 3];
        vm.deal(from, amount);
        uint256 beforeBalance = address(vault).balance;
        vm.prank(from);
        (bool ok, bytes memory result) = address(vault).call{value: amount}("");
        _outcome(ok, result, bytes4(0));
        if (ok) deposited += amount;
        _check(address(vault).balance == beforeBalance + amount, "deposit lost value");
        _check(from.balance == 0, "deposit sender balance");
    }

    function forceDeposit(uint256 rawAmount) external {
        vm.warp(clock);
        uint256 amount = bound(rawAmount, 0, 100 ether);
        // Model unsolicited native value without invoking receive(). No application storage is edited.
        vm.deal(address(vault), address(vault).balance + amount);
        forced += amount;
    }

    function sweepAsOwner(uint256 recipient) external {
        _sweep(sweepOwner, recipient % 6);
    }

    function sweepAsStranger(uint256 actor, uint256 recipient) external {
        _sweep(actors[actor % 3], recipient % 6);
    }

    function _sweep(address caller, uint256 pick) private {
        vm.warp(clock);
        address payable to = pick < 3
            ? recipients[pick]
            : pick == 3 ? payable(address(0)) : pick == 4 ? payable(address(vault)) : refusing;
        uint256 balance = address(vault).balance;
        bytes4 error;
        if (caller != sweepOwner) error = TimeLockMerkleDropH11.NotOwner.selector;
        else if (clock < CLOSE) error = TimeLockMerkleDropH11.NotYetExpired.selector;
        else if (pick == 3 || pick == 4) error = TimeLockMerkleDropH11.InvalidRecipient.selector;
        else if (balance == 0) error = TimeLockMerkleDropH11.NothingToSweep.selector;
        else if (pick == 5) error = TimeLockMerkleDropH11.SweepFailed.selector;

        vm.prank(caller);
        (bool ok, bytes memory result) = address(vault).call(abi.encodeCall(vault.sweepAfterExpiry, (to)));
        _outcome(ok, result, error);
        if (ok && error == bytes4(0)) {
            swept += balance;
            paid[pick] += balance;
            ++successfulSweeps;
            _check(address(vault).balance == 0, "incomplete sweep");
        } else {
            _check(address(vault).balance == balance, "failed sweep moved value");
        }
    }

    function _outcome(bool ok, bytes memory result, bytes4 error) private {
        if (error == bytes4(0)) {
            _check(ok, "eligible call reverted");
            _check(result.length == 0, "unexpected success data");
        } else {
            _check(!ok, "ineligible call succeeded");
            _check(keccak256(result) == keccak256(abi.encodeWithSelector(error)), "wrong revert reason");
            if (!ok) ++rejected[error];
        }
    }

    function _check(bool condition, bytes32 tag) private {
        if (!condition && failure == bytes32(0)) failure = tag;
    }
}

/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH11ModelTest is DropFixture {
    TimeLockMerkleDropH11 internal vault;
    DropModel internal model;
    bytes32 private deployedCodehash;
    bytes32 private expectedRoot;

    function setUp() public virtual {
        _setUp(1_798_689_600 - 1, true, false);
    }

    /// @param production Use the contract exactly as it ships. Its tree is unknown, so a campaign
    /// that needs successful claims uses the same bytecode with the root of a nine-leaf tree.
    function _setUp(uint256 start, bool movingClock, bool production) internal {
        // Fewer leaves than indexes, so index conflicts and leaf conflicts are both common.
        bytes32[] memory tree = new bytes32[](9);
        for (uint256 i; i < tree.length; ++i) {
            tree[i] = _leafOf(i, _actor(i));
        }
        expectedRoot = production ? PRODUCTION_ROOT : OddTailMerkle.root(tree);
        vault = production ? new TimeLockMerkleDropH11() : _deployWithRoot(expectedRoot);
        model = new DropModel(vault, tree, start);
        deployedCodehash = address(vault).codehash;
        vm.warp(start);
        bytes4[] memory selectors = new bytes4[](movingClock ? 7 : 6);
        selectors[0] = model.claimValid.selector;
        selectors[1] = model.claimInvalid.selector;
        selectors[2] = model.deposit.selector;
        selectors[3] = model.forceDeposit.selector;
        selectors[4] = model.sweepAsOwner.selector;
        selectors[5] = model.sweepAsStranger.selector;
        if (movingClock) selectors[6] = model.advanceTime.selector;
        targetContract(address(model));
        targetSelector(FuzzSelector(address(model), selectors));
    }

    function invariant_exactOutcomesAndEligibleCallLiveness() public view {
        assertEq(model.failure(), bytes32(0), "model recorded a rejected eligible call or a wrong outcome");
    }

    function invariant_nativeValueIsConservedAndRecipientsArePaidExactly() public view {
        uint256 received;
        for (uint256 i; i < 3; ++i) {
            assertEq(model.recipients(i).balance, model.paid(i), "wrong recipient delta");
            received += model.recipients(i).balance;
        }
        assertEq(received, model.swept());
        assertEq(address(vault).balance + received, model.deposited() + model.forced());
        assertEq(model.refusing().balance, 0);
        if (model.clock() < model.CLOSE()) assertEq(received, 0, "ETH escaped before expiry");
    }

    function invariant_allTrackedRecordsLeavesAndUnclaimedBitsMatchHistory() public view {
        (
            uint256[] memory indexes,
            DropModel.ExpectedRecord[] memory records,
            bytes32[] memory tree,
            bool[] memory spent
        ) = model.history();
        uint256[] memory backed = new uint256[](tree.length);
        uint256 count;
        for (uint256 slot; slot < indexes.length; ++slot) {
            DropModel.ExpectedRecord memory record = records[slot];
            assertEq(vault.isClaimed(indexes[slot]), record.used, "bitmap differs from independent history");
            (address claimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(indexes[slot]);
            assertEq(claimant, record.claimant);
            assertEq(claimedAt, record.claimedAt);
            assertEq(leaf, record.leaf);
            if (!record.used) continue;
            ++count;
            assertGe(claimedAt, UNLOCK_AT);
            assertLt(claimedAt, EXPIRES_AT);
            for (uint256 i; i < tree.length; ++i) {
                if (tree[i] == leaf) ++backed[i];
            }
        }
        uint256 used;
        for (uint256 i; i < tree.length; ++i) {
            assertEq(vault.isLeafUsed(tree[i]), spent[i], "leaf flag differs from independent history");
            assertEq(backed[i], spent[i] ? 1 : 0, "a used leaf must back exactly one index");
            used += backed[i];
        }
        assertEq(count, model.successfulClaims());
        assertEq(used, count, "every record must carry a leaf of the tree");
        assertFalse(vault.isLeafUsed(expectedRoot), "the public root must never be used as a leaf");
        assertFalse(vault.isLeafUsed(keccak256("stranger")));
    }

    function invariant_windowConstantsAndCodeDoNotChange() public view {
        assertEq(vault.isWindowOpen(), model.clock() >= model.OPEN() && model.clock() < model.CLOSE());
        assertEq(vault.DROP_HOUR(), 11);
        assertEq(vault.UNLOCK_AT(), model.OPEN());
        assertEq(vault.EXPIRES_AT(), model.CLOSE());
        assertEq(vault.EXPIRES_AT() - vault.UNLOCK_AT(), 1 days);
        assertEq(vault.MERKLE_ROOT(), expectedRoot);
        assertEq(vault.owner(), model.sweepOwner());
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.symbol(), "TLMD11");
        assertEq(address(vault).codehash, deployedCodehash);
    }

    function test_modelExercisesAllErrorsAndSuccessfulTransitions() public {
        // Start independently of the invariant campaign's chosen initial phase.
        _setUp(1_798_689_600 - 1, true, false);
        model.claimValid(0, 0, 0);
        model.sweepAsOwner(0);
        model.sweepAsStranger(0, 0);
        model.deposit(3 ether, 0);
        model.forceDeposit(1 ether);
        model.advanceTime(2, 0); // exact unlock
        for (uint256 mode; mode < 4; ++mode) {
            model.claimInvalid(0, 0, 1, mode);
        }
        assertEq(model.rejected(TimeLockMerkleDropH11.InvalidProof.selector), 4);
        model.claimValid(0, 0, 0);
        model.claimValid(0, 1, 1);
        model.claimInvalid(0, 1, 2, 0); // AlreadyClaimed must win over InvalidProof.
        model.claimValid(1, 0, 1); // free index, used leaf
        model.advanceTime(1, 0); // last eligible second
        model.claimValid(15, 8, 2); // the odd tail
        model.sweepAsOwner(0);
        model.advanceTime(2, 0); // exact expiry
        model.claimValid(1, 1, 0);
        model.claimInvalid(0, 1, 1, 3); // DropExpired must win over duplicate and invalid proof.
        model.sweepAsOwner(3);
        model.sweepAsOwner(4);
        model.sweepAsOwner(5);
        model.sweepAsOwner(1);
        model.sweepAsOwner(1); // empty vault
        model.deposit(1, 2);
        model.sweepAsOwner(2); // can sweep again after a later deposit

        assertEq(model.successfulClaims(), 2);
        assertEq(model.successfulSweeps(), 2);
        assertEq(model.swept(), 4 ether + 1);
        assertGt(model.rejected(TimeLockMerkleDropH11.NotYetUnlocked.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.DropExpired.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.InvalidProof.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.AlreadyClaimed.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.LeafAlreadyUsed.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.NotOwner.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.NotYetExpired.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.InvalidRecipient.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.NothingToSweep.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.SweepFailed.selector), 0);
        invariant_exactOutcomesAndEligibleCallLiveness();
        invariant_nativeValueIsConservedAndRecipientsArePaidExactly();
        invariant_allTrackedRecordsLeavesAndUnclaimedBitsMatchHistory();
        invariant_windowConstantsAndCodeDoNotChange();
    }
}

/// @dev Hold time open for longer sequences of conflicting claims and bitmap neighbours.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH11OpenWindowModelTest is TimeLockMerkleDropH11ModelTest {
    function setUp() public override {
        _setUp(1_798_689_600, false, false);
    }
}

/// @dev Start expired so every sequence exercises deposits, rejection recovery, and repeated sweeps.
/// No claim can succeed here whatever the root, so this campaign runs the unmodified contract.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH11ExpiredModelTest is TimeLockMerkleDropH11ModelTest {
    function setUp() public override {
        _setUp(1_798_776_000, false, true);
    }
}
