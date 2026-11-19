//! Run with `zig build bench-responses -Doptimize=ReleaseFast -- [rounds] [large-symbol-count] [large-diagnostic-count]`.
//! Compare identical response sizes, options, result counts, and checksums across revisions.
const std = @import("std");
const zls = @import("zls");
const lsp = zls.lsp;
const types = lsp.types;

const default_rounds = 128;
const default_large_symbol_count = 2048;
const sample_count = 9;
const default_large_diagnostic_count = 512;

const AllocationStats = struct {
    allocations: usize,
    resizes: usize,
    remap_attempts: usize,
    remaps: usize,
    frees: usize,
    allocated_bytes: usize,
    peak_live_bytes: usize,
};

const CountingAllocator = struct {
    child: std.mem.Allocator,
    allocations: usize = 0,
    resizes: usize = 0,
    remap_attempts: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,
    allocated_bytes: usize = 0,
    live_bytes: usize = 0,
    peak_live_bytes: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const result = self.child.rawAlloc(len, alignment, return_address) orelse return null;
        self.allocations += 1;
        self.allocated_bytes += len;
        self.live_bytes += len;
        self.peak_live_bytes = @max(self.peak_live_bytes, self.live_bytes);
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, return_address)) return false;
        self.resizes += 1;
        self.live_bytes = self.live_bytes - memory.len + new_len;
        self.peak_live_bytes = @max(self.peak_live_bytes, self.live_bytes);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.remap_attempts += 1;
        const result = self.child.rawRemap(memory, alignment, new_len, return_address) orelse return null;
        self.remaps += 1;
        self.live_bytes = self.live_bytes - memory.len + new_len;
        self.peak_live_bytes = @max(self.peak_live_bytes, self.live_bytes);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, return_address);
        self.frees += 1;
        self.live_bytes -= memory.len;
    }

    fn stats(self: *const CountingAllocator) AllocationStats {
        return .{
            .allocations = self.allocations,
            .resizes = self.resizes,
            .remap_attempts = self.remap_attempts,
            .remaps = self.remaps,
            .frees = self.frees,
            .allocated_bytes = self.allocated_bytes,
            .peak_live_bytes = self.peak_live_bytes,
        };
    }
};

const WorkspaceResponse = lsp.TypedJsonRPCResponse(types.workspace.Symbol.Result);
const LocationResponse = lsp.TypedJsonRPCResponse(?[]types.Location);
const HighlightResponse = lsp.TypedJsonRPCResponse(?[]types.DocumentHighlight);
const WorkspaceEditResponse = lsp.TypedJsonRPCResponse(?types.WorkspaceEdit);
const CompletionResponse = lsp.TypedJsonRPCResponse(?types.completion.Result);
const SemanticTokensResponse = lsp.TypedJsonRPCResponse(?types.semantic_tokens.Result);
const TextEditsResponse = lsp.TypedJsonRPCResponse(?[]types.TextEdit);
const DiagnosticNotification = lsp.TypedJsonRPCNotification(types.publish_diagnostics.Params);
const SerializationMode = enum { standard, stack_prefix, capacity_hint, manual };

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);
    if (args.len > 4) return usage();

    const rounds = if (args.len >= 2)
        std.fmt.parseInt(usize, args[1], 10) catch return usage()
    else
        default_rounds;
    const large_symbol_count = if (args.len >= 3)
        std.fmt.parseInt(usize, args[2], 10) catch return usage()
    else
        default_large_symbol_count;
    const large_diagnostic_count = if (args.len >= 4)
        std.fmt.parseInt(usize, args[3], 10) catch return usage()
    else
        default_large_diagnostic_count;
    if (rounds == 0 or large_symbol_count == 0 or large_diagnostic_count == 0) return usage();

    std.debug.print(
        "{d} rounds per response sample, {d} samples; workspace symbol structs: {d} byte WorkspaceSymbol, {d} byte SymbolInformation\n",
        .{ rounds, sample_count, @sizeOf(types.workspace.Symbol), @sizeOf(types.SymbolInformation) },
    );
    try benchmarkWorkspaceSymbols(io, allocator, "empty-standard", 0, rounds, .standard);
    try benchmarkWorkspaceSymbols(io, allocator, "empty-stack", 0, rounds, .stack_prefix);
    try benchmarkWorkspaceSymbols(io, allocator, "small-standard", 8, rounds, .standard);
    try benchmarkWorkspaceSymbols(io, allocator, "small-stack", 8, rounds, .stack_prefix);
    try benchmarkWorkspaceSymbols(io, allocator, "large-standard", large_symbol_count, rounds, .standard);
    try benchmarkWorkspaceSymbols(io, allocator, "large-stack", large_symbol_count, rounds, .stack_prefix);
    try benchmarkWorkspaceSymbols(io, allocator, "large-hinted", large_symbol_count, rounds, .capacity_hint);
    try benchmarkWorkspaceSymbols(io, allocator, "large-manual", large_symbol_count, rounds, .manual);
    try benchmarkLocations(io, allocator, large_symbol_count, rounds, .stack_prefix);
    try benchmarkLocations(io, allocator, large_symbol_count, rounds, .capacity_hint);
    try benchmarkLocations(io, allocator, large_symbol_count, rounds, .manual);
    try benchmarkHighlights(io, allocator, large_symbol_count, rounds, .stack_prefix);
    try benchmarkHighlights(io, allocator, large_symbol_count, rounds, .capacity_hint);
    try benchmarkHighlights(io, allocator, large_symbol_count, rounds, .manual);
    try benchmarkWorkspaceEdit(io, allocator, large_symbol_count, rounds, .stack_prefix);
    try benchmarkWorkspaceEdit(io, allocator, large_symbol_count, rounds, .capacity_hint);
    try benchmarkWorkspaceEdit(io, allocator, large_symbol_count, rounds, .manual);
    try benchmarkCompletions(io, allocator, "completions-standard", large_symbol_count, rounds, .standard);
    try benchmarkCompletions(io, allocator, "completions-stack", large_symbol_count, rounds, .stack_prefix);
    try benchmarkCompletions(io, allocator, "completions-hinted", large_symbol_count, rounds, .capacity_hint);
    try benchmarkCompletions(io, allocator, "completions-manual", large_symbol_count, rounds, .manual);
    try benchmarkSemanticTokens(io, allocator, large_symbol_count * 5, rounds, .standard);
    try benchmarkSemanticTokens(io, allocator, large_symbol_count * 5, rounds, .stack_prefix);
    try benchmarkSemanticTokens(io, allocator, large_symbol_count * 5, rounds, .manual);
    try benchmarkTextEdits(io, allocator, large_symbol_count, rounds, .standard);
    try benchmarkTextEdits(io, allocator, large_symbol_count, rounds, .stack_prefix);
    try benchmarkTextEdits(io, allocator, large_symbol_count, rounds, .manual);

    try benchmarkDiagnostics(io, allocator, "diagnostics-empty-standard", 0, rounds, .standard);
    try benchmarkDiagnostics(io, allocator, "diagnostics-empty-stack", 0, rounds, .stack_prefix);
    try benchmarkDiagnostics(io, allocator, "diagnostics-small-standard", 8, rounds, .standard);
    try benchmarkDiagnostics(io, allocator, "diagnostics-small-stack", 8, rounds, .stack_prefix);
    try benchmarkDiagnostics(io, allocator, "diagnostics-large-standard", large_diagnostic_count, rounds, .standard);
    try benchmarkDiagnostics(io, allocator, "diagnostics-large-stack", large_diagnostic_count, rounds, .stack_prefix);
    try benchmarkDiagnostics(io, allocator, "diagnostics-large-manual", large_diagnostic_count, rounds, .manual);
}

fn benchmarkLocations(
    io: std.Io,
    allocator: std.mem.Allocator,
    location_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const locations = try allocator.alloc(types.Location, location_count);
    defer allocator.free(locations);
    for (locations, 0..) |*location, index| {
        const line: u32 = @intCast(index);
        location.* = .{
            .uri = "file:///workspace/src/representative.zig",
            .range = .{
                .start = .{ .line = line, .character = 4 },
                .end = .{ .line = line, .character = 24 },
            },
        };
    }
    const response: LocationResponse = .{
        .id = .{ .number = 1 },
        .result_or_error = .{ .result = locations },
    };
    const allocation_stats, const response_bytes = try measureAllocations(LocationSerialization, allocator, response, mode);
    const time_ns, const checksum_value = try measureTime(LocationSerialization, io, allocator, response, rounds, mode);
    if (checksum_value != response_bytes *% rounds *% sample_count) return error.UnstableChecksum;
    printResult("locations", mode, location_count, response_bytes, time_ns, checksum_value, allocation_stats);
}

fn benchmarkHighlights(
    io: std.Io,
    allocator: std.mem.Allocator,
    highlight_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const highlights = try allocator.alloc(types.DocumentHighlight, highlight_count);
    defer allocator.free(highlights);
    for (highlights, 0..) |*highlight, index| {
        const line: u32 = @intCast(index);
        highlight.* = .{
            .range = .{
                .start = .{ .line = line, .character = 4 },
                .end = .{ .line = line, .character = 24 },
            },
            .kind = .Text,
        };
    }
    const response: HighlightResponse = .{
        .id = .{ .number = 1 },
        .result_or_error = .{ .result = highlights },
    };
    const allocation_stats, const response_bytes = try measureAllocations(HighlightSerialization, allocator, response, mode);
    const time_ns, const checksum_value = try measureTime(HighlightSerialization, io, allocator, response, rounds, mode);
    if (checksum_value != response_bytes *% rounds *% sample_count) return error.UnstableChecksum;
    printResult("highlights", mode, highlight_count, response_bytes, time_ns, checksum_value, allocation_stats);
}

fn benchmarkWorkspaceEdit(
    io: std.Io,
    allocator: std.mem.Allocator,
    edit_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const uri = "file:///workspace/src/representative.zig";
    const edits = try allocator.alloc(types.TextEdit, edit_count);
    defer allocator.free(edits);
    for (edits, 0..) |*edit, index| {
        const line: u32 = @intCast(index);
        edit.* = .{
            .range = .{
                .start = .{ .line = line, .character = 4 },
                .end = .{ .line = line, .character = 24 },
            },
            .newText = "renamed_value",
        };
    }
    var workspace_edit: types.WorkspaceEdit = .{ .changes = .{} };
    defer workspace_edit.changes.?.map.deinit(allocator);
    try workspace_edit.changes.?.map.putNoClobber(allocator, uri, edits);
    const response: WorkspaceEditResponse = .{
        .id = .{ .number = 1 },
        .result_or_error = .{ .result = workspace_edit },
    };
    const allocation_stats, const response_bytes = try measureAllocations(WorkspaceEditSerialization, allocator, response, mode);
    const time_ns, const checksum_value = try measureTime(WorkspaceEditSerialization, io, allocator, response, rounds, mode);
    if (checksum_value != response_bytes *% rounds *% sample_count) return error.UnstableChecksum;
    printResult("workspace-edit", mode, edit_count, response_bytes, time_ns, checksum_value, allocation_stats);
}

fn benchmarkCompletions(
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    item_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const items = try allocator.alloc(types.completion.Item, item_count);
    defer allocator.free(items);
    const insert: types.Range = .{
        .start = .{ .line = 9, .character = 23 },
        .end = .{ .line = 9, .character = 23 },
    };
    const replace: types.Range = .{
        .start = .{ .line = 9, .character = 23 },
        .end = .{ .line = 9, .character = 40 },
    };
    for (items) |*item| {
        item.* = .{
            .label = "representative_field_name",
            .kind = .Field,
            .detail = "usize",
            .sortText = "0representative_field_name",
            .textEdit = .{ .insert_replace_edit = .{
                .newText = "representative_field_name",
                .insert = insert,
                .replace = replace,
            } },
        };
    }
    const result: ?types.completion.Result = .{ .completion_list = .{
        .isIncomplete = false,
        .items = items,
    } };
    const response: CompletionResponse = .{
        .id = .{ .number = 1 },
        .result_or_error = .{ .result = result },
    };
    const allocation_stats, const response_bytes = try measureAllocations(CompletionSerialization, allocator, response, mode);
    const time_ns, const checksum_value = try measureTime(CompletionSerialization, io, allocator, response, rounds, mode);
    if (checksum_value != response_bytes *% rounds *% sample_count) return error.UnstableChecksum;
    printResult(name, mode, item_count, response_bytes, time_ns, checksum_value, allocation_stats);
}

fn benchmarkSemanticTokens(
    io: std.Io,
    allocator: std.mem.Allocator,
    value_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const data = try allocator.alloc(u32, value_count);
    defer allocator.free(data);
    for (data, 0..) |*value, index| value.* = @intCast(index % 32);
    const result: ?types.semantic_tokens.Result = .{ .data = data };
    const response: SemanticTokensResponse = .{
        .id = .{ .number = 1 },
        .result_or_error = .{ .result = result },
    };
    const allocation_stats, const response_bytes = try measureAllocations(SemanticTokensSerialization, allocator, response, mode);
    const time_ns, const checksum_value = try measureTime(SemanticTokensSerialization, io, allocator, response, rounds, mode);
    if (checksum_value != response_bytes *% rounds *% sample_count) return error.UnstableChecksum;
    printResult("semantic-tokens", mode, value_count, response_bytes, time_ns, checksum_value, allocation_stats);
}

fn benchmarkTextEdits(
    io: std.Io,
    allocator: std.mem.Allocator,
    edit_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const edits = try allocator.alloc(types.TextEdit, edit_count);
    defer allocator.free(edits);
    for (edits, 0..) |*edit, index| {
        const line: u32 = @intCast(index);
        edit.* = .{
            .range = .{
                .start = .{ .line = line, .character = 4 },
                .end = .{ .line = line, .character = 24 },
            },
            .newText = "reformatted_value",
        };
    }
    const response: TextEditsResponse = .{
        .id = .{ .number = 1 },
        .result_or_error = .{ .result = edits },
    };
    const allocation_stats, const response_bytes = try measureAllocations(TextEditsSerialization, allocator, response, mode);
    const time_ns, const checksum_value = try measureTime(TextEditsSerialization, io, allocator, response, rounds, mode);
    if (checksum_value != response_bytes *% rounds *% sample_count) return error.UnstableChecksum;
    printResult("text-edits", mode, edit_count, response_bytes, time_ns, checksum_value, allocation_stats);
}

fn printResult(
    name: []const u8,
    mode: SerializationMode,
    item_count: usize,
    response_bytes: usize,
    time_ns: u64,
    checksum_value: usize,
    allocation_stats: AllocationStats,
) void {
    std.debug.print(
        "{s}-{t}: {d} items, {d} bytes, {d} ns/response, checksum={d}\n" ++
            "  allocations={d} resizes={d} remap-attempts={d} remaps={d} frees={d} allocated={d} peak-live={d}\n",
        .{
            name,
            mode,
            item_count,
            response_bytes,
            time_ns,
            checksum_value,
            allocation_stats.allocations,
            allocation_stats.resizes,
            allocation_stats.remap_attempts,
            allocation_stats.remaps,
            allocation_stats.frees,
            allocation_stats.allocated_bytes,
            allocation_stats.peak_live_bytes,
        },
    );
}

fn benchmarkWorkspaceSymbols(
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    symbol_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const symbols = try allocator.alloc(types.workspace.Symbol, symbol_count);
    defer allocator.free(symbols);

    for (symbols, 0..) |*symbol, index| {
        const line: u32 = @intCast(index / 8);
        const character: u32 = @intCast(index % 8);
        symbol.* = .{
            .name = "representative_workspace_symbol",
            .kind = .Function,
            .location = .{ .location = .{
                .uri = "file:///workspace/src/representative.zig",
                .range = .{
                    .start = .{ .line = line, .character = character },
                    .end = .{ .line = line, .character = character + 31 },
                },
            } },
        };
    }

    const response: WorkspaceResponse = .{
        .id = .{ .number = 1 },
        .result_or_error = .{ .result = .{ .workspace_symbols = symbols } },
    };

    const allocation_stats, const response_bytes = try measureAllocations(WorkspaceSerialization, allocator, response, mode);
    const time_ns, const checksum_value = try measureTime(WorkspaceSerialization, io, allocator, response, rounds, mode);
    const expected_checksum = response_bytes *% rounds *% sample_count;
    if (checksum_value != expected_checksum) return error.UnstableChecksum;

    std.debug.print(
        "{s}: {d} symbols, {d} bytes, {d} ns/response, checksum={d}\n" ++
            "  allocations={d} resizes={d} remap-attempts={d} remaps={d} frees={d} allocated={d} peak-live={d}\n",
        .{
            name,
            symbol_count,
            response_bytes,
            time_ns,
            checksum_value,
            allocation_stats.allocations,
            allocation_stats.resizes,
            allocation_stats.remap_attempts,
            allocation_stats.remaps,
            allocation_stats.frees,
            allocation_stats.allocated_bytes,
            allocation_stats.peak_live_bytes,
        },
    );
}

fn benchmarkDiagnostics(
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    diagnostic_count: usize,
    rounds: usize,
    mode: SerializationMode,
) !void {
    const diagnostics = try allocator.alloc(types.Diagnostic, diagnostic_count);
    defer allocator.free(diagnostics);
    const tags = [_]types.Diagnostic.Tag{.Unnecessary};
    const related = [_]types.Diagnostic.RelatedInformation{.{
        .location = .{
            .uri = "file:///workspace/src/related.zig",
            .range = .{
                .start = .{ .line = 17, .character = 8 },
                .end = .{ .line = 17, .character = 27 },
            },
        },
        .message = "symbol was originally declared here",
    }};

    for (diagnostics, 0..) |*diagnostic, index| {
        const line: u32 = @intCast(index);
        diagnostic.* = .{
            .range = .{
                .start = .{ .line = line, .character = 4 },
                .end = .{ .line = line, .character = 35 },
            },
            .severity = .Error,
            .code = .{ .string = "representative_error" },
            .source = "zls",
            .message = "representative diagnostic message with escaped \"content\"",
            .tags = if (index % 4 == 0) &tags else null,
            .relatedInformation = if (index % 4 == 0) &related else null,
        };
    }

    const notification: DiagnosticNotification = .{
        .method = "textDocument/publishDiagnostics",
        .params = .{
            .uri = "file:///workspace/src/representative.zig",
            .diagnostics = diagnostics,
        },
    };

    const allocation_stats, const response_bytes = try measureAllocations(DiagnosticSerialization, allocator, notification, mode);
    const time_ns, const checksum_value = try measureTime(DiagnosticSerialization, io, allocator, notification, rounds, mode);
    const expected_checksum = response_bytes *% rounds *% sample_count;
    if (checksum_value != expected_checksum) return error.UnstableChecksum;

    std.debug.print(
        "{s}: {d} diagnostics, {d} bytes, {d} ns/notification, checksum={d}\n" ++
            "  allocations={d} resizes={d} remap-attempts={d} remaps={d} frees={d} allocated={d} peak-live={d}\n",
        .{
            name,
            diagnostic_count,
            response_bytes,
            time_ns,
            checksum_value,
            allocation_stats.allocations,
            allocation_stats.resizes,
            allocation_stats.remap_attempts,
            allocation_stats.remaps,
            allocation_stats.frees,
            allocation_stats.allocated_bytes,
            allocation_stats.peak_live_bytes,
        },
    );
}

const WorkspaceSerialization = struct {
    const Value = WorkspaceResponse;

    fn stringify(allocator: std.mem.Allocator, response: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .capacity_hint => try zls.response_buffer.stringifyAllocCapacity(
                allocator,
                response,
                .{ .emit_null_optional_fields = false },
                zls.response_buffer.workspaceSymbolCapacityHint(response.result_or_error.result),
            ),
            .manual => (try zls.response_writer.workspaceSymbolResponseStringify(
                allocator,
                .{ .number = 1 },
                response.result_or_error.result,
            )) orelse unreachable,
        };
    }
};

const LocationSerialization = struct {
    const Value = LocationResponse;

    fn stringify(allocator: std.mem.Allocator, response: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .capacity_hint => try zls.response_buffer.stringifyAllocCapacity(
                allocator,
                response,
                .{ .emit_null_optional_fields = false },
                zls.response_buffer.responseCapacityHint(response.result_or_error.result),
            ),
            .manual => try zls.response_writer.locationResponseStringify(allocator, .{ .number = 1 }, response.result_or_error.result),
        };
    }
};

const HighlightSerialization = struct {
    const Value = HighlightResponse;

    fn stringify(allocator: std.mem.Allocator, response: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .capacity_hint => try zls.response_buffer.stringifyAllocCapacity(
                allocator,
                response,
                .{ .emit_null_optional_fields = false },
                zls.response_buffer.responseCapacityHint(response.result_or_error.result),
            ),
            .manual => try zls.response_writer.highlightResponseStringify(allocator, .{ .number = 1 }, response.result_or_error.result),
        };
    }
};

const WorkspaceEditSerialization = struct {
    const Value = WorkspaceEditResponse;

    fn stringify(allocator: std.mem.Allocator, response: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .capacity_hint => try zls.response_buffer.stringifyAllocCapacity(
                allocator,
                response,
                .{ .emit_null_optional_fields = false },
                zls.response_buffer.responseCapacityHint(response.result_or_error.result),
            ),
            .manual => (try zls.response_writer.workspaceEditResponseStringify(
                allocator,
                .{ .number = 1 },
                response.result_or_error.result,
            )) orelse unreachable,
        };
    }
};

const CompletionSerialization = struct {
    const Value = CompletionResponse;

    fn stringify(allocator: std.mem.Allocator, response: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .capacity_hint => try zls.response_buffer.stringifyAllocCapacity(
                allocator,
                response,
                .{ .emit_null_optional_fields = false },
                zls.response_buffer.responseCapacityHint(response.result_or_error.result),
            ),
            .manual => (try zls.response_writer.completionResponseStringify(
                allocator,
                .{ .number = 1 },
                response.result_or_error.result,
            )) orelse unreachable,
        };
    }
};

const TextEditsSerialization = struct {
    const Value = TextEditsResponse;

    fn stringify(allocator: std.mem.Allocator, response: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .capacity_hint => unreachable,
            .manual => try zls.response_writer.textEditsResponseStringify(allocator, .{ .number = 1 }, response.result_or_error.result),
        };
    }
};

const SemanticTokensSerialization = struct {
    const Value = SemanticTokensResponse;

    fn stringify(allocator: std.mem.Allocator, response: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, response, .{ .emit_null_optional_fields = false }),
            .capacity_hint => unreachable,
            .manual => try zls.response_writer.semanticTokensResponseStringify(allocator, .{ .number = 1 }, response.result_or_error.result),
        };
    }
};

const DiagnosticSerialization = struct {
    const Value = DiagnosticNotification;

    fn stringify(allocator: std.mem.Allocator, notification: Value, mode: SerializationMode) error{OutOfMemory}![]u8 {
        return switch (mode) {
            .standard => try std.json.Stringify.valueAlloc(allocator, notification, .{ .emit_null_optional_fields = false }),
            .stack_prefix => try zls.response_buffer.stringifyAlloc(allocator, notification, .{ .emit_null_optional_fields = false }),
            .capacity_hint => unreachable,
            .manual => (try zls.response_writer.diagnosticNotificationStringify(allocator, notification.params.?)) orelse unreachable,
        };
    }
};

fn measureAllocations(
    comptime Serializer: type,
    allocator: std.mem.Allocator,
    value: Serializer.Value,
    mode: SerializationMode,
) !struct { AllocationStats, usize } {
    var counter: CountingAllocator = .{ .child = allocator };
    const counting_allocator = counter.allocator();
    const json = try Serializer.stringify(counting_allocator, value, mode);
    const response_bytes = json.len;
    counting_allocator.free(json);
    if (counter.live_bytes != 0) return error.UnreleasedMemory;
    return .{ counter.stats(), response_bytes };
}

fn measureTime(
    comptime Serializer: type,
    io: std.Io,
    allocator: std.mem.Allocator,
    value: Serializer.Value,
    rounds: usize,
    mode: SerializationMode,
) !struct { u64, usize } {
    var samples: [sample_count]u64 = undefined;
    var total_checksum: usize = 0;
    for (&samples) |*sample| {
        var checksum_value: usize = 0;
        const before = std.Io.Clock.awake.now(io);
        for (0..rounds) |_| {
            const json = try Serializer.stringify(allocator, value, mode);
            checksum_value +%= json.len;
            allocator.free(json);
        }
        const elapsed_ns = before.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        sample.* = @intCast(@divTrunc(elapsed_ns, @as(i96, @intCast(rounds))));
        total_checksum +%= checksum_value;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return .{ samples[sample_count / 2], total_checksum };
}

fn usage() error{InvalidArguments} {
    std.debug.print(
        "Usage: zig build bench-responses -Doptimize=ReleaseFast -- [rounds] [large-symbol-count] [large-diagnostic-count]\n",
        .{},
    );
    return error.InvalidArguments;
}
