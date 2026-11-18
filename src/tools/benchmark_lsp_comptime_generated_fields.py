#!/usr/bin/env python3
"""Measure wide generated-struct field access through checked completions."""

import argparse
import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True
from benchmark_lsp_comptime import measure_completion


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--field-count", type=int, default=1024)
    parser.add_argument("--warmup", type=int, default=5)
    parser.add_argument("--rounds", type=int, default=20)
    args = parser.parse_args()
    if not 1 <= args.field_count <= 4096:
        parser.error("field-count must be 1..4096")
    if args.warmup < 0 or args.rounds < 1:
        parser.error("warmup must be non-negative and rounds positive")

    count = args.field_count
    names = ", ".join(f'"field_{index}"' for index in range(count))
    types = ", ".join("usize" for _ in range(count))
    attributes = ", ".join(".{}" for _ in range(count))
    initializers = ", ".join(f".field_{index} = 1" for index in range(count))
    writes = " ".join(f"state.field_{index} += 1;" for index in range(count))
    source = "\n".join((
        f"const Record = @Struct(.auto, null, &.{{ {names} }}, &.{{ {types} }}, &.{{ {attributes} }});",
        "fn Run() type {",
        "    @setEvalBranchQuota(1000000);",
        f"    var state: Record = .{{ {initializers} }};",
        f"    {writes}",
        f"    const length = state.field_{count - 1};",
        "    return struct { items: [length]u8 };",
        "}",
        "const selected: Run() = undefined;",
        "const field = selected.",
        "",
    ))
    expected = {"items": "[2]u8"}
    metrics = measure_completion(args.binary, source, expected, args.warmup, args.rounds)
    print(json.dumps(dict(metrics, field_count=count), indent=2))


if __name__ == "__main__":
    main()
