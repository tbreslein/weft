# Weft

Weft is a standalone CRDT rope library for [Blood](https://blood-lang.org/),
made for Tyxt as its first consumer. MIT licensed. See `HANDOFF.md` for the
current implementation state, benchmark/profile numbers and remaining work;
`research/` keeps historical design references (line numbers/baselines may be
stale).

## Layout

- `package.blood` — Blood package manifest (`weft`, with clock/stdout caps for
  the benchmark entry).
- `weft.blood` — library implementation and two inline reference tests.
- `weft_tests.blood` — unit, convergence, transaction, undo/redo, coalescing,
  anchor, snapshot/GC, compaction, UTF-8, seeded randomized, layout/allocation
  budget and tree/hidden-cache invariant tests.
- `bench.blood` — open 1M lines, sequential 10k typing, materialize, tail
  flush, 2k random edits, 1k anchor resolves, plus owned paste, remote batch,
  undo/redo, range/line queries, snapshot/compaction and interleaved
  edit+resolve workloads.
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
  `split`/`concat`/`splice`. Sequential `append_local` appends to a **typing tail** with coalesced pieces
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
- **Compaction**: `compact(pins)` drops inactive (undone) delete ops owned by
  the local actor and not protected by live undo/redo stacks or pins; it
  rebuilds the physical target index and keeps visibility unchanged.
  Remote-owned inactive deletes are retained by default because the remote
  owner may still redo. `compact_with_ack(pins, acked)` accepts an explicit
  acknowledged retired-history frontier: inactive deletes at or below the
  frontier may be dropped when not pinned, under the caller's contract that no
  future UndoOp will reference those delete edits. Active deletes, fragments,
  snapshots and pending targets are retained.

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

Maintenance: `release_snapshot(snap)`, `compact_nodes()`, `compact(pins)`,
`compact_with_ack(pins, acked)`.

Types: `FragmentId`, `EditId`, `TransactionId`, `Anchor`, `VersionVector`,
`KnownSet`, `InsertOp`, `DeleteOp`, `DeleteTarget`, `UndoOp`, `UndoChange`,
`Op`, `Transaction`, `Snapshot`, `Stats`.

## Verification and benchmark

```
nix develop -c blood check
nix develop -c blood test          # 57 test declarations; seeded tests sweep 8 seeds by default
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
type_10000_chars_total_us=540..688 per_keystroke_ns=54..68
typing_runs=2 typing_tail_pieces=2 typing_allocs=10057 typing_buffer_copies=0
materialize_12mb_ms=0
fragments=10001 nodes=192
flush_tail_ms=0
random_edits_2000_us=1410..1618
anchor_resolve_1000_us=369..514
final_nodes=6301 final_fragments=10997 final_runs=998
paste_owned_64kb_us=11..14
remote_batch_400_us=863..1185
undo_redo_500_us=285..323
queries_1000_us=1070..1141
snapshot_compact_200_us=141..158
interleaved_edit_resolve_200_us=278..323
checks_ok=true
```

Profile (`blood profile weft.main --release --alloc`, expanded benchmark):
`~68K allocs`, `~65 MiB cumulative`, `~14K buffer copies`, wall ~9.5 ms.
Compared with the pre-change baseline (`~147-160 ns`/key, `10,001` logical
fragments, `192` B-tree nodes after typing; pre-change profile on the original
benchmark: `~147K allocs`, `~642 MiB` cumulative, `~49K` buffer copies;
original spike baseline was `~250 ns`/key and `41,496` nodes), typing now
coalesces into two physical runs/two tail pieces with `10,057` typing-loop
allocs and zero buffer copies, and keeps 192 B-tree nodes. Random local edits
dropped to ~1.4-1.6 ms with only ~6.3K retained arena nodes (intentionally
retained until `compact_nodes`), and anchor resolution dropped to ~0.4-0.5 ms
with the child-prefix cache. Note that the current profile uses the expanded
benchmark (extra paste/remote/query/compaction workloads), so its `~68K allocs
/ ~65 MiB / ~14K copies` are lower despite doing more work. Sanitizer runs
(`--asan`, `--ubsan`) and 100 seeded cases per seeded test pass on Linux
x86_64; macOS/arm64 hosts are not verified here.

## Known limits / next steps

- **Placement index**: anchor resolution walks the active parent chain and
  uses cached subtree totals plus binary-searched child-prefix tables. It
  avoids O(F) placement rebuilds and high-fanout sibling scans; the ancestor
  path itself is still walked linearly in tree depth rather than through a
  stable order-label/segment index.
- **Coalescing storage**: the active run's text buffer is appended
  monotonically and per-edit cumulative bounds are retained; branching on an
  interior logical child splits the run into prefix/singleton/suffix records.
  Old records/ranges stay readable for snapshots, but run extension does not
  copy a new immutable record per keystroke. Full origin-chain metadata
  compression and per-edit range compression in undo/transactions are not
  implemented.
- **B-tree underflow/layout**: split/concat/splice, direct insert and direct
  delete maintain cached summaries, child height and delete path-copying, but
  lazy underflow rebalancing (borrow/merge) is still not implemented; underfull
  leaves may remain after deletes. Direct pure insertion is limited to small
  new piece batches (`<= PIECE_CHUNK`); large pastes/replacements use the
  split/concat path. Layout constants are unchanged from the tuned
  64/32/64 KiB/8 KiB set.
- **Compaction/GC**: `compact_nodes` reclaims unreachable B-tree nodes and
  remaps live snapshot root slots. Delete compaction handles inactive
  tombstones (with explicit acknowledged retired-history frontier for remote
  ones). Automated fragment/text/undo-history GC, shallow checkpoints, and
  owning snapshot payloads independent of the arena are not implemented; a
  released snapshot is invalid by design.
- **Deferred protocol/platform work**: no wire/snapshot serialization yet
  (must be agreed with Tyxt `PROTOCOL.org`/`ROPE.org`, including actor tables
  and idempotence/fuzz tests); no mmap/file-backed leaves or reload epochs; no
  Fugue/FugueMax ordering change (requires a protocol-versioned decision);
  no cross-thread shared arena snapshots or background readers.
- **Validation harness**: deterministic unit/seeded randomized/oracle tests,
  hidden-cache oracle, allocation/layout budget gates and the expanded
  `bench_*` workloads cover the implementation; there is no external Loro/yrs/
  Zed differential runner or long-running randomized fuzz campaign beyond
  `--seeds`. `blood profile --lines` is unavailable without `perf` on this host.
