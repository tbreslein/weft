# Weft

Weft is a standalone CRDT rope library for [Blood](https://blood-lang.org/),
made for Tyxt as its first consumer. MIT licensed. See `HANDOFF.md` for the
original spike notes and the full Tyxt integration list; see `research/` for
the cross-language implementation study and optimization roadmap.

## Layout

- `package.blood` — Blood package manifest (`weft`, with clock/stdout caps for
  the benchmark entry).
- `weft.blood` — library implementation and two inline reference tests.
- `weft_tests.blood` — unit, convergence, transaction, anchor, snapshot,
  compaction, UTF-8, seeded randomized, and tree-invariant/oracle tests.
- `bench.blood` — open 1M lines, sequential 10k typing, materialize, tail
  flush, 2k random edits, and 1k anchor-resolve benchmark.
- `research/` — Zed/Yjs/Loro/Automerge/Fugue/Diamond/rope/editor/systems/Blood
  research and the consolidated architecture/roadmap documents.
- `flake.nix` — pins Blood 0.0.20 and provides `nix develop -c blood ...`.

## Data model and performance architecture

- **IDs and clocks**: `ActorId` is `u32`, `Seq` and `Lamport` are `u64`.
  `FragmentId` and `EditId` are `{ actor: u32, seq: u64 }`; `TransactionId`
  uses the first edit of a local transaction. Each actor allocates increasing
  `seq` values across inserts, deletes, undo records, and aborted transaction
  undo records. Actor `0` is the initial source fragment.
- **Gap-safe versioning**: `VersionVector` is a sorted, in-place contiguous
  applied-prefix vector. `KnownSet` stores exact observed `(actor, seq)` ranges
  as sorted disjoint non-adjacent spans. Every op id is checked and inserted
  into `KnownSet`; `Doc.version` advances only when `KnownSet` gains a
  contiguous prefix. A delete carries both its creation version and its exact
  `observed: KnownSet`; coverage is `del.observed.has(frag.actor, frag.seq)`,
  so an out-of-order seq 2 neither advances the public version vector over a
  gap nor lets a delete cover an unseen fragment. Applying an op anytime
  remains supported.
- **Insertion tree**: every fragment is immutable inserted `str` with a
  `FragmentId`, `EditId`, parent `Anchor`, and `Lamport`. Children are indexed
  per parent and sorted by parent offset then `(lamport desc, actor desc, seq
  desc)`; one-child parent lists store their first child inline without a heap
  `Vec`. Rebuilds and scans are iterative (no recursion depth limit).
- **Anchors**: `Anchor { frag: Option<FragmentId>, offset: u32, bias_right:
  bool }`. `bias_right` resolves after children inserted at that fragment
  offset; `bias_left` before them. Anchors in hidden/deleted ranges collapse
  to the visible boundary; anchors on a missing/unconnected parent resolve to
  `0` until the ancestor arrives. `Doc.anchor_at(offset, bias)` returns an
  anchor that resolves back to `offset` for both biases, including across the
  pending typing tail.
- **Delete ops**: concrete `{ frag, start, end }` spans captured from visible
  text at creation plus `VersionVector` and `KnownSet`. A delete tombstones a
  fragment range only when active (even undo count) and observed. Concurrent
  inserts inside the deleted range survive; a delete arriving before its
  target works when the target arrives.
- **Undo/redo**: owner-scoped replicated visibility. Local undo/redo stacks
  group `EditId`s into transactions (single-edit transactions avoid allocating
  an edits vector); an undo record carries absolute per-edit counts ordered by
  total last-writer-wins `(lamport, actor, op.seq)`. Only edits owned by
  `op.actor` are accepted; invalid/rejected ops are never marked seen.
- **Transactions**: `begin_transaction`, local `insert_local`/`delete_local`,
  then `commit_transaction` groups all edits into one undo/redo entry;
  `abort_transaction` emits a replicated hiding undo record. `apply_transaction`
  validates the whole remote batch before mutating anything; duplicate ids are
  idempotent and skipped. `apply_remote_ops`/`apply_transaction` apply all
  accepted ops and rebuild at most once for the batch.
- **Visible rope B-tree**: persistent append-only arena of copy-on-write
  B-tree nodes (`LEAF_MAX=64`, `INT_MAX=32`, `LEAF_BYTES=64 KiB`,
  `PIECE_CHUNK=8 KiB`; 16-byte `Piece`). Nodes cache visible bytes and newline
  counts and carry a height. Local non-append inserts/deletes use persistent
  `split`/`concat`/`splice` path copying (with root collapse), while sequential
  `append_local` buffers pieces in a **typing tail** instead of path-copying
  the tree per keystroke. Tail is flushed into the tree on snapshot, middle
  insert/delete, or rebuild; all read APIs include pending tail text.
- **Anchor resolution index**: `resolve`/`resolve_many` lazily build a
  placement cache (`frame start`, `subtree visible bytes`, per-fragment cached
  hidden intervals) from the insertion tree/visibility state, giving exact
  anchor results via cached spans and child subtree lengths instead of
  walking/allocating frames for every preceding fragment. Local mutations
  invalidate the cache; a fast path resolves a childless last fragment in O(1)
  while typing. `resolve_exact` remains the tree-walk oracle in tests.
- **Rope queries**: `text_range*`, `delete_local` target collection,
  `line_of_offset`, `offset_of_line`, and `anchor_at` descend cached node
  totals instead of flattening all pieces. Full materialization preallocates
  exact capacity and uses `Bytes.into_str`/`into_vec` (no result copy).
  `count_lines` uses `std.bytes.count_byte` for chunks and a scalar fast path
  for short pieces; newline semantics remain `\n`-only.
- **Text/byte semantics**: public offsets are UTF-8 byte offsets. Internal
  slicing uses raw byte ranges (`push_str_range`), so intermediate edits can
  produce invalid UTF-8 without losing bytes; use `text_bytes`/
  `text_range_bytes` for byte-exact reads. `text`/`text_range` return `""` if
  the selected visible bytes are not valid UTF-8.
- **Snapshots**: `Doc.snapshot(mut d)` flushes pending tail, then returns an
  immutable `{root, bytes, lines, version}` root index into the append-only
  node arena plus the contiguous version marker. Old nodes/fragments are never
  mutated or removed, so `text_at`, `text_at_bytes`, and `resolve_at` remain
  valid across later edits. `resolve_at` works on the snapshot's visible
  pieces; an anchor on a fragment with no visible piece at that snapshot
  resolves to `0` (partial hidden gaps resolve to their visible boundary).
- **Compaction**: `compact(pins)` drops inactive (undone) delete ops that are
  owned by the local actor and not protected by live undo/redo stacks or
  caller pins, rebuilds the target index in place, and invalidates placement
  state. Remote-owned inactive deletes are retained because the owning actor
  may still redo them; active deletes and fragments are retained.

## API summary

`Doc.new(actor)`, `Doc.from_text(actor, move text)` (consuming),
`Doc.new_from_text(actor, text)` (borrowing wrapper).

Queries: `text`, `text_at`, `text_bytes`, `text_at_bytes`, `text_range`,
`text_range_bytes`, `byte_len`, `line_count`, `line_of_offset`,
`offset_of_line`, `snapshot`, `version_vector`, `stats` (includes
`tail_pieces`), `fragment_count`, `node_count`, `delete_count`,
`fragment_exists`.

Anchors: `anchor_at(offset, bias_right)`, `resolve(anchor)` (takes a mutable
`Doc` receiver to build/populate the placement cache), `resolve_many(anchors)`,
`resolve_at(snapshot, anchor)`, `Anchor.root()`, `Anchor.at(...)`.

Local edits: `append_local(text)`, `insert_local(offset, text)`,
`delete_local(start, end)`, `begin_transaction`, `in_transaction`,
`commit_transaction`, `abort_transaction`, `undo`, `redo`, `take_outbox`.

Remote/sync: `valid_op(op)`, `apply_insert`, `apply_delete`, `apply_undo`,
`apply_remote`, `apply_remote_ops`, `apply_transaction`.

Maintenance: `compact(pins)`.

Types: `FragmentId`, `EditId`, `TransactionId`, `Anchor`, `VersionVector`,
`KnownSet`, `InsertOp`, `DeleteOp`, `DeleteTarget`, `UndoOp`, `UndoChange`,
`Op`, `Transaction`, `Snapshot`, `Stats`.

## Verification and benchmark

```
nix develop -c blood check
nix develop -c blood test          # 39 test declarations; seeded tests sweep 8 seeds by default
nix develop -c blood test --release
nix develop -c blood test --seeds 0:20 -k seeded
nix develop -c blood build weft.main -o /tmp/weft-bench && /tmp/weft-bench
```

Observed on Linux x86_64 (Blood 0.0.20 release build, representative run):

```
open_1m_lines_ms=0 withinBudget=true
type_10000_chars_total_us=1413..1606 per_keystroke_ns=141..160
materialize_12mb_ms=0
fragments=10001 nodes=192
flush_tail_ms=0
random_edits_2000_us=3793..4075
anchor_resolve_1000_us=5328..5694
checks_ok=true
```

Compared with the original spike baseline (`~250 ns`/key, `10,001`
fragments/`41,496` nodes, `~125K` allocations and `82K` buffer copies for the
typing benchmark): typing now buffers into the tail, initial tree node count
drops to `192`, allocations for the typing-only path drop to ~1K, and 2k
random local edits plus 1k anchor resolutions complete in a few milliseconds.
Random local edit final arena node count after the benchmark is ~63k because
persistent path copies are intentionally retained for snapshots.

## Known limits / next steps

- Typing-run coalescing at fragment level is not implemented: each typed
  character is still a `Fragment` record (10k fragments in the benchmark),
  although visible pieces stay in the tail and do not path-copy the rope tree.
  Run storage with stable per-edit bounds remains a P1 refactor.
- Remote ops, undo/redo, abort, and remote delete/insert batches still rebuild
  the visible rope from fragments in O(F + P) once per batch; only local
  append/insert/delete are incremental. Undo/redo of a local tail could gain an
  incremental visibility path later.
- The placement cache is built lazily after invalidation, O(F) on the first
  `resolve` after an edit; it is not incrementally maintained. A per-edit
  resolve workload on very large fragment counts should track this.
- The node arena never reclaims unreachable path-copied nodes; compaction drops
  only safe local inactive deletes. Acked tombstone/fragment GC, arena
  mark-copy GC, and explicit snapshot pins/epochs are not implemented yet.
- No wire/snapshot serialization yet; the wire schema should be agreed with
  Tyxt `PROTOCOL.org`/`ROPE.org`.
- No mmap-backed file leaves or lazy loading (`from_text` owns the initial
  text fragment); cross-buffer transaction grouping is host-level.
- The tail is a flat piece list; queries touching arbitrary tail offsets scan
  tail pieces linearly (end-of-document cursor paths are O(1)).
- Ordering remains the parent-anchor + Lamport RGA-like order; Fugue/FugueMax
  non-interleaving would be a protocol-versioned change.
- Single-threaded replica handle; correctness coverage is deterministic plus
  seeded randomized/oracle tests, with no integrated fuzz/property harness or
  external Loro/yrs/Zed oracle runs.
