This directory contains support modules for the analysis backend in
`src/analysis.zig` and its comptime evaluator.

- `comptime.zig`: comptime expression evaluation, aggregate storage, and
  copy-on-write cells.
- `InternPool.zig`: interned types and values shared by analysis and
  evaluation.
- `specialization_cache.zig`: specialization keys and binding snapshots.
- `field_index.zig`: wide generated-container field lookup.
- `value_cell.zig`: mutable comptime storage with path freezing.
- `generated_fields.zig`, `result_location.zig`, `segmented_list.zig`,
  `string_pool.zig`, `callsite_names.zig`, `member_names.zig`: supporting
  indexes and helpers.

The main resolver and LSP-facing analysis still live in `src/analysis.zig`. It
lazily evaluates typed const struct initializers for comptime field reads, and
`src/tools/benchmark_server.zig` measures requests without a JSON-RPC client.
