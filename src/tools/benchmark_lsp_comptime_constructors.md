# Comptime generated container benchmark

`benchmark_lsp_comptime_constructors.py` measures `textDocument/completion` on
a type function that builds a wide `@Struct` from generated name, type, and
attribute arrays. Every response must contain every expected field and type
before its latency is accepted.

```sh
zig build bench-lsp-comptime-constructors -Doptimize=ReleaseSafe -- --field-count 2048
python3 src/tools/benchmark_lsp_comptime_constructors.py /path/to/baseline/zls --field-count 2048
```

`--field-count` accepts 1 through 4096. The generated function requests an
evaluation quota of one million so the widest cases remain evaluable; the
production default quota is unchanged. Each invocation starts a fresh process,
performs five warmup requests, and measures twenty further requests. The script
reports microseconds and the child process's peak resident memory in bytes.
Run baseline and candidate builds alternately after all compilation and tests
have finished.

The benchmark exercises generated-container name handling rather than field
access. Names are materialized and checked for duplicates before the container
type is built. Small lists keep the allocation-free pairwise scan; lists with
at least 32 names use a set so the check stays linear instead of quadratic.

## Recorded comparison

2026-11-18, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The baseline is
`d0ad353f`. Each size used baseline/candidate/candidate/baseline order after all
compilation and tests had finished, with five warmups and twenty measured
requests per process. The table reports the mean of each build's two run
medians.

| Fields | Baseline (us) | Indexed names (us) | Speedup |
| --- | ---: | ---: | ---: |
| 512 | 2806.71 | 2492.18 | 1.13x |
| 2048 | 15114.56 | 10336.15 | 1.46x |

The 16- and 32-field controls remain on the unchanged small-list path.
Process peak resident memory remained about 29.6 MiB for these workloads.

Validation: the analysis suite, including the `@Struct`/`@Union`/`@Enum`
constructor cases in `tests/analysis/builtins.zig`, passes with the final
candidate. The existing comptime array, field, and storage benchmarks are
unchanged by this path.

## Constructor argument and completion fast paths

2026-11-19, Apple Silicon macOS, Zig 0.16.0, ReleaseSafe. The baseline is the
indexed-names candidate above (10336.15 us at 2048 fields). The constructor
argument, literal, generated field, and completion-adjacent fast paths from
the generated-field benchmark apply to this workload as well.

| Fields | Previous candidate (us) | Current (us) | Speedup |
| ---: | ---: | ---: | ---: |
| 2048 | 10336.15 | 4603.67 | 2.25x |

The current value is a single run median (min 4352.13 us, p90 4997.75 us)
measured while unrelated host builds were running. Driving the same source
through the in-process harness measured 1333.63 us at that point, so most of
the remaining end-to-end time is JSON encoding and client decoding of the
2048 completion items rather than server analysis.

Later server-side changes bring the in-process harness to 1184.9 us (mean of
three 40-round ABBA medians), a further 1.13x on the same workload. The
end-to-end rerun then measured 4595.88 us median (min 4336.83 us), unchanged
from the earlier 4603.67 us, which confirms that the remaining end-to-end
time is response encoding and client decoding of the 2048 completion items
rather than server analysis.

## Profiling notes

Sampling the 2048-field constructor benchmark shows the server mostly waiting
for the next request while the Python client decodes responses. Server-side
samples that do land are dominated by `memset` during startup and large
allocation setup rather than by name matching. Further server-side gains need
a client-independent harness that drives the analyser directly.
