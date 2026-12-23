# Weft handoff — CRDT rope in Blood

Weft is the standalone, open-source CRDT rope library for Tyxt (MIT). The
working name during design was `tyxt-rope`; the generic project name is now
**Weft**. Keep the rope API decoupled from Tyxt editor concepts: Tyxt is the
first consumer, not a dependency.

Reference spike implementation and evidence (same machine):

- Repo: `/home/tommy/Projects/tyxt`
- Spike source/tests/bench/README: `/home/tommy/Projects/tyxt/spikes/tyxt-rope/`
  (`rope.blood`, `rope_tests.blood`, `convergence_tests.blood`, `bench.blood`,
  `package.blood`, `README.md`; committed at `de2ef37`, docs in `691a406`).
- Design and locked context:
  `/home/tommy/Projects/tyxt/ROPE.org`,
  `/home/tommy/Projects/tyxt/DESIGN.org` §2/§4/§6/§11/§12/§15,
  `/home/tommy/Projects/tyxt/PROTOCOL.org` §4/§9.
- Toolchain: Blood 0.0.20 pinned in `flake.nix` (the flake patches Linux
  binaries and reseals `std-store` from the matching Blood source, so
  `nix develop` provides a working `blood`). Tested host: Linux x86_64,
  clang 21. The flake targets aarch64-darwin, x86_64-linux, aarch64-linux;
  arm64 was not exercised. The current `flake.nix` description still says
  Tyxt and `.gitignore` has leftover `spikes/tyxt-lua/...` paths from the
  scaffold copy — clean those when setting up the package.

## What the spike proved (14/14 tests passing)

Test command in the spike package: `blood test` (with `caps: [.Clock, .Stdio]`
and `test_caps: [.Clock]`). Covered:

- empty doc, append/middle insert, visible byte length, newline/line count,
  UTF-8 byte offsets;
- randomized local edits against a `Vec<u8>` oracle (fixed-seed LCG, 120
  steps);
- concurrent inserts at the same anchor converge regardless of delivery order;
- delete-vs-concurrent-insert inside the deleted range survives and converges
  (`abcdef`, delete `[2,4)`, concurrent insert `XY` at 3 → `abXYef` on both
  replicas);
- owner-scoped undo/redo across two actors converges; actor A's undo does not
  touch actor B's edit; concurrent redo of disjoint edits commutes;
- three replicas with inserts, deletes, undo and redo delivered forward,
  reverse and interleaved converge to identical text, line count and anchor
  resolutions;
- snapshots remain stable while the document appends/edits;
- basic compaction with pinning (only inactive/unprotected deletes drop);
- 1,000,000-line / 12,000,000-byte open, line index and text length.

Benchmark baseline (Linux x86_64, Blood 0.0.20 release build, 3 runs):

```
open_1m_lines_ms=1 withinBudget=true
type_10000_chars_total_us=2393..2783 per_keystroke_ns=239..278
materialize_12mb_ms=1
fragments=10001 nodes=41496
checks_ok=true
```

That is a 12 MB, 1M-line document in one fragment, then 10k sequential append
characters through the incremental B-tree append path (each character is a
separate fragment — no coalescing yet). General non-append edits rebuilt the
rope from all fragments, so this is not a general-edit latency claim.

## Spike data model and mechanics (what worked)

- **IDs / clocks**: `ActorId = u32`, `Lamport = u64`, `Seq = u64`.
  `FragId { actor, seq }`, `EditId { actor, seq }`. Spike uses a single
  `next_seq` per actor for inserts, deletes and undo records; lamport increments
  locally and `max`es on remote apply.
- **Fragment**: immutable inserted text + `FragId`, edit id, parent `Anchor`,
  lamport. Fragments are never mutated/deleted (except future compaction).
- **Anchor**: `{ frag: Option<FragId>, offset: u32, bias_right: bool }`.
  `None` anchors the virtual root. Anchors resolve against visible pieces;
  bias chooses before/after children inserted at the same fragment offset.
- **Insertion ordering**: insertion fragments form a tree under their parent
  anchor. Children at the same parent offset sort by
  `(lamport desc, actor desc, seq desc)`; DFS emits text/anchors deterministically
  and out-of-order delivery works because the tree is recomputed from parent
  refs. Concurrent insertions at one anchor are deterministic.
- **Delete op**: stores concrete target spans `{ frag: FragId, start, end }`
  captured from the visible text at creation plus the deleter's
  `VersionVector` (actor → highest seq). A fragment/range is tombstoned by an
  active delete only if the delete's version vector covers the fragment's
  creation `(actor, seq)`. Thus a delete does not tombstone a concurrent insert
  it never saw; a later delete containing unseen target fragments works when
  they arrive. Note: this concrete-span op differs from `ROPE.org`'s draft
  `targets: [{anchor, len}]`; reconcile the wire/API shape deliberately.
- **Undo visibility**: no mutations/erasure. `UndoOp` carries per-`EditId`
  absolute counts ordered by LWW `(lamport, actor)` (ordered logs in the doc
  say highest lamport; spike tie-breaks actor). Insertion is visible iff its
  undo count is even and no active delete covers it; deletion is active iff its
  undo count is even. Local undo/redo pops/pushes transactions on that actor's
  stacks and emits replicated `UndoOp`s; a new local transaction clears redo.
  Only the owner of an edit should toggle it (spike relies on local stacks but
  does **not** validate owner on remote `UndoOp`).
- **Visible rope B-tree**: arena (`Vec<Node>`) of leaf/internal nodes; leaves
  hold `Piece { frag_idx, start, end, lines }`; internal nodes cache summed
  visible bytes/newlines. Append path-copies nodes into the arena and splits
  leaves (32 pieces / 16 KiB) / internal nodes (16 kids). `Piece` chunks split
  long fragment ranges at 4 KiB. Node/piece metadata gives O(1) root byte/line
  totals. Node/index sharing works because arena nodes are never mutated after
  creation. Snapshots are just `{ root, bytes, lines }` indices into the arena;
  appending later preserves old roots.
- **Compaction (basic)**: drops a `DeleteOp` only when it is inactive (undone)
  and its edit id is not in live undo/redo stacks or caller-supplied pins;
  rebuilds the rope if anything was dropped. No general tombstone GC or memory
  reclamation yet.
- **Outbox**: local ops (`apply_insert`/`apply_delete`/`apply_undo`) are pushed
  to `Doc.outbox`; `take_outbox` drains them for tests/sync.

Read `spikes/tyxt-rope/rope.blood` for the exact prototype (~980 lines).

## Known spike shortcuts, bugs and missing pieces (fix in Weft)

Do not promote the spike as-is. Specific issues seen while writing it:

1. **General edits are O(F²) rebuilds.** Only sequential local append is
   incremental. `insert_local`, `delete_local`, `undo`, `redo`, remote ops and
   `insert_local` anchor location rebuild by scanning all fragments
   (`collect_children` scans every fragment per node; recursive DFS; piece list
   collection) and rebuilding the whole B-tree. Need incremental split/merge/
   update for arbitrary edits, deletes toggling visibility, undo and remote ops.
2. **B-tree never deletes or balances beyond append splits.** Deletes only hide
   at rebuild; no leaf/internal merge or rebalancing; arena grows with every
   path copy and never reclaims old nodes. 10k appends produced 41,496 nodes.
   Decide whether Weft uses arena snapshots with explicit GC/compaction or
   Blood `Shared<T>`/atomic-RC nodes (Tyxt design mentions Arc-shared CoW;
   Blood has no hidden RC; evaluate). Set memory budgets and measure.
3. **Snapshot is only a tree root.** It does not capture fragments, delete ops,
   version vector, undo/visibility state or op history; no serialization of
   snapshots/ops/undo records. `text_at` uses current `doc.frags` (new arrays
   later could break root reuse assumptions). Also no chunking/encoding for
   reconnect.
4. **Anchor resolution is O(pieces) and anchor creation scans all pieces.**
   `resolve` and `locate_anchor` collect/iterate all pieces; needs indexed
   anchor/fragment lookup and range queries for cursor/selection/proposal use.
   Bias behavior is only lightly tested; deletion/hidden-target resolution
   semantics are not fully specified.
5. **Deletion visibility scan is O(F × D).** Every rebuild scans every delete
   and target for every fragment; needs indexed delete/tombstone coverage in
   tree/fragment metadata, plus efficient merging of overlapping targets.
6. **`last_frag` heuristic is fragile.** `rebuild` picks the last visible
   piece's fragment (or last fragment index if none visible), which can be
   wrong if the tail is tombstoned or fragments have children; local append
   chains depend on it. Maintain the true last-in-sequence fragment via the
   tree, not a heuristic.
7. **No coalescing.** 10k typed chars produced 10k fragments/41k nodes. Tyxt
   requires typing-run coalescing while keeping per-transaction/edit undo ids
   and anchor splits correct. Design how a run holds multiple edit ids/ranges
   and how splits/coalescing interact with snapshots, anchors and undo; measure
   memory under long sessions.
8. **Transactions are minimal.** Local API creates one single-edit transaction
   per call; no explicit multi-op transaction boundary, batch apply, atomic
   rollback/abort, or multi-buffer transaction groups. Tyxt needs multi-edit/
   multi-selection commands and proposal apply as one reviewing-actor
   transaction spanning buffers (one undo entry; one undo/redo covers all
   buffers), with stable per-op edit ids.
9. **Validation/owner rules are incomplete.** Remote `UndoOp` is not checked
   against edit ownership; insert/delete op validation (actor seq/lamport,
   parent anchor existence, duplicate ids, idempotence under replay, malformed
   spans) is minimal. Spike's `seen` map is keyed by `EditId`; need exact op
   identity/idempotence including transactions and undo record IDs. Undo LWW
   semantics for concurrent same-edit toggles should match the documented rule
   and be property-tested.
10. **Op/target schema and version vectors need a deliberate API/wire contract.**
    `DeleteOp` currently stores resolved fragment spans + version vector, while
    `ROPE.org` sketches anchors+len targets. Decide canonical op representation,
    anchor resolution at creation/apply, scope of version vectors, and
    serialization compatible with Tyxt protocol (MessagePack/JSON shapes still
    open in Tyxt `ROPE.org`/`PROTOCOL.org`).
11. **Compaction/pinning is incomplete.** Only drops inactive delete ops not in
    local undo/redo/pins. Missing acknowledged-version-vector tombstone GC,
    text/delete retention while undo/history/comments/proposals/anchors need it,
    anchor lifetime/pin policy, snapshot/cache pinning, persistent-undo opt-in
    interaction, memory reclamation, and metrics. Spike `mark stale`/review
    proposal anchors may need lookup after compaction.
12. **No mmap-backed file leaves / lazy loading / encoding support.** File open
    copies the whole source into one owned `str` fragment and immediately
    chunks it into pieces. Tyxt targets instant 1M-line open and large-file
    memory behavior: design mmap-backed leaves (or source-backed ranges),
    lazy loading, invalidation on disk change, and explicit external-reload/
    epoch semantics (system actor or replace-all ops).
13. **Minimal index/query API.** Only `text()` (full materialization),
    `byte_len`, `line_count`, `resolve`, local edit methods. Missing byte/
    char/line conversions, line index queries, range/slice/iteration of visible
    chunks, decoration/overlay range APIs, selection-friendly anchor creation,
    find/search hooks, `char` metadata if needed (ROPE mentions visible chars
    and newlines; spike caches bytes/newlines only).
14. **UTF-8/UTF-16 specifics.** Buffers are UTF-8 bytes and positions are byte
    offsets; spike tests byte offsets but has no char/grapheme helpers. Host
    core owns UTF-8 validation/grapheme/display width; Weft should define what
    byte offsets/slices guarantee and keep source bytes intact (including
    invalid bytes during intermediate edits if applicable).
15. **Memory/GC accounting.** Arena grows monotonically; no `Debug`/stats for
    fragments/deletes/nodes/bytes; `Node`/`Fragment` clones deep-copy Vec fields
    in places (`node.clone()`), which is a hidden performance cost; `String`/
    `Vec` copies in `frags`/ops. Need profiling and budget checks.
16. **Recursion depth.** DFS over fragment children and rope traversal is
    recursive; deep insertion chains (e.g. typing a chain of nested anchors)
    can overflow the stack. Need iterative traversal or bounded recursion.
17. **No full property/fuzz suite.** Only one fixed-seed local model test and
    three-replica deterministic scenarios. Need randomized multi-replica op
    generation, interleavings/partitions, duplicate/reordered delivery,
    arbitrary anchors/undo/delete cases, and shrinking/model checks (Tyxt uses
    `pkg/verify`? Blood `blood test --fuzz`/verify could help). External
    Loro/yrs/Zed runs were not done; use as oracles only, no runtime dependency.
18. **No persistence/reconnect handshake.** Tyxt sync is snapshot at a version
    marker + ordered live ops, no general anti-entropy/durable op log. Weft
    needs snapshot/op encoding, version-marker semantics, and pending-op replay
    support in coordination with Tyxt protocol (not in this spike).
19. **No locking/thread model.** Single-writer replica per actor; server/client
    ownership and thread affinity are external. Document what Weft guarantees
    (single-threaded replica handle, immutable shared snapshots) and decide
    whether snapshots can cross threads/processes.
20. **Bench coverage is narrow.** Only 1M-line open, 10k append, full
    materialization. Need random edits, delete/undo, anchor resolution, line
    queries, multiple selections, large file open with mmap, snapshot/copy cost,
    compaction, memory, and multi-replica apply.

## What Tyxt needs from Weft before integration

Locked context in Tyxt (don't reopen unless real problem):

- **Editor**: server + clients hold replicas; clients edit local replica and
  send CRDT ops; canonical server state in Tyxt; no durable CRDT op log;
  subscribe/reconnect = snapshot at version marker + ordered live ops; no
  general anti-entropy.
- **Actors**: each client/UI window and agent session is a single-writer actor;
  server packages/system actors also edit; actor resume/fencing handled outside
  Weft, but ops/ids/lamport/seq state must resume cleanly.
- **Text semantics**: UTF-8 byte offsets at API/host boundary; multiple
  selections always; anchors are stable cursor/selection/mark/comment/proposal/
  decoration positions; visible line index in node metadata.
- **Transactions/undo**: per-actor linear undo/redo stack; owner-scoped
  visibility undo (undo/redo toggles only own transaction's ops via replicated
  undo records); concurrent undo/redo by different actors commutes; new local
  transaction clears actor's redo; reverting another actor's edit is a new
  compensating transaction, not shared undo; optional persistent undo is future
  opt-in (must not complicate baseline).
- **Review/proposals**: review hunks are anchored ranges with base version
  vectors/digests; accepted hunks apply atomically as one reviewing-actor
  transaction (possibly cross-buffer), one undo entry; stale validation and
  audit provenance handled at Tyxt layer but Weft must expose transaction
  grouping/stable edit ids/op application and anchors.
- **Performance targets**: warm startup < ~100 ms, keystroke < ~10 ms on large
  files, instant open of 1M-line files, background search/indexing no UI
  blocking, smooth streaming; memory bounded/compaction.
- **Pinning/compaction**: live undo/redo, review comments/proposals, active
  selections/anchors, snapshots/caches must keep needed tombstones/text alive;
  sessions are long-lived; compaction/GC policy must be explicit.

## Suggested Weft library shape (for the next agent to refine)

Keep it a reusable Blood library, not Tyxt-shaped:

- Plain data types and free functions/methods per Tyxt/Blood style; hide
  internal representation. Public vocabulary likely:
  - `ActorId`, `Seq`, `Lamport`, `FragmentId`, `EditId`, `TransactionId`,
    `VersionVector`, `Anchor`/`AnchorBias`, `Op`/`Transaction`, `UndoRecord`,
    `Snapshot`, `Rope`/`Replica`, config/memory stats.
  - Clone/new/open from text or file source; `open_file`/mmap source eventually.
  - `text`, `byte_len`, `line_count`, byte/char/line queries, visible range/
    iterator.
  - local ops: `insert(anchor/offset, bytes)`, `delete(range/anchor spans)`,
    explicit transaction begin/commit/abort/batch; remote `apply(op/ops)`;
    idempotence/out-of-order behavior; outbox/ops access.
  - anchors: `anchor_at(offset,bias)`, `resolve(anchor)`, fragment/offset
    anchors; deletion/bias semantics documented.
  - `undo(actor)`, `redo(actor)` emitting/returning replicated undo records;
    local stacks; optional transaction identity.
  - `version_vector`, `snapshot`, restore/serialize; `apply_remote`.
  - `compact(pins/acked versions)` with metrics.
- Decide and record:
  - concrete wire/op schema + anchor representation + delete target encoding;
  - B-tree arity/leaf sizing/rebuild/merge strategy + CoW allocation model and
    whether snapshots use arena roots or `Shared<T>`;
  - coalescing representation for typing runs with per-edit undo/anchor splits;
  - snapshot serialization/chunking/version marker semantics;
  - compaction/retention/pinning API;
  - test/benchmark matrix and model-checking/fuzz harness;
  - thread/replica ownership and API boundary (Buf/Rope trait vs plain API).
- Port spike tests as a starting corpus, then expand with proper property/
  fuzz tests and multi-replica randomized delivery. Keep the reference 1M-line
  and 10k typing benchmarks plus additional random-edit/delete/undo/anchor
  benchmarks; measure memory/allocations and node/arena growth.
- Run external Loro/yrs/Zed comparisons as oracles only if useful; no runtime
  dependency baseline.
- Coordinate with Tyxt docs (`ROPE.org`, `PROTOCOL.org`, `DESIGN.org`) when
  deciding wire/op/undo/snapshot schemas and compaction/pinning contract; do
  not invent Tyxt protocol details inside Weft without updating/agreeing with
  Tyxt design.
- Platform verification: Linux x86_64 only so far; run on Linux arm64 and
  macOS arm64 eventually (Blood targets all three).
