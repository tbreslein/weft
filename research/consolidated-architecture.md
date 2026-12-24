> **Status: historical design reference.** This note was written before the
> current optimization/correctness pass. Current implementation state, API, and
> benchmark numbers live in `../README.md` and `../HANDOFF.md`. Line numbers,
> baseline metrics, and file layout references below may be stale. Use this
> document for deferred architecture ideas and invariants, not as current API
> documentation.

# Consolidated architecture and optimization plan for Weft in Blood

Consolidates `01-zed.md` through `06-blood-capabilities.md` with the current
`README.md`, `HANDOFF.md`, `weft.blood`, tests and benchmark. Scope: design
spec and migration path only; no implementation files changed.

## 0. Executive summary

Weft already has the right high-level shape: immutable fragments, a deterministic
insertion tree, concrete delete spans + causal coverage, replicated owner-scoped
undo counts, and a persistent append-only arena B-tree for visible text. The
problems are **how work is scheduled and indexed**, not the CRDT vocabulary:

1. Only `append_local` is incremental. Every other local edit, remote op,
   delete, undo/redo and transaction op calls `rebuild()` in O(F + P); a batch of
   N ops does N rebuilds.
2. One keystroke is one `Fragment`, one owned `str`, one piece, one child-map
   entry, one undo entry and ~4 path-copied nodes. 10k typed chars leave
   `fragments=10001`, `nodes=41496`.
3. Queries (`text_range`, `line_of_offset`, `anchor_at`, `delete_local`,
   `resolve`, `resolve_at`) flatten the tree or traverse all fragments O(F/P);
   anchor/fragment/delete lookup is linear or hash-map-with-clone based.
4. `VersionVector` advances to `max(seq)` across gaps, which can make a later
   delete claim coverage of an unseen out-of-order op. `vv_set` also allocates a
   new vector on every update.
5. Clones dominate the profile: 125.3K allocations / 134 MiB in the benchmark,
   including duplicate `leaf_node`/`internal_node` clones, 3 text copies per
   paste, per-node `Vec` headers, and `Map.lookup` cloning `Vec` values.
6. Arena nodes and unreachable fragments/delete records are never reclaimed;
   `Snapshot` is a raw root index with no lifetime/pinning contract.

### Recommended priority summary

| Priority | Change | Main complexity win |
|---|---|---|
| **P0-1** | Gap-safe versioning: sorted in-place VV + per-actor observed range set for duplicate/delete coverage | Correctness; O(A) alloc/copy per op removed |
| **P0-2** | Batch/transaction staging, single flush/rebuild; hot-path clone/allocation cleanup | Batch O(N(F+P)) -> O(N + F + P) or O(N log P); ~50-80% alloc cut |
| **P0-3** | Order-statistic B-tree `split`/`concat`/`splice`, split/merge/borrow, tree-native seek/query | local edit O(F+P) -> O(log P + touched); queries O(P) -> O(log P + output) |
| **P0-4** | Append-only text arena + compact fragment records (IDs/anchors unchanged), `Piece` 16 B | Remove 1 str alloc per char and 2-3 copies per paste |
| **P0-5** | Cached per-fragment merged hidden intervals + dirty visibility update; local delete splices directly | delete/visibility O(F*D) -> O(dirty fragments + touched pieces) |
| **P1-1** | Flat pooled B-tree nodes and compact SoA fragment/run storage; tuned arity/chunk | Remove 2 Vec headers/node; lower node count/cache footprint |
| **P1-2** | Typing-run coalescing with per-edit bounds and stable FragmentId/EditId mapping | ~10k fragments/pieces -> tens/hundreds of runs, pieces; preserve anchors/undo |
| **P1-3** | Indexed anchor/fragment/delete placement (order keys + per-fragment segment map + per-actor range index) | `resolve`/anchor/delete/undo/remote incremental O(log F + log P) |
| **P1-4** | Compact range/undo state and transaction ranges (respecting owner/LWW rules) | Fewer map entries/allocations; versioned visibility query possible |
| **P1-5** | Snapshot pin/root-slot contract + mark-copy arena compaction; delete GC with ack+pins | Bounded node/delete memory; snapshots survive compaction |
| **P2-1** | Fugue/FugueMax ordering evaluation and protocol-versioned migration | Fixes backward interleaving; **changes convergence/wire** |
| **P2-2** | Shallow checkpoints/history truncation + serialization schema | Reconnect/snapshot size, safe tombstone/text GC |
| **P2-3** | Coarse `Shared` arena chunks for workers, mmap text chunks, marks/Peritext, SIMD/columnar encodings | Cross-thread reads, lazy file leaves, rich annotations, wire size |

**Do not change in P0/P1:** insertion-tree ordering semantics, owner-scoped undo
validation, concrete delete targets, `Anchor` representation, or hidden-anchor
resolution behavior. Those are protocol/convergence surface; change only with
explicit tests and a schema/version decision.

---

## 1. Baseline facts that constrain the design

- Blood 0.0.20 has value semantics, no GC, no hidden refcounts. `Vec`/`Box`/`str`
  are 24-byte headers; `.clone()` is a deep copy. `std.Map` is a 16-lane SIMD
  SwissTable with deterministic unseeded hashing; `Map.lookup`/`get` clone the
  value unless `get_view` or `for_each` is used. `Shared<T>` is linear atomic
  RC, not a transparent Arc or copy-on-write tree. `str` slices with owned type
  copy; `Bytes.into_str` transfers without copying while validating.
- `std.bytes.count_byte` is a SIMD byte counter; `find_byte`/`find`/swar helpers
  and `std.mem.Arena` (provide-region scratch) exist. `@derive(std.SoA)` exists.
- Current baseline hot types: `Node` 72 B (two `Vec` headers, one unused),
  `Piece` 24 B, `Fragment` 96 B, `Anchor` 32 B, `InsertOp` 112 B, `Op` 120 B
  (max variant), `Doc` 920 B (5 maps + 8 Vecs).
- Baseline benchmark: 1M lines/12 MB opens in 1 ms; 10k sequential appends take
  ~2.4 ms (~239 ns/keystroke) but allocate 10,001 fragments and 41,496 nodes.
  `blood profile --release --alloc`: 125.3K allocs, 134 MiB cumulative, 82.2K
  buffer copies, regime allocator-bound. This is an append-only number; general
  edits/remote/undo currently rebuild the rope in O(F + P).

### Existing invariants that must be preserved

1. **Convergence/order:** fragments form a tree under parent `Anchor`; children
   sort by parent offset ascending, then `(lamport desc, actor desc, seq desc)`;
   DFS emits parent text around children. Out-of-order children may live under a
   missing parent and become visible when the parent arrives.
2. **Anchors:** `Anchor { frag: Option<FragmentId>, offset: u32, bias_right }`.
   `bias_right` resolves after children inserted at that fragment offset,
   `bias_left` before. Anchors inside hidden/deleted text collapse to the visible
   boundary before hidden text. `resolve_at` currently resolves hidden anchors to
   `0` instead (documented discrepancy, see §8).
3. **Deletes:** `DeleteOp` stores concrete `{frag, start, end}` spans captured
   from visible text plus the creator's causal version. A fragment range is
   hidden iff an active delete (even undo count) covers the target fragment's
   creation id. Concurrent inserts not named by a target survive; a delete
   arriving before its target works when the target arrives.
4. **Undo/redo:** replicated owner-scoped absolute counts ordered last-writer-
   wins by `(lamport, actor)`; only edits owned by `op.actor` accepted; invalid
   ops are rejected without being marked seen. A new local transaction clears
   redo. Transactions group edits for undo; abort emits a replicated undo record
   hiding its edits.
5. **Snapshots:** immutable value `{root, bytes, lines, version}` referencing the
   append-only node arena; old roots stay valid while old nodes are never removed
   or mutated and fragments are never mutated/deleted.
6. **Byte-exactness:** public offsets are UTF-8 byte offsets; source bytes may be
   temporarily invalid UTF-8 and must be preserved by byte APIs. Do not enforce
   char-boundary splits in pieces/chunks.

---

## 2. Target architecture

Keep the logical CRDT layer and visible layer separate, with a mutable
current-document placement index over an immutable-visible tree:

```
Doc
 ├─ truth/op layer
 │   ├─ text arena (append-only chunks) + Fragment/Run records
 │   ├─ insertion/order metadata (parents, lamports, children adjacency)
 │   ├─ deletes + targets + observed version sets
 │   ├─ undo/redo state (owner-scoped LWW) + local transaction stacks
 │   ├─ known/seen range set + contiguous VersionVector
 │   └─ op/transaction indexes (dense edit/fragment/delete lookup)
 ├─ visible layer
 │   ├─ persistent order-statistic B-tree of visible segments/pieces
 │   ├─ cached visible bytes/lines per node; persistent roots for snapshots
 │   └─ root-slot table (optional P1) for snapshot/pin compaction
 ├─ mutable placement index (current doc only)
 │   ├─ order keys per segment; fragment/run -> segments
 │   ├─ fragment/run -> text span and edit bounds
 │   └─ dirty-fragment/visibility cache
 └─ outbox / staging state
```

### 2.1 Versioning types

```blood
// Sorted by actor, binary-search get; seq is the contiguous observed prefix
// from 1 (a snapshot/sync claim must not hide gaps).
pub struct VersionVector {
    entries: Vec<(u32, u64)>
}

// Exact observed set, stored as disjoint inclusive seq ranges per actor.
// Typical in-order actor = one range, so no Map<EditId,bool> entry per op.
@derive(Copy)
pub struct SeqSpan { pub lo: u64, pub hi: u64 } // inclusive

pub struct KnownSet {
    // actor sorted; spans sorted, non-overlapping, non-adjacent
    entries: Vec<(u32, Vec<SeqSpan>)>
}
```

Operations:

```blood
fn vv_get(v: VersionVector, actor: u32) -> u64          // binary search O(log A)
fn vv_set(mut v: VersionVector, actor: u32, seq: u64)   // in place O(A) shift worst case
fn vv_merge(mut v: VersionVector, move other: VersionVector) // two-pointer O(A+B)
fn vv_contiguous(v: VersionVector, known: KnownSet, actor: u32) -> u64
fn known_insert(mut k: KnownSet, actor: u32, seq: u64) -> bool // false if duplicate
fn known_has(k: KnownSet, actor: u32, seq: u64) -> bool        // O(log A + log ranges)
fn known_prefix(k: KnownSet, actor: u32) -> u64                // contiguous from 1
```

Rules:

- `Doc.version` is a **contiguous prefix projection** of `known`; it advances
  only when `known_prefix` increases. Applying actor B seq 5 before seq 4 does
  not set `B=5`.
- Duplicate detection uses `known_has` (or `known_insert` returning false)
  instead of a permanently growing `Map<EditId,bool>`.
- Delete coverage must be exact. Recommendation: replace the per-delete
  `VersionVector` coverage check with a compact **observed `KnownSet`** (or
  keep VV for public metadata and store observed ranges for coverage). Target
  `(frag.actor, frag.seq)` is covered iff `known_has(del.observed, actor, seq)`.
  This preserves current semantics—including delete-before-target with a gap—
  without letting a max vector claim unseen seqs. If concrete targets are made
  authoritative (trusted boundary validation) the observed set can be omitted;
  do not silently mix the two policies.

### 2.2 Text arena, fragments and runs

```blood
// Sealed immutable chunks; offsets stay valid as arena grows. Chunking avoids
// copying a 12 MB buffer on growth and allows future file/mmap source chunks.
@derive(Copy)
pub struct TextSpan { chunk: u32, start: u32, len: u32 } // 12 B

// Per-edit logical record; still 1:1 with insertion op unless compressed in a Run.
pub struct Fragment {
    id: FragmentId,
    edit: EditId,
    parent: Anchor,      // compact to parent_idx/offset/flags in P1
    lamport: u64,
    text: TextSpan,
    // P1 visibility/segment metadata may live in parallel arrays/arenas
}

// P1 typing-run compression. Anchors/undo still speak FragmentId/EditId;
// a run's edit_bounds map seq -> byte offset within run text.
pub struct Run {
    actor: u32,
    seq_start: u64,
    seq_len: u32,
    text: TextSpan,
    edit_bounds: SliceRef, // into edit_bounds_arena: seq_len+1 cumulative u32 bytes
    lamport_start: u64,    // require contiguous lamport increments; else split
    parent: Anchor,        // first edit's parent
    flags: u8,
}
```

`Run` is an **append-only storage/emission grouping**, not a new public ID.
`FragmentId {actor, seq}` resolves through a per-actor sorted run/fragment list
(binary search seq range, then `edit_bounds[seq - seq_start]`). Splitting or
expanding a run creates new immutable run records; old records remain valid for
old pieces/snapshots. Never mutate a run's text, edit bounds, or fragment IDs.

### 2.3 Visible order-statistic B-tree

Target compact layout (staged: P0 keeps current `Node` shape minimal, P1 moves
to flat pools):

```blood
priv const LEAF_MAX: u32 = 96u32;    // tune 64..128 after run coalescing
priv const LEAF_MIN: u32 = 32u32;
priv const LEAF_BYTES: u64 = 16384u64;
priv const INT_MAX: u32 = 32u32;     // tune 16 vs 32
priv const INT_MIN: u32 = 16u32;     // root exempt
priv const PIECE_CHUNK: u32 = 4096u32;

@derive(Copy, Eq, Show)
priv struct Piece {                   // 16 B (was 24 B)
    frag: u32,      // dense fragment idx (or run/segment ref in P1)
    start: u32,
    end: u32,
    lines: u32,     // safe: piece span and line counts fit u32
}

// P1 flat pooled arena; ids remain stable indices, old ranges are never overwritten
struct LeafNode { items_off: u32, items_len: u32, bytes: u64, lines: u64 }
struct InternalNode {
    kids_off: u32, kids_len: u32, bytes: u64, lines: u64,
    // optional parallel child summaries for binary search (P1 measure):
    // kid_bytes_off/kid_lines_off or one compact ChildSummary array
}
struct RopeTree {
    leaves: Vec<LeafNode>,
    internals: Vec<InternalNode>,
    leaf_items: Vec<Piece>,
    kids: Vec<NodeRef>,          // tagged u32 or {idx, leaf}
    root: NodeRef,
    // optional per-node child-byte prefix sums if profile requires binary search
}
```

Node invariants:

- Leaves hold `1..=LEAF_MAX` pieces, bytes `<= LEAF_BYTES` (a single piece may
  exceed budget only if unavoidable; split its byte range when possible).
- Non-root leaves are not underfull by both measures: if
  `count < LEAF_MIN && bytes < LEAF_BYTES/4`, borrow from a neighbor or merge/
  redistribute. Root leaf is exempt. Never leave empty leaves.
- Internal nodes (except root) have `INT_MIN..=INT_MAX` children; root has 2..=
  `INT_MAX` (collapse a one-child root). Split overfull leaf/internal at midpoint
  by bytes/items; keep pieces on boundaries. Recompute `bytes`/`lines` from
  moved items/children only; `lines` is additive over byte ranges.
- All traversal is iterative (explicit frame stack or reusable scratch),
  because Blood does not guarantee tail calls and deep insertion/rope chains
  already motivated iterative DFS. Use `view`/index borrows; never clone child
  Vecs into frames.

---

## 3. P0 — immediate / high leverage

### P0-1. Gap-safe versioning and in-place VV

**Change.** Implement sorted `VersionVector` with binary search/in-place update
and two-pointer merge; add `KnownSet` range set; replace `seen` map with
`known_has`/`known_insert`; store observed ranges on `DeleteOp` (or use exact
observed set for coverage). Update `Doc.version` from `known_prefix` after each
accepted op. Keep `apply_anytime` behavior (do not defer ops).

**Pseudocode:**

```blood
fn accept_id(d: Doc, actor: u32, seq: u64) -> bool {
    if known_has(d.known, actor, seq) { return false }
    known_insert(mut d.known, actor, seq)
    let p = known_prefix(d.known, actor)
    if p > vv_get(d.version, actor) { vv_set(mut d.version, actor, p) }
    true
}

fn delete_covers(frag_id: FragmentId, del: DeleteOp) -> bool {
    // exact observed-set check, not seq <= max
    known_has(del.observed, frag_id.actor, frag_id.seq)
}
```

**Complexity/benefit.** `vv_get`/`known_has` O(log A + log gaps); update in
place removes one heap allocation per local append/remote op and full-vector
rebuild on merge; duplicate tracking becomes O(actors + gaps) instead of one map
entry per op ever. Fixes a real convergence/correctness hazard: an out-of-order
seq currently advances VV over missing ops, so later local deletes can
incorrectly cover concurrent fragments.

**Risks.** Changing coverage semantics changes which fragments a delete hides
on gap histories. It must be a protocol/wire-versioned rule; add tests where
actor B's seq 2 arrives before seq 1, a local delete is created, then seq 1
arrives, and where a delete names a target above a gap. Do not simply switch to
contiguous VV coverage without the observed set or authoritative targets:
delete-before-target across a gap would stop applying. Keeping `apply_anytime`
avoids the larger behavioral change of Zed/Loro/Yrs deferred queues.

### P0-2. Batch/transaction staging and hot-path cleanup

**Changes (all semantics-preserving):**

1. Split validation from state mutation. `apply_transaction` validates all op
   shapes **and duplicate outcomes** first, then stages fragment/delete/undo
   changes and indexes without touching the visible tree, then flushes once.
   `apply_remote_ops` stages contiguous accepted ops the same way (preserve
   per-op return counts/duplicate skip behavior).
2. Add internal `stage_insert`/`stage_delete`/`stage_undo` (no `rebuild`), and
   one `flush_dirty(d, dirty_frags, structural_change)` that applies incremental
   splices or one fallback rebuild for the whole batch.
3. Clone/allocation cleanup from the profile:
   - `leaf_node(move items)`, `internal_node(nodes, move kids)` consume owned
     Vecs; compute totals from old totals + delta rather than rescanning all
     items/children; avoid splitting slices into temporary Vecs twice.
   - `Bytes.with_capacity` for `Doc.text`/`text_at`/`text_range`; use
     `Bytes.into_str(move b)` (handle malformed with the current `""` fallback)
     instead of copy-validating `to_str()`.
   - Add `Doc.from_text(actor, move text)` (or owned-text variants of local
     edits) and store fragment text in the arena so paste text is copied once.
   - `Map.get_view`/`for_each` for read paths; dense indexed vectors or
     `Map.push_entry`/`ensure`+`push_at` for `children` and `target_index`.
   - `std.bytes.count_byte(text, '\n')` replaces byte-at-a-time `count_lines`.
   - In-place/sort-based `merge_intervals`; skip when empty/one interval.
   - `compact` two-pass without cloning all deletes when `removed == 0`;
     retain/move deletes; use `Set`/sorted vector for protected edit IDs.
   - Move ops into outbox (`std.mem.take`/`move`) for undo/redo/abort; move
     transaction edit Vecs out with `std.mem.take`; validate `UndoOp` duplicate
     edits with a set/sort, not O(k²) Vec scans.
   - `record_edit` should not allocate a `Transaction` + `Vec<EditId>` per
     single-keystroke undo entry; use an inline single-edit variant or compact
     `(actor, seq_start, seq_len)` range until multiple edits/ranges need a Vec.
   - `Piece.lines` -> `u32` (16 B piece); keep node totals `u64`.
4. `apply_transaction` atomicity: since staging mutates indexes only after
   validation, keep the whole batch validated before touching state. Duplicate
   IDs within the batch are accepted idempotently (first apply wins); malformed
   op rejects the whole batch untouched. Pre-reserve index/map capacities for
   batch sizes when known.

**Pseudocode:**

```blood
fn Doc.apply_batch(mut d: Doc, ops: Vec<Op>) -> bool {
    // validate all shapes; ensure no state mutation on failure
    for op in ops { if !valid_op(op) { return false } }
    let dirty = DirtySet.new()
    for op in ops {
        match op {
            .Insert { op: ins } => if accept_id(d, ins.actor, ins.seq) { stage_insert(mut d, ins, mut dirty) }
            .Delete { op: del } => if accept_id(d, del.actor, del.seq) { stage_delete(mut d, del, mut dirty) }
            .Undo { op: undo } => if accept_id(d, undo.actor, undo.seq) { stage_undo(mut d, undo, mut dirty) }
        }
        // stage_* updates logical indexes/visibility caches; never rebuilds rope;
        // records seen/id only after acceptance; updates lamport max per accepted op
    }
    flush_dirty(mut d, dirty)   // incremental splices, or one fallback rebuild
    true
}
```

**Complexity/benefit.** N-op transaction/remote batch: O(N(F+P)) -> O(N + F +
P) with one rebuild, or O(N log P) once P0-3/P1 incremental updates are in
place. Benchmark instrumentation should show roughly halved allocations (~40k
duplicate clones / ~10 MiB removed from profile sites) and significant copy
reduction on 12 MB materialization/paste. This is the lowest-risk high-payoff
step; land it first with existing tests.

**Risks.** Staging must preserve per-op validation order/lamport max and
duplicate semantics exactly; `valid_op` currently accepts malformed-looking
span overlaps as long as each `start < end`—do not tighten semantics silently.
Any fallback rebuild path must see the same logical indexes after staging as
old per-op apply did. `accept_id` must not mark rejected malformed ops seen.

### P0-3. Incremental order-statistic B-tree splice + tree-native queries

**Change.** Add persistent B-tree operations to the visible tree and use them
instead of full `tree_from_pieces` where the visible range is known. Keep
`rebuild` as a correctness fallback for structural changes that cannot be
located cheaply yet (see scope below).

Core primitives:

```blood
struct LeafPos { leaf: NodeRef, slot: u32, byte_in_piece: u64, prefix: u64 }

fn seek_byte(tree, root, target: u64) -> LeafPos
// descend using cached node bytes; at leaf scan <= leaf items with prefix sums.
// Iterative; no collect_pieces allocation.

fn seek_line(tree, root, target_line: u64) -> LeafPos
// symmetric descent using cached node lines; used by offset_of_line/line queries.

fn text_range(tree, root, start: u64, end: u64, mut out: Bytes)
// seek start; iterative cursor emits only overlapping pieces until end.

fn split_at(tree, root, byte_off: u64) -> (NodeRef, NodeRef)
// path-copy; may split the boundary Piece at byte_off (lines from count_byte on
// the fragment text slice) and split/rebalance leaves along the path.

fn concat(tree, left: NodeRef, right: NodeRef) -> NodeRef
// handles differing heights; merges/redistributes boundary underfull nodes;
// returns persistent root; inputs untouched.

fn splice(tree, root, start: u64, end: u64, move new_pieces: Vec<Piece>) -> NodeRef {
    let (left, rest) = split_at(tree, root, start)
    let (_, right) = split_at(tree, rest, end - start)
    let mid = tree_from_pieces(move new_pieces)  // packed builder
    concat(tree, concat(tree, left, mid), right)
}
```

Pseudocode for split part (builder style):

```blood
fn split_leaf_at_piece(tree, leaf, slot, byte_in_piece) -> (PieceList, PieceList):
    left = items[0..slot]; right = items[slot+1..]
    p = items[slot]
    if byte_in_piece > 0 && byte_in_piece < p.len():
        a = Piece { p.frag, p.start, p.start+byte_in_piece, lines = count_lines(p slice) }
        b = Piece { p.frag, p.start+byte_in_piece, p.end, lines = p.lines - a.lines }
        left.push(a); right.insert0(b)
    else if byte_in_piece == 0:
        right.insert0(p)
    else:
        left.push(p)
    return (left, right)
```

Builder/packing: `tree_from_pieces` packs leaves greedily up to `LEAF_MAX`/bytes
then parents up to `INT_MAX`; for incremental changed ranges keep untouched
left/right subtrees as node refs and only build changed leaves. Rebalance
boundary leaves/children in `concat` (borrow from sibling if underfull and sibling
has spare; else merge if combined fits; else redistribute). All totals recomputed
from changed items/children; `lines`/`bytes` additive.

Apply to operations:

- `append_local`: splice new piece(s) at `byte_len()` (P0 path-copy; P1 tail
  buffer reduces per-keystroke nodes further).
- `insert_local`: parent anchor resolution already gives visible offset; splice
  the new fragment's visible pieces at that offset. Splice is valid for the local
  insertion result because local priority is newest and places the fragment at
  the requested visible offset; still verify against oracle in tests.
- `delete_local`: first collect targets using range traversal only (walk pieces
  intersecting `[start,end)` with `seek_byte`, O(log P + touched pieces), rather
  than `collect_pieces`); then splice out `[start,end)`; stage delete metadata
  and hidden-interval cache as in P0-5.
- Queries:
  - `text_range`/`text_range_bytes`: `seek_byte` + cursor emission, O(log P +
    pieces touched + output) instead of collecting all pieces.
  - `line_of_offset(offset)`: descend by `bytes`; add child `lines`; count
    newlines in the single partial piece range with `std.bytes.count_byte`;
    O(log P + piece ≤ 4 KiB).
  - Add `offset_of_line(line)` symmetrical descent by `lines` (Tyxt/tree-sitter
    points; absent today).
  - `anchor_at(offset,bias)`: `seek_byte` + return the piece's fragment ID and
    byte offset directly; no `collect_pieces`.
  - `text`/`text_at`: iterative stack, `Bytes.with_capacity`, append raw slices
    with `push_str_range`/byte copy; O(output).
- P0 scope for remote/undo: batch once (P0-2) and keep a fallback rebuild for
  operations whose visible insertion position/visibility cannot be proven
  cheaply (e.g., remote child arriving before its parent, arbitrary undo
  affecting multiple fragments). P1-3 index makes these incremental too. Log a
  metric/counter for fallback rebuild frequency.

**Complexity/benefit.** Local non-append edits and deletes change the visible
tree in O(log P + touched pieces) node path copies instead of O(F + P) full
rebuild/traversal. `line_of_offset`, `anchor_at`, ranges become O(log P + output)
or O(log P + 4 KiB), matching the current O(1) `byte_len`/`line_count`. With
`Piece` 16 B and leaf cap tuned, allocation count per edit drops sharply. Landing
this before run coalescing still fixes general-edit latency on large docs.

**Risks / invariants.** Every old node remains immutable; path copies only
create new ids. Splitting a piece must handle non-UTF-8 byte boundaries (raw byte
ranges, `count_byte` only for `\n`) and preserve exact bytes. Empty leaves and
one-child roots must be removed; underfull leaves must not accumulate after
random deletes. Local splice assumes the requested visible offset equals the
emitted position; keep randomized differential tests against a reference model
and fall back to rebuild/assert if mismatch is detected in development. Do not
compute `lines` as full-piece lines if slicing within a piece; scan only the
partial piece and subtract/recompute.

### P0-4. Text arena and compact physical fragments

**Change.** Store all inserted/source text in append-only chunks:

```blood
struct TextChunk { bytes: Bytes } // or str/Bytes; future source kind: owned|file|mmap
struct TextArena { chunks: Vec<TextChunk>, active: u32, active_len: u32 }
```

- `Doc.new_from_text` consumes the input string/bytes into chunk 0 (add
  `from_text(actor, move text: str)`; keep borrowed `new_from_text` wrapper for
  compatibility). Do not capture a borrowed view beyond the call.
- Local/remote inserts copy text once into the active chunk (seal at e.g. 1 MiB;
  preserve byte slices even if UTF-8 invalid). `Fragment.text` becomes a
  `TextSpan {chunk, start, len}` (12 B instead of 24 B `str` + allocation).
- Outbox/internal staged ops can reference `TextSpan` + metadata instead of
  owning another copy of the text; materialize `Op` strings only on
  `take_outbox()` (or provide owned local-edit variants). This removes the
  3-owned-copies behavior for large pastes. `InsertOp` public shapes remain
  unchanged at the API boundary until wire format is decided.
- Piece chunks still default to 4 KiB; `Piece.lines` u32. Fragment records keep
  `FragmentId`, `EditId`, parent anchor, lamport exactly as now; anchor
  resolution and `fragment_exists` semantics are unchanged.
- During compaction/snapshot pinning, arena chunks are immutable and shared by
  offset; never relocate a chunk while a snapshot root can reference its spans.

**Complexity/benefit.** Eliminates ~10k `str` allocations and per-fragment text
headers in the typing benchmark; removes 2 copies per paste/insert; enables
future mmap/file-backed chunks. Fragment struct shrinks (text 24 B -> 12 B),
and text storage is contiguous/cache-friendly for materialization and newline
scans.

**Risks.** Arena growth/reallocation: use chunked storage so offsets (not raw
pointers) stay valid; a single `Bytes` growth would copy megabytes and snapshots
using offsets are still valid numerically but cost spikes. Ensure `Doc.text` and
returned ops preserve invalid-UTF-8 fallback behavior. Do not merge/edit text in
place; text arena is append-only.

### P0-5. Cached delete intervals and incremental visibility

**Change.** Replace per-traversal `collect_del_intervals` (which looks up
`target_index`, checks undo/VV, merges intervals for every fragment on every
emit/resolve frame) with a maintained per-fragment hidden-interval cache for the
current document:

```blood
struct FragVis {
    hidden_off: u32,   // slice into interval_arena
    hidden_len: u32,
    dirty: bool,
    // optionally visible_len cached once recomputed
}
// interval_arena: Vec<(u32,u32)> merged sorted clamped half-open intervals
// targets_by_frag: dense per-fragment or flat edge lists (pending map for
// targets whose fragment hasn't arrived yet)
```

Update on state changes:

```blood
fn mark_delete_targets(dirty: DirtySet, d: Doc, del_idx: u32) {
    for t in d.deletes[del_idx].targets {
        match d.frag_index.lookup(t.frag) { // ID -> dense idx, no Vec clone
            .Some(fi) => dirty.mark_frag(fi)
            .None => () // pending target already recorded; resolved on insert
        }
    }
}

fn recompute_hidden(d: Doc, fi: u32) -> Vec<(u32,u32)> {
    if edit_undone(d.undo_state, frag.edit) { return full-hidden sentinel }
    let refs = target_refs_for_frag(d, fi)
    if refs.is_empty() { return [] }
    let out = scratch_vec() // reuse/arena scratch; no per-frame allocation
    for tr in refs {
        let del = d.deletes[tr.delete]
        if !edit_undone(d.undo_state, del.id) &&
           known_has(del.observed, frag.id.actor, frag.id.seq) {
            let s = umin(tr.start, flen); let e = umin(tr.end, flen)
            if s < e { out.push((s, e)) }
        }
    }
    sort_by_start_then_end(mut out) // sort_unstable / linear merge, not O(k²)
    merge_in_place(mut out)
    out
}
```

- `apply_delete`/`apply_undo`/`undo`/`redo`/`abort` mark affected fragments
  dirty once per batch. Undo toggling a delete edit marks that delete's target
  fragments; undo toggling an insert edit marks that fragment. Batch all dirty
  fragments then apply visibility changes once.
- In P0, local `delete_local` already knows the visible `[start,end)` interval:
  splice it out directly (P0-3) and update hidden caches for named targets. For
  remote/undo/redo with dirty fragments, either fall back to one rebuild per
  batch (now using cached intervals, no per-frame scans) or apply incremental
  fragment-segment updates once P1-3 placement index exists.
- Emission uses the cached merged intervals; skip all delete/undo work entirely
  when `deletes.len()==0` and `undo_state.len()==0`. Avoid sorting intervals at
  query time; clamp only.
- Keep pending delete targets keyed by `FragmentId` until target arrives; do not
  drop a delete just because its target is absent (test
  `out of order delete before target insert applies when target arrives`), and
  don't let `compact` drop it while pending/live.

**Complexity/benefit.** Rebuild/emission visibility work drops from per-fragment
× per-delete scanning/sorting to O(affected fragment targets log k) on state
change and O(1) interval lookup during emission. Repeated undo/redo/remote
deletes no longer allocate frame-local interval Vecs. Overlapping deletes from
many peers merge in O(k log k) or linear if sorted input.

**Risks.** Cache invalidation is the main correctness risk: every path that
changes `deletes`, undo state (including LWW overwrite by a newer/older UndoOp),
delete activation, observed version coverage, compaction, or fragment arrival
must mark exactly the affected fragments. Keep the cache as a derived/memoized
structure and have a debug/test mode recompute from raw refs to assert equality.
Visibility of parent/child fragments is independent: hiding/undoing a parent
fragment must not hide child fragments; delete targets only hide the named
fragment byte ranges. Intervals are clamped to current fragment length and raw
byte offsets; never split/count chars.

---

## 4. P1 — next

### P1-1. Flat pooled B-tree, compact records, arity/chunk tuning

**Change.** Convert `RopeTree` to flat pooled leaf/internal arenas and slice
ranges (target sketch in §2.3), removing the two `Vec` headers per node and per
node-child/item allocations. Store `Piece` 16 B; optionally split fragment
metadata into SoA columns (`actor`, `seq`, `parent_idx`, `parent_offset`,
`lamport`, `text_chunk/off/len`, `edit_seq`) so scans touch only needed columns.
Store child summaries (bytes/lines) in parallel pools only if descent
benchmarks show dereferencing child nodes is the bottleneck; otherwise use
`view` borrows and linear scan ≤32 fanout.

**Arity/chunk defaults and tuning matrix.** Start with `LEAF_MAX = 96`,
`LEAF_BYTES = 16 KiB`, `INT_MAX = 32`, `INT_MIN = 16`, `PIECE_CHUNK = 4 KiB`;
benchmark candidates `LEAF_MAX ∈ {64, 128, 256}`, `INT_MAX ∈ {16, 32}`,
`PIECE_CHUNK ∈ {4 KiB, 8 KiB, 16 KiB}` on: sequential typing, random middle
inserts, random deletes, 1M-line open/materialize, line/offset queries, memory
and node count. Do not copy Zed's 128 B chunks or Ropey's 1 KiB nodes blindly:
Weft's leaves hold fragment-span references, not inline text, and its typed
runs after coalescing should produce few pieces per leaf. Keep byte cap plus
item cap; do not cap leaves by line count only (long-line files). If real line
scans still matter, consider per-chunk newline bitmaps only after tree descent
and `count_byte` are in place.

**Complexity/benefit.** Removes ~48 B headers per node plus allocator traffic
(41k nodes -> much fewer after coalescing); pooled slices improve locality and
map directly to persistent snapshots (indices remain valid; old slices never
overwritten). Raising fanout reduces height/seek hops; raising leaf item cap
prevents leaves underfilled by small pieces before run coalescing.

**Risks.** Flat pools are append-only for snapshot safety; compacting them
requires P1-5 pin contract. Do not reuse indices without epoch/generation, and
avoid watermarks in nodes that become stale after splits. Measure arity changes
with both native and `--release` builds; Blood overflow/bounds checks make
small-node loops more expensive than in Rust.

### P1-2. Typing-run coalescing preserving FragmentId, EditId, anchors, undo

**Design rule.** Coalesce **physical content/emission** first; never mutate a
committed fragment's text, merge distinct `FragmentId`s into one public ID, or
reuse one `EditId` for multiple undoable edits. Public `Anchor` remains
`{frag: FragmentId, offset: bytes, bias_right}`; `FragmentId` remains
`{actor, seq}`; `EditId` remains per op; delete targets remain fragment spans.
A run only maps `(actor, seq)` -> byte offset within its `TextSpan`:

```blood
fn frag_to_run_span(d: Doc, id: FragmentId, start: u32, end: u32) -> Option<(RunRef, u32, u32)> {
    let run = lookup_run_by_seq(d.runs_by_actor, id.actor, id.seq)? // binary search
    let i = (id.seq - run.seq_start).to_u32()
    let base = edit_bounds_at(d, run, i)       // cumulative bytes before this edit
    let elen = edit_bounds_at(d, run, i+1) - base
    let s = umin(start, elen); let e = umin(end, elen)
    if s < e { .Some((run, base + s, base + e)) } else { .None }
}
```

**Coalescing rule (safe stage).** When accepting a local sequential insertion
(e.g. `append_local` / typing at the end) with same actor, `seq = prev+1`,
contiguous `lamport`, text appended adjacent in the same arena chunk, parent
anchor = previous fragment end, and no concurrent attachment/transaction split
requires separate metadata, append its bytes to the active run and append its
byte end to `edit_bounds`. Keep the per-edit `(seq, length, lamport)` mapping.
If the op is remote or ordering is not a simple chain, create a run of length 1
or append only if deterministic and identical on every replica; otherwise store
an ordinary fragment record referencing a single-edit run. Runs are immutable;
extending creates a new run record (old snapshots keep old ranges). Old run
records can be reclaimed only when no snapshot/piece references them.

**Expansion/split rules.** A run may need splitting when a child anchor targets
an interior fragment/offset, when a different parent/order branches, or for a
structural fallback. Because `edit_bounds` retains the exact per-edit byte
spans and `lamport_start` plus contiguous lamports, expansion is deterministic
and identity-preserving: emit per-edit Fragment records (or sub-runs) with the
same `FragmentId`s, `EditId`s, parent anchors, and lamports. Expansion is a
local storage choice; both representations must produce identical visible
output and anchor resolution. For an anchor at `(FragmentId(seq), offset)`:

1. Find run by `(actor, seq)`; compute `run_byte_off`.
2. Segment/placement index finds the visible segment containing that byte (or
   hidden interval collapsing to visible boundary in §P1-3).
3. `bias_right`/left chooses before/after child segments at that fragment offset
   exactly as insertion-tree emission does.

**Undo/delete interaction.** Undo state is still keyed by logical edit (or a
range of seqs); visibility of a run is partitioned by the union of:
edit undo-state boundaries, active delete intervals converted via
`frag_to_run_span`, child fragment anchor offsets, and transaction boundaries as
needed for segment splitting. Visible pieces never span a visibility boundary;
they may span multiple edits only when their visibility is identical and no
anchor/child boundary intervenes. Undo/redo of a transaction toggles all its
per-edit entries/ranges and marks the affected run spans dirty; LWW tie-breaking
stays per-edit `(lamport, actor)` and owner check unchanged. `Transaction` can
coalesce its edit list to sorted seq ranges `(actor, seq_start, seq_end)` when
contiguous, expanding on partial undo/redo; do not merge transactions across
different actors or non-contiguous seqs.

**Do not** store only a run-level undo state if edits inside a run can have
different counts/transactions; keep per-edit boundaries/ranges. **Do not**
coalesce across an undo/transaction boundary unless you can split on undo
exactly and still report the same `fragment_exists`/anchor offsets.

**Complexity/benefit.** 10k typed keystrokes become a handful of runs and a few
4 KiB pieces/leaves (number of runs equals typing sessions/interruptions, not
characters). Per-edit `edit_bounds` is 4 B/edit; fragment text storage shrinks
from one `str` per char to chunks. Visible tree node count drops from ~41k to
hundreds. Maps for children/targets/undo can be range-indexed by actor/seq,
cutting per-op entries. Expected memory drop is large; benchmark both run
coalescing and piece coalescing separately to separate effects.

**Risks.** The subtle part is ordering: a run is a linear insertion chain, not a
replacement for the insertion tree's branching semantics. Concurrent children
at interior offsets must split/expand around the exact byte offset and preserve
sibling priority and bias. Coalesce only deterministic linear chains; use a
conservative rule ("same actor consecutive seq, contiguous lamport, parent is
previous fragment end, text contiguous") and test out-of-order parent arrival,
concurrent interior insertion, split comparisons, invalid UTF-8 bytes, and undo
of individual edits inside a run. If ordering metadata is compressed too,
reconstructing children lists must be deterministic across replicas; defer full
origin-chain compression to P2 until this is proven. Old snapshots/pieces
referencing old run records must keep those records/text alive.

### P1-3. Indexed anchor/fragment/delete placement and batched queries

**Change.** Add a current-document placement index so fragment/delete/undo
updates locate visible segments in O(log) and resolve anchors without walking
the insertion tree or flattening pieces.

```blood
@derive(Copy) struct SegRef { idx: u32 }
struct SegmentInfo {
    // immutable public-ish info stored in segment arena
    frag_idx: u32, frag_start: u32, frag_end: u32,
    key_off: u32, key_len: u32, // variable-length order label in label arena
    lines: u32,
}
struct FragPlacement {
    // flat list/range of current segments belonging to a fragment/run:
    seg_off: u32, seg_len: u32, // into segment_refs arena; sorted by frag_start
}
struct PlacementIndex {
    // current-doc mutable (not shared with snapshots)
    frag_segments: Vec<FragPlacement>, // aligned to dense fragment/run idx
    segments: Vec<SegmentInfo>,
    seg_refs: Vec<u32>,
    labels: Vec<u64>,                  // lexicographic variable labels (Locator-like)
    // per-actor op/fragment lookup:
    // runs/frags sorted by seq range -> run/frag record
}
```

- **Order labels:** Use order-maintenance labels (Zed `Locator`-style
  variable-length lexicographic `[u64]`, stored in a flat u64 arena; segment
  holds `(off,len)` not an owned Vec). Midpoint insertion handles sequential
  typing at depth 1-2; if the gap between neighbors is exhausted, relabel
  current tree segments and path-copy the visible tree into a new root (old
  snapshots keep old labels inside their own root records). Labels are internal
  only; public anchors never contain them.
- **Rank/seek by label:** Every visible-tree item stores segment ref; when
  splitting/merging leaves update `frag_segments` entries for items in the
  affected leaf (≤ leaf items; use flat edge lists, no per-fragment Vec
  allocation in common case). B-tree can allocate new labels between neighbors
  on insert; tree is ordered by label, and descent accumulates cached bytes/lines.
- **Resolve `Anchor`:** `(frag,offset)` -> per-actor run/fragment lookup ->
  fragment/segment list binary search by `frag_start` -> visible tree seek by
  segment label -> visible prefix + offset adjustment; if target fragment/offset
  is hidden/deleted, collapse to visible boundary before hidden text; apply
  child-before/after bias using children at `(frag,offset)`. Handle missing
  parent/fragment: return 0 until parent arrives (preserve existing behavior).
  Target O(log F + log segments + log P) instead of O(F) DFS with per-frame
  allocations.
- **Batched resolution:** `resolve_many`/`anchor_at_many` sort anchors by
  tree/order key and resolve in one cursor traversal (Zed's
  `summaries_for_anchors` pattern) for selections/diagnostics.
- **Snapshot resolution:** `resolve_at` must use the snapshot root, not current
  placement state. Either store/derive a snapshot-local compact segment/anchor
  index (e.g., persist a pinned `PlacementIndex` slice per snapshot root) or
  keep a tree traversal over snapshot pieces as fallback. Decide/document
  hidden-anchor behavior (see §8); do not accidentally make `resolve_at` consult
  current-doc visibility.
- **Delete/undo application:** For each dirty fragment, compute old visible
  segments from `frag_segments`, compute new merged visible intervals from the
  cached hidden intervals / undo state, emit replacement segment pieces, and
  update the visible tree with local splices at those segment labels. Delete
  targets convert via `frag_to_run_span`; pending targets resolve when the
  fragment arrives. This makes remote inserts/deletes/undo incremental.
- **Splitting:** When a piece/segment is split at an offset, replace one segment
  record with two adjacent segments with new labels; old segment records stay in
  append-only arenas for old tree roots/snapshots. Update current fragment
  segment list accordingly; never mutate a segment's bytes/fragment range.

**Complexity/benefit.** `resolve`/`anchor_at`/delete/undo/remote apply move from
O(F) or O(F+P) to O(log F + log P + local fanout); `resolve_at` either same or
documented O(P) fallback. Per-fragment segment lists remove `collect_pieces`
from delete target collection and visibility updates. Labels preserve order
under insert without renumbering.

**Risks.** Order-label evaluation must be deterministic and must not leak into
wire/stored op semantics; only current tree order matters. Relabeling must
path-copy/reorder tree records while preserving snapshot roots. Segment index is
a cache: every leaf split/merge/splice must update it or invalidate affected
fragments (debug mode should reconstruct and compare). A fragment split by child
inserts has multiple segments; don't assume one segment per fragment. Preserve
byte-offset semantics and hidden-boundary collapse. Snapshot root resolution
cannot use the mutable current placement index.

### P1-4. Compact undo state, transactions, and validation ranges

- Store `undo_state` as per-actor sorted ranges `(seq_lo, seq_hi, count,
  lamport, actor)` when counts are uniform (common: undo/redo increments all
  edits in a transaction); split ranges on per-edit LWW update. Keep exact
  LWW comparison `(lamport, actor)` and absolute counts (max semantics), not
  additive counters. Owner validation (`edit.actor == op.actor`) stays.
- `UndoOp.changes` can be coalesced to ranges `(edit actor, seq lo..hi, count)`
  internally/wire candidate when contiguous; keep exact per-edit expansion on
  apply. Ensure duplicate/overlap validation O(k log k), not Vec `contains`.
- Local transactions: keep `Transaction { id, actor, edits }` with a compact
  single-edit/inline representation and range coalescing; commit/abort move
  vectors out (`std.mem.take`). Do not add time-window transaction grouping in
  core library; it belongs to the host/editor layer (Zed groups at 300 ms in
  history/UI; Weft transaction boundaries are explicit). If Tyxt later wants
  auto-grouping, implement in host using explicit begin/commit, keeping Weft
  core deterministic.
- Optional immutable undo log: if future versioned visibility/`edits_since`
  requires evaluating undo at an old version, retain `(edit_id, undo_id, count)`
  entries (Zed UndoMap shape) rather than overwriting `undo_state`. Current
  snapshots reference materialized roots and don't query old undo history, so
  the compact last-writer state is sufficient for now; record this as an
  explicit protocol decision.

**Complexity/benefit.** Undo state shrinks from one map entry per edit ever to
one range per actor/contiguous transaction; undo/redo validation and apply
linear in transaction ranges; fewer allocations in history stacks.

**Risks.** Splitting ranges on LWW updates and preserving exact max-count
semantics must be property-tested against the current map model (including
stale lower-lamport UndoOps, same-edit concurrent undos/redos, out-of-order
UndoOps, abort records). `compact` must remove inactive delete undo states but
never protected/live edits; range GC must respect pins and pending ops.

### P1-5. Snapshot pin/root-slot contract and mark-copy arena compaction

**Problem.** Plain `Snapshot { root: u32, ... }` is a raw index into the same
append-only arena. Any arena compaction/reuse silently invalidates live
snapshots; conversely never reclaiming means path-copied garbage persists
forever. Blood has no GC; `Shared<T>` is linear atomic RC, not a per-node Arc.

**Recommended contract (Blood-friendly, no per-node RC):**

```blood
pub struct Snapshot {
    slot: u32,       // logical root slot, stable across compaction
    epoch: u32,      // detects released/reused slots (checked in text_at/resolve_at)
    bytes: u64,
    lines: u64,
    version: VersionVector,
}
struct RootEntry { node: NodeRef, epoch: u32, live: bool }
// Doc holds roots: Vec<RootEntry>; current root is a reserved slot (e.g. 0)
```

- `Doc.snapshot()` allocates a root slot (O(1)); old root slots remain
  immutable/readable via `text_at`/`resolve_at`. `Doc.release_snapshot(snap)`
  marks a slot dead (or `compact(live_snaps: Vec<Snapshot>, pins: Vec<EditId>)`
  takes the caller's live snapshots explicitly). Copied `Snapshot` values whose
  slot was already released are detected by `epoch` (return empty/error or trap
  in debug; define API).
- **Arena mark-copy** (`Doc.compact_nodes`): mark reachable node ids from
  current root + live root slots (plus any snapshot-local indexes); copy them
  into fresh pooled arenas with a dense old->new remap `Vec<u32>`/`BitSet`;
  rewrite child refs and update every live root slot to the new `NodeRef`; swap
  arenas and drop old. O(live nodes + arena index for marking); improves locality
  and releases dead path-copied nodes. Trigger by stats threshold/metric, not on
  every edit. Do not attempt in-place reuse of node ids while any snapshot root
  can be observed.
- **Cross-thread snapshots:** Keeping `Doc` single-writer is still the rule.
  A worker that needs to read while the writer edits should either own an
  immutable snapshot contract (pin + no compaction while it runs) or use coarse
  `Shared<ArenaChunk>` handles for sealed chunk buffers (P2), never per-node
  atomic RC. Never expose a borrowed `view` out of a `Shared.with` closure.
- **Delete-op/fragment compaction (separate GC):** `compact(pins, ack?)` drops
  inactive (undone) deletes not pinned by live undo/redo stacks, explicit pins,
  or outstanding snapshot/op needs; ack vectors can allow dropping old active
  tombstones/undo history only when all replicas/snapshots that could observe
  them are released/acknowledged. Keep active deletes, all fragments referenced
  by live ops/anchors/delete targets, and text covered by snapshot roots.
  Define "acknowledged" as an explicit caller input (Tyxt server/reconnect
  contract), never guess from local VV alone. Compacting delete ops must rebuild
  dense target/delete indexes (and hidden-interval caches) consistently; no
  clones when nothing is removed.
- Pending targets (delete before target insert) are pins until resolved or the
  delete itself is safely collected.

**Complexity/benefit.** Bounds node arena to live roots + compacted egress;
`compact_nodes` O(live nodes) once per trigger instead of unbounded O(edits)
growth. Snapshot creation remains O(1); `text_at` O(output) preserved. Root-slot
table adds one small entry per live snapshot, not per snapshot copy (copies
share slot; epoch catches use-after-release).

**Risks.** If callers hold unregistered plain roots or release a snapshot copied
elsewhere, epoch must prevent stale reads—never silently resolve a reused slot
with wrong bytes. Compaction while another thread reads is a data race unless
the snapshot owns/borrows immutable storage. `resolve_at` on compacted snapshot
roots needs fragment/run/delete metadata still retained; node GC does not imply
fragment/history GC. Do not conflate "node unreachable from current root" with
"safe to delete fragment text": old snapshots and anchors may still reference
logic and transform semantics.

---

## 5. P2 — later / protocol-level

### P2-1. Fugue/FugueMax ordering decision

Research 03 shows Weft's single-parent offset tree is RGA-like and can exhibit
backward interleaving; Fugue adds a right origin + child side, FugueMax adds
secondary right-origin ordering for maximal non-interleaving. Research 01/02
caution that changing ordering is a convergence/protocol change and
`Anchor.bias_right` is **not** a Fugue right origin.

Plan:

1. Add interleaving test cases (forward, backward prepend, multi-replica Fig.
   6/7, Yjs backward example) against current Weft before changing anything.
2. If Tyxt requires stronger non-interleaving, introduce explicit op fields
   `right_origin` and `side`/Fugue metadata with a **new ordering/protocol
   version**. Existing parent-only ops cannot be reinterpreted without
   migration (e.g., checkpoint base + new ops, or preserve old ordering mode).
3. Define character/byte origin semantics for runs; splitting/fragmenting must
   be deterministic. Start with Fugue (simpler), evaluate FugueMax right-origin
   metadata cost/larger wire state after tests.
4. Never repurpose `Anchor.bias_right`; keep resolution bias separate from
   ordering provenance.

### P2-2. Shallow checkpoints, history truncation, serialization

- Align with Tyxt protocol (snapshot at version marker + ordered live op tail,
  no durable CRDT log): checkpoint = immutable cached visible state/base text +
  compact base fragment/anchor/version metadata needed by live anchors, plus
  retained post-checkpoint ops. Truncate/drop older history only when all live
  snapshots/undo stacks/pins/proposals are released or explicitly rebased; reject
  remote updates that depend on/are concurrent with trimmed history (Loro
  shallow-root rule) rather than silently mis-merging. Anchors into frozen base
  need stable IDs/mapping or explicit epoch/rebind semantics; document the
  validity limit.
- Wire/snapshot encoding: choose schema with Tyxt (`PROTOCOL.org`/`ROPE.org`)
  before freezing. Borrow selectively: actor table + LEB128/delta/RLE for IDs,
  seqs, offsets, edit bounds, delete/undo ranges (Yjs/Yrs/Yjs v2, Loro blocks,
  Automerge columns); text content in a separate byte stream (optionally
  compressed); snapshot = state + retained op tail; include validation limits
  for lengths/ranges/UTF-8 policy on decode. Blood `std.bind.Pack`/`std.json`
  work offline; msgpack/cbor packages are extra/vendoring decisions. Keep an
  explicit op/snapshot schema version; wire-version gate gap-safe VV/observed
  range semantics.
- Start simple (blocked varint/RLE fields, checksum, version tag), not a generic
  columnar engine (Automerge/Hexane complexity is not justified for Weft's
  current small structs).

### P2-3. Other deferred work

- **Coarse `Shared` arena chunks / mmap:** For background indexing or file
  leaves, share sealed immutable text/chunk buffers at coarse granularity with
  explicit ownership; add `.Fs`/mmap capability only when file-backed leaves are
  implemented. Text arena chunks already model source-backed ranges; mmap
  chunks avoid initial 12 MB copy. Snapshots can retain a coarse chunk handle
  instead of copying.
- **Peritext marks/annotations:** If Tyxt stores formatting/comments/proposals
  in Weft, add anchored mark spans separately (LWW per mark type,
  expansion policy per mark, stable anchors over FragmentId/byte offsets, pins
  for compaction). Do not bloat core rope nodes with per-character mark sets.
- **SIMD/char/UTF-16 metadata:** `std.bytes.count_byte` is the immediate newline
  win; add UTF-16/char counts per node only if the host/UI actually needs them,
  keeping bytes primary for byte-exact invalid UTF-8. CRLF/Unicode line-ending
  monoid requires seam invariants (Ropey style) only if Tyxt changes line-ending
  semantics.
- **Threading model:** keep `Doc` single-writer; cross-thread use explicit
  coarse shared immutable chunks/snapshots with tags (root/version) so stale
  results are discarded; avoid per-node atomics/RC.

---

## 6. Migration path from current implementation

Keep changes landable in stages, with existing behavior/tests passing at each
step and no wire freeze until P2 decisions:

| Stage | Changes | Compatibility / verification |
|---|---|---|
| **A (P0-1/P0-2)** | In-place sorted VV + `KnownSet`; observed coverage on deletes; batch staging + single flush/rebuild; clone/allocation cleanup; `Piece.lines` u32; `count_byte`; interval sort fix; owned/consume text helpers | No ordering/anchor changes. Add gap/out-of-order delete tests and batch duplicate/malformed tests; compare `blood profile --alloc` and existing 28 tests; keep old map-based model in tests as oracle. Version/coverage rule recorded for future wire schema. |
| **B (P0-3/P0-4/P0-5)** | Text arena + lightweight fragments; B-tree `split`/`concat`/`splice`, split/merge/borrow, `seek_byte`/`seek_line`, `offset_of_line`; tree-native queries; cached hidden intervals and local delete splice | Keep `rebuild` fallback for remote/undo structural cases. Randomized differential tests: random inserts/deletes/undo/redo plus snapshots and invalid UTF-8; compare byte text, line counts, anchors, node invariants (`min/max`, no empty leaves, non-root fill); benchmark random edits not just append. Assert incremental result equals fallback rebuild in debug/test mode. |
| **C (P1-1/P1-2/P1-3/P1-4)** | Flat pools/SoA; typing runs with `edit_bounds`; placement/order-key index; indexed resolve/delete/undo/remote; range undo/transactions | Run expansion/split equivalence tests; anchor/delete/undo against oracle with runs and without; out-of-order parent/delete-before-target; deep chain; multiple actors; snapshots across incremental edits; tune arity/chunk with benchmark matrix. Keep fallback rebuild behind a debug flag and compare outputs throughout. |
| **D (P1-5)** | Root-slot snapshot contract, pins, mark-copy node compaction, ack/pin delete GC | Test multiple live snapshots across compaction, stale/released slot epoch detection, text_at/resolve_at validity, delete/undo pins; stats/memory thresholds. Document caller contract; do not compact by default in existing tests unless explicitly pinned. |
| **E (P2)** | Fugue ordering under new protocol/ordering version; shallow checkpoint/wire schema; Shared/mmap/marks/SIMD | Interleaving suite before/after; protocol migration/re-encode tests; anchor/snapshot behavior across checkpoint; decoder fuzz/round-trip limits; cross-thread API tests. |

**Compatibility gating:** P0-P1 keep the in-memory op shapes (`InsertOp`,
`DeleteOp`, `UndoOp`, anchors) and convergence semantics; VV/observed-set change
is internal but must be schema-versioned before wire freeze. P1 run coalescing
is storage/emission-only; existing `FragmentId`/`EditId`/`Anchor` values and
`fragment_exists` results stay identical. P2 ordering change is explicitly a
new protocol version; do not reinterpret existing parent-only ops.

---

## 7. Cross-cutting test and benchmark matrix

Add as implementation proceeds (converting randomized tests to seeded
`(seed: u64)` enables Blood `--fuzz/--seeds/--replay`; `pkg/verify` can be
vendored if offline package cache remains unavailable):

- **Correctness/oracles:** current byte-vector model for random local edits;
  randomized multi-replica delivery forward/reverse/interleaved with duplicates;
  out-of-order parent arrival, delete-before-target across actor seq gaps, undo
  LWW stale/conflicting ops, transaction atomicity (malformed batch leaves state
  unchanged), owner validation, invalid UTF-8 byte-exact APIs, deep insertion
  chains, anchors at hidden boundaries and bias children, snapshot immutability
  across all operations.
- **New invariants:** B-tree leaf/internal min/max occupancy, no empty leaves,
  byte/line summaries equal recomputation, incremental splice equals full
  rebuild, run/mapping equivalence, hidden-interval cache equals recomputation,
  compaction leaves all pinned snapshots/text identical, epoch rejects stale
  snapshot reads.
- **Benchmarks (add `bench_*` functions for `blood bench` or keep `main`
  smoke):** 1M-line open/materialize, 10k sequential typing (fragments, runs,
  nodes, allocs/bytes), random middle insert/delete on large doc, remote batch
  apply (1k-10k ops), undo/redo/abort batches, `text_range`/`line_of_offset`/
  `offset_of_line`/`anchor_at`/`resolve` random queries, snapshot creation +
  reads, compaction memory/time, copy/allocation counters. Track node/piece
  counts, arena bytes, and `@budget` checks around hot paths to prevent clone
  regressions. Measure `--release` (default optimized) and repeated paired runs;
  don't trust a single noisy `--lto` run.

---

## 8. Disagreements and open decisions

| Topic | Research disagreement / hazard | Recommendation |
|---|---|---|
| **Ordering model** | 03: Weft's parent-anchor tree is RGA-like and can backward-interleave; Fugue/FugueMax fix it. 01/02: haven't verified Weft's invariants, and changing ordering is protocol-breaking; `bias_right` is not right-origin. | Keep current ordering through P1; add interleaving tests; make Fugue a P2 protocol-versioned change with explicit right-origin/side fields only if Tyxt needs maximal non-interleaving. |
| **Out-of-order delivery** | Zed/Loro/Yrs defer ops until causal version observed (cleaner invariants, needs buffering/wait semantics). Weft applies anytime with lazy parent/delete targets (tests depend on it). | Preserve Weft's apply-anytime behavior (avoid semantic/API change), but fix VV gap claims with exact `KnownSet`/observed coverage. Deferred queue is a separate protocol/API decision. |
| **Undo model** | Zed allows any replica to undo any edit and keeps append-only `(edit,undo)` counts; Weft restricts undo to edit owner and overwrites per-edit LWW state. Loro/Yjs/Automerge use local inverse/compensating ops instead of replicated visibility. | Keep owner-scoped replicated visibility (README/tests and Tyxt locked context); do not change owner validation. If versioned visibility/`edits_since` is needed later, add immutable undo log/max-over-history; local inverse undo requires Tyxt semantic decision. |
| **Run coalescing** | Zed does not coalesce per-keystroke fragments (relies on cheap fragments + Locator); Yjs/Loro/Automerge compress runs heavily. Merging FragmentIds directly breaks anchors/undo/delete targets/snapshots. | Stage physical text/piece/run coalescing while preserving `FragmentId`/`EditId` via `edit_bounds` and immutable split/expand; defer origin-tree compression/Fugue until stable-ID tests pass. |
| **B-tree arity/chunk** | xi/Ropey ~1 KB leaves/8-24 children; Zed 128 B chunks/12 children; Loro 12 internal; Diamond 32-entry leaves; Weft currently 32 pieces/16 KiB/16 internal. No universal constant; workload-dependent. | Start from coalesced pieces and tune `LEAF_MAX` 64-128, `INT_MAX` 16-32, `PIECE_CHUNK` 4-16 KiB on Weft traces; do not copy Zed/xi chunk sizes into a fragment-reference tree. |
| **Snapshot reclamation** | Zed Arc refcount gives automatic node reclamation with shared snapshots; Loro shallow snapshots cut history entirely; Blood has no GC, `Shared` is linear coarse RC. | Use explicit root-slot/pin contract + mark-copy compaction for nodes, and a separate ack+pins/shallow-cut policy for fragments/tombstones. No per-node RC and no silent reuse while snapshots exist. |
| **`resolve_at` hidden anchors** | `resolve` collapses hidden/deleted anchors to the visible boundary; `resolve_at` currently returns `0` for anchors in hidden text (`README` says hidden anchor resolves 0 for snapshot, while 02/03 flag the semantic difference). | Preserve current behavior until Tyxt decides, but document/test it explicitly; do not "fix" one side accidentally during incremental visibility/snapshot work. If unify, choose boundary-collapse for consistency under a behavior version. |
| **Undo/version history** | Zed records immutable undo entries usable by `was_visible(version)`/`edits_since`; Weft's overwrite map cannot answer historical visibility from current doc alone. | Keep compact last-writer state for now; store enough immutable history only if Tyxt needs historical sync/diff/versioned queries; snapshots are materialized roots, not history checkpoints. |
| **Text layout** | Zed moves text out of fragments into separate visible/deleted ropes; Weft fragments own text and pieces reference spans. | Text arena + spans keeps Weft's single-copy model without a second visible/deleted rope; deleted text remains in fragments/arena needed for undo/anchors. |

---

## 9. Explicit risks to convergence, anchors, undo, snapshots

1. **VV/delete coverage changes can alter merged text.** Any change from max-VV
   coverage to observed-set coverage changes which concurrent fragments a delete
   hides on gap histories. All replicas must use the same rule and wire version;
   test out-of-order insert/delete/undo across replicas, delete-before-target,
   and delete targets above gaps. Never advance causal version across gaps.
2. **Incremental splice vs insertion-tree emission.** Local splice assumes the
   visible offset equals emitted position; remote inserts/children at interior
   fragment offsets, hidden parent fragments, bias boundaries, and out-of-order
   parents can differ. Keep a debug fallback equality check against full
   `emit_all_pieces`/rebuild; fallback triggers must be identical semantically,
   not just fast. Never hide child fragments when a parent fragment is hidden or
   undone.
3. **Node immutability/snapshot roots.** Path copying must create new nodes and
   never mutate nodes/ranges reachable from an old root. Flat pooled slices and
   order labels must be append-only (or clearly generation-versioned). `Snapshot`
   raw root plus compaction without a pin/epoch contract silently corrupts old
   reads; `resolve_at` must not use current-doc placement/visibility caches.
4. **Run coalescing identity.** Anchors, delete targets, undo records, and
   `fragment_exists` all assume stable `(actor, seq) + byte offset`. A run must
   retain exact per-edit byte bounds and lamports; merging distinct FragmentIds
   or mutating run text/bounds in place breaks old anchors/snapshots and can
   diverge replicas if coalescing is arrival-order-dependent. Moving an edit out
   of a run must preserve its owner, count, LWW timestamp, transaction grouping,
   and bias behavior. Undo/delete visibility boundaries must split visible
   pieces exactly.
5. **Delete/undo cache invalidation.** Hidden intervals and visible lengths are
   derived state. Any new/updated/undone delete, undo LWW overwrite, compaction,
   fragment arrival, or undo-state change must mark every affected target
   fragment dirty; pending delete targets must not be dropped before their
   target arrives. Debug/test recomputation from raw delete refs is required.
6. **Undo ownership/LWW.** Do not accidentally make run-level or range-level
   undo allow cross-actor toggles, additive counts, or lose `(lamport, actor)`
   tie-breaks. Preserve "reject invalid undo without marking seen"; pin live
   undo/redo and delete ops against compaction. `abort_transaction` emits a
   replicated undo record; it is not an erasure and must remain convergent/undone
   state for other replicas.
7. **Snapshot/arena GC and tombstone GC are different problems.** Compacting
   node arena nodes does not justify deleting fragments, tombstone targets, or
   undo state still needed by anchors, live snapshots, undo/redo, proposals, or
   out-of-order ops. Acked/shallow truncation must reject concurrent/pre-cutoff
   updates rather than mis-merge; anchors into trimmed history need explicit
   invalidation/rebind semantics.
8. **Metadata/byte semantics.** Keep byte offsets and raw invalid UTF-8 bytes;
   do not use UTF-8 char-boundary splits or `to_str` copies in internal paths.
   If CRLF/UTF-16/char summaries are added, define seam/line-ending invariants
   and validate them; `Piece.lines` arithmetic is additive over byte ranges, but
   slicing a piece requires recounting the partial byte range.

---

## 10. One-page bottom line

Do **P0-1/P0-2 first** (gap-safe versioning; batch staging and clone cleanup):
they are high-confidence correctness/perf wins with small diffs. Then land
**P0-3/P0-4/P0-5** (B-tree splice/queries, text arena, cached visibility) to make
general local edits and queries incremental on the existing data model. After
that, **P1-1/P1-2/P1-3** give the architectural payoff: flat pooled B-tree with
tuned arity, typing runs that preserve all IDs/anchors/undo, and indexed
anchor/fragment/delete lookup. **P1-5** establishes a real snapshot pin/root-slot
and compaction contract before memory reclamation is enabled. Leave ordering
changes (Fugue/FugueMax), shallow history/wire serialization, and cross-thread
shared chunks to P2 with explicit protocol versions. Every stage keeps an oracle
(full rebuild/byte model) in tests and benchmarks node/piece/allocation counts,
not only latency.
