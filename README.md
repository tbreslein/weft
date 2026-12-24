# Weft

Weft is a standalone CRDT rope library for [Blood](https://blood-lang.org/),
made for Tyxt as its first consumer. MIT licensed. See `HANDOFF.md` for the
current implementation state, benchmark/profile numbers and remaining work;
`research/` keeps historical design references (line numbers/baselines may be
stale).

## Layout

- `package.blood` — Blood package manifest (`weft`, with clock/stdout caps for
  the benchmark entry).
- `weft.blood` — core library implementation and two inline reference tests.
- `weft_wire.blood` — versioned binary encoding/decoding for ops, op lists,
  actor tables and full snapshot state.
- `weft_fugue.blood` — optional protocol-versioned Fugue/FugueMax ordering
  mode (element graph, origins/sides, pending-origin handling).
- `weft_tests.blood` — unit, convergence, transaction, undo/redo, coalescing,
  Fugue/FugueMax, wire/snapshot, underflow/GC, anchor, snapshot, compaction,
  UTF-8, seeded randomized, layout/allocation budget and invariant tests.
- `bench.blood` — open 1M lines, sequential 10k typing, materialize, tail
  flush, 2k random edits, 1k anchor resolves, owned paste, remote batch,
  undo/redo, range/line queries, snapshot/compaction, interleaved edit+resolve
  and wire/snapshot workloads.
- `flake.nix` — pins Blood 0.0.20 and provides `nix develop -c blood ...`.

## Data model and performance architecture

- **IDs and clocks**: `ActorId` is `u32`, `Seq` and `Lamport` are `u64`.
  `FragmentId` and `EditId` are `{ actor: u32, seq: u64 }`; `TransactionId`
  uses the first edit of a local transaction. Each actor allocates increasing
  `seq` values across inserts, deletes, undo records, and aborted transaction
  undo records. Actor `0` is reserved for the initial source fragment.
- **Gap-safe versioning**: `VersionVector` is a sorted, in-place contiguous
  applied-prefix vector. `KnownSet` stores exact observed `(actor, seq)` ranges
  as sorted disjoint non-adjacent spans. Every op id is checked and inserted
  into `KnownSet`; `Doc.version` advances only when `KnownSet` gains a
  contiguous prefix. A delete carries both its creation version and its exact
  `observed: KnownSet`; coverage is `del.observed.has(frag.actor, frag.seq)`,
  so an out-of-order seq 2 neither advances the public version vector over a
  gap nor lets a delete cover an unseen fragment. Applying an op anytime
  remains supported.
- **Insertion tree**: every logical insertion fragment has immutable
  `FragmentId`, `EditId`, parent `Anchor`, and `Lamport`; ordering is the
  deterministic parent-offset + `(lamport desc, actor desc, seq desc)` tree.
  Children are indexed per parent with the first child inline
  (`Children { first, rest }`). All fragment-tree traversal is iterative.
- **Typing-run storage/coalescing**: a physical `Fragment` record may store a
  linear run of consecutive same-actor logical fragments (`seq_start`,
  `seq_len`, `edit_ends` cumulative per-edit byte bounds, contiguous
  `lamport_start + i`, run text in an append-only `Bytes` buffer). Public
  `FragmentId`/`EditId`/Anchors/delete targets and per-edit undo/delete
  granularity are never merged. A run is extended only for a contiguous
  sequential chain with no attached children; attaching a child to an interior
  logical fragment splits the run into prefix/singleton/suffix physical records
  and reconstructs the exact insertion chain. Only the last logical fragment
  of a run may own children. Old snapshots keep their piece ranges and text
  prefixes stable; stale split records remain only for snapshot reads.
- **Optional Fugue/FugueMax ordering**: the default remains the RGA-like
  parent-anchor tree (`OrderingMode.RgaV1`). `Doc.new_with_order` /
  `Doc.from_text_with_order` opt into `FugueV1` or `FugueMaxV1`; local
  `fugue_insert_local` and replicated `FugueInsertOp` carry left/right origins
  (`Start`/`End`/`Element { frag, byte }`) and `FugueSide`, and replicate as
  `Op.FugueInsert`. Internally a fragment's bytes are element nodes in a
  two-sided origin tree (left children, node, right children; left siblings
  sorted by element ID, right siblings by ID for Fugue or reverse right-origin
  order then ID for FugueMax). Origins may arrive out of order and wait in
  `fugue_pending` until both origins are active; duplicates are idempotent.
  Fugue documents use full element-graph rebuilds and disable typing-run
  coalescing/tail buffering; the default RGA paths and benchmarks are
  unchanged.
- **Delete ops and visibility cache**: concrete `{ frag, start, end }` spans
  clamped to logical fragment length plus `VersionVector`/`KnownSet`. Each
  active physical fragment caches merged hidden byte intervals (undo-hidden
  logical ranges plus active observed delete targets); new deletes merge
  incrementally, and undo/visibility changes mark affected fragments dirty and
  recompute from raw refs. `hidden_cache_ok` tests compare cached intervals to
  a fresh recomputation. Pending delete targets are keyed by logical
  `FragmentId` until the target arrives.
- **Undo/redo**: owner-scoped replicated visibility. Local undo/redo stacks
  group `EditId`s into transactions (single-edit transactions avoid an edits
  vector); an undo record carries absolute per-edit counts ordered by total
  last-writer-wins `(lamport, actor, op.seq)`. Only edits owned by `op.actor`
  are accepted; invalid/rejected ops are never marked seen. Undo/redo/abort
  visibility flips update only affected fragment subtrees and cache state.
- **Transactions and incremental remote apply**: `apply_transaction`
  validates the whole batch before mutating anything; duplicate ids are
  idempotent skips. Remote inserts, deletes, undo records, local undo/redo and
  abort apply incrementally: the flush tail is materialized, old affected
  fragment subtree spans are captured, state/visibility is changed, and only
  those subtree spans are re-emitted and spliced into the persistent rope.
  Structural run splits and ambiguous hidden sibling spans fall back to a
  full rebuild. Snapshot immutability is preserved because the rope arena is
  append-only and old snapshot roots keep their own node indices.
- **Visible rope B-tree and tail**: persistent append-only arena of
  copy-on-write B-tree nodes (`LEAF_MAX=64`, `INT_MAX=32`, `LEAF_BYTES=64 KiB`,
  `PIECE_CHUNK=8 KiB`; 16-byte `Piece`). Nodes cache visible bytes/newline
  counts and height. Local non-append inserts use a direct single-descent
  persistent insert (`insert_pieces_direct`) for small pure insertions, and
  local deletes use `delete_range_tree` to copy only boundary paths and skip
  fully covered subtrees; large/replacement splices fall back to persistent
  `split`/`concat`/`splice`. Delete-path internal nodes rebalance underfull
  children via `kids_rebalance_underflow`/`join_level` (leaf/child merge or
  redistribution; `LEAF_MIN_ITEMS=16`, `LEAF_MIN_BYTES=16 KiB`,
  `INT_MIN=16`). Sequential `append_local` appends to a **typing tail** with coalesced pieces
  and binary-searchable cumulative byte/line prefix arrays (`tail_end`,
  `tail_line_end`). Tail is flushed by `snapshot`, middle edits/deletes,
  remote/undo updates or rebuild; all read APIs include pending tail text.
  `Doc.append_local_owned`/`insert_local_owned` consume their input string and
  avoid an extra input copy compared with the borrowing variants.
- **Anchor resolution index**: per-fragment cached visible subtree lengths
  (`frag_sub`, with dirty propagation to ancestors) and lazily cached sorted
  child-offset/subtree-prefix tables (`frag_child_prefix`, invalidated along
  the ancestor path) replace full-document placement rebuilds. The child
  prefix table makes sibling subtree sums and at-offset children binary
  searches instead of O(fanout) scans. `resolve`/`resolve_many` find an
  anchor's frame by walking the active parent chain, then use the cached hidden
  intervals and child prefix offsets; walking a long typing run does not
  rebuild O(F) arrays and run logical bounds are binary-searched. Anchors at
  interior logical fragments of a run collapse/expand with the same bias and
  child-boundary semantics as split fragments. `resolve_exact` remains the
  iterative tree-walk oracle in seeded tests.
- **Queries**: `text_range*`, line/offset queries, `anchor_at`, `line_of_offset`
  and `offset_of_line` descend cached B-tree totals; tail queries binary-search
  the tail prefix arrays. `count_lines` counts `\n` only using a scalar short
  path and `std.bytes.count_byte` for chunks.
- **Text/byte semantics**: public offsets are UTF-8 byte offsets. Raw byte
  ranges are copied via `[u8]` spans, so intermediate edits can create invalid
  UTF-8 without losing bytes; `text_bytes`/`text_range_bytes` are exact and
  `text`/`text_range` return `""` when selected bytes are not valid UTF-8.
- **Snapshots and node GC**: snapshots use logical root slots with a generation
  epoch and live flag. `Doc.snapshot` pins the frozen root in a slot;
  `text_at*`/`resolve_at` resolve through the slot, so node-arena compaction
  can update the live root without changing caller snapshot values.
  `Doc.release_snapshot` releases a slot; a stale/released snapshot is safely
  detected by epoch and returns `""`/`0` (never aliases reused storage).
  `Doc.compact_nodes` performs iterative mark-copy GC from the current root
  and all live snapshot roots, remapping live roots and dropping unreachable
  path-copied nodes.
- **Wire/serialization**: `weft_wire.blood` implements a provisional
  versioned binary codec (`WIRE_VERSION=1`, magic headers): `encode_op`/
  `decode_op`, `encode_ops`/`decode_ops`, `encode_actor_table`/
  `decode_actor_table`, and `encode_snapshot_state`/`decode_snapshot_state`.
  Variable-length integers, length-checked byte/string fields (UTF-8 validated
  on decode), bounded counts derived from remaining bytes, range/order checks,
  and trailing-byte rejection make malformed/truncated inputs return `None`
  cleanly. Ops cover Insert/Delete/Undo/FugueInsert; actor tables map unique
  actor ids to unique non-empty names (`Doc.set_actor_name`/`actor_name`/
  `actor_table`); snapshot state serializes scalar/version/known/actor-table,
  active runs with edit bounds and optional Fugue metadata, deletes, undo
  state, undo/redo transaction stacks and ordering mode (outbox/in-flight sync
  tail is caller-managed). The schema is versioned and explicitly provisional
  pending Tyxt `PROTOCOL.org`/`ROPE.org` agreement.
- **Compaction/GC**: `compact(pins)` drops inactive (undone) delete ops owned
  by the local actor and not protected by live undo/redo stacks or pins; it
  rebuilds the physical target index and keeps visibility unchanged.
  Remote-owned inactive deletes are retained by default because the remote
  owner may still redo. `compact_with_ack(pins, acked)` accepts an explicit
  acknowledged retired-history frontier: inactive deletes at or below the
  frontier may be dropped when not pinned, under the caller's contract that no
  future UndoOp will reference those delete edits. `compact_fragments()`
  reclaims stale split-run text records not referenced by the active tree,
  pending tail, active run ranges or live snapshots (leaving stable index
  stubs). `compact_history(pins, acked)` retires acknowledged local undo/redo
  transactions and visible even-count undo-state entries while retaining
  hidden odd-count visibility state and pins. `compact_all(pins, acked)`
  runs delete/history/fragment/arena compaction and returns a
  `CompactReport`; active deletes, active fragments, pending targets and live
  snapshot text are retained.

## API summary

`Doc.new(actor)`, `Doc.from_text(actor, move text)` (consuming),
`Doc.new_from_text(actor, text)` (borrowing wrapper).

Queries: `text`, `text_at`, `text_bytes`, `text_at_bytes`, `text_range`,
`text_range_bytes`, `byte_len`, `line_count`, `line_of_offset`,
`offset_of_line`, `snapshot`, `snapshot_valid`, `version_vector`, `stats`
(includes `runs`, `tail_pieces`, `hidden_intervals`), `fragment_count`,
`run_count`, `node_count`, `delete_count`, `fragment_exists`.

Anchors: `anchor_at(offset, bias_right)`, `resolve(anchor)` (takes a mutable
`Doc` receiver), `resolve_many(anchors)`, `resolve_at(snapshot, anchor)`,
`Anchor.root()`, `Anchor.at(...)`.

Local edits: `append_local(text)`, `append_local_owned(move text)`,
`insert_local(offset, text)`, `insert_local_owned(offset, move text)`,
`delete_local(start, end)`, `begin_transaction`, `in_transaction`,
`commit_transaction`, `abort_transaction`, `undo`, `redo`, `take_outbox`.

Remote/sync: `valid_op(op)`, `apply_insert`, `apply_delete`, `apply_undo`,
`apply_remote`, `apply_remote_ops`, `apply_transaction`.

Maintenance/GC: `release_snapshot(snap)`, `compact_nodes()`,
`compact_fragments()`, `compact_history(pins, acked)`, `compact_all(pins, acked)`,
`compact(pins)`, `compact_with_ack(pins, acked)`.

Wire/ordering: `encode_op`, `decode_op`, `encode_ops`, `decode_ops`,
`ActorTable` (`new`, `len`, `set`, `name`, `entries`), `encode_actor_table`,
`decode_actor_table`, `encode_snapshot_state`, `decode_snapshot_state`,
`Doc.set_actor_name`, `Doc.actor_name`, `Doc.actor_table`; ordering
`OrderingMode` (`RgaV1`, `FugueV1`, `FugueMaxV1`), `FugueOrigin`, `FugueSide`,
`FugueElementId`, `FugueMeta`, `FugueInsertOp`, `Doc.new_with_order`,
`Doc.from_text_with_order`, `Doc.order_mode`, `Doc.fugue_insert_local`, and
`Op.FugueInsert`.

Types: `FragmentId`, `EditId`, `TransactionId`, `Anchor`, `VersionVector`,
`KnownSet`, `InsertOp`, `DeleteOp`, `DeleteTarget`, `UndoOp`, `UndoChange`,
`Op`, `Transaction`, `Snapshot`, `Stats`, `CompactReport`, `FugueInsertOp`,
`FugueOrigin`, `FugueSide`, `FugueElementId`, `FugueMeta`, `OrderingMode`.

## Verification and benchmark

```
nix develop -c blood check
nix develop -c blood test          # 69 test declarations; seeded tests sweep 8 seeds by default
nix develop -c blood test --release
nix develop -c blood test --seeds 0:100 -k seeded
nix develop -c blood test --release --asan
nix develop -c blood test --release --ubsan
nix develop -c blood build weft.main -o /tmp/weft-bench && /tmp/weft-bench
nix develop -c blood profile weft.main --release --alloc
```

Observed on Linux x86_64 (Blood 0.0.20, release build, representative runs):

```
open_1m_lines_ms=0 withinBudget=true
type_10000_chars_total_us=598..659 per_keystroke_ns=59..65
typing_runs=2 typing_tail_pieces=2 typing_allocs=10057 typing_buffer_copies=0
materialize_12mb_ms=0
fragments=10001 nodes=192
flush_tail_ms=0
random_edits_2000_us=1913..2020
anchor_resolve_1000_us=365..389
final_nodes=6301 final_fragments=10997 final_runs=998
paste_owned_64kb_us=12..13
remote_batch_400_us=877..902
undo_redo_500_us=281..355
queries_1000_us=1070..1092
snapshot_compact_200_us=148..175
interleaved_edit_resolve_200_us=296..365
wire_ops_1000_us=130..186 wire_ops_bytes=19372
wire_snapshot_300_us=6371..6653 wire_snapshot_bytes=10500
checks_ok=true
```

Profile (`blood profile weft.main --release --alloc`, expanded benchmark
including wire/snapshot workloads): `~90K allocs`, `~91 MiB cumulative`,
`~14K buffer copies`, wall ~16 ms. Compared with the pre-change baseline
(`~147-160 ns`/key, `10,001` logical fragments, `192` B-tree nodes after
typing; pre-change profile on the original benchmark: `~147K allocs`,
`~642 MiB` cumulative, `~49K` buffer copies; original spike baseline was
`~250 ns`/key and `41,496` nodes), typing now coalesces into two physical
runs/two tail pieces with `10,057` typing-loop allocs and zero buffer copies,
and keeps 192 B-tree nodes. Random local edits run ~2 ms with only ~6.3K
retained arena nodes (intentionally retained until `compact_nodes`), and
anchor resolution runs ~0.37 ms with the child-prefix cache. Fugue and wire
live under the same test/benchmark umbrella without affecting the default RGA
paths. Sanitizer runs (`--asan`, `--ubsan`) and 100 seeded cases per seeded
test pass on Linux x86_64; macOS/arm64 hosts are not verified here.

## Known limits / next steps

- **Ordering modes**: default `RgaV1` keeps the existing parent-anchor
  Lamport/actor/seq tree. Opt-in `FugueV1`/`FugueMaxV1` uses an element graph
  rebuilt on edits (no typing-run coalescing, tail buffering or incremental
  B-tree splice path yet) and remains a separate protocol-versioned mode;
  mixing RGA `InsertOp` and `FugueInsertOp` in one document is rejected.
- **Wire schema**: the versioned binary codec is provisional version 1. It is
  validated/fuzz-tested against malformed inputs and round-trips ops/state,
  but must still be aligned with Tyxt `PROTOCOL.org`/`ROPE.org` before freezing
  as a cross-implementation format. Snapshot state excludes the outbox/in-flight
  sync tail (caller-managed) and does not embed live snapshot-slot handles.
- **Compaction/GC**: `compact_nodes` reclaims unreachable B-tree nodes and
  remaps live snapshot root slots; `compact_fragments` releases stale split-run
  text; `compact_history`/`compact_with_ack` require the caller's explicit
  acknowledged retired-history frontier and retain active fragments, hidden
  visibility state, pending targets and snapshot text. Automatic fragment/
  active-history GC, shallow-cut rejection semantics and long-lived durable
  checkpoints are not implemented; released snapshots are invalid by design.
- **Placement/B-tree**: anchor resolution walks the active parent chain with
  cached subtree totals and binary-searched child prefixes; the ancestor path
  itself is linear in depth rather than an order-label/segment index. Deletes
  rebalance underfull subtrees, but layout constants remain 64/32/64 KiB/8 KiB
  and direct pure insertion is limited to `<= PIECE_CHUNK`; large pastes use
  split/concat.
- **Platform/environment**: no mmap/file-backed lazy leaves, reload epochs or
  cross-thread shared-arena readers (kept out of scope as platform/ownership
  specific); macOS/arm64 hosts and external Loro/yrs/Zed differential oracles
  are not verified here. `blood profile --lines` is unavailable without `perf`
  on this host.
