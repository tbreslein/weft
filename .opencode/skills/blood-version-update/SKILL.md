---
name: weft blood version update
description: Update weft's pinned Blood toolchain — bump flake pins, run the full test/sanitizer/seeded matrix, fix ownership breakages, refresh handoff pin facts, and report std-lib opportunities. Use for Blood version bumps in this repo or when /update-blood delegates to it.
---

# weft Blood version update

Inputs: TARGET is the Blood version to move to (if absent, read the latest release tag from https://api.github.com/repos/anomalyco/blood/releases/latest and strip the leading `v`). If /update-blood delegated to you, it supplies TARGET, the extracted Blood source path (with `releases/` notes), the old-skill path, and the updated skill path. Otherwise load the `blood` skill at `~/gearflake/dotfiles/opencode/skills/blood/SKILL.md` and fetch the vTARGET release archive for its release notes. When present, the cache directory `~/Projects/.blood-versions/vTARGET/` holds `source/` release notes, `old-skill/`, `signatures.txt` and `api-diff.txt` for analysis.

Before changing anything, compare the old skill (or the previously pinned version's docs) with the updated skill and read the release notes. Work only in this repository. Check `git status` first and never commit pre-existing unrelated changes.

Read `AGENTS.md`, `README.md`, and `HANDOFF.md` (living state/invariants/benchmarks; `research/` files are explicitly historical — leave their old baseline references alone). `AGENTS.md` and `README.md` currently record the pin as 0.0.20: update factual pin statements during the bump.

If the orchestrator supplied cached hashes (`$HOME/Projects/.blood-versions/vTARGET/pins.env`), run `~/gearflake/scripts/bump-blood-flake.sh <TARGET> .` from this repo root instead of editing `flake.nix` by hand. Otherwise bump the Blood pin in `flake.nix` directly:
- set `version = "TARGET"`
- refresh `sourceHash` with `nix store prefetch-file --unpack --json https://github.com/anomalyco/blood/archive/refs/tags/vTARGET.tar.gz`
- refresh each release asset hash (`macos-arm64`, `linux-x86_64`, `linux-arm64`) with `nix store prefetch-file --json <url>`
- keep SRI `sha256-...` format; leave unrelated dependencies unchanged
- update `flake.lock` only if an input changed

## Verify and fix

Root package, no lockfile. Run the documented matrix:

```sh
nix develop -c env BLOOD_TOOLCHAIN=local blood check
nix develop -c env BLOOD_TOOLCHAIN=local blood test
nix develop -c env BLOOD_TOOLCHAIN=local blood test --release
nix develop -c env BLOOD_TOOLCHAIN=local blood test --seeds 0:100 -k seeded
nix develop -c env BLOOD_TOOLCHAIN=local blood test --release --asan
nix develop -c env BLOOD_TOOLCHAIN=local blood test --release --ubsan
```

Sanitizers were verified on Linux x86_64; on platforms where a variant is unsupported, skip it and note that rather than forcing it. The default test count is 69 (4 seeded tests, 8 seeds by default). If a change touches ownership, cloning, or perf-sensitive paths, also build/run the benchmark entry: `nix develop -c env BLOOD_TOOLCHAIN=local blood build weft.main -o /tmp/weft-bench`.

Breakages here are usually ownership/borrow-rule or std API changes in `weft.blood`, `weft_wire.blood`, `weft_fugue.blood`, and tests; fix minimally and preserve wire format and invariants. Refresh factual pin/verification lines in `README.md`, `AGENTS.md`, and `HANDOFF.md` (state, test counts, platform notes); do not rewrite historical benchmark numbers as new measurements unless rerun.

Commit the bump and breakage fixes only, staging explicit paths (never `git add -A` over unrelated dirty files). Use a clear message naming the Blood version.

Push only when the commit contains nothing beyond the version bump, repo-required bump bookkeeping, and breakage fixes. Use plain `git push` (git rejects non-fast-forward pushes by default; there is no `--ff-only` push option). If you changed scope, applied refactors, or left required repo bump work undone, do not push; report exactly what remains.

Read-only analysis (do not apply): compare the previously pinned Blood version with TARGET using the release notes and old-vs-new skill diff, then inspect this repo for concrete useful standard-library or language changes — a new std function replacing hand-written code, a new feature simplifying code or removing a workaround, or changed/removed API behavior the project uses. Cite file paths and line numbers, explain the change and benefit, and state explicitly when there are none.

Specific focus: `std.Option.cloned` around map `get_view`, `Vec.sort_by`/`sort_by_key` replacing hand-rolled sorts, text/math helpers, and seeded test helpers (`std.rand` opportunities must preserve deterministic seeds/vectors — flag rather than change blindly).

Report back: check/test commands and results, breakage fixes made, commit hash and push status (or why not pushed and what remains), and the read-only std-lib/language findings.
