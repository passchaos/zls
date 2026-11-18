# In-process server benchmark

`benchmark_server.zig` drives the LSP server directly through
`sendRequestSync`, so measurements exclude JSON-RPC transport and client
decoding. It opens the given source under an `untitled:///` URI and repeats a
completion request at a fixed position.

```sh
zig build bench-server -Doptimize=ReleaseSafe -- source.zig line character rounds
```

`line` and `character` are zero-based. The tool performs five warmups, then
reports min, median, and p90 in microseconds for the measured requests.

## Initial measurements

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe.

| Workload | In-process | Python LSP client |
| --- | ---: | ---: |
| Typed comptime field condition | 13.0 us | ~130 us |
| 2048-field generated `@Struct` | 8998 us | ~10000 us |

The typed condition shows that JSON-RPC transport dominates small requests.
The 2048-field constructor case is server-bound.

Sampling the 2048-field run places most server CPU in `memset`. A first
attempt that cached the zeroed `alignments`, `defaults`, and
`comptime_fields` arrays for all-empty attributes did not move the case
(9179 us versus 8998 us). The call graph attributes the remaining `memset`
to `Value.create` and intern-pool/string-pool setup, so the next step is to
measure those callers separately before changing the constructor path.
Initializing `Value` fields in place instead of a whole-struct assignment
also stayed within noise (8857 us versus 8998 us), so the remaining cost is
spread across type resolution and intern-pool setup rather than one copy.
Caching empty aggregate values for repeated attribute literals regressed
(10242 us versus 8998 us); the cache hash cost exceeds the saved
allocations.
