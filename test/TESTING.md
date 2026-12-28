# Additional TLMD11 test coverage

This contribution adds tests to the accepted implementation. All delivered changes are under
`test/`; the application, dependencies, Foundry configuration, and pre-existing tests are unchanged.
The tests use vendored dependencies and run without network access.

| File | Additional coverage |
| --- | --- |
| `TimeLockMerkleDropH11.Adversarial.t.sol` | Wallet-gas equivalence, callback rollback and refund accounting, reentrancy with a replenished balance, `msg.sender` versus `tx.origin`, exact event topics/data, retry after invalid proof, nonpayable sweep, one-wei sweeps, the maximum timestamp, every bit of the highest bitmap word, and arbitrary high-bit index separation. |
| `TimeLockMerkleDropH11.Model.t.sol` | Three independent model campaigns against the unmodified production contract: the full timeline, a fixed open window, and the expired phase. Exact return/revert outcomes, eligible-call liveness, custody conservation, individual recipient receipts, claimed and unclaimed records, constant parameters, and unchanged runtime code. |
| `TimeLockMerkleDropH11.OddTail.t.sol` | Explicit seven- and nine-leaf synthetic tree expressions, invalid self-duplication at multiple promoted levels, and a fuzz property relating the last leaf's proof length to the population count of its index, for sizes 1–129. |
| `utils/WalletGas.sol` | The supplied Foundry reference helper, copied unchanged. Compares return data and events at the minimum successful call gas and with gas to spare, restoring state between probes. |

The pre-existing tests retain the required `UNLOCK_AT - 1`, `UNLOCK_AT`, `EXPIRES_AT - 1`,
`EXPIRES_AT`, duplicate, invalid-proof, and sweep-gating checks. The new deterministic model walk
also reaches all nine implementation custom errors, successful claims at both eligible endpoints,
a successful sweep at expiry, an empty repeat sweep, and a subsequent funded sweep.

## Properties selected from the five discovery passes

The pinned Pashov fizz conservation, round-trip/rounding, transition, adversarial, and protocol-type
guides were applied directly, with the Trail of Bits guidance on meaningful properties and bounded
generation. No auxiliary agents or additional testing libraries were used. The tests below are
original; no upstream templates were copied except the separately identified `WalletGas` helper.

| Pass | Property and basis | Test approach |
| --- | --- | --- |
| Conservation | Normal deposits + unsolicited ETH = current vault balance + actual receipts. Claims neither charge nor pay ETH. Source: `src/TimeLockMerkleDropH11.sol:89`, `:98`, `:118`. | Independent cumulative ghosts and per-recipient balances, checked after each randomized action; callback refunds checked separately. |
| Round trips / narrowing | A deposit followed by an authorized sweep transfers exactly the deposited value; returned callback ETH remains available. The claim window check must happen before narrowing the timestamp to `uint64`. Source: `:98`, `:128`. | Zero, one wei, randomized amounts/refunds, repeated deposits/sweeps, and deployment/claim/sweep at `type(uint256).max`. There are no shares, exchange rates, or rounding conversions to test. |
| State transitions | Each accepted index has exactly one immutable record; every untouched index stays unclaimed with a zero record. Every eligible call succeeds and every rejected call returns the specified error. Source: `:98`, `:153`, `:158`. | A separate model tracks expected records without reading application records to decide outcomes. Indexes span bitmap word boundaries, `uint128`, and the highest `uint256` word. |
| Adversarial behavior | Only the owner may sweep after expiry; a failed transfer is atomic; reentrant owner calls are refused even with ETH available; gas estimation must not allow successful calls to skip work. Source: `:118`. | Distinct caller/origin, refusing recipient, receiver writes before reverting, receiver refunds, authorized reentrant receiver, and supplied wallet-gas helper. |
| Protocol type | This is a timed record vault, not an ERC-20 or an ERC-4626 vault. Supply remains zero, parameters/code remain fixed, and the window is exactly half-open. Odd tails are promoted without self-hashing in the off-chain tree convention. Source: `:138`, `:148`, `:164`, and the task's fold requirement. | Production state invariants plus explicitly synthetic seven/nine-leaf vectors and a structural tail-proof property. |

The economic and transition checks express the requested behavior, the implementation's documented
failure contract, or exact balance identities. They do not assume payouts to claimants, leaf-to-caller
binding, transferable ownership, ERC-20 behavior, or a zero balance after a receiver sends ETH back.

## Stateful harness details

Each new campaign runs 256 sequences of depth 128 (32,768 randomized handler calls), configured
inline in the test file. The three campaigns provide 98,304 calls in total. The advancing clock is
monotonic; dedicated open/expired campaigns give sustained claim conflicts and repeated sweeps.
Actors and sweep recipients are distinct, and inputs are bounded without `vm.assume` discards.

The model's expected record is updated only after an eligible successful claim. It never uses the
vault's `isClaimed()` result to decide whether a duplicate is expected. Both unclaimed and claimed
records are checked, so accidental writes to neighbouring tracked indexes are observable.

Every low-level result is checked against an independently predicted outcome. Unexpected reverts,
unexpected successes, wrong errors, and incorrect value deltas set a persistent failure flag that
the invariant asserts is zero. This avoids silently swallowing failures under the repository's
`fail_on_revert = false` setting. Each campaign includes a deterministic walk proving that all
modeled success paths and error paths are reachable.

Forced ETH uses `vm.deal` only to increase the vault balance and an independent donation counter;
application storage and code are not modified by the production model. The isolated reentrancy
unit test uses `vm.etch` at the owner's address to simulate a contract owner, replenishes the vault
inside the callback, and checks the exact ReentrancyGuard error before a later successful sweep.

## Scope and evidence limits

- No production recipient leaf/proof dataset was supplied. Successful production-instance claims
  use `leaf = MERKLE_ROOT` with an empty proof, the identity case of the expressly required
  OpenZeppelin verifier. This exercises the real claim implementation but is not evidence that a
  particular recipient is eligible. The task's opaque leaf interface does not bind a leaf to an
  index or a caller; these tests do not invent such a requirement.
- Multi-level proofs use the existing `DropFixture` root-substitution mechanism and clearly
  labeled synthetic trees. The existing bytecode-equivalence test checks that only the root is
  substituted. The seven/nine-leaf expected roots are explicit tree expressions rather than results
  taken from the shared builder's fold loop. No synthetic proof is represented as a production proof.
- This task supplies no deployed Sepolia address or pinned fork block. These are local contract
  tests, not a deployment, a broadcast, or a live-chain verification. The supplied protected checks
  were read as acceptance inputs; their factory/environment-specific deployment runner is not
  reproduced by this suite.
- No implementation defect was reproduced in these checks, so no defect report is submitted. The
  unavailable recipient dataset remains the coverage gap; no production data, deployment results,
  or test results were fabricated.

## Reproduce

Keep generated compiler files and logs in the non-delivered scratch directory:

```sh
forge build --offline --out test/scratch/out --cache-path test/scratch/cache
FOUNDRY_FUZZ_SEED=0x264a8b25218d8b0a7d59615dbfb2c20abbee556cf15078cca82d5f22ca3245c1 forge test --offline --out test/scratch/out --cache-path test/scratch/cache
```

No configuration edits, environment reads, forks, FFI, skipped tests, or downloaded dependencies are
required. Ordinary `forge build` and `forge test` discover the same source and tests; the explicit
output/cache arguments keep generated files in the assignment's allowed scratch area.

Final local validation: `forge build --offline` with the output/cache arguments above succeeded
using Solidity 0.8.24. The full seeded offline test run reported **75 tests passed, 0 failed,
0 skipped across 8 suites**. Forge groups each campaign's invariant functions as one reported
test. All three new campaigns completed 256 runs / 32,768 calls with zero handler reverts or
discards; the three new stateless fuzz properties each completed 1,000 runs. Build lint warnings
were limited to the application's intentional timestamp comparisons. Logs and generated compiler
artifacts are in `test/scratch/` and are excluded from delivery.
