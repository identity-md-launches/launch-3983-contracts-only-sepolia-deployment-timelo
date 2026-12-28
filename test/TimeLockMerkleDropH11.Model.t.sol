// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH11} from "src/TimeLockMerkleDropH11.sol";

contract ModelRejectingRecipient {
    receive() external payable {
        revert("refusing model recipient");
    }
}

/// @notice An independent history of calls against the unmodified deployed vault.
/// @dev Expected claim state is never populated by reading isClaimed/claimRecord. Call failures
/// are checked for exact reasons, including unexpected reverts on otherwise eligible calls.
/// Sticky failures survive fail_on_revert=false: a handler never asserts and loses the evidence.
contract ProductionDropModel is Test {
    uint256 public constant OPEN = 1_798_689_600;
    uint256 public constant CLOSE = 1_798_776_000;
    uint256 public constant INDEX_COUNT = 16;
    bytes32 public constant ROOT = 0xf75b3251e8ff9ec54892e1ad8b7e55ee0d4a084c62b66999cd003db3fac6101a;

    struct ExpectedRecord {
        bool used;
        address claimant;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH11 public immutable vault;
    address public immutable sweepOwner;
    address payable public immutable refusing;
    address[3] public actors;
    address payable[3] public recipients;
    mapping(uint256 slot => ExpectedRecord record) public expected;

    uint256 public clock;
    uint256 public deposited;
    uint256 public forced;
    uint256 public swept;
    uint256[3] public paid;
    uint256 public successfulClaims;
    uint256 public successfulSweeps;
    mapping(bytes4 selector => uint256 count) public rejected;
    bytes32 public failure;

    constructor(TimeLockMerkleDropH11 vault_, uint256 start) {
        vault = vault_;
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

    function claimValid(uint256 slot, uint256 actor) external {
        _claim(slot % INDEX_COUNT, actor % 3, true);
    }

    function claimInvalid(uint256 slot, uint256 actor) external {
        _claim(slot % INDEX_COUNT, actor % 3, false);
    }

    function _claim(uint256 slot, uint256 actor, bool valid) private {
        vm.warp(clock);
        ExpectedRecord memory prior = expected[slot];
        bytes4 error;
        if (clock < OPEN) error = TimeLockMerkleDropH11.NotYetUnlocked.selector;
        else if (clock >= CLOSE) error = TimeLockMerkleDropH11.DropExpired.selector;
        else if (prior.used) error = TimeLockMerkleDropH11.AlreadyClaimed.selector;
        else if (!valid) error = TimeLockMerkleDropH11.InvalidProof.selector;

        bytes32 leaf = valid ? ROOT : bytes32(0);
        uint256 balance = address(vault).balance;
        uint256 callerBalance = actors[actor].balance;
        vm.prank(actors[actor]);
        (bool ok, bytes memory result) =
            address(vault).call(abi.encodeCall(vault.claim, (indexAt(slot), leaf, new bytes32[](0))));
        _outcome(ok, result, error);
        _check(address(vault).balance == balance, "claim changed custody");
        _check(actors[actor].balance == callerBalance, "claim charged/paid caller");
        if (ok && error == bytes4(0)) {
            expected[slot] = ExpectedRecord(true, actors[actor], uint64(clock));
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
contract TimeLockMerkleDropH11ModelTest is Test {
    TimeLockMerkleDropH11 internal vault;
    ProductionDropModel internal model;
    bytes32 private deployedCodehash;

    function setUp() public virtual {
        _setUp(1_798_689_600 - 1, true);
    }

    function _setUp(uint256 start, bool movingClock) internal {
        vault = new TimeLockMerkleDropH11();
        model = new ProductionDropModel(vault, start);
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

    function invariant_allTrackedRecordsAndUnclaimedBitsMatchHistory() public view {
        uint256 count;
        for (uint256 slot; slot < model.INDEX_COUNT(); ++slot) {
            uint256 index = model.indexAt(slot);
            (bool used, address claimant, uint64 time) = model.expected(slot);
            assertEq(vault.isClaimed(index), used, "bitmap differs from independent history");
            (address actualClaimant, bytes32 leaf, uint64 claimedAt) = vault.claimRecord(index);
            assertEq(actualClaimant, claimant);
            assertEq(claimedAt, time);
            assertEq(leaf, used ? model.ROOT() : bytes32(0));
            if (used) {
                ++count;
                assertGe(claimedAt, model.OPEN());
                assertLt(claimedAt, model.CLOSE());
            }
        }
        assertEq(count, model.successfulClaims());
    }

    function invariant_windowConstantsAndCodeDoNotChange() public view {
        assertEq(vault.isWindowOpen(), model.clock() >= model.OPEN() && model.clock() < model.CLOSE());
        assertEq(vault.DROP_HOUR(), 11);
        assertEq(vault.UNLOCK_AT(), model.OPEN());
        assertEq(vault.EXPIRES_AT(), model.CLOSE());
        assertEq(vault.EXPIRES_AT() - vault.UNLOCK_AT(), 1 days);
        assertEq(vault.MERKLE_ROOT(), model.ROOT());
        assertEq(vault.owner(), model.sweepOwner());
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.symbol(), "TLMD11");
        assertEq(address(vault).codehash, deployedCodehash);
    }

    function test_modelExercisesAllErrorsAndSuccessfulTransitions() public {
        // Start independently of the invariant campaign's chosen initial phase.
        _setUp(1_798_689_600 - 1, true);
        model.claimValid(0, 0);
        model.sweepAsOwner(0);
        model.sweepAsStranger(0, 0);
        model.deposit(3 ether, 0);
        model.forceDeposit(1 ether);
        model.advanceTime(2, 0); // exact unlock
        model.claimInvalid(0, 1);
        model.claimValid(0, 0);
        model.claimValid(0, 1);
        model.claimInvalid(0, 2); // AlreadyClaimed must win over InvalidProof.
        model.advanceTime(1, 0); // last eligible second
        model.claimValid(15, 2);
        model.sweepAsOwner(0);
        model.advanceTime(2, 0); // exact expiry
        model.claimValid(1, 0);
        model.claimInvalid(0, 1); // DropExpired must win over duplicate and invalid proof.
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
        assertGt(model.rejected(TimeLockMerkleDropH11.NotOwner.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.NotYetExpired.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.InvalidRecipient.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.NothingToSweep.selector), 0);
        assertGt(model.rejected(TimeLockMerkleDropH11.SweepFailed.selector), 0);
        invariant_exactOutcomesAndEligibleCallLiveness();
        invariant_nativeValueIsConservedAndRecipientsArePaidExactly();
        invariant_allTrackedRecordsAndUnclaimedBitsMatchHistory();
        invariant_windowConstantsAndCodeDoNotChange();
    }
}

/// @dev Hold time open for longer sequences of conflicting claims and bitmap neighbours.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH11OpenWindowModelTest is TimeLockMerkleDropH11ModelTest {
    function setUp() public override {
        _setUp(1_798_689_600, false);
    }
}

/// @dev Start expired so every sequence exercises deposits, rejection recovery, and repeated sweeps.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH11ExpiredModelTest is TimeLockMerkleDropH11ModelTest {
    function setUp() public override {
        _setUp(1_798_776_000, false);
    }
}
