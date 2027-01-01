# Weft handoff — current state and remaining work

Date: 2027-01-01. This supersedes the earlier baseline handoff. The current
implementation is in `weft.blood`; `README.md` is the current public API/user
documentation. Two historical design references remain in `research/`
(`consolidated-architecture.md`, `consolidated-validation-roadmap.md`); they
are marked historical and may contain stale line numbers/baselines.

## 1. Current state

Weft is a standalone Blood CRDT rope library (MIT) intended for Tyxt. Package
manifest is at the repo root (`package.blood`, name `weft`, Blood 0.0.30 via
`flake.nix`). Files:

- `weft.blood` — core library implementation (~5.8k lines) + 2 inline tests.
- `weft_wire.blood` — provisional versioned binary op/actor-table/snapshot
  codec with malformed-decode validation (~1.1k lines).
- `weft_fugue.blood` — opt-in FugueV1/FugueMaxV1 ordering mode and element
  graph (~0.9k lines).
- `weft_tests.blood` — 67 additional tests (69 total declarations; 4 are
  seeded and sweep 8 seeds by default).
- `bench.blood` — entry `weft.main` benchmark plus public `bench_*` workload
  helpers for owned paste, remote batches, undo/redo, range/line queries,
  snapshot/compaction and interleaved edit+resolve.
- `README.md` — current public API, architecture, benchmark and known limits.
- `research/consolidated-architecture.md` — historical design details for
  deferred items (coalescing, placement index, snapshot GC, wire/Fugue etc).
- `research/consolidated-validation-roadmap.md` — historical invariants I1–I12,
  test matrix and benchmark workloads (used as a checklist; baseline/layout
  references are stale).

Verified on macOS arm64 with Blood 0.0.30 (`BLOOD_TOOLCHAIN=local`):
`blood check` and all five test commands below passed with the listed counts.
`blood lint` exited 1 with the same 46 warnings and 44 advisories as 0.0.28.

Verified commands (Linux x86_64, Blood 0.0.20 baseline):

```sh
nix develop -c blood check
nix develop -c blood test                 # 69 passed
nix develop -c blood test --release       # 69 passed
nix develop -c blood test --seeds 0:100 -k seeded   # 100 seeds each passed (4 seeded tests)
nix develop -c blood test --release --asan         # 69 passed
nix develop -c blood test --release --ubsan        # 69 passed
nix develop -c blood build weft.main -o /tmp/weft-bench && /tmp/weft-bench
nix develop -c blood profile weft.main --release --alloc
```

Current reference benchmark (Linux x86_64, Blood 0.0.20, release default,
representative runs):

```
open_1m_lines_ms=0 withinBudget=true
type_10000_chars_total_us=598..659  per_keystroke_ns=59..65
materialize_12mb_ms=0
fragments=10001 nodes=192
flush_tail_ms=0
random_edits_2000_us=1913..2020
anchor_resolve_1000_us=365..389
typing_runs=2 typing_tail_pieces=2 typing_allocs=10057 typing_buffer_copies=0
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
`~14K buffer copies`, wall ~16 ms, instrumentation RSS ~36.8 MiB. Compared
with the pre-change baseline (`~147K allocs` / `~642 MiB` / `~49K` copies on
the original benchmark, and ~147-160 ns/key; original spike was ~250 ns/key
and 41,496 nodes): typing is ~2-4x faster per keystroke, coalesces 10k public
logical fragments into 2 physical runs/2 tail pieces/192 B-tree nodes, typing
allocs are ~10K with zero buffer copies in the typing loop, random edits
retain ~6.3K arena nodes (for snapshots) and run ~2 ms (direct persistent
insert/delete, in-place hidden interval merging and allocation cleanup), and
anchor resolution runs ~0.37 ms using cached child prefix tables. The wire/
Fugue additions live in their own paths/tests and do not change default RGA
results; the expanded profile still stays well below the original alloc/copy
baseline.

## 2. Current architecture and rules that must not regress

### Identity and ordering
- `ActorId=u32`, `Seq=u64`, `Lamport=u64`; `FragmentId`/`EditId`/`TransactionId`
  are `{actor,seq}`. One seq per op; local `next_seq` increments across
  inserts/deletes/undo/redo/abort. Actor `0` is initial source content; actor
  `0` base fragment is always `seq=1`.
- Logical fragments are immutable inserted text with `FragmentId`, `EditId`,
  parent `Anchor`, and `Lamport`. Children are indexed per parent logical id
  in sorted order: parent offset asc, then `(lamport desc, actor desc, seq
  desc)`. `Children { first: u32, rest: Vec<u32> }` keeps single-child parent
  lists allocation-free. All fragment/tree traversals are iterative.
- Ordering is intentionally still the original RGA-like parent-anchor tree.
  Do not change ordering without a protocol-versioned decision and interleaving
  characterization tests (Fugue/FugueMax remain deferred).

### Typing-run coalescing and physical fragments
- `Doc.frags` holds physical `Fragment` records (runs). Each has first logical
  `id`/`edit`, parent of first logical, first `lamport`, an append-only
  `std.bytes.Bytes` text buffer, `seq_len`, and cumulative `edit_ends` for
  `seq_len>1` (empty for single logical fragments).
- `Doc.run_ranges: Vec<RunRange>` is the sorted active `(actor, seq_start,
  seq_len) -> frag idx` range index. Historical split records remain in
  `frags` (needed by old snapshot pieces) but are removed from `run_ranges`.
- Safe coalescing rule: same actor, consecutive seq, contiguous lamport (+1),
  parent is the last logical fragment end with matching offset, and neither
  parent nor new logical id has attached/pending children. Appending extends
  the run's text/edit bounds and range length without changing public IDs.
  Only a run's last logical fragment may own children; attaching a child to an
  interior logical fragment splits the run into prefix/singleton/suffix
  physical records and reconstructs the exact insertion chain (middle/suffix
  parent anchors/lamports/priorities reconstructed deterministically).
- `fragment_count()`/`Stats.fragments` count logical fragments; `run_count()`
  /`Stats.runs` count active physical runs. `fragment_exists` checks active
  logical range. Old snapshot pieces retain physical frag indices/text ranges;
  stale split records remain readable.
- Undo/visibility partition a run by logical ranges via `edit_ends`; logical
  delete targets clamp to the target logical fragment length and map to
  run-relative absolute offsets. Pending targets keyed by logical `FragmentId`
  resolve when the target logical fragment/run arrives.

### Gap-safe versioning and validation
- `VersionVector` is sorted by actor and mutated in place; it is the
  **contiguous applied prefix**, not max seq. `KnownSet` stores exact observed
  `(actor,seq)` as sorted disjoint non-adjacent inclusive ranges. `accept_id`
  inserts into `KnownSet`, then advances `VersionVector` to
  `KnownSet.prefix(actor)` only.
- `DeleteOp` has `pub observed: KnownSet` (creation snapshot) plus `version`
  and concrete `targets`. Delete coverage is exact
  `del.observed.has(frag.actor, frag.seq)` (checked against the logical target
  `FragmentId`, not the physical run's first id). `valid_delete` rejects targets
  not covered by `observed` or malformed spans.
- Invalid ops are rejected before state/seen mutation. `apply_transaction`
  validates the whole batch before any mutation; duplicate ids are idempotent
  skips. `apply_remote_ops` skips invalid/duplicate per op. Remote/batch ops
  now apply incrementally (see visibility section) instead of full rebuild.
- Undo LWW key is total `(op.lamport, op.actor, op.seq)` against
  `UndoState {count,lamport,actor,seq}`. Undo validation accepts only changes
  whose `edit.actor == op.actor`.
- Local transactions: `begin_transaction`/`commit_transaction`/
  `abort_transaction`. Single-edit `Transaction` uses `single: Option<EditId>`
  and empty `edits` to avoid per-keystroke Vec allocation; multi-edit uses
  `edits`. `abort_transaction` emits a replicated hiding `UndoOp` and does not
  enter redo history.

### Cached visibility and incremental apply
- `Doc.frag_hidden: Vec<Vec<(u32,u32)>>` caches merged sorted clamped hidden
  byte intervals per physical fragment; `Doc.frag_dirty` plus
  `dirty_frags` track fragments needing recomputation. `refresh_visibility`
  recomputes from raw state: undone logical edits from `undo_state` plus active
  observed delete targets from `Doc.run_targets` (per-physical-fragment target
  refs). `Doc.pending_targets` holds targets for fragments not yet arrived.
- New active delete targets merge intervals incrementally with
  `merge_into_hidden`; undo/visibility changes mark affected fragments dirty
  and recompute. `compute_fragment_hidden` is the raw oracle used by tests
  (`hidden_cache_ok`); undo state scanning uses Map key/value views rather than
  scanning every logical seq.
- Remote inserts/deletes/undo, local undo/redo/abort use incremental
  visibility updates: flush tail, capture old affected fragment subtree spans
  (placement start from ancestor walk + cached visible subtree size), apply
  state, refresh visibility, re-emit only affected subtrees and splice those
  ranges into the persistent rope. Affected descendant spans are filtered by
  ancestor relationship; ambiguous same-position zero-length hidden sibling
  spans fall back to one rebuild. Structural run splits call rebuild after
  split; normal coalesced/remote ops do not full rebuild.
- `Doc.frag_sub` caches visible bytes per physical fragment subtree, with
  `frag_sub_dirty` propagation to ancestors (`mark_sub_dirty_from`,
  `ensure_sub`). `Doc.frag_child_prefix` lazily caches sorted child effective
  offsets with cumulative subtree bytes (sentinel total at end), invalidated
  whenever a child list or child subtree changes; `resolve_indexed` binary
  searches it for sibling/at-offset sums. `resolve_start` walks the active
  parent chain (root fast path avoids path allocation); there is no full
  placement array rebuild after edits. `resolve_exact` remains the iterative
  tree-walk oracle.

### Visible rope B-tree and tail
- Constants: `LEAF_MAX=64`, `INT_MAX=32`, `LEAF_BYTES=65536`, `PIECE_CHUNK=8192`.
- `Piece` is 16 bytes: `{frag_idx:u32,start:u32,end:u32,lines:u32}` (line counts
  fit u32 because pieces are bounded by `PIECE_CHUNK`; node totals stay u64).
- `Node` has `leaf:bool`, `height:u8`, `items`, `kids`, cached `bytes`, `lines`.
  Nodes are immutable in an append-only `Vec<Node>` arena; old roots stay valid
  for snapshots. `EMPTY=0xFFFFFFFF` is an internal split/concat sentinel only;
  `Doc.root` is always concrete.
- Local append pushes/coalesces tail pieces with `tail_end`/`tail_line_end`
  cumulative byte/line prefix arrays; it does not path-copy the B-tree per
  keystroke. Tail is flushed by `snapshot`, middle insert/delete and incremental
  remote/undo updates; cleared by rebuild.
- All read paths include pending tail; tail offset/line queries binary-search
  prefix arrays (`tail_index_of_byte`/`tail_index_of_line`). `anchor_at` and
  `locate_anchor` map run byte offsets to logical fragment IDs/offsets at
  internal boundaries to preserve both biases.
- Local middle `insert_local` uses `insert_pieces_direct` for pure small
  insertions (single-descent persistent path copy, leaf split into two leaves,
  exact line-count clipping at piece boundaries); large/replacement splices use
  persistent `split_tree`/`concat_nodes`/`splice_tree`. Local deletes use
  `delete_range_tree`, copying only boundary paths and skipping fully covered
  subtrees instead of building/discarding split-middle trees. Underflow
  borrow/merge rebalancing remains lax (underfull leaves may remain).
- Delete-path internal nodes call `kids_rebalance_underflow`: underfull leaf
  children (`items < 16 && bytes < 16384`) or internal children (`kids < 16`)
  are merged/redistributed with a neighbor via `join_level`; the underflow
  test verifies post-delete occupancy and snapshot stability.
- `emit_all_pieces` traverses physical runs: prefix text before the last
  logical fragment, then last logical text interleaved with children attached
  to the last logical id. Run text emission uses cached hidden intervals.
- `Doc.append_local_owned(move text)` / `insert_local_owned(offset, move text)`
  consume input text; borrowed variants clone for the public op shape. Outbox
  still retains one public `InsertOp` per local edit.

### Optional Fugue/FugueMax ordering
- `OrderingMode` is document-fixed at construction: `RgaV1` (default, all
  existing paths), `FugueV1`, `FugueMaxV1`. Existing `Op.Insert` stays RGA;
  mixing RGA inserts into a Fugue document is rejected.
- `FugueInsertOp` wraps the same `InsertOp` identity/payload plus left/right
  `FugueOrigin` (`Start`/`End`/`Element { frag, byte }`) and `FugueSide`.
  Local `Doc.fugue_insert_local(offset,text)` scans the full element order
  (including tombstones/hidden elements) to choose origins and the Fugue
  right-child/left-child rule, emits `Op.FugueInsert`, records per-edit undo,
  and rebuilds the rope in element order. Existing `append_local`/
  `insert_local` delegate to this path in Fugue mode; local delete/undo/redo/
  snapshots reuse the normal fragment/visibility/snapshot machinery.
- `Doc.fugue_meta` stores per-fragment first-byte origins/side; a fragment's
  bytes form an implicit right-child chain sharing its right origin. Child
  lists live in `fugue_left`/`fugue_right` (`Map<FugueElementId, Vec<...>>`)
  and root lists `fugue_root_left`/`fugue_root_right`; siblings are sorted by
  lexicographic element ID for left children and for plain Fugue right
  children, while FugueMax right children sort by reverse current right-origin
  order with ID tie-break. Missing-origin fragments are accepted once and kept
  in `fugue_pending` until origins attach; duplicate ids are rejected by
  `KnownSet`. `fugue_element_order` is iterative (left subtree, node, right
  subtree); `fugue_emit_pieces` emits visible byte ranges/grouped pieces;
  `resolve_fugue` walks the same tree for exact bias-aware anchor positions;
  `resolve_at` uses snapshot pieces. This is intentionally a full-rebuild
  opt-in mode, not the RGA incremental path.
- Wire op encoding supports `Op.FugueInsert` and snapshot state serializes
  ordering mode plus per-run Fugue metadata; out-of-order pending state is
  reconstructed by re-running attach on decode.

### Wire/serialization
- `weft_wire.blood` defines provisional `WIRE_VERSION=1` binary formats with
  magic headers: `WEFO` op, `WEFB` op list, `WEFA` actor table, `WEFS` full
  snapshot state. Varint integers, bounded counts from remaining bytes,
  length-prefixed bytes/UTF-8-validated strings, sorted/unique VV and KnownSet
  ranges, and trailing-byte rejection are enforced; malformed/truncated input
  returns `None` without mutating a document. `encode_snapshot_state` includes
  actor/next_seq/lamport/version/known, actor names, active runs with edit
  bounds (and Fugue meta when applicable), deletes, undo state, undo/redo
  stacks and ordering mode; outbox is caller-managed and excluded.
- `ActorTable` maps unique actor IDs to unique non-empty names; `Doc.
  set_actor_name`/`actor_name`/`actor_table` expose the same table on a doc.
  `Op/*` validation is applied on decode; duplicate actor entries/order,
  invalid UTF-8, bad flags, overflow-length varints and malformed ranges are
  rejected.

### Snapshots, compaction and GC
- `Snapshot { slot:u32, epoch:u32, bytes, lines, version }` references a root
  slot (`Doc.snap_roots: Vec<RootEntry { root, epoch, live }>`); released slots
  are reused with a new epoch. `snap_root` validates slot/epoch/live; stale or
  released snapshots return `""`/`0` safely and never alias reused storage.
  `snapshot_valid` and `release_snapshot` expose explicit liveness/release.
- `Doc.compact_nodes` iteratively marks nodes reachable from current root plus
  live snapshot roots, copies them into a dense new node arena with child
  remapping, updates current root and every live root slot, and returns dropped
  node count. Snapshot text/line/version data and resolve results are unchanged;
  current/tail/placement state is not semantically changed.
- `compact(pins)` drops only inactive (undone) deletes owned by the local actor
  not protected by live undo/redo stacks or pins; it rebuilds the physical
  target index and retains remote-owned inactive deletes because the owner may
  still redo. `compact_with_ack(pins, acked: VersionVector)` accepts an explicit
  acknowledged retired-history frontier and may drop inactive deletes with
  `del.seq <= acked.get(del.actor)` when unpinned under that contract.
- `compact_fragments()` marks fragment indices referenced by active run ranges,
  tail pieces, current tree nodes and all live snapshot roots, then clears
  unreferenced stale split-run fragment text to empty stubs (stable indices).
  `compact_history(pins, acked)` removes acknowledged local undo/redo
  transactions (all edits <= acked, none pinned) and even-count undo-state
  entries, retaining hidden odd-count state to preserve visibility.
  `compact_all(pins, acked)` runs delete/history/fragment/node compaction and
  returns `CompactReport`. Active fragments/deletes/pending targets/snapshots
  are retained.

### Text/byte semantics and Blood notes
- Public offsets are UTF-8 bytes. Raw byte ranges are copied from `Bytes` views;
  `text`/`text_range` return `""` when selected bytes are not valid UTF-8,
  while `text_bytes`/`text_range_bytes` stay exact. `count_lines` counts `\n`
  only.
- `Doc.from_text(actor, move text)` consumes input into a `Bytes` buffer;
  `new_from_text` clones. `Stats` now has `runs`, `tail_pieces`,
  `hidden_intervals` in addition to fragments/deletes/nodes/bytes/lines/undo.
- Blood gotchas retained: no `let mut`; `mut`/`move` must match callee
  convention; `Vec.view_of_mut` allows in-place run-text extension; avoid
  holding a view while mutating the same `Doc`; `Map.get_view`/map views avoid
  clones; `std.mem.take` moves/resets fields; `Bytes.into_str` validates and
  transfers text output.

## 3. Remaining work (priority order)

### Completed in this pass (keep gates green)
1. **Incremental visibility/placement (P0/P1 #1)**: cached per-fragment merged
   hidden intervals, per-fragment active delete target refs with pending target
   resolution, incremental `merge_into_hidden`, dirty-fragment refresh,
   per-fragment subtree visible cache with lazy ancestor invalidation,
   ancestor-walk anchor resolution, incremental remote/delete/undo/redo/abort
   subtree splicing with structural-split/ambiguous rebuild fallbacks. Tests:
   coalesced split/delete/undo/remote out-of-order, seeded convergence, anchor
   oracle vs exact, hidden-cache oracle, interleaved edit+resolve benchmark.
2. **Typing-run coalescing (P1 #2)**: safe sequential run extension with
   `edit_ends` per-edit bounds, deterministic run splitting on interior child
   attachment, public IDs/anchors/per-edit undo/delete preserved, tail piece
   coalescing, out-of-order/duplicate/invalid-UTF-8/snapshot/long-session tests
   and seeded multi-replica convergence.
3. **Snapshot ownership/GC and acknowledged compaction (P1 #3)**:
   root slots + epoch/live liveness, `release_snapshot`/`snapshot_valid`, safe
   stale returns, `compact_nodes` mark-copy arena GC, explicit
   `compact_with_ack` retired-history frontier for inactive deletes while
   retaining remote-owned inactive deletes by default. Tests cover reuse/no
   alias, snapshot text/resolve across compaction, remote redo convergence and
   ack/pin behavior. (Fragments/text/undo-history GC and shallow/checkpoint
   contracts remain deferred.)
4. **B-tree splice/concat allocation cleanup and underflow (#4)**: direct
   single-descent persistent insert (`insert_pieces_direct`) and direct range
   delete (`delete_range_tree`), avoided internal `kids` clone/sort allocation
   in `add_fragment`, singleton/small-capacity `build_tree`, smaller traversal
   stacks; final arena nodes for 2k random edits dropped from ~63k to ~6.3k.
   Delete-path underflow is rebalanced via
   `kids_rebalance_underflow`/`join_level` (`LEAF_MIN_ITEMS=16`,
   `LEAF_MIN_BYTES=16KiB`, `INT_MIN=16`) with an occupancy/snapshot test;
   layout constants remain 64/32/64KiB/8KiB without paired tuning changes.
5. **Tail/query and owned paste cleanup (#5)**: cumulative tail byte/line
   prefix arrays with binary search, coalesced tail pieces, owned local paste
   APIs, hidden-interval-aware emission, reduced temporary allocations.
6. **Validation/benchmark harness (#6)**: added layout/allocation/buffer-copy
   gates, hidden-cache/prefix-cache invariants, seeded coalesced convergence
   test, long-run interior/anchor/delete target test, direct tree boundary and
   large-paste fallback tests, expanded test count to 57 (69 after items 7-9), `bench_*` helpers
   plus extra benchmark lines, verified `--asan`/`--ubsan`, 100 seeded cases
   per seeded test, and profile alloc report.
   Also landed in this pass: in-place hidden interval merge, child-offset prefix
   cache for binary-searched sibling subtree sums, binary-searched run logical
   bounds and long-run undo scan bound, conditional `last_frag` recomputation
   for remote inserts, skipped parent-span capture when a remote insert cannot
   coalesce, and pre-validation/duplicate checks before flushing tail or
   mutating caches. Reviewer-found fixes covered mixed zero/positive sibling
   visibility spans, out-of-range parent offsets for `last_frag`, rejected-op
   state immutability, and pending multi-target deletes.
7. **Fragment/undo-history GC and safe compaction**: `compact_fragments`,
   `compact_history` and `compact_all` (with `CompactReport`) plus tests for
   stale split text release after snapshot release, acknowledged transaction/
   undo-state retirement, pins and snapshot text preservation.
8. **Wire/snapshot/op serialization + actor table**: versioned binary codec in
   `weft_wire.blood` for all op kinds (including `FugueInsert`), op lists,
   actor tables and full snapshot state; strict malformed/truncation/trailing/
   range/UTF-8 validation; `Doc` actor-name table; round-trip and mutation-fuzz
   tests; wire op/snapshot benchmark workloads.
9. **Protocol-versioned Fugue/FugueMax ordering**: opt-in `OrderingMode` and
   `FugueInsertOp`/`Op.FugueInsert`, element graph with left/right origins and
   side, pending out-of-order origins, deterministic ID/reverse-right-origin
   sibling ordering, local/remote edits/delete/undo/snapshot/wire tests and
   seeded convergence tests. Default RGA paths and benchmarks remain untouched.

### Remaining (explicitly out of scope / optional platform-specific)
10. **File/mmap-backed lazy text leaves and external reload epochs** — requires
    `.Fs` capability/lazy source chunks and storage/ownership changes; not
    implemented (platform-specific, intentionally outside this pass). Needs
    MemFs/temp-file truncation/invalid-UTF-8/change-while-snapshot tests when
    started.
11. **Cross-thread/shared-arena readers, coarse `Shared` chunks, background
    indexing** — intentionally single-writer; requires an explicit ownership/
    protocol contract.
12. **Durable shallow checkpoints/event-graph history truncation and wire
    format freeze** — explicit acknowledged churn GC exists (`compact_history`/
    `compact_with_ack`/`compact_all`), but shallow-cut rejection semantics,
    critical-version frontiers and freezing version 1 with Tyxt
    `PROTOCOL.org`/`ROPE.org` remain protocol work. The current wire schema is
    versioned and provisional, not a frozen cross-implementation contract.
13. **Optional measured work**: order-label/segment-index placement if deep/
    high-fanout profiling demands it; layout/arity tuning only with paired
    benchmarks; harness/outbox/history enhancements outside the explicit
    contracts above.

## 4. Fresh-session workflow

1. Read this file, `README.md`, `weft.blood`, and `weft_tests.blood` first.
2. Run `nix develop -c blood check && nix develop -c blood test --release` and
   `nix develop -c blood build weft.main -o /tmp/weft-bench && /tmp/weft-bench`.
3. For any new change, add a failing invariant/oracle/seeded test first; preserve
   all §2 semantics and benchmark gates; run default/release tests, seeded
   `--seeds 0:100 -k seeded`, sanitizer runs where available, and profile with
   `blood profile weft.main --release --alloc`.
4. Update `README.md` (public behavior/API/limits) and this handoff as work
   lands. Keep `research/` historical docs marked historical; don't rely on
   their line numbers.
5. Preserve exact current invariants; when trading semantics (ordering,
   compaction safety, wire shape), document the protocol decision and add
   explicit migration/version tests.
