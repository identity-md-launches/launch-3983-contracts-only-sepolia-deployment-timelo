# Vendored dependencies

Plain files, no git submodules, so the project builds with no network.

| Directory | Upstream | Version | What is kept |
| --- | --- | --- | --- |
| `forge-std/` | github.com/foundry-rs/forge-std | v1.18.0 | `src/`, licences, `package.json` (tests only, never deployed) |
| `openzeppelin-contracts/` | npm `@openzeppelin/contracts` | 5.6.1 | only the five files the contract imports: `utils/cryptography/MerkleProof.sol`, `utils/cryptography/Hashes.sol`, `utils/ReentrancyGuard.sol`, `utils/StorageSlot.sol`, `utils/structs/BitMaps.sol`, plus `LICENSE` and `package.json` |

The OpenZeppelin files are byte-for-byte those of the npm tarball `contracts-5.6.1.tgz`
(integrity `sha512-Ly6SlsVJ3mj+b18W3R8gNufB7dTICT105fJhodGAGgyC2oqnBAhqSiNDJ8V8DLY05cCz81GLI0CU5vNYA1EC/w==`).
Nothing in either directory was edited.
