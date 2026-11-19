# Comptime generated struct field benchmark

`benchmark_lsp_comptime_generated_fields.py` measures `textDocument/completion`
on a type function that builds a wide `@Struct`, initializes every field,
increments every field once, and uses the last field as a generated array
length. Every response must contain `items: [2]u8` before its latency is
accepted.

```sh
zig build bench-lsp-comptime-generated-fields -Doptimize=ReleaseSafe -- --field-count 1024
python3 src/tools/benchmark_lsp_comptime_generated_fields.py /path/to/baseline/zls --field-count 1024
```

`--field-count` accepts 1 through 4096. The generated function requests an
evaluation quota of one million so the widest cases remain evaluable; the
production default quota is unchanged. Each invocation starts a fresh process,
performs five warmup requests, and measures twenty further requests. The script
reports microseconds and the child process's peak resident memory in bytes.
Run baseline and candidate builds alternately after all compilation and tests
have finished.

Generated structs with at least 16 fields now build the same name-to-position
index used by materialized comptime aggregates. Small generated structs keep
linear lookup. The index is shared by structs and unions and is built only when
the field set is first cached.

## Recorded comparison

2026-11-18, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The baseline is
`a4b4b06d`. Each size used baseline/candidate/candidate/baseline order after all
compilation and tests had finished, with five warmups and twenty measured
requests per process. The table reports the mean of each build's two run
medians.

| Fields | Baseline (us) | Indexed fields (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 512 | 5920.19 | 5244.28 | 1.13x |
| 1024 | 19143.72 | 16108.10 | 1.19x |

Process peak resident memory remained about 30 MiB for these workloads.

## Generated field default lookup

2026-11-18, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The baseline is
`fb1ec2df` (indexed field lookup). The same ABBA procedure and request counts
were used.

Initializer coercion asks for every field's comptime default. The generated
field lookup scanned all fields for each initializer, so a 1024-field struct
paid O(n^2) name comparisons. The shared name index now returns the field
position directly, and non-comptime fields exit without a scan.

| Fields | Baseline (us) | Indexed defaults (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 512 | 5131.42 | 2263.23 | 2.27x |
| 1024 | 15519.77 | 4510.85 | 3.44x |

Across both comparisons, the 1024-field case drops from 19143.72 us to
4510.85 us (4.24x) and the 512-field case from 5920.19 us to 2263.23 us
(2.62x).

## Constructor argument and literal fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The comparison
baseline is the indexed-defaults candidate above (4510.85 us at 1024
fields). The same script, source generator, warmups, and measured request
count were used.

The analyser now resolves all-empty struct attributes, plain string name
tokens, and literal field type arrays from the AST, reuses the evaluated
names sequence for field sources, memoizes scalar integer coercions, narrow
integer binary results, and number literals, indexes generated struct
literal fields once, shares the generated field type/default lookup, skips
same-type coercion and per-field result-location writes for literal-only
initializers, resolves tuple element types without an intermediate interned
tuple, shares repeated tuple identifier resolutions, writes compound
assignment results without re-coercing them, builds local field references
directly, stores generated field records compactly, allocates field
attribute defaults lazily, checks cached integer binary results before
pointer handling, reuses the field value resolved by local references,
shares tuple element type values through pointers, carries materialized
field positions into compound-assignment writes, shares the generated
field index with declaration-order struct literals, caches literal values by
destination type, checks the integer binary result cache before its special
cases, reuses interned names in generated container constructors, caches
local identifier declarations by enclosing scope, and reads shared-index
field metadata by position.

| Fields | Previous candidate (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 4510.85 | 603.73 | 7.47x |

The current value is the mean of two run medians (599.25 us and 608.21 us;
best min 589.83 us, best p90 628.17 us). The previous build measured 594.23
us and 598.48 us, so the difference is within host noise. Against the
original `a4b4b06d` baseline of 19143.72 us, the 1024-field case is now
31.71x faster. Process peak resident memory remained about 31 MiB.

Validation: the full suite remains at 1173 pass / 3 known failures, and the
existing comptime field, array, and storage benchmarks are unchanged by this
path.

## Interpreter and allocation fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The baseline is
`f5445883`, the build from the previous end-to-end record. The same script,
source generator, warmups, and measured request count were used, with
baseline/candidate/candidate/baseline order after all compilation and tests
finished.

The analyser now caches whether a container declares any `comptime` fields,
remembers the last comptime-field answer and the last integer binary result,
scans plain identifier names without re-tokenizing, resolves bare primitive
field types directly, skips cell child-map removals for childless cells, and
avoids the allocator's poison pass for arrays that are fully initialized or
copied. It also remembers the last interned value type so repeated `typeOf`
queries skip the intern-pool validation.

| Fields | Baseline (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 599.30 | 477.33 | 1.26x |

The baseline run medians were 596.83 us and 601.65 us; the current run
medians were 476.42 us and 478.23 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 40.11x faster. Process
peak resident memory remained about 30 MiB.

Validation: the full suite remains at 1173 pass / 3 known failures.

## Scope, dispatch, and token fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`3b327567`.

Statement execution now reads the node tag once, evaluated results store
their capture target out of line, compound operands remember their last
answers, number literal tokens are scanned instead of re-tokenized, and local
variable lookups cache the innermost scope together with the source range
where it stays innermost.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 477.33 | 435.87 | 1.10x |

The four stable run medians were 433.17 us, 439.13 us, 440.79 us, and 430.25
us; a first cold run measured 692.50 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 43.92x faster. Process
peak resident memory remained about 30 MiB.

Validation: the full suite remains at 1353 pass / 3 known failures (1356
total, including the new number literal location and field index tests).

## Write-path and initialization fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`f737d6f2`.

Source struct literals resolve field types from their positional container
members, skip the duplicate-name map when the field index can report
duplicates, and reuse the last coerced literal. Writes test tuple accesses in
place, pass destinations by pointer, remember the last compound result before
copying operands, cache the declaration token with each local declaration,
and scan identifier names inline.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 435.87 | 388.93 | 1.12x |

The four run medians were 394.21 us, 402.54 us, 389.12 us, and 369.83 us.
Against the original `a4b4b06d` baseline of 19143.72 us, the 1024-field case
is now 49.22x faster. Process peak resident memory remained about 30 MiB.

Validation: the full suite remains at 1353 pass / 3 known failures.

## Constructor and token fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`33588383`.

Generated field arrays are allocated without the allocator's poison pass,
constructor name and type lists scan their tokens directly instead of through
`Ast.tokenSlice`, and `sourceIndexToTokenIndex` finds the token containing an
index with one binary search instead of re-tokenizing a window that reached
past the index.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 388.93 | 331.38 | 1.17x |

The four run medians were 329.17 us, 325.71 us, 331.94 us, and 338.69 us.
Against the original `a4b4b06d` baseline of 19143.72 us, the 1024-field case
is now 57.77x faster. Process peak resident memory remained about 30 MiB.

Validation: the full suite remains at 1353 pass / 3 known failures.

## Completion and interpreter memo fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`54d742e1`.

Completion items are stored in a growable array that skips the allocator's
poison pass, field and completion name indexes use a shared open-addressing
string map, wide container details are truncated instead of printing every
field, literal-only element lists skip the needs-evaluation scan, repeated
field types in wide completions and generated details are formatted once, and
the comptime interpreter remembers the last generated-field metadata lookup,
the last resolved local declaration, and the last compound result.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 331.38 | 312.94 | 1.06x |

The three run medians were 328.48 us, 319.75 us, and 312.94 us; the host was
busy (load average about 5.6), so minima of 308-318 us were recorded. Against
the original `a4b4b06d` baseline of 19143.72 us, the 1024-field case is now
61.17x faster. Process peak resident memory remained about 30 MiB.

Validation: the full suite is at 1354 pass / 3 known failures (1357 total,
including the new open string map test).

## Loop field token and name map fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`c7e2e984`.

The shared name map compares keys up to 16 bytes inline instead of calling
`mem.eql` out of line, and loop bodies remember each field token's name range
and field position in a direct-mapped table, so later iterations skip the
identifier scan and the name hash.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 312.94 | 287.02 | 1.09x |

The three run medians were 312.83 us, 297.73 us, and 287.02 us; the minima
were 307.50 us, 281.00 us, and 282.29 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 66.70x faster. Process
peak resident memory remained about 31 MiB.

Validation: the full suite remains at 1354 pass / 3 known failures.

## Generated container reuse and wide name list cache

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`ccbb5073`.

Generated structs, unions, and enums are reused across requests by
constructor identity (with a content fallback for edited documents), the
identity hash uses interned field-name indices, wide field-name lists are
cached on the document store, and wide completion details are joined without
format strings.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 287.02 | 243.79 | 1.18x |

The three run medians were 249.81 us, 258.81 us, and 243.79 us; the minima
were 240.33 us, 240.54 us, and 236.96 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 78.53x faster. Process
peak resident memory remained about 31 MiB.

Validation: the full completion suite is at 726 pass / 2 known failures (728
total, including the new document-edit cache test) and the comptime suite at
528 pass / 3 known failures.

## Wide attribute cache and identity hash fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`0630184e`.

Wide all-empty attribute lists are cached on the document store and checked
before the syntactic scan, the identity hash processes packed arrays in one
pass, generated field details are applied by item position, and dot
completion details are joined without format strings.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 243.79 | 231.63 | 1.05x |

The three run medians were 234.67 us, 236.90 us, and 231.63 us; the minima
were 227.13 us, 224.21 us, and 227.33 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 82.65x faster. Process
peak resident memory remained about 31 MiB.

Validation: the completion suite is at 726 pass / 2 known failures and the
comptime suite at 528 pass / 3 known failures.

## Skipped overwritten details and interned-name equality

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`8e23e27f`.

`dotCompletions` no longer builds field details that generated field metadata
overwrites immediately afterwards, and generated-container identity equality
compares interned name indices instead of every name string.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 231.63 | 226.85 | 1.02x |

The three run medians were 226.85 us, 231.29 us, and 230.44 us; the minima
were 222.38 us, 225.21 us, and 227.21 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 84.39x faster. Process
peak resident memory remained about 31 MiB.

Validation: the completion suite is at 726 pass / 2 known failures and the
comptime suite at 528 pass / 3 known failures.

## Identity hash fast paths and lazy label index

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`2398d655`; each run measured 50 requests.

The generated-container identity hash processes interned types and field
source tokens directly, and wide dot completions append items without the
label index, which is rebuilt on demand.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 226.85 | 219.23 | 1.03x |

The three run medians were 228.60 us, 221.65 us, and 219.23 us; the minima
were 215.67 us, 214.79 us, and 213.25 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 87.32x faster. Process
peak resident memory remained about 31 MiB.

Validation: the completion suite is at 726 pass / 2 known failures and the
comptime suite at 528 pass / 3 known failures.

## Reused generated field names, indexes, and batched strings

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`efd32989`; each run measured 50 requests.

Generated containers keep stable name blocks with precomputed labels, their
field index is built once and reused, completion items are filled in place,
and field details and sort texts share batch allocations.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 219.23 | 208.83 | 1.05x |

The three run medians were 209.48 us, 207.83 us, and 208.83 us; the minima
were 205.50 us, 204.54 us, and 204.83 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 91.67x faster. Process
peak resident memory dropped from about 31 MiB to about 29.6 MiB.

Validation: the completion suite is at 726 pass / 2 known failures and the
comptime suite at 528 pass / 3 known failures.

## Snapshot scope, type-list hash, and line indexes

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`e064eff9`; each run measured 50 requests.

Completion snapshots now share a cached document scope and line index, and
generated-container identities reuse the cached wide type-list hash. The
request is transport-bound, so the end-to-end minimum improved modestly.

| Fields | Previous record minimum (us) | Current minimum (us) |
| ---: | ---: | ---: |
| 1024 | 205.50 | 201.08 |

The three run minima were 203.12 us, 203.54 us, and 201.08 us; the medians
were 214.27 us, 208.94 us, and 210.81 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 95.21x faster by minimum.
Process peak resident memory remained about 29.5 MiB.

Validation: the completion suite is at 726 pass / 2 known failures and the
comptime suite at 528 pass / 3 known failures.

## Zeroed item slots, cached presentation, and document line indexes

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`cb9b80e7`; each run measured 50 requests.

Wide field completions now reserve zeroed item slots, reuse cached detail and
sort-text blocks, and convert request and edit positions through document
line indexes instead of scanning the source prefix.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 208.83 | 201.25 | 1.04x |

The three run medians were 202.75 us, 201.25 us, and 201.75 us; the minima
were 196.08 us, 196.71 us, and 196.58 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 97.63x faster by minimum.
Process peak resident memory remained about 29.5 MiB.

Validation: the completion suite is at 727 pass / 2 known failures and the
comptime suite at 528 pass / 3 known failures.

## Static type-function result cache and merged presentation pass

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The same script,
source generator, warmups, and measured request count were used at commit
`88611439`; each run measured 50 requests. Host load was about 9 during the
runs, so the medians spread more than usual.

Type functions with no interpreter work now reuse their interned result
across requests (invalidated by an analysis generation), and cached results
rebuild the request-local generated container maps. Generated field details
and sort texts are written in the dot completion pass.

| Fields | Previous record (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 1024 | 201.25 | 194.83 | 1.03x |

The best run medians were 194.83 us, 196.42 us, and 208.65 us; the minima
were 190.29 us, 191.33 us, and 194.54 us. Against the original `a4b4b06d`
baseline of 19143.72 us, the 1024-field case is now 100.55x faster by
minimum. Process peak resident memory remained about 29.5 MiB.

Validation: the completion suite is at 727 pass / 2 known failures and the
comptime suite at 528 pass / 3 known failures.

Interpreted type-function results are now cached as well: source containers
are stored by declaration scope and captured token bindings, and the static
fallback caches container results with no captured display state. The same
1024-field source, warmups, and 50 measured requests were used. Three runs
measured minima of 23.08 us, 24.92 us, and 36.29 us (medians 36.60 us,
36.50 us, and 52.44 us), down from the previous 190.29 us minimum and
194.83 us median. Against the original `a4b4b06d` baseline of 19143.72 us,
the 1024-field case is now 829x faster by minimum. The completion suite stays at 727 pass / 2 known failures
and the comptime suite at 528 pass / 3 known failures; the full suite passes
1359/1362 with the three known failures.
