# Weft

Weft is a standalone CRDT rope library for [Blood](https://blood-lang.org/),
built for Tyxt. It provides concurrent text editing with replicated inserts,
deletes, owner-scoped undo/redo and transactions, stable anchors, immutable
snapshots, compact typing-run storage and optional Fugue/FugueMax ordering.

Weft is single-writer per `Doc` (no threads or file/mmap backing) and MIT
licensed. See [HANDOFF.md](HANDOFF.md) for implementation details, benchmark
profiles and the remaining protocol/platform work.

## Features

- **Replicated text editing** — concurrent inserts and deletes converge
  regardless of delivery order, duplicates or batching.
- **Gap-safe versions and deletes** — `VersionVector` tracks the contiguous
  applied prefix per actor; deletes carry their exact observed ID set so an
  out-of-order op never over-claims coverage.
- **Undo/redo and transactions** — owner-scoped, replicated visibility with
  total last-writer-wins ordering. Local transactions group edits and can
  commit or abort.
- **Anchors and snapshots** — `anchor_at` produces positions that resolve
  deterministically, including across hidden text and both biases. Snapshots
  remain immutable and can be explicitly released.
- **Efficient storage** — typing runs coalesce into physical run records while
  preserving per-edit IDs, anchors, undo and delete granularity. The visible
  rope is a persistent B-tree with a coalesced typing tail; local edits use
  incremental path copying.
- **Byte-exact text** — offsets are UTF-8 byte offsets. Intermediate edits may
  split multibyte characters; `text_bytes`/`text_range_bytes` stay exact and
  `text`/`text_range` return `""` when the selected bytes are not valid UTF-8.
- **Compaction** — mark-copy node GC, stale split-fragment cleanup, delete
  compaction and explicit acknowledged history GC.
- **Wire serialization** — versioned binary encoding for ops, op batches,
  actor tables and full document snapshots, with strict malformed-input
  rejection.
- **Optional Fugue/FugueMax ordering** — opt-in ordering modes alongside the
  default RGA-like parent-anchor tree.

## Quick start

```blood
let doc = Doc.new_from_text(1u32, "hello\nworld\n")

let _ = doc.insert_local(6u64, "brave ")
let _ = doc.delete_local(0u64, 1u64)
assert doc.text() == "ello\nbrave world\n"

// Replicate local operations to a peer.
let ops = doc.take_outbox()
let peer = Doc.new_from_text(2u32, "hello\nworld\n")
assert peer.apply_transaction(ops)
assert peer.text() == doc.text()

// Undo locally and replicate the undo record.
assert doc.undo()
let _ = peer.apply_transaction(doc.take_outbox())
assert doc.text() == peer.text()
```

## API at a glance

### Documents and local edits
- `Doc.new(actor)`, `Doc.from_text(actor, move text)`,
  `Doc.new_from_text(actor, text)`
- `append_local(text)`, `append_local_owned(move text)`
- `insert_local(offset, text)`, `insert_local_owned(offset, move text)`
- `delete_local(start, end)`, `undo()`, `redo()`
- `begin_transaction()`, `in_transaction()`, `commit_transaction()`,
  `abort_transaction()`
- `take_outbox()` — returns ops produced since the last drain.

### Reading and indexing
- `text()`, `text_bytes()`, `text_range(start, end)`,
  `text_range_bytes(start, end)`
- `byte_len()`, `line_count()`, `line_of_offset(offset)`,
  `offset_of_line(line)` — line endings are `\n`; lines are 0-based.
- `stats()`, `fragment_count()`, `run_count()`, `node_count()`,
  `delete_count()`, `fragment_exists(id)`, `version_vector()`

### Anchors and snapshots
- `anchor_at(offset, bias_right)`, `resolve(anchor)`,
  `resolve_many(anchors)`, `Anchor.root()`, `Anchor.at(frag, offset, bias)`
- `snapshot()`, `text_at(snapshot)`, `text_at_bytes(snapshot)`,
  `resolve_at(snapshot, anchor)`
- `snapshot_valid(snapshot)`, `release_snapshot(snapshot)`

A snapshot pins its frozen root until released. Reading a released/stale
snapshot safely returns `""`/`0` rather than aliasing newer content.

### Remote/sync
- `valid_op(op)`, `apply_insert(op)`, `apply_delete(op)`, `apply_undo(op)`
- `apply_remote(op)`, `apply_remote_ops(ops)`, `apply_transaction(ops)`

`apply_transaction` validates the whole batch before mutating anything;
duplicate op IDs are idempotent skips.

### Compaction and GC
- `compact_nodes()` — reclaim unreachable persistent B-tree nodes.
- `compact_fragments()` — release stale split-run text no longer referenced by
  live trees or snapshots.
- `compact(pins)` — drop safe local inactive deletes.
- `compact_with_ack(pins, acked)` — retire acknowledged inactive deletes.
- `compact_history(pins, acked)` — retire acknowledged local undo/redo
  transactions and visible undo-state entries.
- `compact_all(pins, acked)` — run all of the above and return a
  `CompactReport`.

Active text, live snapshots and hidden visibility state are always retained.

### Wire serialization
- Ops: `encode_op(op)` / `decode_op(bytes)`, `encode_ops(ops)` /
  `decode_ops(bytes)`
- Actor tables: `ActorTable`, `encode_actor_table` /
  `decode_actor_table`, plus `Doc.set_actor_name`, `Doc.actor_name`,
  `Doc.actor_table`
- Full document state: `encode_snapshot_state(doc)` /
  `decode_snapshot_state(bytes)`

The format is binary, versioned (`WIRE_VERSION = 1`) and provisional pending
agreement with Tyxt's protocol schema. Decoding rejects truncated, malformed,
out-of-range or trailing-byte input by returning `None`.

### Ordering modes
The default mode is `RgaV1`, preserving the original parent-anchor ordering.
Opt into Fugue with `Doc.new_with_order(actor, .FugueV1)` or
`Doc.from_text_with_order(actor, text, .FugueMaxV1)`. Local Fugue inserts use
`fugue_insert_local(offset, text)` and replicate as `Op.FugueInsert` carrying
left/right origins and side. Fugue mode uses full element-graph rebuilds and
does not coalesce typing runs; the default RGA mode is unaffected.

## Development

Weft pins Blood 0.0.30 through `flake.nix`. On Linux and macOS arm64,
Blood requires Clang 18+ or Apple Clang 17+.

```sh
nix develop -c blood check
nix develop -c blood test
nix develop -c blood test --release
nix develop -c blood test --seeds 0:100 -k seeded
nix develop -c blood test --release --asan
nix develop -c blood test --release --ubsan

nix develop -c blood build weft.main -o /tmp/weft-bench && /tmp/weft-bench
nix develop -c blood profile weft.main --release --alloc
```

On macOS arm64 with Blood 0.0.30, `blood check` passed and all 69 tests passed
in default, release, release ASan and release UBSan builds. All 4 seeded tests
also passed 100 seeds each.

Observed on Linux x86_64 (Blood 0.0.20, release build):

| Workload | Result |
|---|---:|
| Open 1M-line / 12 MB document | <1 ms |
| Type 10k chars sequentially | ~60–65 ns/key, 2 runs, 2 tail pieces, 0 buffer copies |
| Materialize 12 MB text | <1 ms |
| 2k random local edits | ~1.9–2.0 ms |
| 1k anchor resolutions | ~0.37 ms |
| Retained arena nodes after 2k edits | 6,301 |
| 64 KB owned paste | ~12–13 µs |
| 400-op remote batch | ~0.9 ms |
| 1k range/line/anchor queries | ~1.1 ms |
| 200 snapshots + node compaction | ~150–175 µs |
| Wire round-trip 1k ops / 300-edit snapshot | ~0.13–0.19 ms / ~6.4–6.7 ms |

## Layout

- `weft.blood` — core CRDT rope, visibility, snapshots and compaction.
- `weft_wire.blood` — binary op/actor-table/snapshot codec.
- `weft_fugue.blood` — optional Fugue/FugueMax ordering mode.
- `weft_tests.blood` — unit, convergence, seeded, invariant and budget tests.
- `bench.blood` — benchmark entry point and workload helpers.
- `README.md`, `HANDOFF.md`, `research/` — user docs, implementation status
  and historical design references.

## Limitations

- Single-writer per `Doc`; no mmap/file-backed lazy leaves, reload epochs or
  cross-thread shared-arena readers.
- Wire version 1 is provisional until aligned with Tyxt's protocol schema.
- Fugue modes rebuild the visible rope from the element graph and disable
  typing-run coalescing/tail buffering.
- GC beyond explicit acknowledged frontiers is caller-managed; released
  snapshots are invalid by design.
- Ordering is the default RGA-like tree unless an opt-in Fugue mode is chosen.
