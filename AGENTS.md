# Weft

Weft is the standalone Blood CRDT rope library for Tyxt (formerly the
`tyxt-rope` working name). MIT licensed.

Read `HANDOFF.md` first for the current implementation state, invariants,
benchmarks, and remaining work. `README.md` documents the current public API,
architecture, and known limits. `research/` keeps two historical design
references (marked historical; line numbers/baselines may be stale).

The Blood package is at the repo root (`package.blood`, `weft.blood`,
`weft_tests.blood`, `bench.blood`). The flake pins Blood 0.0.28 for Linux and
macOS hosts.

Common commands:

```sh
nix develop -c blood check
nix develop -c blood test
nix develop -c blood test --release
nix develop -c blood build weft.main -o /tmp/weft-bench && /tmp/weft-bench
```
