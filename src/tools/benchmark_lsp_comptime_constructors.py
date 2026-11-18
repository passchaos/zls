#!/usr/bin/env python3
"""Measure generated-container constructors through checked LSP completions."""

import argparse
import json
from pathlib import Path
import sys

sys.dont_write_bytecode = True
from benchmark_lsp_comptime import measure_completion


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--field-count", type=int, default=2048)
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
    source = "\n".join((
        "fn Select() type {",
        "    @setEvalBranchQuota(1000000);",
        f"    return @Struct(.auto, null, &.{{ {names} }}, &.{{ {types} }}, &.{{ {attributes} }});",
        "}",
        "const selected: Select() = undefined;",
        "const field = selected.",
        "",
    ))
    expected = {f"field_{index}": f"field_{index}: usize" for index in range(count)}
    metrics = measure_completion(args.binary, source, expected, args.warmup, args.rounds)
    print(json.dumps(dict(metrics, field_count=count), indent=2))


if __name__ == "__main__":
    main()
