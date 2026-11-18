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

Sampling the 2048-field run places most server CPU in `memset`. The struct
constructor path zeroes `alignments`, `defaults`, and `comptime_fields` arrays
for every `@Struct` evaluation. The next optimization target is caching
constructor results by call site and evaluated arguments so those arrays are
converted once per request.
