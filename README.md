# TimeLockMerkleDropH11 (TLMD11)

Hour 11 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
"Hour 11 — Odd-Tail Merkle Fold: No Trailing Leaf Ever Duplicated".

One standalone contract, `src/TimeLockMerkleDropH11.sol`, for a contracts-only launch on Sepolia
(chain id 11155111). It is a non-token, time-locked Merkle claim vault: during one 24-hour window
it records, once per index, who presented a leaf and proof that fold to a fixed Merkle root.

- No token: `symbol()` is the label `"TLMD11"`, `totalSupply()` is always `0`, nothing is minted.
- No fees, no pause, no proxy, no upgrade, no `delegatecall`, no `selfdestruct`.
- No admin, except that the owner may sweep any native ETH once the drop has expired.

## Deployment parameters

All of them are compile-time constants. The constructor takes **no arguments**, reads no timestamp
and calls no other contract, so it cannot revert whenever it is deployed (before, during or after
the window) and whoever deploys it.

| Constant | Value | Meaning |
| --- | --- | --- |
| `DROP_HOUR` | `11` | which of the 24 hourly drops this is |
| `UNLOCK_AT` | `1798689600` | 2026-12-31T04:00:00Z, first second a claim succeeds |
| `EXPIRES_AT` | `1798776000` | 2027-01-01T04:00:00Z, first second a claim fails; `UNLOCK_AT + 86400` |
| `MERKLE_ROOT` | `0xf75b3251e8ff9ec54892e1ad8b7e55ee0d4a084c62b66999cd003db3fac6101a` | root every claim must fold to |
| `OWNER` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` | the launch owner, sole caller of `sweepAfterExpiry` |

| Launch value | |
| --- | --- |
| Contract name | `TimeLockMerkleDropH11` (21 characters) |
| Constructor arguments | none |
| ETH sent at deployment | none (the constructor is not payable) |
| Compiler | solc `0.8.24` (source pragma `0.8.24`), optimizer on, 200 runs, EVM `cancun`, `bytecode_hash = "none"` |
| Libraries | OpenZeppelin Contracts 5.6.1, internal functions only: nothing to link |

The owner is a constant rather than `msg.sender` because the launch factory is the deployer, and the
factory must never own the contract. It is not a constructor argument because the brief asks for a
constructor with none. `owner()` returns it.

## Interface

| Function | Who | What it does |
| --- | --- | --- |
| `claim(uint256 index, bytes32 leaf, bytes32[] proof)` | anyone | records the claim of `index` for `msg.sender` |
| `sweepAfterExpiry(address payable to)` | `OWNER` | sends the whole native ETH balance to `to`, at or after `EXPIRES_AT` |
| `receive()` | anyone | accepts optional native ETH, emits `NativeReceived` |
| `isWindowOpen()` | view | `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT` |
| `isClaimed(uint256 index)` | view | whether the index is claimed (packed bitmap, 256 indexes per word) |
| `claimRecord(uint256 index)` | view | `(address claimant, bytes32 leaf, uint64 claimedAt)`, all zero while unclaimed |
| `verifyLeaf(bytes32 leaf, bytes32[] proof)` | pure | `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` |
| `symbol()` / `totalSupply()` / `owner()` | pure | `"TLMD11"` / `0` / `OWNER` |
| `DROP_HOUR()` `UNLOCK_AT()` `EXPIRES_AT()` `MERKLE_ROOT()` `OWNER()` | pure | the constants |

`claim` checks, in this order, and reverts with the first that applies:

1. `NotYetUnlocked()` if `block.timestamp < UNLOCK_AT`
2. `DropExpired()` if `block.timestamp >= EXPIRES_AT`
3. `AlreadyClaimed()` if the index has a claim
4. `InvalidProof()` if `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false

It then sets the index's bit, stores `claimant = msg.sender`, `leaf` and
`claimedAt = uint64(block.timestamp)`, and emits
`DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
It makes no external call, is not payable and moves no ETH.

`sweepAfterExpiry` is `nonReentrant` (OpenZeppelin `ReentrancyGuard`) and reverts with
`NotOwner()`, `NotYetExpired()` (before `EXPIRES_AT`), `InvalidRecipient()` (zero address or the
vault itself), `NothingToSweep()` (zero balance) or `SweepFailed()` (the recipient refused the ETH;
the balance stays and the owner can sweep to another address). It emits `NativeSwept(to, amount)`.
It can be called again for ETH that arrives later.

| Time | `claim` with a valid proof | `sweepAfterExpiry` by the owner |
| --- | --- | --- |
| `UNLOCK_AT - 1` | `NotYetUnlocked` | `NotYetExpired` |
| `UNLOCK_AT` | succeeds | `NotYetExpired` |
| `EXPIRES_AT - 1` | succeeds | `NotYetExpired` |
| `EXPIRES_AT` and later | `DropExpired` | succeeds |

## Merkle tree format

Proofs are verified with OpenZeppelin `MerkleProof.verify`: at each step the running hash and the
next proof element are sorted and hashed, `keccak256(min ‖ max)`. An unpaired trailing node moves up
a level unchanged, which simply makes its proof one element shorter. It must not be duplicated or
hashed with itself: that is a different tree with a different root
(`test_trailingLeafDuplicatedWithItselfDoesNotVerify`). `test/utils/OddTailMerkle.sol` is a
reference builder for this fold.

The contract receives the leaf already hashed and treats it as an opaque `bytes32`. How a leaf is
derived from a recipient is the requester's off-chain convention; the contract does not know it.

## What the proof check does and does not prove

The interface is the one the brief specifies. `claim` adds two checks on top of
`MerkleProof.verify`, and some properties of a caller-chosen leaf remain. Each is pinned by a test.

Enforced on chain:

1. **No empty proof.** `MerkleProof.verify([], MERKLE_ROOT, leaf)` reduces to `leaf == MERKLE_ROOT`,
   so the public root would otherwise be a valid "leaf" for anyone. `claim` reverts `InvalidProof`
   on an empty proof (`verifyLeaf` stays the plain OpenZeppelin call and still returns true for the
   root). **Consequence: a one-leaf tree cannot be claimed.** The odd-tail fold implies at least two
   leaves. If the production tree has exactly one leaf, the requester must say so before launch.
2. **Each leaf claims at most one index.** `claim` records every leaf it accepts, and a leaf that
   was already used reverts `LeafAlreadyUsed` (`isLeafUsed(leaf)` reads that record). One published
   `(leaf, proof)` can no longer be replayed across other indexes.

Not enforced, because the fix needs the requester's leaf encoding:

3. **The leaf is not bound to the index or to the caller.** The first caller to present an unused
   valid leaf records it at whichever unclaimed index it picks, and is recorded as the claimant. A
   pending claim's leaf and proof can be copied from the mempool and submitted first.
4. **An interior node verifies as a "leaf"** with the rest of its path. A proof on chain reveals
   such nodes. Each one can take one index, and only once.

So on chain, a claim proves that *someone presented a not-yet-used leaf with a non-empty proof that
folds to the root, first, for that index, inside the window*. It is not an access control. The vault
pays nothing out, so no funds are at risk, but an index can still be squatted with a front-run or
interior-node claim. Squatting one now costs one real or interior leaf, where before one leaf (or
the root) could take every index.

Whoever consumes the records (a site, an indexer, a later reward) must therefore accept a
`DropClaimed` event or `claimRecord` only when its `leaf` is the leaf the published tree assigns to
that `index`, and, if leaves commit to an address, when `claimant` is that address. The leaf is
stored and emitted for exactly this check. A squatted index cannot be claimed again on chain. The
full fix is for `claim` to derive the leaf from `index` and `msg.sender` (for example
`keccak256(bytes.concat(keccak256(abi.encode(index, account))))`). That only works if the
production root was built with that same encoding, and the brief does not give it, so it was not
done. It is an open question for the requester.

## Owner, powers and trust

- `OWNER` can do one thing: after `EXPIRES_AT`, send the vault's entire ETH balance to an address of
  its choice. It cannot pause, change the root or the window, alter or delete a claim, or act before
  expiry.
- Ownership cannot be transferred or renounced. If the owner's key is lost, ETH in the vault is
  stuck; if it is stolen, the thief can sweep after expiry. Claims are unaffected either way.
- ETH is optional. Claims never pay it out. **Anything sent to the vault, by anyone and at any time,
  is locked until `EXPIRES_AT` and then belongs to whoever the owner sweeps it to.** Do not send ETH
  expecting it to reach claimants. ETH forced in without `receive()` (a self-destruct, a block
  reward) is swept the same way.
- ERC-20 or NFT tokens sent to the contract by mistake cannot be recovered: there is no function for
  them, as the brief allows no admin beyond the ETH sweep.

## Assumptions

- Time is `block.timestamp`. A block proposer can shift it by a few seconds, so a claim sent in the
  last seconds before `EXPIRES_AT`, or a sweep in the first seconds after, may land on either side.
- `index` is any `uint256`; the contract does not know how many leaves the tree has.
- A proof may be any length; the caller pays for the hashing.
- The owner address is the launch owner given for this launch. The Merkle root, timestamps and hour
  are the brief's.
- The contract was not deployed, broadcast or verified on an explorer from here: the launch does
  that from the bytecode as built.

## After launch

Nothing has to be configured: there are no setters. Operational responsibilities:

| Who | What |
| --- | --- |
| Requester | Distribute each recipient's `index`, `leaf` and `proof` before 2026-12-31T04:00:00Z, built with the sorted-pair, odd-tail-promoted fold above. Check each with `verifyLeaf` (callable at any time) before publishing. |
| Requester / indexer | Filter claim records by expected leaf, as described under "What the proof check does and does not prove". |
| Claimants | Call `claim` between `UNLOCK_AT` and `EXPIRES_AT - 1`. There is no extension and no second window. |
| Owner | Optionally, at or after 2027-01-01T04:00:00Z, call `sweepAfterExpiry(to)` if the vault holds ETH. |
| Launch deployer | Explorer verification of the deployed bytecode. |

## Build and test

```sh
forge build
forge test
forge fmt --check
```

Dependencies are vendored under `lib/` as ordinary files (see `lib/README.md`); no network and no
submodule is needed. The tests read no environment variable, use no `ffi` and no file access.

| File | Covers |
| --- | --- |
| `test/TimeLockMerkleDropH11.t.sol` | constants, constructor at any time and from any deployer, CREATE2 deployment and runtime limits, absence of pause/upgrade/token/ownership functions, window boundaries, claims at `UNLOCK_AT - 1`, `UNLOCK_AT`, `EXPIRES_AT - 1`, `EXPIRES_AT`, duplicates, invalid proofs, empty-proof refusal (root as leaf, one-leaf tree), one index per leaf, order of checks, bitmap and record packing, odd-tail trees of 2 to 33 leaves, agreement of `verifyLeaf` with `MerkleProof.verify`, the documented properties |
| `test/TimeLockMerkleDropH11.Sweep.t.sol` | deposits, time gate and owner gate of the sweep, recipients, empty vault, refusing recipient, forced ETH, reentrancy by the owner, independence from claim records |
| `test/TimeLockMerkleDropH11.Invariant.t.sol` | random sequences of time jumps, claims, deposits and sweeps: ETH conserved, nothing leaves before expiry or to a stranger, claims only in the window and once per index, records never change |

**How the tests reach a valid claim.** The preimages of the production root are the requester's and
are not in this repository, so no test can build a multi-level proof for it. The tests therefore use
two instances: the contract exactly as shipped (time gates, sweep, rejection of foreign proofs, and
refusal of the root as a leaf), and the *same creation bytecode with only the 32-byte root swapped* for the
root of a tree built in the test, through which real odd-tail proofs are exercised.
`test_patchedInstanceIsTheShippedBytecodeWithOnlyTheRootSwapped` proves the two differ in nothing
else. No recipient's real proof for the production root has been run against the contract; the
requester should check theirs with `verifyLeaf` after deployment.

## Review status

The tests passing is not an audit. No Slither, Mythril or other analyser was available here and
none was run. The contract holds only optional ETH that its owner can recover; an independent
review should still read the section on what the proof check proves before release.
