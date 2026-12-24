> **Status: historical design reference.** This note was written before the
> current optimization/correctness pass. Current implementation state, API, and
> benchmark numbers live in `../README.md` and `../HANDOFF.md`. Line numbers,
> baseline metrics, and file layout references below may be stale. Use this
> document for deferred architecture ideas and invariants, not as current API
> documentation.

# Weft consolidation: validation, benchmarks, risks, and phased roadmap

Date: 2026-12-23
Scope: standalone Blood package in this repo (`weft.blood`, `weft_tests.blood`,
`bench.blood`, `package.blood`). Consolidates the six research notes in
`research/01`–`06` against the current implementation and `README.md` /
`HANDOFF.md`. No implementation files were changed.

Sources shorthand used below:

- **[Zed]** `research/01-zed.md`
- **[YLA]** `research/02-yjs-loro-automerge.md`
- **[FDE]** `research/03-fugue-diamond-egwalker.md`
- **[Ropes]** `research/04-ropes-editors.md`
- **[Sys]** `research/05-systems-perf.md`
- **[Blood]** `research/06-blood-capabilities.md`

## 1. Current baseline (facts the roadmap must preserve or deliberately change)

### 1.1 Implementation shape

- IDs: `FragmentId`/`EditId`/`TransactionId = { actor: u32, seq: u64 }`;
  `Lamport = u64`. Seq is shared across inserts, deletes, undo records, and
  aborted-transaction undo records. Actor `0` is the base initial fragment in
  `new_from_text`.
- Ordering: insertion tree of immutable `Fragment { id, edit, parent: Anchor,
  lamport: u64, text: str }`. Children of the same parent sort by
  `(parent.offset asc, lamport desc, actor desc, seq desc)`. This is
  RGA-like (left-parent only), not Fugue.
- Anchors: `Anchor { frag: Option<FragmentId>, offset: u32, bias_right: bool }`.
  `resolve` walks the entire insertion tree iteratively and computes visible
  prefix around the target fragment/offset. Hidden/deleted targets collapse to
  the visible boundary before hidden text. Missing/unreachable parents collapse
  to `0` until they arrive. `anchor_at` linearizes all pieces. `resolve_at`
  operates on an older visible root and resolves hidden anchors to `0` (distinct
  from current `resolve`).
- Visibility: insert visible iff its undo count is even and no active delete
  covering the fragment is active and covers the fragment's creation
  `(actor, seq)`. Delete active iff its undo count is even. Delete ops hold
  concrete fragment spans captured from visible text plus the deleter's full
  `VersionVector`.
- Undo: owner-scoped replicated absolute counts, LWW by
  `(lamport, actor)` with `>=` actor tie-break. Local `undo_stack` /
  `redo_stack` group `EditId`s into transactions; new local transaction clears
  redo. Ops whose edited `edit.actor != op.actor` are rejected without marking
  seen.
- Rope: append-only arena `Vec<Node>` of copy-on-write B-tree nodes; leaf cap
  32 pieces / 16 KiB, internal cap 16 children, pieces sliced at 4 KiB
  (`PIECE_CHUNK`). Node caches `bytes` and `lines` (`\n` count). Only
  sequential `append_local` path-copies the right spine; `insert_local`,
  `delete_local`, remote ops, undo/redo, abort call `rebuild` = emit all
  visible pieces + rebuild whole tree.
- Snapshots: `{ root: u32, bytes, lines, version: VersionVector }`; validity
  depends on nodes and fragments never being removed/mutated in the current
  arena.
- Compaction: `compact(pins)` drops inactive (undone) `DeleteOp`s not protected
  by local undo/redo stacks or caller pins, rebuilds `target_index`, and
  removes those delete ids from `undo_state`. It does not reclaim fragments,
  nodes, `seen`, insert undo state, or old delete/undo history in general.
- Validation: `valid_op` checks nonzero seq/lamport, id/actor/seq consistency,
  valid target lengths, and undo owner/duplicate-edit rules. `apply_transaction`
  validates op shapes for the whole batch first, then applies each op;
  duplicate IDs are skipped, not errors. There is no wire format yet.

### 1.2 Measured baseline (Linux x86_64, Blood 0.0.20, release build)

```
open_1m_lines_ms=1 withinBudget=true
type_10000_chars_total_us=2398..2783 per_keystroke_ns=239..278
materialize_12mb_ms=1
fragments=10001 nodes=41496
checks_ok=true
```

Profiler baseline from [Blood] (`blood profile weft.main --release --alloc`):
`125.3K` allocations, `134.0 MiB` cumulative, `82.2K` buffer copies, peak RSS
~68 MiB, allocator-bound. Largest avoidable sites: `leaf_node`/`internal_node`
extra clones (~40k allocations / ~9.4 MiB), `Doc.new_from_text` text clone
(16 MiB), `Doc.text*` `Bytes.to_str` copy (32 MiB), `vv_set` allocations,
per-node/child `Vec` cloning in `append_piece_to_tree`, `outbox` growth.

### 1.3 Validation baseline

- `blood test`: 28 tests pass (26 in `weft_tests.blood`, 2 inline in
  `weft.blood`). Several randomized tests use hardcoded LCG states and are not
  seedable; `blood test --fuzz/--seeds` skips/refuses plain tests.
- `blood lint`: 40 findings (32 warnings, 8 advice), including a
  `conditional_assert` in an anchor round-trip loop, seven test-only needless
  clones, and an empty catch in `bench.blood`.
- There is no tree-invariant checker, no allocation/copy budget test, no
  out-of-order per-actor sequence-gap + delete test, no same-actor LWW tie
  permutation test, no compaction-then-future-redo convergence test, no
  snapshot-liveness/GC test, and no seeded multi-replica fuzz runner.
- `bench.blood` is a manual `main` only; it is not laid out as `bench_*`
  functions for `blood bench`.

## 2. Invariants to preserve and validate

Every optimization/test below refers to these invariants.

| ID | Invariant |
|---|---|
| **I1 Identity** | Every fragment, edit, delete, undo, transaction id is immutable and unique per `(actor, seq)`; one seq is consumed per local/remote op; actor `0` remains reserved for base text (document/enforce). Coalescing never changes externally visible fragment/edit identity or per-edit undo/delete granularity. |
| **I2 Convergence/order** | Given the same set of ops, all replicas converge to identical visible bytes, line count, and anchor resolutions regardless of delivery order, duplicates, or batching. Current ordering key is deterministic and total; any ordering change is a protocol version change. |
| **I3 Byte exactness** | Offsets are UTF-8 byte offsets. Intermediate edits may split multi-byte UTF-8 sequences; raw bytes survive all edit/delete/undo/snapshot paths. `text()`/`text_range()` return `""` iff visible bytes are not valid UTF-8 (current behavior); byte APIs stay exact. Newline counting counts `\n` only. |
| **I4 Visibility** | An insert is visible iff its undo count is even and no active delete covers it with a covering version vector. A delete is active iff its undo count is even. Targets are clamped to fragment length; overlapping targets merge; toggling undo/redo affects exactly the edits in the transaction/count. |
| **I5 Anchors** | Resolving an anchor on visible text returns the visible byte boundary for that fragment/offset; `bias_right=false` places it before children inserted at that offset and before hidden text; `bias_right=true` places it after children inserted at that offset (and after text up to offset). An anchor inside hidden/deleted text collapses to the visible boundary before hidden text. Missing/unconnected parent resolves to `0` until the ancestor arrives, then resolves normally. Snapshot `resolve_at` semantics (currently hidden anchor -> `0`) are explicit and tested separately. |
| **I6 Tree validity** | Every reachable node is acyclic/immutable; all leaves at equal depth; non-root nodes within declared occupancy/bounds; internal `bytes`/`lines` equal sum of children; leaf `bytes`/`lines` equal sum of pieces; pieces are sorted, non-overlapping, valid fragment ranges; root `bytes`/`lines` equal visible totals. |
| **I7 Transactions/batches** | `apply_transaction` and batch APIs validate the entire batch before any state change. A rejected batch changes no text, index, version, lamport, seq, seen map, undo stack, or outbox. Duplicate ids are idempotent; duplicate ids with different payloads are defined and tested. Applying a batch is semantically equal to applying ops one by one, except for allowed performance batching. |
| **I8 Undo/LWW** | Undo/redo visibility uses absolute counts and a deterministic total LWW order (currently `(lamport, actor)` plus arrival order for equal key; this is not total if same actor reuses a lamport). Owner scope is enforced without marking rejected ops seen. Local redo clears on the first edit of a new transaction; abort emits a replicated hiding undo record; nested/empty transaction behavior is explicit. |
| **I9 Version vectors** | A version vector only claims causally observed contiguous coverage per actor. Out-of-order ops do not advance the claimed coverage across gaps. Snapshot version vectors have a documented meaning (contiguous applied prefix vs highest seen) suitable for sync. `covers(actor, seq)` implies every earlier op for that actor at the snapshot version was observed/applied. |
| **I10 Snapshots** | A snapshot created at version V continues to produce the exact text, byte/line count, and anchor resolutions of V while the document changes. Snapshot validity may require explicit pins or owned handles after arena/op GC; stale snapshots must fail loudly or be documented invalid, never silently alias reused storage. |
| **I11 Compaction/GC safety** | Compaction/GC never changes current text, visible line counts, snapshot text, or currently resolvable anchors; it retains all data required by pins, live undo/redo, snapshots, anchors, and any specified future operations (including remote redo/undo that may still arrive), or explicitly rejects those operations under a shallow/acknowledged contract. |
| **I12 Validation/limits** | Validation rejects malformed ops at trust boundaries (including wire decode). Document/enforce `u32` fragment/offset limits, `u64` bytes/lines sums, actor uniqueness, zero/overflow cases, and UTF-8 boundary policy. Trap-checking release builds remain correct. |

## 3. Optimization → invariants → required validation

The table maps every research recommendation cluster to invariants and required
tests. “Before” means add the characterization/property test before changing the
implementation; for semantic fixes, the new failure test should fail first.
“After” means the same suite plus new invariant/targeted cases must pass in both
debug/default and release tests (and with seeds).

### 3.1 Consolidated optimization matrix

| # | Optimization / research sources | Invariants at risk | Before + after required tests / fuzz | Measurement / exit evidence |
|---|---|---|---|---|
| **O1** | Batch remote/transaction apply with one state update/rebuild: [Zed] §8/§13, [YLA] P0#1, [FDE] §9 P0#1, [Sys] P0#1, [Blood] #9 | I2, I3, I4, I7, I8, I9 | Characterization: malformed batch leaves all state unchanged; duplicate/reordered ops; parent/delete/undo arriving in any order. Add rebuild-counter test: N-op batch invokes rebuild at most once (or zero after splice); compare batch vs sequential results, outbox/seen/version/lamport/seq unchanged on reject. Fuzz: random batch partitions, shuffled/duplicated ops. | Count rebuild calls and visited fragments per batch; 1k and 10k batch benchmarks forward/reverse/shuffled/duplicated; wall-time gate established after baseline. |
| **O2** | Incremental splice path-copying + split/join/underflow for arbitrary edits, deletes, undo, remote ops: [Zed] §8/§13#1, [YLA] P0#1, [FDE] §9 P0#1, [Ropes] §Actionable 2–3/8, [Sys] P1#8, [Blood] #6/#9 | I2, I3, I4, I6, I10 | Before: tree invariant checker; oracle local random edit/delete test with snapshot validity after every step; boundary edits (0, end, empty, whole doc, 4 KiB/16 KiB/piece splits, invalid UTF-8 bytes); delete/reinsert/merge/split patterns. After: `splice_*` primitive tests + invariant checker after each op; snapshot roots from every step; random deletions causing empty/underfull leaves; append after tail delete/undo; `rebuild` forbidden on normal ops; compare against full-rebuild oracle. | Nodes allocated per edit bounded by path + splits (no O(F) growth); visited fragments bounded; random middle edits on 1M-line doc scale O(log P); internal `bytes`/`lines` exact; snapshot checks pass. |
| **O3** | B-tree descent for range/line/offset queries and snapshot text/resolve: [Zed] §2/§13, [YLA] P0#4, [FDE] §9 P0#2, [Ropes] #4, [Sys] P0#5, [Blood] #7 | I2, I3, I5, I6, I10 | Before: capture current `collect_pieces` results as oracle for randomized docs and all boundary offsets (0, len, `\n` positions, newline-adjacent, hidden gaps, empty, invalid UTF-8); `line_of_offset` at offset before/after newline and end; reverse/clamped ranges; snapshot `text_at` and `resolve_at`. After: replace queries with descent and run differential oracle test; test `offset_of_line` if added; no `collect_pieces` allocation in queries. | Query time independent of P (ratio 1M vs 10k doc bounded), allocations per query O(output) or constant; `line_count`/`byte_len` remain O(1). |
| **O4** | Indexed anchor resolution + batched anchor_at/resolve/many, fragment→piece/leaf index: [Zed] §4–§5, [YLA] P1#10, [FDE] §9 P0#2, [Sys], [Blood] | I2, I5, I10 | Before: full anchor oracle (current iterative DFS) across visible/hidden/deleted/undone/out-of-order/missing-parent anchors and all biases, plus children at same offset. After: indexed `resolve` equals oracle for all cases; `resolve_many` equals resolving individually in any input order, duplicates included; `anchor_at_many`; hidden boundary and snapshot `resolve_at` tests; property random anchors over random docs/edits/undo/delete. | Anchor resolve visits only path/local children (not all F); 10k-anchor benchmark; zero/minimal temporary allocations; snapshot resolution uses snapshot root without scanning all pieces. |
| **O5** | Typing-run/content coalescing with stable character IDs and per-edit spans: [Zed] §13#3, [YLA] P1#8, [FDE] §9 P0#3, [Ropes] #1, [Sys] P0#2 | I1, I2, I3, I4, I5, I8, I10 | Before: exhaustive run/transaction/ace anchor tests (below §3.2). After: coalescing on/off produces same visible bytes/line counts and same anchor resolutions for every pre-coalesce anchor; per-edit undo/delete toggles subsets; concurrent insert splits run correctly; snapshots before/after coalesce stable; out-of-order remote run/split/delete/undo converges. Fuzz: random typing + edits + deletes + undo + delivery with runs forced to merge/split; compare coalesced vs non-coalesced where semantics equal. | Record `fragments/runs/edits/allocations/nodes`; 10k typing node count target substantially below 41,496 (account for distinct run/edit metadata); no copy growth per keystroke; long-session memory bounded. |
| **O6** | Shared append-only text arena, visible-piece coalescing (adjacent same-buffer spans), typing tail buffer, larger effective piece spans: [Ropes] #1, [Sys] P0#2/#4, [Blood] #2/#4 | I1, I3, I5, I6, I10 | Before: snapshot stability across piece boundary changes; anchor round-trip at old/new chunk boundaries; delete targets spanning multiple pieces/chunks; invalid UTF-8 across chunk edges; tail-buffer tests (queries include unflushed tail; snapshot freezes tail; middle insert flushes; undo/remote flushes). After: same tests + piece-coalescing oracle (visible text/anchors unchanged), snapshot after tail append, deletion of part of a coalesced run, compaction. | 12 MB document node/leaf count; per-keystroke allocations; 10k typing nodes/leaves; tail buffer pages; large paste copies. |
| **O7** | Layout/struct packing: split leaf/internal node arenas or variants, move Vecs, flat child/target edge pools, `Piece.lines: u32`, per-child summaries, compact `Op`/outbox representation, sorted/fixed-capacity small vectors: [Zed] §6, [YLA] P2#13–14, [FDE] §8.3#6, [Ropes] #6, [Sys] §3/§5, [Blood] #10 | I1, I3, I6, I12 | Structural tests: `size_of` assertions; metadata sum checks after every mutation; fanout boundary tests (leaf 32/33 pieces, 16/17 children, byte cap); high-degree sibling ordering matches old `sort_children` oracle; piece line count fits `u32` under 4 KiB chunk; overflow/saturating boundary tests. Fuzz random edits with invariant checker. | `blood profile --static`/`--alloc`, `std.mem.size_of` report; allocation count/MiB and node footprint decrease; no wall regression > noise. |
| **O8** | Allocation/clone cleanup: consume vectors in `leaf_node`/`internal_node`, `into_str`/`with_capacity` materialization, owned text constructors/`from_text`, move ops into outbox/delete storage, avoid `Map.lookup` clones (`get_view`/indexed), skip empty delete/undo scans, `compact` no-op fast path, avoid outbox `Op` clone: [Blood] quick wins 1–9, [Sys] P0#3, [Ropes] #6 | I1, I3, I7, I10 | Before/after: `@budget` private wrappers on `append_local`/`insert_local`/`text`/`apply_transaction` to lock allocation/copy counts; retain invalid UTF-8 behavior (`text_bytes`/`text`); API tests for owned constructors/outbox ownership; `size_of` checks; `compact` unchanged results and snapshots. | Profiler alloc/copy sites eliminated; `buffer_copies`/`allocs` drop; materialization copies drop from 2 to 1 (or 0 with owned); no API behavior regressions. |
| **O9** | SIMD/SWAR newline counting, newline bitmaps/caches only if profiling demands: [Zed] §7, [Ropes] #5/#9, [Sys] §7, [Blood] §3 | I3 | Before/after: `count_lines` oracle on random bytes incl invalid UTF-8, CR/LF pairs, lone `\r`, empty, all newlines, 4 KiB boundaries; line queries; snapshot line counts. Do not change line-ending semantics without explicit decision/versioning. | Newline scan benchmark on 12 MB/long lines; compare scalar/SWAR/SIMD; keep portable fallback; only keep if measurable. |
| **O10** | Undo/history overhaul: total LWW tie-break, validation hardening, append-only versioned undo log (`was_visible`/`edits_since`), transaction grouping/nesting/300 ms time window: [Zed] §5/§9, [YLA] P2#9, [FDE] §7.2/§9 P2#9, [Blood] #9 | I2, I4, I7, I8, I9, I10, I11 | Before: permutation tests of concurrent undo/redo with equal and different lamports/actors; same-actor equal-lamport differing seq/count test (currently arrival-order dependent); stale undo ignored; duplicate undo; undo owner rejection; abort and redo-clearing; remote undo before edit; undo after compaction. If adding history log: `was_visible(version)`/`edits_since(version)` vs full replay oracle. Grouping tests with nested/empty txns and deterministic clock. Fuzz multi-replica undo/redo delivery. | Correctness property suite passes all permutations/seeds; no undo metadata regressions; if log added, size/query benchmark and compaction pins gate. |
| **O11** | Version vector sorted/in-place + contiguous applied coverage/pending gaps + compact seen tracking + actor-id uniqueness/table: [YLA] P1#5–6, [FDE] §3.2/§4, [Sys] §4/P1#12–13, [Blood] #3/#4 | I1, I2, I4, I7, I9, I12 | Before: VV property test vs Map model (set/merge/get/covers/duplicates/sorted); gap tests: deliver actor B seq 2 before seq 1, then local/remote delete and query/snapshot; ensure VV does not claim seq 1; duplicate delivery at both seqs; snapshot VV meaning; actor 0 guard; edge seq 0/`u64` limits. After: same tests pass with sorted in-place VV + pending/seen tracking; randomized multi-replica delivery with gaps converges. | No per-op VV Vec allocation; profile alloc count; correctness seeds; memory of VV entries/seen map reduced. |
| **O12** | Incremental delete target/interval indexing and interval merge/sort, child sorting at high fanout: [YLA] P0#3/#6, [Zed] §4, [FDE] §8.3, [Sys] §5/P1#11, [Blood] #8 | I3, I4, I5, I6 | Before: interval merge oracle vs sort+merge; randomized overlapping deletes/undo; many concurrent children under one parent ordering oracle; delete/undo of partial fragment ranges; target clamped beyond fragment; duplicate targets. After: incremental hidden intervals update only affected fragments; test same cases + snapshots + anchors hidden inside intervals. | Many-delete interval benchmark; high-fanout ordering cost; no O(F×D) rescans; allocations per toggle. |
| **O13** | Logical compaction/tombstone/history GC with acknowledged vectors/frontiers and explicit pins: [Zed] §12/§13#8, [YLA] P1#7, [FDE] §4.3/§7.3/§9 P1#7, [Sys] §9/P1#10, [Ropes] #6 | I2, I4, I7, I8, I10, I11 | Before: existing compact test; add active/pinned/inactive matrix; snapshot pins; compact then remote redo/undo convergence test; compact on multiple replicas with different timing; idempotence; pin release; undo log version queries; shallow-cut rejection tests if added. After: compaction preserves all pinned/needed data and current/snapshot output; drops only proven-unneeded records per explicit contract. | Counts of deletes/fragments/nodes/undo records dropped; memory/RSS drop; no growth over repeated compact; convergence with lagging replicas/acked vectors. |
| **O14** | Snapshot-aware arena GC/ownership: explicit pin registry/owned snapshot handles/generations, mark/compact arena, or coarse `Shared` arena chunks; snapshots across threads: [Zed] §8, [YLA] P1#7, [FDE] §8.3#4, [Ropes] #6, [Sys] §8/§9/P2#14, [Blood] §4 | I5, I6, I10, I11 | Before: decide ownership contract; tests for multiple snapshot lifetimes, snapshot `text_at`/`resolve_at` across subsequent edits, compaction with K pinned snapshots, stale/unpinned snapshot behavior (loud failure/invalid), anchor resolution against snapshots, repeated compact/checkpoint. After: mark/compact remaps pinned roots; snapshot content unchanged; stale handles rejected; if shared chunks/threads, no data races (targeted stress/sanitizer where available). | Live node count after GC vs live text/snapshots; RSS/arena bytes drop; no stale-root aliasing; GC/compact time and memory bounds. |
| **O15** | Critical-version checkpointing / shallow history / event graph / replay: [FDE] §4/§9 P1#7, [Zed] §10, [YLA] Loro sections | I1, I2, I7, I9, I10, I11 | Only if Tyxt protocol requires: frontier vs VV conversion tests, critical-version replay against model, missing-dependency staging, shallow-cut rejects ops depending on trimmed history/concurrent with root, pin/snapshot/anchor survival, serialization round-trip. | Deferred until wire/history contract; cancellation if Tyxt snapshot-at-marker + live ops suffices. |
| **O16** | Fugue/FugueMax ordering change (right origins, left/right child sides, per-character origins or run chains): [FDE] §2/§9 P1#6 | I1, I2, I4, I5, I8, I10, I12 | Separate semantic track: add paper interleaving reproductions (forward, backward prepend, Fig. 6/7, Yjs backward) first; property tests for forward/maximal non-interleaving and convergence under reorder/duplicates; run split/merge + character-ID anchors; delete/undo/snapshot on split runs; migration/wire version. Do not conflate `bias_right` with right origin. | Protocol/size cost: right-origin metadata, saved size, anchor resolution; require explicit Tyxt/protocol decision before code. |
| **O17** | Compact wire/serialization + snapshot/op format + actor table + malformed-decode fuzz: [Zed] §9, [YLA] P2#11–12, [FDE] §5/§9 P1#8, [Blood] std `Pack`/msgpack/cbor notes | I1, I2, I3, I7, I9, I10, I12 | Deferred until protocol shape agreed with Tyxt. Required when started: round-trip every op/undo/txn/snapshot; snapshot vs op-tail equivalence; malformed lengths/varints/truncation/UTF-8/unknown fields fuzz (no panics/OOM); actor formatting/indices; duplicate/replay idempotence; version compatibility. | Encode/decode size/time benchmarks on typing/paste/delete traces; load/save snapshot; fuzz corpus. |
| **O18** | mmap-backed/lazy file leaves and external reload/epoch semantics: HANDOFF #12, [Blood] §5/§7, [Ropes] | I1, I3, I6, I10, I11 | Only after rope/storage stabilized: MemFs/temp-file tests for open/close/invalid path/truncation/change, source kind in pieces/fragments, epoch/invalidation, snapshot independence from mutable file, boundary reads/invalid bytes. | File open latency/memory (1M lines, large files), lazy access, RSS; cross-platform later. |
| **O19** | Only-if-measured: RRB/finger trees, transients/mutable drafts, coarse `Shared` background readers, prefetch/SIMD UTF-8 validation: [Sys] §2/§6/§8/P2#14–16, [Zed] §6, [Blood] §7 | I6, I10 | Do not start without profile proof and explicit ownership contract. If explored: targeted stress tests, no semantic change, sanitizer/thread checks for shared snapshot readers. | Must beat current baseline on named workload; otherwise reject to keep code small. |

### 3.2 Coalescing: correctness contract and required cases

Coalescing is the highest-risk optimization because it touches identity,
anchors, undo granularity, and snapshots. Two separable options:

1. **Storage/visible-piece coalescing only** (O6): fragments and IDs stay
   exactly one per op; share append-only text storage and emit larger visible
   pieces/tail buffer. Lowest semantic risk; still leaves per-op metadata.
2. **Run/content coalescing** (O5): represent a typing run as one run record or
   span with stable character addressing, carrying per-edit IDs/ranges and
   per-transaction boundaries. This requires an explicit stable-ID contract
   before implementation.

Mandatory rules:

- Never mutate or remove a fragment/run record referenced by a snapshot, an
  existing anchor, a delete target, or undo metadata.
- Every character/byte position in a run must remain addressable after
  splits/merges. Either keep `(run_id, inner_byte_offset)` where `run_id` is
  stable, or keep an immutable split map from old `(fragment_id, offset)` to
  current run + offset. Do not merge fragments by reusing one `FragmentId` and
  discarding old IDs.
- Per-edit undo/delete semantics remain exact: edits from different
  transactions/actors/undo entries cannot be inseparable. Visibility boundaries
  split emitted visible pieces on demand.
- A coalesced run records which edit/transaction ranges occupy which byte
  offsets; deleting/undoing/resetting a subset hides only that subset and
  preserves surrounding bytes.
- Anchors created before coalescing/splitting resolve identically afterward,
  including bias right/left at internal boundaries and concurrent inserts at
  those boundaries.
- Out-of-order arrival of a run's splits/inserts/deletes/undos must converge and
  obey all visibility/anchor rules.
- UTF-8 byte offsets remain raw-byte offsets; a run boundary/split may fall
  inside a multi-byte sequence. Do not rely on `str` slicing boundaries; use
  byte storage/slices like current pieces.

Required tests/fuzz (add before content-run coalescing; storage-only coalescing
needs the snapshot/scan subset):

- `typing run coalesces while per-edit undo stays exact` (append multiple
  chars/transactions; undo hides only last transaction/character; redo
  restores; outbox ops match non-coalesced sequence).
- `coalesced run splits at transaction, delete, and concurrent anchor
  boundaries` (each split point; anchors at offsets 0..len, both biases,
  children inserted at boundary).
- `anchor created before coalesce survives split/delete/undo` (resolve compare
  against pre-coalesce oracle; snapshots taken before coalescing remain
  unchanged).
- `delete target inside coalesced run and undo of that delete` (middle spans,
  multiple targets across pieces, full run delete, delete-run then concurrent
  insert).
- `coalesced run remote delivery with reorder, duplicates, out-of-order split
  insert/delete/undo` (multi-replica convergence + anchor equality).
- `coalesced run with invalid UTF-8 and multi-byte splits` (byte-exact
  `text_bytes`).
- `coalescing enabled vs disabled same semantics` where ordering is unchanged;
  plus invariant checker and long-session node/fragment/alloc bounds.
- Fuzz/property: seeded random typing runs interleaved with edits/deletes/
  undo/redo/remote delivery and forced run splits/merges; compare text/lines/
  anchors/snapshots against a non-coalesced reference and check invariants.

### 3.3 Incremental splice: correctness contract and required cases

Splice/rebalance changes every non-append path. Required before enabling:

- Tree invariant checker (I6) run after every test operation, plus explicit
  occupancy policy: leaf max/min pieces and bytes, internal max/min children,
  root exceptions, empty-document root, split/merge/borrow behavior. Define
  whether pure append keeps current greedy packing and how delete repairs
  underflow.
- Orchard/oracle test comparing incremental result to full `emit_all_pieces` +
  `tree_from_pieces` reconstruction after every step.
- Boundary tests: edit at 0, end, empty doc, whole-document delete/reinsert,
  exact `PIECE_CHUNK`/`LEAF_BYTES`/`LEAF_MAX`/`INT_MAX` boundaries, invalid
  UTF-8 splits, edits crossing many leaves, deletes emptying leaves and
  collapsing root, inserts after append-tail delete/undo (`last_frag` must be a
  true last-in-sequence fragment, not a tombstoned heuristic).
- Snapshot tests after every step: old root remains readable and anchor
  `resolve_at` matches; mutations never modify existing nodes.
- Instrumented test: normal local/remote operations do not call full rebuild
  (except explicitly allowed repair/compaction paths); nodes allocated per edit
  bounded by path height + split constant; visited fragments bounded by
  affected region.
- Seeded randomized model test with invariant checks per step and occasional
  snapshot creation/comparison; fuzz edit sequences including very deep
  insertion chains (iterative traversal, no stack overflow), random delete
  ranges and reinsertion.

### 3.4 Visibility toggles, deletes, and anchors

Required tests around `delete_local`, `apply_delete`, `apply_undo`, `undo`,
`redo`, `abort_transaction`:

- Every toggle preserves exact visible bytes/lines and tree summaries; toggling
  an edit twice restores exact prior state and anchors at prior positions
  (snapshot and current).
- Delete coverage edge cases: target partially outside fragment (clamp), target
  exactly at fragment start/end, adjacent/overlapping/duplicate targets,
  multiple active deletes on one fragment, undo/redo of one of several deletes,
  delete of already hidden text, delete capturing pieces split by `PIECE_CHUNK`.
- Hidden anchor semantics: anchor inside deleted/tombstoned/undone fragment
  collapses to visible boundary before hidden text for both biases; anchor at
  hidden start/end; anchor at offset with children at same offset, some hidden;
  after undo restores visibility and anchor resolves to expected new offset;
  after redo hides again.
- Missing/unconnected parent anchors resolve `0`; after parent arrives resolve
  exactly as if delivered in order (existing out-of-order child test expanded
  with anchors/deletes/undo).
- Delete-before-target and undo-before-edit tests; duplicate deletes/undos;
  stale LWW undo ignored; same-actor equal-lamport tie (must be fixed to a
  total order or explicitly documented/deterministic).
- Snapshot interaction: snapshot taken before delete/undo/redo/compact keeps
  `text_at` and `resolve_at`; current `resolve_at` hidden→0 behavior explicitly
  locked by a test (or changed deliberately with API docs).
- Fuzz: multi-replica random ops with shuffled/partitioned delivery and
  duplicates, checking convergence of text, lines, and a set of visible/hidden/
  boundary anchors against oracle.

### 3.5 Out-of-order ops and version-vector gaps

Current implementation updates `version[actor] = max(version[actor], seq)` for
every insert/delete/undo and keeps `seen: Map<EditId,bool>` per arrived op. If
actor B seq 2 arrives before seq 1, public `VersionVector` claims B=2 even
though B=1 was never seen. In the current concrete-target delete shape, targets
name specific fragments/offsets, which limits direct hiding of unrelated
fragments, but this still violates I9 and becomes incorrect for forged/future
range/anchor targets, sync delta computation, snapshot version markers, and any
GC/ack logic using version vectors. It can also make a delete-creator's VV
overclaim unseen operations used in validation/coverage checks.

Before changing VV/gap behavior, add failing characterization tests:

- Deliver B seq 2, then perform/emit local delete or snapshot, then deliver B
  seq 1; assert snapshot/delete VV does not claim B seq 1 until applied; test
  delete/undo/insert of both seqs and coverage predicates.
- Duplicate delivery of seq 2 and seq 1; reversed/random permutations for
  inserts/deletes/undos from multiple actors; gaps that never fill (remain
  pending/unclaimed, not lost); `version` used for sync delta does not omit
  missing ops.
- Decide representation: per-actor contiguous applied prefix plus separate
  seen/pending range tracking (or defer semantic apply while staging pending
  ops). Do not derive `seen` from a VV that advances over gaps; either enforce
  contiguous delivery or keep compact pending/seen ranges. `std.BitSet`/ranges
  or sorted interval vectors are candidates ([Blood] std.BitSet/Map notes).
- Validate/update all call sites (`add_fragment`, `apply_insert`,
  `apply_delete`, `apply_undo`, `new_from_text`, snapshot capture) and add a
  property test comparing VV state against an exact sent-operation model.

### 3.6 Snapshots, compaction, and arena GC

Required before changing snapshots/GC:

- Ownership contract decision: `Snapshot` currently contains only `root: u32`
  into `Doc.nodes`, so `Doc.compact`/GC cannot repair existing caller-owned
  snapshot values. Choose one explicitly:
  1. explicit registered pins/owned snapshot handles in `Doc` (snapshot must be
     released; stale use fails loudly via generation/epoch), or
  2. snapshots own a coarse immutable arena chunk/generation (e.g. coarse
     `Shared<T>` chunks, not per-node atomic refcounts), or
  3. snapshots materialize independent data when they must survive compaction.
- Never reuse node slots/roots without generation checks; a plain reusable
  `u32` root index is an ABA hazard. If using a fresh-arena copy, remap all live
  roots (current + pinned snapshots) or preserve old arena ownership.
- Tests: multiple snapshots at different versions across insert/delete/undo/
  splice/coalescing; `text_at`, `text_at_bytes`, `resolve_at` for all of them
  after further mutations and after arena compaction; snapshot line/byte counts;
  anchors hidden at snapshot vs visible; repeated compaction; stale handle
  detection; pins released; memory/node count after compaction drops to bounded
  live set.

Tombstone/delete compaction contract issue to resolve before expanding
`compact`:

- Dropping an inactive (undone) delete is only safe if no future op can
  reactivate it. Today a replica can compact away an undone delete and later
  receive the owner's redo undo record (count 2): the non-compacted replica
  reactivates the delete, the compacted replica has lost it and diverges. Local
  undo/redo stack pins do not cover remote redo. Required fix/test: either pin
  every potentially reactivatable delete (which is nearly all unless retired by
  an acknowledged version/frontier or permanent owner history cut), preserve a
  compact tombstone record/history, or define an explicit acknowledged/shallow
  contract that rejects such late ops. Add `compact then future redo across two
  replicas converges` as a required test; it should fail before the fix.
- `compact` must not affect current text, snapshots, or anchor resolution; add
  tests for active vs inactive vs pinned vs snapshot-pinned deletes, repeated
  compact/idempotence, removed delete ids in `undo_state`, and target-index
  consistency. Keep logical op/visibility GC separate from arena node GC.

## 4. Benchmark and profiling matrix

### 4.1 Harness and measurement protocol

- Keep `bench.blood` `main` as a smoke/CLI entry; add `pub fn bench_*(mut b:
  std.perf.Bencher) -> u64` functions (and split larger workloads into
  bench-only helpers if needed) so `blood bench` can collect samples, JSON/TSV,
  comparisons, and regression gates ([Blood] §8). Add stable key=value output or
  a wrapper script for CI/local gating; every bench also asserts correctness
  (text/lines/stats/invariants) and exits nonzero on failure.
- Commands:
  - `nix develop -c blood check`
  - `nix develop -c blood test --release` and seeded runs
  - `nix develop -c blood build weft.main --release -o /tmp/weft-bench` (default
    build is already optimized; `--release` explicit)
  - `nix develop -c blood profile weft.main --release --alloc`,
    `--static`, `--heap-live` (record exact top sites and totals)
  - `nix develop -c blood build ... --lto thin|full`,
    `--pgo generate=DIR` then `--pgo use=FILE`, `BLOOD_CPU=generic`,
    `--opt 3`; compare repeated paired runs (single LTO run was noisy/slower in
    [Blood]); do not turn noisy wall-time differences into hard gates until
    repeated variance is characterized.
- Separate setup/allocation noise (e.g., `bench_lines` building the 1M-line
  string) from measured regions or report both; profiler `--alloc` includes
  setup, so use in-program `std.perf.heap_allocs/heap_bytes/buffer_copies` or
  test-only counters around the measured operation for deterministic gates.
- Deterministic gates preferred: allocation/copy counts, rebuild/visited-node
  counters, node/leaf/fragment counts, `@budget` wrappers, `size_of`. Wall-time
  and RSS are tracked per release/host and compared with repeated runs. Record
  compiler flags, CPU target, host, Blood version, and workload seed.
- Run correctness tests in both default/dev and `--release`; optional
  `--asan`/`--ubsan`/`--guard` where supported (note `--guard` rejects
  `--fuzz`; `--lines` profile sampling needs `perf`, unavailable in this
  environment; use `--alloc`, `--static`, `--sampler`/`folded` when available).
- Final platform follow-up: Linux arm64 and macOS arm64 builds/tests before
  claiming cross-platform performance ([HANDOFF] notes only x86_64 Linux tested).

### 4.2 Workload matrix

Baseline = current x86_64 Linux release; gates are relative until repeated runs
establish variance. Every row includes a correctness check in addition to
timing.

| Workload | Setup and actions | Metrics / statistics | Purpose / gate |
|---|---|---|---|
| W1 Open 1M lines | `new_from_text` 12 MB/1M lines; also `from_text` owned variant after O8 | open ns, nodes/fragments, peak/live bytes, copies; `withinBudget <100ms` | Preserve ~1 ms open; no full input copy after owned constructor. |
| W2 Sequential typing 10k | 10k single-char `append_local`; report coalescing/storage variant and stats | total/per-key ns, fragments/runs, pieces, nodes/leaf count, allocations/copies, outbox retained bytes | Baseline 239 ns/key, 10,001 frags, 41,496 nodes; gate on node/alloc reduction and no latency regression. |
| W3 Paste / middle insert | Paste 1 KB, 64 KB, 1 MB at end and middle of 12 MB doc; also transaction-batched paste | per-op time, bytes copied, nodes allocated, rebuild count, peak memory | Verify O(log n + bytes) incremental splice/arena sharing; avoid triple text copies. |
| W4 Random edit/delete/undo/redo | Deterministic seeded trace on 1M-line and smaller docs; mixed insert/delete/undo/redo; separate typing vs random locations | ns/op, nodes allocated/op, rebuild/visited fragment counts, final model match, snapshot checks | Exposes O(F) rebuilds and underflow/merge overhead; target flat scaling with document size. |
| W5 Remote batch apply | 2–3 replicas; 1/100/1k/10k-op batches in forward, reverse, shuffled, duplicated delivery; mixed inserts/deletes/undos | total/per-op time, rebuild count, convergence check, memory | Prove batch atomic single update/rebuild and no O(N×F). |
| W6 Anchor resolution | 1k/10k random offsets on 1M-line doc (visible, hidden, boundaries, both biases); `anchor_at`, `resolve`, batched `resolve_many` | ns/anchor, visited nodes/fragments, allocs, equality with oracle | Target O(log F/height), allocations near zero; snapshot resolution included. |
| W7 Range/line queries | Random small/mid/full `text_range[_bytes]`, `line_of_offset`, `line_count`, `byte_len`, `offset_of_line` if added; 1M-line and single 12 MB line docs | ns/query, bytes returned, nodes visited, allocs; newline scan microbench | Target O(log P + range/output); decoded line boundaries exact. |
| W8 Snapshots/text_at | Snapshot every 1/100/1000 edits; read `text_at`/`resolve_at` after further edits; many pinned snapshots | snapshot ns, text_at time, pinned/live node count, arena growth, RSS | O(1) snapshot creation; bounded retained memory; later GC validates memory drop. |
| W9 Compaction/GC | Workloads with many deletes/undos/compaction pins; run `compact(pins)` and arena compaction with K pinned snapshots | dropped deletes/nodes, compact time, live bytes/RSS before/after, snapshot/anchor checks | Verify real reclamation and pin correctness; no-op compact cheap; repeat without growth. |
| W10 Memory/allocations/layout | `blood profile --alloc/--static/--heap-live`; in-program heap/copy counters; `@budget` tests; `size_of` report | alloc count/bytes, buffer copies, peak RSS, struct sizes, code size | Deterministic gates for O7/O8/O9; detect hidden Blood clones and arena bloat. |
| W11 Multi-replica/idempotence correctness bench | Random op generation + shuffled/duplicate application; verify every replica text/lines/anchors; optional fuzz seeds | apply time, convergence, visible/line/anchor equality, invariant checks | Correctness under adversarial delivery; also perf of repeated duplicate apply. |
| W12 UTF-8/line-ending edge micro | Docs with multi-byte, invalid bytes, CRLF, lone CR, no trailing newline; edits splitting code points | byte-exact checks, line count, query timing | Prevent byte/SIMD/coalescing regressions; semantics must stay documented. |
| W13 Deferred wire/mmap | When O17/O18 start: encode/decode size/time, snapshot load/save, malformed decode, mmap open/RSS | bytes/op, encode/decode time, load time, memory | Separate gate before Tyxt protocol freeze/integration. |

Build profiles to track (not all as hard gates initially): default optimized
build, `--release`, `--release --lto thin` and `full`, PGO `generate`/`use` with
representative typing+edit trace, `--opt 3`/`s`/`z` occasionally for size, and
`BLOOD_CPU=generic` vs default. Note default build already showed ~2.60 ms for
W2; `--dev` is a diagnostic (~21 ms) only; LTO/PGO changes need paired repeated
runs before adoption.

## 5. Algorithmic risks and tradeoffs

| Risk | Source / mechanism | Mitigation / decision gate |
|---|---|---|
| **R1 Fugue vs current RGA-like ordering** | Current single-parent tree + `(lamport desc, actor desc, seq desc)` permits backward interleaving (e.g. `b`, then A prepends `a` at 0, B concurrently inserts `x` at 0; sibling order can interleave depending tie-break). `Anchor.bias_right` is anchor resolution bias, **not** Fugue `rightOrigin`. Fugue/FugueMax add a second origin/side; FugueMax right-sibling order depends on reverse right-origin list order, not Lamport. Runs make per-character origin semantics nontrivial. | Freeze current ordering for all performance PRs. Add interleaving reproduction tests and decide protocol separately (O16). If adopted, define per-byte/char stable origins, run splitting, wire version/migration, and measure metadata cost (FugueMax larger). Do not claim non-interleaving from Lamport alone. |
| **R2 Version-vector gaps** | VV advances by `max(seq)` while ops may arrive out of order; overclaims unseen seqs. In current concrete targets direct damage is limited, but coverage checks/future range targets/delta sync/GC/ack logic become unsound; `seen` map grows forever. | Implement contiguous applied prefix + pending/range tracking (or enforce contiguous delivery), test seq2-before-seq1 behavior, keep pending outside public VV ([YLA]/[FDE] pending rules). Add actor-uniqueness contract: `u32` actor collisions quick with random assignment; reserve actor 0, or map wire actor IDs to dense document indices / widen before wire freeze. |
| **R3 Undo LWW and ownership** | LWW key `(lamport, actor)` with `>=` actor tie-break is not total for same-actor equal-lamport ops (actor-resume/fencing/split brain), making arrival order matter. Absolute counts (max semantics) differ from additive counters. Owner-scoped acceptance differs from Zed (any replica) and must be deliberate. Local stack/visibility divergence, abort remaining visible in outbox until undo applied, and 300 ms grouping/host-level multi-buffer grouping need explicit semantics. | Make LWW key total (include seq/op id or another immutable tie-break) with permutation tests; retain absolute counts/max semantics; document owner/resume/fencing contract; decide whether to keep append-only undo log for `was_visible(version)`; grouping/time-window is local undo granularity only and must not break replay across replicas. `undo_state` growth needs compaction/history policy. |
| **R4 Tombstone/delete compaction divergence** | Dropping an undone delete op on one replica while another still has it means a future remote redo can reactivate it on one side only; compact currently protects only local stacks/caller pins. Active deletes/fragments retained; no acknowledged-version GC; snapshots not represented in `compact(pins)` unless caller passes pins. | Add two-replica compact+redo convergence test first. Either retain compact tombstone/history, pin all reactivatable deletes, or require acknowledged version/frontier and reject late `undo`/ops under shallow contract. Never let compaction change observable text/snapshots; separate logical op GC from node arena GC. |
| **R5 Snapshot arena ownership / ABA** | `Snapshot` is `{root: u32,...}` into `Doc.nodes`; GC cannot update existing snapshot values. Reusing slots/roots causes old snapshots to silently read new nodes. Arena grows with every path copy; cross-thread reads of arena while writer pushes are a data race. Coarse `Shared` chunks or owned handles are Blood-friendly; per-node atomic RC adds cost and `Shared` is explicit linear RC, not GC. | Choose ownership contract before any slot reuse/GC: registered pins/owned handles with generation checks, or coarse `Shared` immutable chunks, or materialized snapshots. Keep append-only until contract is implemented and tested; test multiple pinned snapshots + stale handle failure + memory drop. |
| **R6 Coalescing vs stable identity/anchors** | Merging fragment text/IDs would break anchors, delete targets, `fragment_exists`, per-edit undo, and snapshots. Blood `str`/`Vec` are value types, not hidden `Arc`; clones copy. | Start with shared text arena + visible piece coalescing/tail buffer that leaves fragments/IDs intact. Only do run coalescing with stable character addressing (immutable run ID + inner byte offset or split map), per-edit spans, explicit split rules; never mutate records reachable from snapshots. Test undo subset/split/anchor/out-of-order before enabling. |
| **R7 Eg-walker / event graph / shallow history scope** | Full Loro/Eg-walker OpLog+DAG+DiffCalculator+shallow cuts is a large architectural change; shallow cuts reject peers concurrent with or dependent on trimmed history and complicate anchors/undo. Weft's direct op CRDT already converges without event replay. | Do not adopt wholesale for performance. Keep current model; if history GC needed, first add acked-vector checkpoints/pins and only then consider shallow cut/event graph with explicit rejection rules and Tyxt protocol agreement. |
| **R8 Wire format/actor IDs not frozen** | No serialization yet; op shape (`concrete targets + VV`), actor `u32` width, snapshot meaning (state vs full history), error/idempotence semantics can become compatibility burdens if frozen accidentally by tests. | Treat op/undo/tx shapes as provisional until Tyxt `PROTOCOL.org`/`ROPE.org` agreement; add boundary validation and round-trip/malformed fuzz before integration; keep public API decoupled. |
| **R9 Incremental tree complexity** | Splice/rebalance and incremental visibility introduce invariant bugs (empty/underfull leaves, stale summaries, wrong split offsets, `last_frag` heuristic, out-of-order hidden fragments). Append-only path copying is simple; general splice must remain iterative and summarized. | Implement invariant checker and full-rebuild oracle first; add underflow/merge tests and instrumentation proving no rebuild; keep rebuild as repair/compaction fallback; tune fanout/leaf caps only with measurements ([Ropes]/[Sys] warn node-size tradeoffs and Blood allocator/guard costs). |
| **R10 Layout/optimization overreach** | Hexane-like columnar engine, generic RRB/finger trees, SWAR/SIMD validation, prefetching, per-node RC add complexity without proven payoff on Weft's small value-semantics rope. `Piece.lines u32`/offset narrowing can overflow if piece/chunk limits are changed or `bytes/lines` exceed `u64`. | Defer to measured P2 experiments; keep overflow checks and explicit `u64` totals; use `std.mem.size_of` and allocation profile before/after; do not hand-roll intrinsics or copy Hexane wholesale. |
| **R11 Snapshot `resolve_at` semantics inconsistency** | Current `resolve` collapses hidden anchors to visible boundary; `resolve_at` resolves hidden-in-snapshot anchors to `0` and does not use full insertion-tree visibility. Callers (cursors/selections/comments) could observe surprising jumps. | Lock current behavior with explicit test/docs now; decide before Tyxt integration whether snapshots should use the same boundary-collapse semantics or `resolve_at` should be documented as visible-pieces-only. Batch/index changes must preserve chosen semantics exactly. |
| **R12 Byte/UTF-8 and line-ending assumptions** | Public offsets are UTF-8 bytes and invalid bytes are allowed intermediate state; rope/editor techniques relying on char boundaries, CRLF normalization, UTF-16 indices, or str slicing would corrupt bytes. `text()` returning `""` on invalid UTF-8 can hide errors. | Keep raw byte pieces/arena, count only `\n` unless line-ending semantics are deliberately versioned; test invalid UTF-8 and multi-byte splits through every new path; expose byte APIs/errors for editor callers. |
| **R13 Batch validation/duplicate edge semantics** | `valid_op` checks shape; duplicate IDs with different payloads are skipped silently; empty transactions/deletes/undo changes allowed; offsets/targets beyond fragment length are clamped. Wire/peer input needs explicit first-wins/identity semantics. | Document and test duplicate-id/different-payload, empty op, out-of-range targets, actor 0, and malformed batch no-mutation rules; validate at wire boundary; keep whole-batch no-state-change guarantee. |
| **R14 File/mmap laziness** | mmap/file-backed leaves introduce external invalidation, epoch/reload semantics, and source lifetime not covered by current API/package capabilities (`caps` lacks `.Fs`). | Defer until rope/storage stable and protocol/epoch contract defined; test with MemFs/temp files and capability updates. |

## 6. Phased PR-sized roadmap

Ordering rationale: establish test/benchmark harness and invariant oracle first;
remove measured waste without semantic change; fix causal/version/undo
correctness before compaction/GC; make mutations incremental and queries
indexed; then address storage coalescing and explicit GC/ownership; keep
ordering and wire changes as separate protocol decisions. Each phase is a
sequence of small PRs with independent exit gates; do not start a later phase's
semantic change while earlier correctness tests are red.

### Phase 0 — Harness, characterization, and baseline recording (test/bench only)

PR-sized work:

1. **Seedable test/property foundation**: convert randomized local-edit and
   multi-replica tests to `test "... " (seed: u64)` with xorshift/LCG seeding,
   deterministic replay output (seed/step), and helper generators; add a
   test-only tree invariant checker and anchor oracle; add regression tests
   documenting current semantics and known anomalies without asserting the
   anomaly as desired (e.g. hidden `resolve_at`, missing parent, current
   interleaving case). Clean vacuous `conditional_assert`/test lint issues.
2. **Benchmark harness scaffold**: add `bench_*` functions/workloads W1–W12
   skeleton (correctness assertions included), keep `bench.blood` `main`; add
   local runner/profile script or documented commands; record repeated baseline
   runs (default/release, LTO/PGO notes) and allocation profile counts in
   docs. Add `@budget` private test helpers for future allocation/copy gates.
   Document `std.mem.size_of` baseline for `Doc`/`Node`/`Piece`/`Fragment`/ops.

Exit criteria:

- `nix develop -c blood check`, `blood test --release`, and seeded runs pass
  (including fixed-seed smoke cases) on baseline; all 28 existing tests plus
  new characterization/invariant tests pass.
- Every randomized test can be replayed with `--seeds`/`--seed`; benchmark
  smoke produces all matrix rows and fails loudly on correctness mismatch.
- Baseline numbers and profiler sites recorded; no implementation change yet.

### Phase 1 — Low-risk allocation, layout, and version-vector correctness

PR-sized work:

1. **Clone/copy cleanup (O8, O9 cheap parts, O12 interval sort)**:
   make `leaf_node`/`internal_node` consume moved Vecs; avoid double clones in
   `append_piece_to_tree`; move ops into outbox/delete storage; `Doc.text*`
   pre-size `Bytes` and use `into_str`; add `from_text`/owned text constructors
   (preserve borrowed APIs/behavior); use `Map.get_view`/indexed lookup and
   skip empty delete/undo scans; no-op fast path in `compact`; replace scalar
   `count_lines` with `std.bytes.count_byte` and interval/child sorting with
   sort+binary insertion only where oracle-equal. Add `@budget`/size/bench
   gates. No ordering/visibility semantic change.
2. **VersionVector + gap tracking (O11)**: implement sorted, in-place VV
   operations with property tests vs Map model; add contiguous applied coverage
   /pending-or-seen tracking so out-of-order seqs do not contaminate VV; test
   seq2-before-seq1 insert/delete/undo/snapshot/coverage cases; define snapshot
   version meaning and actor 0/uniqueness validation. Keep API compatible unless
   a deliberate type/field change is documented; add correctness tests first.
3. **Packed layout/intermediate node storage (O7)**: `Piece.lines: u32` with
   chunk-limit assertions, split leaf/internal storage or node pools, remove
   both-Vec header overhead; flat child/target adjacency or indexed side tables
   where benchmark/profile justifies; metadata/summary invariant tests and
   `size_of` gates. Keep `bytes`/`lines` totals `u64`.

Exit criteria / measurement gates:

- Phase 0 suite plus new VV/gap/invariant tests pass with at least the chosen
  seed count (e.g. 20–50 seeds) in default and release builds.
- `blood profile --alloc` shows identified clone/copy sites eliminated and
  cumulative alloc/copy counts reduced from baseline; per-keystroke/open/
  materialize wall time not regressed beyond repeated-run noise; 12 MB
  materialization does not double-copy unnecessarily.
- `size_of Piece <= 16`, `Node`/arena memory per node reduced or unchanged with
  documented numbers; tree invariant checks pass.
- Out-of-order gap tests demonstrate VV no longer overclaims unseen seqs; no
  convergence regressions.

### Phase 2 — Batch apply, query descent, incremental splices, incremental visibility

PR-sized work:

1. **Batch apply once (O1)**: restructure `apply_remote_ops`/
   `apply_transaction` to validate the batch, apply all state/index changes,
   then rebuild/splice once; add test-only rebuild counter; tests for atomic
   rejection (compare all state fields), duplicate IDs/payloads, parent/delete/
   undo ordering within batch vs sequential. Benchmark W5. (If this lands before
   splice, one rebuild for a batch is already a major win and easy to verify.)
2. **Query descent (O3)**: add tree cursor/seek helpers by cached `bytes` and
   `lines`; rewrite `text_range[_bytes]`, `line_of_offset`, `anchor_at`,
   `delete_local` target collection and snapshot `text_at`/`resolve_at` to avoid
   `collect_pieces`; compare against captured oracle on randomized docs/boundary
   offsets; add `offset_of_line` if needed by Tyxt/tree-sitter; benchmark W6/W7.
3. **Incremental splice + occupancy/underflow (O2)**:
   - 3a. Implement persistent B-tree splice primitives (leaf split/merge/
     borrow, internal split/join, iterative path copy, exact summary
     recomputation) with tree invariant checker and full-rebuild differential
     oracle. First route `insert_local`/`delete_local` through splice (append
     remains path-copy); add boundary/fuzz/snapshot tests; benchmark W3/W4.
   - 3b. Add dirty-fragment/visibility update path and incremental delete-
     interval maintenance (O12) so `apply_delete`, `apply_undo`, `undo`,
     `redo`, `abort_transaction`, remote ops update only affected fragments/
     pieces; maintain true `last_frag` without heuristic; extend invariant/
     snapshot/oracle tests; assert zero rebuilds on normal paths.
4. **Batch + splice integration** if 3 landed after 1: remove per-op rebuild
   inside batches (batch collects touched fragments and applies once), verify
   single/zero rebuild counter and W5 scaling.

Exit criteria / measurement gates:

- Query tests match `collect_pieces` oracle on randomized/boundary/snapshot/
  invalid-UTF8 docs; query allocations independent of document size; W6/W7
  timing flat with P.
- Tree invariant oracle passes after every randomized operation; snapshot
  roots created at every step remain valid; deep-chain and underflow/merge cases
  pass.
- Rebuild counter: normal single edit/delete/undo/remote op = 0 rebuilds;
  batch = at most one state materialization (or zero incremental updates); no
  O(F) visited-fragment count for point edits.
- W4/W5 improve directionally and pass correctness; nodes allocated per edit
  bounded by height/splits; 1M-line random edit time no longer scales with F.
- Existing typing/open/materialize wall gates hold; no allocation/copy
  regression vs Phase 1.

### Phase 3 — Indexed anchors and coalescing/string storage

PR-sized work:

1. **Indexed anchor resolution + batched APIs (O4)**: add fragment→current
   position/leaf index maintained by splice/splits (or summary-based
   resolution), implement `resolve_many`/`anchor_at_many` sorted batch
   resolution; preserve all anchor bias/hidden/missing-parent/snapshot
   semantics; exhaustive oracle and seeded random-anchor tests; benchmark W6;
   ensure dropped index does not change tree invariants.
2. **Shared text arena + visible-piece coalescing + tail buffer (O6)**:
   first move fragment text storage to append-only chunked byte arena with
   immutable ranges (fragment/op IDs unchanged), coalesce adjacent visible
   same-buffer pieces at emission/leaf level, add bounded typing tail buffer if
   benchmark warrants; keep byte-exact slicing and snapshot validity; tests for
   run splitting/deletion/anchors/undo/snapshots/invalid UTF-8 and tail flush
   semantics; benchmark W2/W3/W10.
3. **Content/run coalescing with stable character IDs and per-edit spans
   (O5)**: only after O6 measurements and stable-ID design review. Add run
   record/span representation with immutable character addressing, per-edit/
   transaction ranges, and split-at-anchor/delete/undo boundaries; preserve all
   external fragment/edit semantics as specified in §3.2 (or define explicit
   new identity/API/wire version). Run full coalescing test/fuzz suite,
   incl. remote out-of-order and snapshots; benchmark long-session memory and
   sequential typing.

Exit criteria / measurement gates:

- Anchor oracle: indexed/batched resolution equals exhaustive DFS for every
  tested anchor (all biases, hidden, boundaries, missing parent, children at
  offset, snapshots); resolving 1k anchors does not visit all F; benchmark
  anchor resolution improved and allocations bounded.
- Storage/visible coalescing: documents/anchors/undo/delete/snapshots/tests
  identical to pre-change oracle; 10k sequential typing node count drops
  substantially (target: at least ~10× fewer arena nodes from 41,496 baseline;
  track run/edit/fragment counts separately), per-keystroke allocation/copy
  count drops; 12 MB open/materialize not regressed.
- If content-run coalescing is enabled: coalescing on/off differential tests
  pass, all anchor-before/after-split and per-edit undo/delete subset tests
  pass in debug/release/fuzz; long-session memory/node bound documented and
  met; protocol/wire identity decision recorded.

### Phase 4 — Undo/LWW semantics, logical compaction, snapshot-aware arena GC

PR-sized work:

1. **Undo/validation semantic hardening (O10)**: make LWW order total (include
   seq/op identity or documented tie-break) with same-actor equal-lamport
   permutation tests; validate/document empty/malformed/duplicate payload
   semantics; fix any owner/resume edge cases; add nested transaction/empty
   transaction/abort/redo-clear tests; decide whether to retain append-only
   undo history for `was_visible(version)`/`edits_since` (only if required by
   Tyxt diffs/history) with replay-oracle tests and memory gate.
2. **Compaction correctness and pins (O13 logical part)**: resolve R4 first
   with failing two-replica compact+future-redo test; define pin model
   (caller edits, undo/redo, snapshots/anchors/annotations, acknowledged
   version vectors/frontiers); either retain/reactivate-safe records or enforce
   acknowledged/shallow rejection; make compact no-op fast path and target-index
   rebuild incremental; tests for active/inactive/pinned/snapshot-pinned,
   idempotence, snapshots unaffected, convergence with differing compaction
   states; benchmark W9.
3. **Snapshot ownership + arena GC (O14)**: choose and document contract from
   §3.6; implement pinned root/generation handling or coarse shared arena
   chunks / materialized boundary; mark-and-compact live reachable nodes
   remapping current/pinned roots; reject stale handles loudly; tests with
   multiple snapshots across all mutation types, compaction after snapshots,
   memory/node drop, stale access; benchmark W8/W9/W10 memory. Do not reuse
   roots without generation/ownership safety.
4. **History/fragment/tombstone GC (if required by Tyxt)** (O13/O15):
   only after acknowledged-version/pin contract and wire format; shallow
   checkpoint cuts with explicit concurrent/old-op rejection, anchors/fragments
   over frozen base, pins; property tests and memory gates. If Tyxt's snapshot-
   at-version-marker + live-op-tail protocol is sufficient, keep this smaller
   and skip event-graph/Eg-walker machinery.

Exit criteria / measurement gates:

- All undo permutation/tie/owner/transaction tests pass across seeds; LWW is
  deterministic independent of arrival order; validation never mutates state on
  rejection.
- Compact+redo convergence test passes for two replicas with asymmetric
  compaction; compact changes neither text/lines nor any snapshot; pinned
  records retained; deletes/nodes/bytes dropped measured in W9; no-op compact
  allocates/clones ~none.
- Arena GC: after compact with K pinned snapshots, live node count is bounded
  by live text + snapshot deltas, memory/RSS drops from baseline, repeated GC
  stable; all pinned snapshot texts/anchors unchanged; stale snapshot access
  fails loudly (not silently wrong).
- If history GC is added: shallow/acked rejection tests and pin tests pass;
  docs state concurrency/epoch limitations.

### Phase 5 — Deferred semantic/protocol/platform work (only on demand)

- **Fugue/FugueMax ordering (O16)**: separate protocol-versioned PR after
  interleaving tests and per-character/run-ID design; do not mix with
  performance PRs. Decision needed from Tyxt protocol before implementing; if
  declined, document current RGA-like backward-interleaving limitation.
- **Wire/serialization + actor table (O17)**: agree schema with Tyxt
  `PROTOCOL.org`/`ROPE.org`; implement encode/decode, snapshot/state-vs-history
  marker, validation and malformed fuzz; operational benchmark W13. Required
  before integration, not before Phases 1–4.
- **mmap/file-backed leaves (O18)**: after rope storage/ownership stabilizes;
  add `.Fs`/capability support, epoch invalidation, MemFs/file tests, open/RSS
  benchmarks.
- **Event graph/Eg-walker/shallow snapshots (O15)**, **background `Shared`
  snapshot readers (O19)**, **Hexane/columnar, RRB/finger trees, prefetch,
  hand-rolled SIMD UTF-8 validation**: only with an explicit measured
  bottleneck and ownership/safety contract; otherwise keep simple rope/storage.
- **Cross-platform verification**: Linux arm64 and macOS arm64 build/test/bench
  checks before claiming platform coverage.

## 7. Practical checklists

### 7.1 Must-have tests before/after any future PR

- Run `blood check`, default/dev tests, `--release` tests, seeded randomized
  tests (`--seeds`), and relevant benchmark correctness assertions.
- For every new edit/visibility/storage path, run tree invariant checker after
  operations and compare against oracle/reference; include empty doc, offset
  0/end, whole-doc delete, invalid UTF-8 split, hidden anchor, snapshot before
  and after.
- For every semantic/identity change, add failing characterization/property
  test first; replay with printed seed; update README/xHANDOFF semantics only
  after decision.
- For every optimization, record before/after deterministic counters
  (allocs/copies/rebuilds/visited nodes/nodes allocated) plus repeated wall
  timings and RSS; never gate solely on a single noisy run.
- Do not introduce a semantic behavior change (ordering, LWW tie, VV
  meaning, hidden `resolve_at`, compaction retention) inside a perf PR.

### 7.2 Suggested new test names (non-exhaustive, grouped by contract)

`typing_run_preserves_per_edit_undo`, `anchor_survives_coalesce_split`,
`delete_inside_coalesced_run`, `coalesced_remote_out_of_order_converges`,
`splice_invariants_under_random_edits`, `splice_snapshot_stability`,
`visibility_toggle_hidden_anchor_boundaries`, `seq_gap_delete_coverage`,
`seq_gap_snapshot_version`, `version_vector_gap_property`,
`same_actor_lww_tie_permutations`, `compact_then_remote_redo_converges`,
`pinned_snapshot_survives_arena_gc`, `stale_snapshot_fails_loudly`,
`batch_rejection_leaves_no_mutation`, `batch_single_rebuild`,
`query_descent_matches_collect_pieces`, `resolve_many_equals_single`,
`newline_count_edge_bytes`, `size_and_budget_gates`,
`fugue_forward_backward_interleaving` (characterization until R1 decision).

### 7.3 Explicit “do not” list from research

- Do not treat `Anchor.bias_right` as Fugue right origin; do not mix ordering
  semantic change with performance changes.
- Do not derive `seen` or delete coverage from a VV advancing over gaps.
- Do not merge fragment/run IDs or mutate text/IDs behind snapshots, anchors,
  delete targets, or in-flight ops without stable character addressing.
- Do not drop tombstones/fragments/delete ops without pins and an explicit
  acknowledged/shallow contract; do not assume local undo/redo pins cover
  remote future redo.
- Do not implement node arena GC with plain root-index reuse or while snapshots
  are unowned; do not let snapshots silently read another generation.
- Do not copy Yjs GC-without-history or Loro/Eg-walker/Hexane wholesale; keep
  Weft's byte-exact, snapshot-valid, owner-scoped semantics unless deliberately
  changed with a protocol decision.
- Do not assume Blood `.clone()` is cheap like Rust `Arc::clone`; verify with
  `--alloc` and `@budget`.
- Do not call the 239 ns/key append benchmark a general-edit claim; gate random
  edits, remote batches, anchors, queries, snapshots, and memory separately.
