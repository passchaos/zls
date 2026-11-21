//! Measure in-process LSP requests without a JSON-RPC client.
//! Run with `zig build bench-server -Doptimize=ReleaseSafe -- source.zig line character rounds [method] [fresh] [cputime]`.
//! `method` defaults to `completion`; `hover`, `definition`, `documentSymbol`,
//! `semanticTokens`, `semanticTokensRange`, `foldingRange`, `inlayHint`,
//! `signatureHelp`, `references`, `documentHighlight`, and `selectionRange`
//! are also accepted. `completionSerialized`, `semanticTokensSerialized`,
//! `semanticTokensRange`, `foldingRangeSerialized`, `inlayHintSerialized`,
//! and `documentSymbolSerialized` additionally run the response writer the
//! server uses. `completionAfterTokens` issues semantic tokens first so the
//! second request's warm-cache cost is measurable. `fresh` sends a
//! whole-document edit before
//! every request, so result caches miss and the measurement covers the
//! post-edit path; `freshToken` appends a declaration instead of a comment
//! so structural caches miss too. `didChange` times the edit notification
//! itself and requires one of the two modes. A trailing `cputime` switches
//! to thread CPU time.
const std = @import("std");
const zls = @import("zls");
const test_options = @import("test_options");
const types = zls.lsp.types;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);
    if (args.len < 5) return error.Usage;

    const path = args[1];
    const line = try std.fmt.parseInt(u32, args[2], 10);
    const character = try std.fmt.parseInt(u32, args[3], 10);
    const rounds = try std.fmt.parseInt(usize, args[4], 10);
    if (rounds == 0) return error.InvalidRounds;
    const method = if (args.len >= 6) args[5] else "completion";
    const fresh = args.len >= 7 and std.mem.eql(u8, args[6], "fresh");
    const fresh_token = args.len >= 7 and std.mem.eql(u8, args[6], "freshToken");
    const timed_did_change = std.mem.eql(u8, method, "didChange");
    if (timed_did_change and !(fresh or fresh_token)) return error.Usage;
    // An optional trailing `cputime` switches the timer to this thread's CPU
    // time, which stays meaningful on a busy host.
    const cputime = std.mem.eql(u8, args[args.len - 1], "cputime");

    const nowNanos = struct {
        fn now(io: std.Io, use_cputime: bool) u64 {
            if (use_cputime) {
                var ts: std.c.timespec = undefined;
                if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) == 0) {
                    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
                }
            }
            return @intCast(std.Io.Clock.awake.now(io).toNanoseconds());
        }
    }.now;

    const source = try std.Io.Dir.cwd().readFileAllocOptions(
        init.io,
        path,
        allocator,
        .limited(std.zig.max_src_size),
        .of(u8),
        0,
    );
    defer allocator.free(source);

    const cwd = try std.process.currentPathAlloc(init.io, allocator);
    defer allocator.free(cwd);

    var config: zls.configuration.UnresolvedConfig = .{
        .semantic_tokens = .full,
        .prefer_ast_check_as_child_process = false,
    };
    config.zig_exe_path = try std.Io.Dir.path.resolve(allocator, &.{ cwd, test_options.zig_exe_path });
    defer allocator.free(config.zig_exe_path.?);
    config.zig_lib_path = try std.Io.Dir.path.resolve(allocator, &.{ cwd, test_options.zig_lib_path });
    defer allocator.free(config.zig_lib_path.?);
    config.global_cache_path = try std.Io.Dir.path.resolve(allocator, &.{ cwd, test_options.global_cache_path });
    defer allocator.free(config.global_cache_path.?);

    var config_arena: std.heap.ArenaAllocator = .init(allocator);
    defer config_arena.deinit();
    const environ_map = try config_arena.allocator().create(std.process.Environ.Map);
    environ_map.* = .init(allocator);
    var config_manager: zls.configuration.Manager = try .init(init.io, config_arena.allocator(), environ_map);
    try config_manager.setConfiguration(.frontend, &config);
    _ = try config_manager.resolveConfiguration(config_arena.allocator());

    const server: *zls.Server = try .create(.{
        .io = init.io,
        .allocator = allocator,
        .transport = null,
        .config_manager = &config_manager,
    });
    defer server.destroy();

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    _ = try server.sendRequestSync(arena.allocator(), "initialize", .{ .capabilities = .{} });
    _ = try server.sendNotificationSync(arena.allocator(), "initialized", .{});

    const uri = try zls.Uri.parse(allocator, "untitled:///benchmark.zig");
    defer uri.deinit(allocator);
    _ = try server.sendNotificationSync(arena.allocator(), "textDocument/didOpen", types.TextDocument.DidOpenParams{
        .textDocument = .{
            .uri = uri.raw,
            .languageId = .{ .custom_value = "zig" },
            .version = 1,
            .text = source,
        },
    });

    var fresh_source: std.ArrayList(u8) = .empty;
    defer fresh_source.deinit(allocator);
    if (fresh or fresh_token) {
        try fresh_source.appendSlice(allocator, source);
        try fresh_source.appendSlice(allocator, if (fresh_token)
            "\nconst _bench_fresh_token = 1;\n"
        else
            "\n// fresh edit\n");
    }
    var version: i32 = 1;

    var samples: std.ArrayList(u64) = .empty;
    defer samples.deinit(allocator);
    const warmup = 5;
    // The real server builds one arena per message; `ZLS_FRESH_ARENA` makes the
    // benchmark do the same so that per-message arena cost is measurable.
    const fresh_arena = std.c.getenv("ZLS_FRESH_ARENA") != null;
    for (0..warmup + rounds) |index| {
        var round_arena: std.heap.ArenaAllocator = .init(allocator);
        defer if (fresh_arena) round_arena.deinit();
        const request_arena = if (fresh_arena) round_arena.allocator() else arena.allocator();
        if (!fresh_arena) _ = arena.reset(.retain_capacity);
        if (fresh or fresh_token) {
            version += 1;
            const text = if (index % 2 == 0) fresh_source.items else source;
            const change_start = nowNanos(init.io, cputime);
            _ = try server.sendNotificationSync(request_arena, "textDocument/didChange", types.TextDocument.DidChangeParams{
                .textDocument = .{ .uri = uri.raw, .version = version },
                .contentChanges = &.{.{ .text_document_content_change_whole_document = .{ .text = text } }},
            });
            if (timed_did_change) {
                const change_elapsed = nowNanos(init.io, cputime) - change_start;
                if (index >= warmup) try samples.append(allocator, change_elapsed);
                continue;
            }
        }
        const start = nowNanos(init.io, cputime);
        try sendBenchmarkRequest(server, request_arena, method, uri.raw, line, character);
        const elapsed = nowNanos(init.io, cputime) - start;
        if (index >= warmup) try samples.append(allocator, elapsed);
    }

    std.mem.sort(u64, samples.items, {}, std.sort.asc(u64));
    const min = samples.items[0];
    const median = samples.items[samples.items.len / 2];
    const p90 = samples.items[(samples.items.len - 1) * 9 / 10];
    var stdout_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    try stdout.interface.print(
        "rounds={d} min={d:.3}us median={d:.3}us p90={d:.3}us\n",
        .{ rounds, @as(f64, @floatFromInt(min)) / 1000.0, @as(f64, @floatFromInt(median)) / 1000.0, @as(f64, @floatFromInt(p90)) / 1000.0 },
    );
    try stdout.interface.flush();
}

fn sendBenchmarkRequest(
    server: *zls.Server,
    arena: std.mem.Allocator,
    method: []const u8,
    uri: []const u8,
    line: u32,
    character: u32,
) !void {
    const position: types.Position = .{ .line = line, .character = character };
    const text_document: types.TextDocument.Identifier = .{ .uri = uri };
    if (std.mem.eql(u8, method, "completion")) {
        _ = try server.sendRequestSync(arena, "textDocument/completion", types.completion.Params{
            .textDocument = text_document,
            .position = position,
        });
    } else if (std.mem.eql(u8, method, "hover")) {
        _ = try server.sendRequestSync(arena, "textDocument/hover", types.Hover.Params{
            .textDocument = text_document,
            .position = position,
        });
    } else if (std.mem.eql(u8, method, "definition")) {
        _ = try server.sendRequestSync(arena, "textDocument/definition", types.Definition.Params{
            .textDocument = text_document,
            .position = position,
        });
    } else if (std.mem.eql(u8, method, "documentSymbol")) {
        _ = try server.sendRequestSync(arena, "textDocument/documentSymbol", types.DocumentSymbol.Params{
            .textDocument = text_document,
        });
    } else if (std.mem.eql(u8, method, "semanticTokens")) {
        _ = try server.sendRequestSync(arena, "textDocument/semanticTokens/full", types.semantic_tokens.Params{
            .textDocument = text_document,
        });
    } else if (std.mem.eql(u8, method, "completionAfterTokens")) {
        // Two analysis requests after one edit; the caller compares the sum
        // against the individual timings to see how much the second request
        // benefits from caches warmed by the first.
        _ = try server.sendRequestSync(arena, "textDocument/semanticTokens/full", types.semantic_tokens.Params{
            .textDocument = text_document,
        });
        _ = try server.sendRequestSync(arena, "textDocument/completion", types.completion.Params{
            .textDocument = text_document,
            .position = position,
        });
    } else if (std.mem.eql(u8, method, "completionSerialized")) {
        const result = try server.sendRequestSync(arena, "textDocument/completion", types.completion.Params{
            .textDocument = text_document,
            .position = position,
        });
        const message = try zls.response_writer.completionResponseStringify(arena, .{ .number = 1 }, result);
        _ = message;
    } else if (std.mem.eql(u8, method, "semanticTokensSerialized")) {
        const result = try server.sendRequestSync(arena, "textDocument/semanticTokens/full", types.semantic_tokens.Params{
            .textDocument = text_document,
        });
        const message = try zls.response_writer.semanticTokensResponseStringify(arena, .{ .number = 1 }, result);
        _ = message;
    } else if (std.mem.eql(u8, method, "inlayHintSerialized")) {
        const hints = try server.sendRequestSync(arena, "textDocument/inlayHint", types.InlayHint.Params{
            .textDocument = text_document,
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = line, .character = character },
            },
        });
        if (try zls.response_writer.inlayHintsResponseStringify(arena, .{ .number = 1 }, hints)) |message| {
            _ = message;
        } else {
            const response: zls.lsp.TypedJsonRPCResponse(?[]const types.InlayHint) = .{
                .id = .{ .number = 1 },
                .result_or_error = .{ .result = hints },
            };
            _ = try zls.response_buffer.stringifyAlloc(arena, response, .{ .emit_null_optional_fields = false });
        }
    } else if (std.mem.eql(u8, method, "documentSymbolSerialized")) {
        const symbols = try server.sendRequestSync(arena, "textDocument/documentSymbol", types.DocumentSymbol.Params{
            .textDocument = text_document,
        });
        if (try zls.response_writer.documentSymbolsResponseStringify(arena, .{ .number = 1 }, symbols)) |message| {
            _ = message;
        } else {
            const response: zls.lsp.TypedJsonRPCResponse(?types.DocumentSymbol.Result) = .{
                .id = .{ .number = 1 },
                .result_or_error = .{ .result = symbols },
            };
            _ = try zls.response_buffer.stringifyAlloc(arena, response, .{ .emit_null_optional_fields = false });
        }
    } else if (std.mem.eql(u8, method, "foldingRangeSerialized")) {
        const ranges = try server.sendRequestSync(arena, "textDocument/foldingRange", types.FoldingRange.Params{
            .textDocument = text_document,
        });
        if (try zls.response_writer.foldingRangesResponseStringify(arena, .{ .number = 1 }, ranges)) |message| {
            _ = message;
        } else {
            const response: zls.lsp.TypedJsonRPCResponse(?[]const types.FoldingRange) = .{
                .id = .{ .number = 1 },
                .result_or_error = .{ .result = ranges },
            };
            _ = try zls.response_buffer.stringifyAlloc(arena, response, .{ .emit_null_optional_fields = false });
        }
    } else if (std.mem.eql(u8, method, "semanticTokensRange")) {
        _ = try server.sendRequestSync(arena, "textDocument/semanticTokens/range", types.semantic_tokens.Params.Range{
            .textDocument = text_document,
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = line, .character = character },
            },
        });
    } else if (std.mem.eql(u8, method, "foldingRange")) {
        _ = try server.sendRequestSync(arena, "textDocument/foldingRange", types.FoldingRange.Params{
            .textDocument = text_document,
        });
    } else if (std.mem.eql(u8, method, "inlayHint")) {
        _ = try server.sendRequestSync(arena, "textDocument/inlayHint", types.InlayHint.Params{
            .textDocument = text_document,
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = line, .character = character },
            },
        });
    } else if (std.mem.eql(u8, method, "signatureHelp")) {
        _ = try server.sendRequestSync(arena, "textDocument/signatureHelp", types.SignatureHelp.Params{
            .textDocument = text_document,
            .position = position,
        });
    } else if (std.mem.eql(u8, method, "documentHighlight")) {
        _ = try server.sendRequestSync(arena, "textDocument/documentHighlight", types.DocumentHighlight.Params{
            .textDocument = text_document,
            .position = position,
        });
    } else if (std.mem.eql(u8, method, "selectionRange")) {
        _ = try server.sendRequestSync(arena, "textDocument/selectionRange", types.SelectionRange.Params{
            .textDocument = text_document,
            .positions = &.{position},
        });
    } else if (std.mem.eql(u8, method, "references")) {
        _ = try server.sendRequestSync(arena, "textDocument/references", types.reference.Params{
            .textDocument = text_document,
            .position = position,
            .context = .{ .includeDeclaration = true },
        });
    } else {
        return error.UnknownMethod;
    }
}
