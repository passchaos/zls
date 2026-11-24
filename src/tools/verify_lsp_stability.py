#!/usr/bin/env python3
"""Replay concurrent cold imports, aggregate hovers and edits over stdio LSP."""

import argparse
import json
import os
from pathlib import Path
import signal
import statistics
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from benchmark_lsp_references import Client


class ReplayClient(Client):
    def batch(self, requests, timeout):
        pending = {}
        started = time.monotonic()
        for method, params in requests:
            self.sequence += 1
            pending[self.sequence] = method
            self.send(dict(id=self.sequence, method=method, params=params))
        replies = []
        while pending:
            try:
                message = self.receive(started + timeout)
            except TimeoutError as error:
                raise TimeoutError(f"{len(pending)} LSP replies still pending after {timeout:g} seconds") from error
            if "method" in message:
                if "id" in message:
                    self.send(dict(id=message["id"], result=None))
                continue
            method = pending.pop(message["id"])
            if "error" in message:
                raise AssertionError(f"{method}: {message['error']}")
            replies.append((method, message.get("result")))
        return replies, (time.monotonic() - started) * 1000


def position(source, anchor, offset=0):
    matches = [(row, line) for row, line in enumerate(source.splitlines()) if anchor in line]
    if len(matches) != 1:
        raise AssertionError(f"expected one occurrence of {anchor!r}")
    row, line = matches[0]
    column = line.index(anchor) + offset
    return dict(line=row, character=len(line[:column].encode("utf-16-le")) // 2)


def run_case(binary, root, source, requests, rounds, timeout, stderr_path, zig):
    with tempfile.TemporaryDirectory(prefix="zls-stability-config-") as directory:
        config = Path(directory) / "zls.json"
        settings = dict(enable_build_on_save=False)
        if zig:
            settings["zig_exe_path"] = str(zig.resolve())
        config.write_text(json.dumps(settings))
        uri = (root / "src/main.zig").as_uri()
        with stderr_path.open("w") as stderr:
            process = subprocess.Popen([str(binary), "--config-path", str(config)], cwd=root,
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
                                       start_new_session=True)
            client = ReplayClient(process)
            try:
                client.batch([("initialize", dict(processId=os.getpid(), rootUri=root.as_uri(),
                    capabilities=dict(textDocument=dict(completion=dict(completionItem=dict(snippetSupport=True)),
                        definition=dict(linkSupport=True), hover=dict(contentFormat=["plaintext"])))))], timeout)
                client.notify("initialized", {})
                client.notify("textDocument/didOpen", dict(textDocument=dict(
                    uri=uri, languageId="zig", version=1, text=source)))
                samples = []
                reply_count = 0
                for iteration in range(rounds):
                    if iteration:
                        # Repeatedly add/remove trivia without touching files on disk.
                        text = source + ("\n// stability replay\n" if iteration % 2 else "")
                        client.notify("textDocument/didChange", dict(textDocument=dict(uri=uri, version=iteration + 1),
                                      contentChanges=[dict(text=text)]))
                    batch = []
                    for method, params in requests:
                        if method == "textDocument/inlayHint":
                            params = dict(range=dict(start=dict(line=0, character=0),
                                          end=dict(line=len(source.splitlines()), character=0)))
                        batch.append((method, dict(textDocument=dict(uri=uri), **params)))
                    replies, elapsed = client.batch(batch, timeout)
                    for method, result in replies:
                        if method.endswith(("hover", "definition", "completion")) and not result:
                            raise AssertionError(f"empty {method} result")
                        if method.endswith("completion"):
                            items = result.get("items", []) if isinstance(result, dict) else result
                            if not items:
                                raise AssertionError("empty completion items")
                    samples.append(elapsed)
                    reply_count += len(replies)
                client.batch([("shutdown", None)], timeout)
                client.notify("exit", None)
                process.wait(timeout=timeout)
                if process.returncode:
                    raise AssertionError(f"ZLS exited with {process.returncode}")
                return dict(passed=True, replies=reply_count, rounds=rounds,
                            median_batch_ms=statistics.median(samples), maximum_batch_ms=max(samples))
            finally:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
                process.stdin.close()
                process.stdout.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--project", type=Path, help="Also replay requests against an agent-learn checkout")
    parser.add_argument("--zig", type=Path, help="Override the Zig compiler used by the server")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.rounds < 1 or args.timeout <= 0:
        parser.error("rounds and timeout must be positive")
    args.output.mkdir(parents=True, exist_ok=True)
    cases = []
    with tempfile.TemporaryDirectory(prefix="zls-stability-source-") as directory:
        root = Path(directory)
        source = 'const std = @import("std");\nconst Io = std.Io;\npub fn useIo(io: Io) void { _ = io; }\n'
        pos = position(source, "std.Io", len("std.I"))
        cases.append(("cold_concurrent_imports", root, source,
                      [("textDocument/" + method, dict(position=pos))
                       for _ in range(16) for method in ("hover", "definition")]))
        source = '\n'.join(('fn take(comptime value: anytype) void { _ = value; }',
            'const vector = @as(@Vector(2, usize), .{ 1, 0 });',
            'const array = @as([2]usize, .{ 1, 0 });',
            'const tuple = .{ @as(usize, 1), @as(usize, 0) };',
            'comptime { take(vector); take(array); take(tuple); }', ''))
        requests = [("textDocument/hover", dict(position=position(
                    source, anchor, len("const ") + 1 if anchor.startswith("const ") else len("take(") + 1)))
                    for anchor in ("const vector", "const array", "const tuple", "take(vector)", "take(array)", "take(tuple)")]
        cases.append(("aggregate_hovers", root, source, requests))
        if args.project:
            root = args.project.resolve()
            source = (root / "src/main.zig").read_text()
            requests = []
            for anchor, offset in (("netz.runtime.Backend.init", len("netz.runtime.Backend.")),
                                   ("client.requestUriWithTimeout", len("client.")),
                                   ("std.json.parseFromSlice", len("std.json."))):
                pos = position(source, anchor, offset)
                requests.extend(("textDocument/" + method, dict(position=pos))
                                for method in ("completion", "definition", "hover"))
            requests.extend((("textDocument/inlayHint", {}), ("textDocument/semanticTokens/full", {})))
            cases.append(("project_concurrent_edits", root, source, requests))
        report = dict(binary=str(args.binary.resolve()), cases={})
        for name, root, source, requests in cases:
            try:
                result = run_case(args.binary.resolve(), root, source, requests, args.rounds,
                                  args.timeout, args.output / (name + ".stderr.log"), args.zig)
            except (AssertionError, RuntimeError, TimeoutError, subprocess.TimeoutExpired) as error:
                result = dict(passed=False, error=str(error))
            report["cases"][name] = result
            print(name + ": " + json.dumps(result), flush=True)
        (args.output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    return 0 if all(result["passed"] for result in report["cases"].values()) else 1


if __name__ == "__main__":
    sys.exit(main())
