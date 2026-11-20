//! Direct JSON writers for the large LSP response families. Reflection
//! serialization spends most of a wide response on per-field writer calls, so
//! these paths append into one buffer instead.

const std = @import("std");
const lsp = @import("lsp");
const types = lsp.types;
const response_buffer = @import("response_buffer.zig");

const JsonBuffer = struct {

    bytes: []u8,
    len: usize = 0,
    allocator: std.mem.Allocator,

    /// The buffer is written before it is read, so it is allocated and
    /// released without the safe-mode poison pass; the tail past `len` is
    /// never read.
    fn init(allocator: std.mem.Allocator, capacity: usize) error{OutOfMemory}!JsonBuffer {
        if (capacity == 0) return .{ .bytes = &.{}, .allocator = allocator };
        const bytes = allocator.rawAlloc(capacity, .of(u8), @returnAddress()) orelse
            return error.OutOfMemory;
        return .{ .bytes = bytes[0..capacity], .allocator = allocator };
    }

    fn deinit(buffer: *JsonBuffer) void {
        if (buffer.bytes.len != 0) {
            buffer.allocator.rawFree(buffer.bytes, .of(u8), @returnAddress());
        }
        buffer.* = undefined;
    }

    fn append(buffer: *JsonBuffer, data: []const u8) error{OutOfMemory}!void {
        if (buffer.len + data.len > buffer.bytes.len) return buffer.appendSlow(data);
        @memcpy(buffer.bytes[buffer.len..][0..data.len], data);
        buffer.len += data.len;
    }

    fn appendSlow(buffer: *JsonBuffer, data: []const u8) error{OutOfMemory}!void {
        try buffer.reserve(data.len);
        return buffer.append(data);
    }

    fn reserve(buffer: *JsonBuffer, additional: usize) error{OutOfMemory}!void {
        const needed = buffer.len + additional;
        if (needed <= buffer.bytes.len) return;
        const new_capacity = @max(needed, buffer.bytes.len + buffer.bytes.len / 2 + 64);
        buffer.bytes = try buffer.allocator.realloc(buffer.bytes, new_capacity);
    }

    inline fn byte(buffer: *JsonBuffer, value: u8) error{OutOfMemory}!void {
        if (buffer.len == buffer.bytes.len) try buffer.reserve(1);
        buffer.bytes[buffer.len] = value;
        buffer.len += 1;
    }

    fn number(buffer: *JsonBuffer, value: anytype) error{OutOfMemory}!void {
        if (@typeInfo(@TypeOf(value)).int.signedness == .signed) {
            var signed: i64 = value;
            if (signed < 0) {
                try buffer.byte('-');
                signed = -signed;
            }
            return buffer.unsignedNumber(@intCast(signed));
        }
        return buffer.unsignedNumber(@intCast(value));
    }

    fn unsignedNumber(buffer: *JsonBuffer, value: u64) error{OutOfMemory}!void {
        var text_buffer: [20]u8 = undefined;
        var index: usize = text_buffer.len;
        var remaining = value;
        while (true) {
            index -= 1;
            text_buffer[index] = '0' + @as(u8, @intCast(remaining % 10));
            remaining /= 10;
            if (remaining == 0) break;
        }
        try buffer.append(text_buffer[index..]);
    }

    /// Two-digit pairs for the compact token payload.
    const digit_pairs: [200]u8 = blk: {
        var table: [200]u8 = undefined;
        for (0..100) |i| {
            table[i * 2] = '0' + @as(u8, @intCast(i / 10));
            table[i * 2 + 1] = '0' + @as(u8, @intCast(i % 10));
        }
        break :blk table;
    };

    /// Writes the comma-separated token array in one pass. The response
    /// capacity reserves 11 bytes per value, so the fast path skips every
    /// bounds check and converts two digits per division.
    fn appendTokenData(buffer: *JsonBuffer, data: []const u32) error{OutOfMemory}!void {
        if (data.len == 0) return;
        if (buffer.len + data.len *| 11 > buffer.bytes.len) {
            for (data, 0..) |value, index| {
                if (index != 0) try buffer.byte(',');
                try buffer.tokenNumber(value);
            }
            return;
        }
        var at = buffer.len;
        var text: [10]u8 = undefined;
        for (data, 0..) |value, index| {
            if (index != 0) {
                buffer.bytes[at] = ',';
                at += 1;
            }
            var count: usize = 0;
            var remaining = value;
            while (remaining >= 100) {
                const pair = remaining % 100;
                remaining /= 100;
                // Least-significant digit first; the copy below reverses.
                text[count] = digit_pairs[pair * 2 + 1];
                text[count + 1] = digit_pairs[pair * 2];
                count += 2;
            }
            if (remaining >= 10) {
                text[count] = digit_pairs[remaining * 2 + 1];
                text[count + 1] = digit_pairs[remaining * 2];
                count += 2;
            } else {
                text[count] = '0' + @as(u8, @intCast(remaining));
                count += 1;
            }
            while (count != 0) {
                count -= 1;
                buffer.bytes[at] = text[count];
                at += 1;
            }
        }
        buffer.len = at;
    }

    /// Writes `value` without the two runtime-length `append` calls that
    /// dominate the compact semantic-token payload, whose every element is a
    /// small number.
    inline fn tokenNumber(buffer: *JsonBuffer, value: u32) error{OutOfMemory}!void {
        if (buffer.len + 11 > buffer.bytes.len) try buffer.reserve(11);
        var text_buffer: [10]u8 = undefined;
        var count: usize = 0;
        var remaining = value;
        while (true) {
            text_buffer[count] = '0' + @as(u8, @intCast(remaining % 10));
            count += 1;
            remaining /= 10;
            if (remaining == 0) break;
        }
        var at = buffer.len;
        while (count != 0) {
            count -= 1;
            buffer.bytes[at] = text_buffer[count];
            at += 1;
        }
        buffer.len = at;
    }

    fn boolean(buffer: *JsonBuffer, value: bool) error{OutOfMemory}!void {
        try buffer.append(if (value) "true" else "false");
    }

    fn string(buffer: *JsonBuffer, value: []const u8) error{OutOfMemory}!void {
        try buffer.reserve(value.len + 2);
        buffer.bytes[buffer.len] = '"';
        buffer.len += 1;
        var i: usize = 0;
        while (i < value.len) {
            const run = escapeScanLength(value, i);
            if (run != 0) {
                // Escapes expand the payload, so the initial reserve is not
                // enough for the runs that follow them.
                try buffer.reserve(run);
                @memcpy(buffer.bytes[buffer.len..][0..run], value[i..][0..run]);
                buffer.len += run;
                i += run;
                if (i == value.len) break;
            }
            try buffer.specialEscape(value[i]);
            i += 1;
        }
        buffer.bytes[buffer.len] = '"';
        buffer.len += 1;
    }

    /// Returns the number of bytes at `start` that need no JSON escaping.
    fn escapeScanLength(value: []const u8, start: usize) usize {
        var i = start;
        if (std.simd.suggestVectorLength(u8)) |block_len| {
            const Block = @Vector(block_len, u8);
            const control: Block = @splat(0x20);
            const quote: Block = @splat('"');
            const backslash: Block = @splat('\\');
            while (i + block_len <= value.len) : (i += block_len) {
                const block: Block = value[i..][0..block_len].*;
                const needs_escape = (block < control) | (block == quote) | (block == backslash);
                const bits: std.meta.Int(.unsigned, block_len) = @bitCast(needs_escape);
                if (bits != 0) return i - start + @ctz(bits);
            }
        }
        while (i < value.len) : (i += 1) {
            const c = value[i];
            if (c < 0x20 or c == '"' or c == '\\') return i - start;
        }
        return value.len - start;
    }

    fn specialEscape(buffer: *JsonBuffer, c: u8) error{OutOfMemory}!void {
        switch (c) {
            '\\' => try buffer.append("\\\\"),
            '"' => try buffer.append("\\\""),
            0x08 => try buffer.append("\\b"),
            0x0C => try buffer.append("\\f"),
            '\n' => try buffer.append("\\n"),
            '\r' => try buffer.append("\\r"),
            '\t' => try buffer.append("\\t"),
            else => {
                var text_buffer: [6]u8 = undefined;
                const text = std.fmt.bufPrint(&text_buffer, "\\u{x:0>4}", .{c}) catch unreachable;
                try buffer.append(text);
            },
        }
    }
};

/// Consecutive completion items usually share their edit ranges, so the
/// serialized range bytes are reused from the output buffer instead of
/// formatting the same numbers again.
const RangeCache = struct {
    const Entry = struct { range: types.Range, start: usize, end: usize };

    first: ?Entry = null,
    second: ?Entry = null,

    fn append(cache: *RangeCache, buffer: *JsonBuffer, range: types.Range) error{OutOfMemory}!void {
        if (cache.first) |entry| {
            if (std.meta.eql(entry.range, range)) {
                // Reserve before slicing: growing the buffer may move it.
                try buffer.reserve(entry.end - entry.start);
                try buffer.append(buffer.bytes[entry.start..entry.end]);
                return;
            }
        }
        if (cache.second) |entry| {
            if (std.meta.eql(entry.range, range)) {
                try buffer.reserve(entry.end - entry.start);
                try buffer.append(buffer.bytes[entry.start..entry.end]);
                return;
            }
        }
        const start = buffer.len;
        try appendRange(buffer, range);
        cache.second = cache.first;
        cache.first = .{ .range = range, .start = start, .end = buffer.len };
    }
};

/// Serialize a `textDocument/completion` response directly. Reflection
/// serialization spends most of a wide response on per-field writer calls, so
/// this path writes the envelope and the item fields into one buffer. Returns
/// null when the result uses fields this path does not emit.
pub fn completionResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?types.completion.Result,
) error{OutOfMemory}!?[]u8 {
    return completionResponseStringifyCapacity(allocator, id, result, response_buffer.completionCapacityHint(result) + 64);
}

fn completionResponseStringifyCapacity(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?types.completion.Result,
    capacity: usize,
) error{OutOfMemory}!?[]u8 {
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    var range_cache: RangeCache = .{};
    if (!try appendCompletionResult(&buffer, &range_cache, result)) {
        buffer.deinit();
        return null;
    }
    try buffer.byte('}');
    if (buffer.len == buffer.bytes.len) return buffer.bytes;
    return try allocator.realloc(buffer.bytes, buffer.len);
}

/// Serialize a `textDocument/publishDiagnostics` notification. Returns null
/// when a diagnostic uses fields this path does not emit.
pub fn diagnosticNotificationStringify(
    allocator: std.mem.Allocator,
    params: types.publish_diagnostics.Params,
) error{OutOfMemory}!?[]u8 {
    var capacity: usize = 64 +| params.uri.len;
    for (params.diagnostics) |diagnostic| {
        capacity +|= 128 +| diagnostic.message.len;
        if (diagnostic.source) |source| capacity +|= 16 +| source.len;
        if (diagnostic.relatedInformation) |related| {
            for (related) |info| capacity +|= 64 +| info.location.uri.len +| info.message.len;
        }
    }
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try buffer.append("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":");
    try buffer.string(params.uri);
    if (params.version) |version| {
        try buffer.append(",\"version\":");
        try buffer.number(version);
    }
    try buffer.append(",\"diagnostics\":[");
    var ranges: RangeCache = .{};
    for (params.diagnostics, 0..) |diagnostic, index| {
        if (index != 0) try buffer.byte(',');
        if (diagnostic.codeDescription != null or diagnostic.data != null) {
            buffer.deinit();
            return null;
        }
        try buffer.append("{\"range\":");
        try ranges.append(&buffer, diagnostic.range);
        if (diagnostic.severity) |severity| {
            try buffer.append(",\"severity\":");
            try buffer.number(@intFromEnum(severity));
        }
        if (diagnostic.code) |code| {
            try buffer.append(",\"code\":");
            switch (code) {
                .number => |number| try buffer.number(number),
                .string => |string| try buffer.string(string),
            }
        }
        if (diagnostic.source) |source| {
            try buffer.append(",\"source\":");
            try buffer.string(source);
        }
        try buffer.append(",\"message\":");
        try buffer.string(diagnostic.message);
        if (diagnostic.tags) |tags| {
            try buffer.append(",\"tags\":[");
            for (tags, 0..) |tag, tag_index| {
                if (tag_index != 0) try buffer.byte(',');
                try buffer.number(@intFromEnum(tag));
            }
            try buffer.byte(']');
        }
        if (diagnostic.relatedInformation) |related| {
            try buffer.append(",\"relatedInformation\":[");
            for (related, 0..) |info, info_index| {
                if (info_index != 0) try buffer.byte(',');
                try buffer.append("{\"location\":{\"uri\":");
                try buffer.string(info.location.uri);
                try buffer.append(",\"range\":");
                try ranges.append(&buffer, info.location.range);
                try buffer.append("},\"message\":");
                try buffer.string(info.message);
                try buffer.byte('}');
            }
            try buffer.byte(']');
        }
        try buffer.byte('}');
    }
    try buffer.append("]}");
    return try finishResponse(&buffer, allocator);
}

/// Serialize a `textDocument/rename`-style workspace edit response. Returns
/// null when the edit uses document changes or annotations.
pub fn workspaceEditResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?types.WorkspaceEdit,
) error{OutOfMemory}!?[]u8 {
    var capacity: usize = 64;
    if (result) |edit| {
        if (edit.changes) |changes| {
            var iterator = changes.map.iterator();
            while (iterator.next()) |entry| {
                capacity +|= 32 +| entry.key_ptr.*.len;
                for (entry.value_ptr.*) |text_edit| capacity +|= 64 +| text_edit.newText.len;
            }
        }
    }
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |edit| {
        if (edit.documentChanges != null or edit.changeAnnotations != null) {
            buffer.deinit();
            return null;
        }
        try buffer.byte('{');
        if (edit.changes) |changes| {
            try buffer.append("\"changes\":{");
            var ranges: RangeCache = .{};
            var iterator = changes.map.iterator();
            var first_entry = true;
            while (iterator.next()) |entry| {
                if (!first_entry) try buffer.byte(',');
                first_entry = false;
                try buffer.string(entry.key_ptr.*);
                try buffer.append(":[");
                for (entry.value_ptr.*, 0..) |text_edit, index| {
                    if (index != 0) try buffer.byte(',');
                    try appendTextEdit(&buffer, &ranges, text_edit);
                }
                try buffer.byte(']');
            }
            try buffer.byte('}');
        }
        try buffer.byte('}');
    } else {
        try buffer.append("null");
    }
    return try finishResponse(&buffer, allocator);
}

/// Serialize a list of text edits (`textDocument/formatting`,
/// `textDocument/willSaveWaitUntil`).
pub fn textEditsResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?[]types.TextEdit,
) error{OutOfMemory}![]u8 {
    var capacity: usize = 64;
    if (result) |edits| {
        for (edits) |edit| capacity +|= 64 +| edit.newText.len;
    }
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |edits| {
        try buffer.byte('[');
        var ranges: RangeCache = .{};
        for (edits, 0..) |edit, index| {
            if (index != 0) try buffer.byte(',');
            try appendTextEdit(&buffer, &ranges, edit);
        }
        try buffer.byte(']');
    } else {
        try buffer.append("null");
    }
    return finishResponse(&buffer, allocator);
}

fn appendTextEdit(buffer: *JsonBuffer, ranges: *RangeCache, edit: types.TextEdit) error{OutOfMemory}!void {
    try buffer.append("{\"range\":");
    try ranges.append(buffer, edit.range);
    try buffer.append(",\"newText\":");
    try buffer.string(edit.newText);
    try buffer.byte('}');
}

/// Serialize a `textDocument/semanticTokens/full` response.
pub fn semanticTokensResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?types.semantic_tokens.Result,
) error{OutOfMemory}![]u8 {
    var capacity: usize = 64;
    if (result) |tokens| {
        capacity +|= 11 *| tokens.data.len;
        if (tokens.resultId) |result_id| capacity +|= 32 +| result_id.len;
    }
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |tokens| {
        try buffer.byte('{');
        if (tokens.resultId) |result_id| {
            try buffer.append("\"resultId\":");
            try buffer.string(result_id);
            try buffer.byte(',');
        }
        try buffer.append("\"data\":[");
        try buffer.appendTokenData(tokens.data);
        try buffer.append("]}");
    } else {
        try buffer.append("null");
    }
    return finishResponse(&buffer, allocator);
}

fn appendResponseStart(buffer: *JsonBuffer, id: lsp.JsonRPCMessage.ID) error{OutOfMemory}!void {
    try buffer.append("{\"jsonrpc\":\"2.0\",\"id\":");
    switch (id) {
        .number => |number| try buffer.number(number),
        .string => |string| try buffer.string(string),
    }
    try buffer.append(",\"result\":");
}

/// Serialize a `textDocument/foldingRange` response directly. Returns null
/// when a range uses a kind this path does not emit.
pub fn foldingRangesResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?[]const types.FoldingRange,
) error{OutOfMemory}!?[]u8 {
    var capacity: usize = 64;
    if (result) |ranges| capacity +|= ranges.len *| 96;
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |ranges| {
        try buffer.byte('[');
        for (ranges, 0..) |range, index| {
            if (index != 0) try buffer.byte(',');
            if (!try appendFoldingRange(&buffer, range)) {
                buffer.deinit();
                return null;
            }
        }
        try buffer.byte(']');
    } else {
        try buffer.append("null");
    }
    return try finishResponse(&buffer, allocator);
}

fn appendFoldingRange(buffer: *JsonBuffer, range: types.FoldingRange) error{OutOfMemory}!bool {
    if (range.kind) |kind| switch (kind) {
        .comment, .imports, .region => {},
        .custom_value => return false,
    };
    try buffer.append("{\"startLine\":");
    try buffer.tokenNumber(range.startLine);
    if (range.startCharacter) |character| {
        try buffer.append(",\"startCharacter\":");
        try buffer.tokenNumber(character);
    }
    try buffer.append(",\"endLine\":");
    try buffer.tokenNumber(range.endLine);
    if (range.endCharacter) |character| {
        try buffer.append(",\"endCharacter\":");
        try buffer.tokenNumber(character);
    }
    if (range.kind) |kind| {
        try buffer.append(",\"kind\":");
        switch (kind) {
            .comment => try buffer.append("\"comment\""),
            .imports => try buffer.append("\"imports\""),
            .region => try buffer.append("\"region\""),
            .custom_value => unreachable,
        }
    }
    if (range.collapsedText) |text| {
        try buffer.append(",\"collapsedText\":");
        try buffer.string(text);
    }
    try buffer.byte('}');
    return true;
}

/// Serialize a `textDocument/documentSymbol` response directly. Reflection
/// serialization spends most of a nested outline on per-field writer calls.
/// Returns null when the result uses a shape this path does not emit.
pub fn documentSymbolsResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?types.DocumentSymbol.Result,
) error{OutOfMemory}!?[]u8 {
    var capacity: usize = 64;
    if (result) |r| switch (r) {
        .document_symbols => |symbols| capacity +|= documentSymbolsCapacity(symbols),
        // Flat symbol lists are rare; leave them to the generic serializer.
        .symbol_informations => return null,
    };
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |r| {
        if (!try appendDocumentSymbols(&buffer, r.document_symbols)) {
            buffer.deinit();
            return null;
        }
    } else {
        try buffer.append("null");
    }
    return try finishResponse(&buffer, allocator);
}

fn documentSymbolsCapacity(symbols: []const types.DocumentSymbol) usize {
    var capacity: usize = 2;
    for (symbols) |symbol| {
        capacity +|= 96 +| symbol.name.len;
        if (symbol.detail) |detail| capacity +|= 16 +| detail.len;
        if (symbol.children) |children| capacity +|= documentSymbolsCapacity(children);
    }
    return capacity;
}

fn appendDocumentSymbols(buffer: *JsonBuffer, symbols: []const types.DocumentSymbol) error{OutOfMemory}!bool {
    try buffer.byte('[');
    for (symbols, 0..) |symbol, index| {
        if (index != 0) try buffer.byte(',');
        if (!try appendDocumentSymbol(buffer, symbol)) return false;
    }
    try buffer.byte(']');
    return true;
}

fn appendDocumentSymbol(buffer: *JsonBuffer, symbol: types.DocumentSymbol) error{OutOfMemory}!bool {
    // Fields this path does not emit must stay empty so the generic
    // serializer can take over instead of dropping data.
    if (symbol.tags != null or symbol.deprecated != null) return false;
    try buffer.append("{\"name\":");
    try buffer.string(symbol.name);
    if (symbol.detail) |detail| {
        try buffer.append(",\"detail\":");
        try buffer.string(detail);
    }
    try buffer.append(",\"kind\":");
    try buffer.number(@intFromEnum(symbol.kind));
    try buffer.append(",\"range\":");
    try appendRange(buffer, symbol.range);
    try buffer.append(",\"selectionRange\":");
    try appendRange(buffer, symbol.selectionRange);
    // The builder always stores a slice, empty for leaves, and the generic
    // serializer emits it as `[]`.
    try buffer.append(",\"children\":");
    if (!try appendDocumentSymbols(buffer, symbol.children orelse &.{})) return false;
    try buffer.byte('}');
    return true;
}

/// Serialize a `textDocument/inlayHint` response directly. Returns null when
/// a hint uses fields this path does not emit.
pub fn inlayHintsResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?[]const types.InlayHint,
) error{OutOfMemory}!?[]u8 {
    var capacity: usize = 64;
    if (result) |hints| for (hints) |hint| {
        capacity +|= 128 +| hint.label.string.len;
        if (hint.tooltip) |tooltip| capacity +|= 32 +| tooltip.markup_content.value.len;
    };
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |hints| {
        try buffer.byte('[');
        for (hints, 0..) |hint, index| {
            if (index != 0) try buffer.byte(',');
            if (!try appendInlayHint(&buffer, hint)) {
                buffer.deinit();
                return null;
            }
        }
        try buffer.byte(']');
    } else {
        try buffer.append("null");
    }
    return try finishResponse(&buffer, allocator);
}

fn appendInlayHint(buffer: *JsonBuffer, hint: types.InlayHint) error{OutOfMemory}!bool {
    if (hint.textEdits != null or hint.data != null) return false;
    if (hint.label != .string) return false;
    if (hint.tooltip) |tooltip| switch (tooltip) {
        .string => return false,
        .markup_content => |markup| switch (markup.kind) {
            .plaintext, .markdown => {},
            .unknown_value => return false,
        },
    };
    try buffer.append("{\"position\":");
    try appendPosition(buffer, hint.position);
    try buffer.append(",\"label\":");
    try buffer.string(hint.label.string);
    if (hint.kind) |kind| {
        try buffer.append(",\"kind\":");
        try buffer.number(@intFromEnum(kind));
    }
    if (hint.tooltip) |tooltip| {
        const markup = tooltip.markup_content;
        try buffer.append(",\"tooltip\":{\"kind\":");
        switch (markup.kind) {
            .plaintext => try buffer.append("\"plaintext\""),
            .markdown => try buffer.append("\"markdown\""),
            .unknown_value => unreachable,
        }
        try buffer.append(",\"value\":");
        try buffer.string(markup.value);
        try buffer.byte('}');
    }
    if (hint.paddingLeft) |padding| {
        try buffer.append(",\"paddingLeft\":");
        try buffer.boolean(padding);
    }
    if (hint.paddingRight) |padding| {
        try buffer.append(",\"paddingRight\":");
        try buffer.boolean(padding);
    }
    try buffer.byte('}');
    return true;
}

fn finishResponse(buffer: *JsonBuffer, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    try buffer.byte('}');
    if (buffer.len == buffer.bytes.len) return buffer.bytes;
    return try allocator.realloc(buffer.bytes, buffer.len);
}

fn appendLocation(buffer: *JsonBuffer, ranges: *RangeCache, location: types.Location) error{OutOfMemory}!void {
    try buffer.append("{\"uri\":");
    try buffer.string(location.uri);
    try buffer.append(",\"range\":");
    try ranges.append(buffer, location.range);
    try buffer.byte('}');
}

/// Serialize a `workspace/symbol` response. Returns null when a symbol uses
/// fields this path does not emit.
pub fn workspaceSymbolResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?types.workspace.Symbol.Result,
) error{OutOfMemory}!?[]u8 {
    var capacity: usize = 64;
    if (result) |symbols| switch (symbols) {
        .workspace_symbols => |items| {
            for (items) |symbol| {
                const uri = switch (symbol.location) {
                    .location => |location| location.uri,
                    .location_uri_only => |location| location.uri,
                };
                capacity +|= 96 +| symbol.name.len +| uri.len;
                if (symbol.containerName) |name| capacity +|= 16 +| name.len;
            }
        },
        .symbol_informations => |items| {
            for (items) |symbol| {
                capacity +|= 96 +| symbol.name.len +| symbol.location.uri.len;
                if (symbol.containerName) |name| capacity +|= 16 +| name.len;
            }
        },
    };
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |symbols| switch (symbols) {
        .workspace_symbols => |items| {
            try buffer.byte('[');
            var ranges: RangeCache = .{};
            for (items, 0..) |symbol, index| {
                if (symbol.data != null) {
                    buffer.deinit();
                    return null;
                }
                if (index != 0) try buffer.byte(',');
                try buffer.append("{\"location\":");
                switch (symbol.location) {
                    .location => |location| try appendLocation(&buffer, &ranges, location),
                    .location_uri_only => |location| {
                        try buffer.append("{\"uri\":");
                        try buffer.string(location.uri);
                        try buffer.byte('}');
                    },
                }
                try buffer.append(",\"name\":");
                try buffer.string(symbol.name);
                try buffer.append(",\"kind\":");
                try buffer.number(@intFromEnum(symbol.kind));
                if (symbol.tags) |tags| try appendTags(&buffer, tags);
                if (symbol.containerName) |name| {
                    try buffer.append(",\"containerName\":");
                    try buffer.string(name);
                }
                try buffer.byte('}');
            }
            try buffer.byte(']');
        },
        .symbol_informations => |items| {
            try buffer.byte('[');
            var ranges: RangeCache = .{};
            for (items, 0..) |symbol, index| {
                if (index != 0) try buffer.byte(',');
                try buffer.append("{");
                var has_field = false;
                if (symbol.deprecated) |deprecated| {
                    try buffer.append("\"deprecated\":");
                    try buffer.boolean(deprecated);
                    has_field = true;
                }
                if (has_field) try buffer.byte(',');
                try buffer.append("\"location\":");
                try appendLocation(&buffer, &ranges, symbol.location);
                try buffer.append(",\"name\":");
                try buffer.string(symbol.name);
                try buffer.append(",\"kind\":");
                try buffer.number(@intFromEnum(symbol.kind));
                if (symbol.tags) |tags| try appendTags(&buffer, tags);
                if (symbol.containerName) |name| {
                    try buffer.append(",\"containerName\":");
                    try buffer.string(name);
                }
                try buffer.byte('}');
            }
            try buffer.byte(']');
        },
    } else {
        try buffer.append("null");
    }
    return try finishResponse(&buffer, allocator);
}

fn appendTags(buffer: *JsonBuffer, tags: anytype) error{OutOfMemory}!void {
    try buffer.append(",\"tags\":[");
    for (tags, 0..) |tag, index| {
        if (index != 0) try buffer.byte(',');
        try buffer.number(@intFromEnum(tag));
    }
    try buffer.byte(']');
}

/// Serialize a `textDocument/references`-family response.
pub fn locationResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?[]types.Location,
) error{OutOfMemory}![]u8 {
    var capacity: usize = 64;
    if (result) |locations| {
        for (locations) |location| capacity +|= 96 +| location.uri.len;
    }
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |locations| {
        try buffer.byte('[');
        var ranges: RangeCache = .{};
        for (locations, 0..) |location, index| {
            if (index != 0) try buffer.byte(',');
            try appendLocation(&buffer, &ranges, location);
        }
        try buffer.byte(']');
    } else {
        try buffer.append("null");
    }
    return finishResponse(&buffer, allocator);
}

/// Serialize a `textDocument/documentHighlight` response.
pub fn highlightResponseStringify(
    allocator: std.mem.Allocator,
    id: lsp.JsonRPCMessage.ID,
    result: ?[]types.DocumentHighlight,
) error{OutOfMemory}![]u8 {
    var capacity: usize = 64;
    if (result) |highlights| {
        capacity +|= 128 *| highlights.len;
    }
    var buffer: JsonBuffer = try .init(allocator, capacity);
    errdefer buffer.deinit();
    try appendResponseStart(&buffer, id);
    if (result) |highlights| {
        try buffer.byte('[');
        var ranges: RangeCache = .{};
        for (highlights, 0..) |highlight, index| {
            if (index != 0) try buffer.byte(',');
            try buffer.append("{\"range\":");
            try ranges.append(&buffer, highlight.range);
            if (highlight.kind) |kind| {
                try buffer.append(",\"kind\":");
                try buffer.number(@intFromEnum(kind));
            }
            try buffer.byte('}');
        }
        try buffer.byte(']');
    } else {
        try buffer.append("null");
    }
    return finishResponse(&buffer, allocator);
}

fn appendCompletionResult(buffer: *JsonBuffer, cache: *RangeCache, result: ?types.completion.Result) error{OutOfMemory}!bool {
    const completion = result orelse {
        try buffer.append("null");
        return true;
    };
    switch (completion) {
        .completion_items => |items| return appendCompletionItems(buffer, cache, items),
        .completion_list => |list| {
            if (list.itemDefaults != null or list.applyKind != null) return false;
            try buffer.append("{\"isIncomplete\":");
            try buffer.boolean(list.isIncomplete);
            try buffer.append(",\"items\":");
            if (!try appendCompletionItems(buffer, cache, list.items)) return false;
            try buffer.byte('}');
        },
    }
    return true;
}

fn appendCompletionItems(buffer: *JsonBuffer, cache: *RangeCache, items: []const types.completion.Item) error{OutOfMemory}!bool {
    try buffer.byte('[');
    for (items, 0..) |item, index| {
        if (index != 0) try buffer.byte(',');
        if (!try appendCompletionItem(buffer, cache, item)) return false;
    }
    try buffer.byte(']');
    return true;
}

fn appendCompletionItem(buffer: *JsonBuffer, cache: *RangeCache, item: types.completion.Item) error{OutOfMemory}!bool {
    // Fields this path does not emit must stay empty so the generic
    // serializer can take over instead of dropping data.
    if (item.preselect != null or item.insertTextMode != null or item.textEditText != null or
        item.additionalTextEdits != null or item.commitCharacters != null or
        item.command != null or item.data != null) return false;

    try buffer.append("{\"label\":");
    try buffer.string(item.label);

    if (item.labelDetails) |details| {
        try buffer.append(",\"labelDetails\":{");
        var has_field = false;
        if (details.detail) |detail| {
            try buffer.append("\"detail\":");
            try buffer.string(detail);
            has_field = true;
        }
        if (details.description) |description| {
            if (has_field) try buffer.byte(',');
            try buffer.append("\"description\":");
            try buffer.string(description);
            has_field = true;
        }
        try buffer.byte('}');
    }
    if (item.kind) |kind| {
        try buffer.append(",\"kind\":");
        try buffer.number(@intFromEnum(kind));
    }
    if (item.tags) |tags| {
        try buffer.append(",\"tags\":[");
        for (tags, 0..) |tag, index| {
            if (index != 0) try buffer.byte(',');
            try buffer.number(@intFromEnum(tag));
        }
        try buffer.byte(']');
    }
    if (item.detail) |detail| {
        try buffer.append(",\"detail\":");
        try buffer.string(detail);
    }
    if (item.documentation) |documentation| switch (documentation) {
        .string => |string| {
            try buffer.append(",\"documentation\":");
            try buffer.string(string);
        },
        .markup_content => |content| {
            try buffer.append(",\"documentation\":{\"kind\":");
            try buffer.string(@tagName(content.kind));
            try buffer.append(",\"value\":");
            try buffer.string(content.value);
            try buffer.byte('}');
        },
    };
    if (item.deprecated) |deprecated| {
        try buffer.append(",\"deprecated\":");
        try buffer.boolean(deprecated);
    }
    if (item.sortText) |sort_text| {
        try buffer.append(",\"sortText\":");
        try buffer.string(sort_text);
    }
    if (item.filterText) |filter_text| {
        try buffer.append(",\"filterText\":");
        try buffer.string(filter_text);
    }
    if (item.insertText) |insert_text| {
        try buffer.append(",\"insertText\":");
        try buffer.string(insert_text);
    }
    if (item.insertTextFormat) |format| {
        try buffer.append(",\"insertTextFormat\":");
        try buffer.number(@intFromEnum(format));
    }
    if (item.textEdit) |edit| {
        try buffer.append(",\"textEdit\":");
        switch (edit) {
            .text_edit => |text_edit| {
                try buffer.append("{\"range\":");
                try cache.append(buffer, text_edit.range);
                try buffer.append(",\"newText\":");
                try buffer.string(text_edit.newText);
                try buffer.byte('}');
            },
            .insert_replace_edit => |insert_replace| {
                try buffer.append("{\"newText\":");
                try buffer.string(insert_replace.newText);
                try buffer.append(",\"insert\":");
                try cache.append(buffer, insert_replace.insert);
                try buffer.append(",\"replace\":");
                try cache.append(buffer, insert_replace.replace);
                try buffer.byte('}');
            },
        }
    }
    try buffer.byte('}');
    return true;
}

fn appendRange(buffer: *JsonBuffer, range: types.Range) error{OutOfMemory}!void {
    try buffer.append("{\"start\":");
    try appendPosition(buffer, range.start);
    try buffer.append(",\"end\":");
    try appendPosition(buffer, range.end);
    try buffer.byte('}');
}

fn appendPosition(buffer: *JsonBuffer, position: types.Position) error{OutOfMemory}!void {
    try buffer.append("{\"line\":");
    try buffer.number(position.line);
    try buffer.append(",\"character\":");
    try buffer.number(position.character);
    try buffer.byte('}');
}

test "completion response json" {
    const items = [_]types.completion.Item{
        .{
            .label = "field",
            .kind = .Field,
            .detail = "usize",
            .sortText = "0field",
            .textEdit = .{ .text_edit = .{
                .newText = "field",
                .range = .{
                    .start = .{ .line = 1, .character = 2 },
                    .end = .{ .line = 1, .character = 7 },
                },
            } },
        },
        .{
            .label = "other",
            .documentation = .{ .markup_content = .{ .kind = .plaintext, .value = "docs" } },
            .deprecated = true,
            .tags = &.{.Deprecated},
            .insertText = "other",
            .insertTextFormat = .Snippet,
        },
        .{
            .label = "third",
            .labelDetails = .{ .detail = "(x: usize)", .description = "fn" },
            .kind = .Function,
            .textEdit = .{ .insert_replace_edit = .{
                .newText = "third()",
                .insert = .{
                    .start = .{ .line = 2, .character = 3 },
                    .end = .{ .line = 2, .character = 3 },
                },
                .replace = .{
                    .start = .{ .line = 2, .character = 3 },
                    .end = .{ .line = 2, .character = 8 },
                },
            } },
        },
        .{
            .label = "escaped \"quoted\"\n\ttabbed \\ value",
            .documentation = .{ .string = "plain \"docs\"" },
        },
    };
    const result: ?types.completion.Result = .{ .completion_list = .{
        .isIncomplete = false,
        .items = &items,
    } };
    const Response = lsp.TypedJsonRPCResponse(?types.completion.Result);
    const response: Response = .{ .id = .{ .number = 1 }, .result_or_error = .{ .result = result } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = (try completionResponseStringify(std.testing.allocator, .{ .number = 1 }, result)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);

    // A result that uses fields the fast path does not emit must fall back.
    const unsupported = [_]types.completion.Item{.{
        .label = "with_command",
        .command = .{ .title = "run", .command = "zls.run" },
    }};
    try std.testing.expectEqual(
        @as(?[]u8, null),
        try completionResponseStringify(std.testing.allocator, .{ .number = 1 }, .{ .completion_list = .{
            .isIncomplete = false,
            .items = &unsupported,
        } }),
    );

    // Null results and string ids keep the envelope shape.
    const null_generic = try response_buffer.stringifyAlloc(std.testing.allocator, Response{
        .id = .{ .string = "req-1" },
        .result_or_error = .{ .result = null },
    }, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(null_generic);
    const null_fast = (try completionResponseStringify(std.testing.allocator, .{ .string = "req-1" }, null)).?;
    defer std.testing.allocator.free(null_fast);
    try std.testing.expectEqualStrings(null_generic, null_fast);

    // An undersized buffer must grow without invalidating cached range bytes.
    const grown = (try completionResponseStringifyCapacity(std.testing.allocator, .{ .number = 1 }, result, 8)).?;
    defer std.testing.allocator.free(grown);
    try std.testing.expectEqualStrings(generic, grown);
}

test "json string escaping grows after an expanding escape" {
    var buffer: JsonBuffer = try .init(std.testing.allocator, 8);
    defer buffer.deinit();
    // A control character expands to six bytes, so the initial reserve for the
    // unescaped text is no longer enough for the run that follows it.
    try buffer.string("\x01" ++ ("a" ** 100));
    try std.testing.expectEqualStrings("\"\\u0001" ++ ("a" ** 100) ++ "\"", buffer.bytes[0..buffer.len]);
}

test "json string escaping matches a reference encoding" {
    var value: [256]u8 = undefined;
    for (&value, 0..) |*byte, index| byte.* = @intCast(index);

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(std.testing.allocator);
    try expected.append(std.testing.allocator, '"');
    for (value) |c| {
        switch (c) {
            '\\' => try expected.appendSlice(std.testing.allocator, "\\\\"),
            '"' => try expected.appendSlice(std.testing.allocator, "\\\""),
            0x08 => try expected.appendSlice(std.testing.allocator, "\\b"),
            0x0C => try expected.appendSlice(std.testing.allocator, "\\f"),
            '\n' => try expected.appendSlice(std.testing.allocator, "\\n"),
            '\r' => try expected.appendSlice(std.testing.allocator, "\\r"),
            '\t' => try expected.appendSlice(std.testing.allocator, "\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                var text_buffer: [6]u8 = undefined;
                const text = std.fmt.bufPrint(&text_buffer, "\\u{x:0>4}", .{c}) catch unreachable;
                try expected.appendSlice(std.testing.allocator, text);
            },
            else => try expected.append(std.testing.allocator, c),
        }
    }
    try expected.append(std.testing.allocator, '"');

    var buffer: JsonBuffer = try .init(std.testing.allocator, 16);
    defer buffer.deinit();
    try buffer.string(&value);
    try std.testing.expectEqualStrings(expected.items, buffer.bytes[0..buffer.len]);
}

test "location and highlight response json" {
    const range: types.Range = .{
        .start = .{ .line = 1, .character = 2 },
        .end = .{ .line = 1, .character = 7 },
    };
    const locations = [_]types.Location{
        .{ .uri = "file:///workspace/src/a.zig", .range = range },
        .{ .uri = "file:///workspace/src/a.zig", .range = range },
        .{ .uri = "file:///workspace/src/b.zig", .range = .{
            .start = .{ .line = 3, .character = 0 },
            .end = .{ .line = 3, .character = 9 },
        } },
    };
    const LocationResponse = lsp.TypedJsonRPCResponse(?[]types.Location);
    const location_response: LocationResponse = .{ .id = .{ .number = 7 }, .result_or_error = .{ .result = @constCast(&locations) } };
    const location_generic = try response_buffer.stringifyAlloc(std.testing.allocator, location_response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(location_generic);
    const location_fast = try locationResponseStringify(std.testing.allocator, .{ .number = 7 }, @constCast(&locations));
    defer std.testing.allocator.free(location_fast);
    try std.testing.expectEqualStrings(location_generic, location_fast);

    const null_location_response: LocationResponse = .{ .id = .{ .number = 7 }, .result_or_error = .{ .result = null } };
    const null_location_generic = try response_buffer.stringifyAlloc(std.testing.allocator, null_location_response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(null_location_generic);
    const null_location_fast = try locationResponseStringify(std.testing.allocator, .{ .number = 7 }, null);
    defer std.testing.allocator.free(null_location_fast);
    try std.testing.expectEqualStrings(null_location_generic, null_location_fast);

    const highlights = [_]types.DocumentHighlight{
        .{ .range = range, .kind = .Text },
        .{ .range = range },
    };
    const HighlightResponse = lsp.TypedJsonRPCResponse(?[]types.DocumentHighlight);
    const highlight_response: HighlightResponse = .{ .id = .{ .number = 8 }, .result_or_error = .{ .result = @constCast(&highlights) } };
    const highlight_generic = try response_buffer.stringifyAlloc(std.testing.allocator, highlight_response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(highlight_generic);
    const highlight_fast = try highlightResponseStringify(std.testing.allocator, .{ .number = 8 }, @constCast(&highlights));
    defer std.testing.allocator.free(highlight_fast);
    try std.testing.expectEqualStrings(highlight_generic, highlight_fast);
}

test "diagnostic notification json" {
    const range: types.Range = .{
        .start = .{ .line = 4, .character = 8 },
        .end = .{ .line = 4, .character = 20 },
    };
    const tags = [_]types.Diagnostic.Tag{.Unnecessary};
    const related = [_]types.Diagnostic.RelatedInformation{.{
        .location = .{ .uri = "file:///workspace/src/a.zig", .range = range },
        .message = "declared here",
    }};
    const diagnostics = [_]types.Diagnostic{
        .{
            .range = range,
            .severity = .Error,
            .code = .{ .string = "E001" },
            .source = "zls",
            .message = "first \"error\"",
            .tags = &tags,
            .relatedInformation = &related,
        },
        .{
            .range = range,
            .severity = .Hint,
            .code = .{ .number = 42 },
            .message = "second error",
        },
    };
    const params: types.publish_diagnostics.Params = .{
        .uri = "file:///workspace/src/a.zig",
        .version = 3,
        .diagnostics = &diagnostics,
    };
    const Notification = lsp.TypedJsonRPCNotification(types.publish_diagnostics.Params);
    const notification: Notification = .{
        .method = "textDocument/publishDiagnostics",
        .params = params,
    };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, notification, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = (try diagnosticNotificationStringify(std.testing.allocator, params)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);
}

test "workspace symbol response json" {
    const range: types.Range = .{
        .start = .{ .line = 2, .character = 4 },
        .end = .{ .line = 2, .character = 9 },
    };
    const tags = [_]types.SymbolTag{.Deprecated};
    const symbols = [_]types.SymbolInformation{
        .{
            .name = "first_symbol",
            .kind = .Function,
            .location = .{ .uri = "file:///workspace/src/a.zig", .range = range },
            .containerName = "Container",
        },
        .{
            .name = "second_symbol",
            .kind = .Variable,
            .deprecated = true,
            .tags = &tags,
            .location = .{ .uri = "file:///workspace/src/b.zig", .range = range },
        },
    };
    const result: ?types.workspace.Symbol.Result = .{ .symbol_informations = &symbols };
    const Response = lsp.TypedJsonRPCResponse(?types.workspace.Symbol.Result);
    const response: Response = .{ .id = .{ .number = 3 }, .result_or_error = .{ .result = result } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = (try workspaceSymbolResponseStringify(std.testing.allocator, .{ .number = 3 }, result)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);

    const workspace_symbols = [_]types.workspace.Symbol{
        .{
            .name = "with_location",
            .kind = .Struct,
            .location = .{ .location = .{ .uri = "file:///workspace/src/a.zig", .range = range } },
        },
        .{
            .name = "uri_only",
            .kind = .Field,
            .location = .{ .location_uri_only = .{ .uri = "file:///workspace/src/b.zig" } },
            .containerName = "Container",
        },
    };
    const workspace_result: ?types.workspace.Symbol.Result = .{ .workspace_symbols = &workspace_symbols };
    const workspace_response: Response = .{ .id = .{ .number = 3 }, .result_or_error = .{ .result = workspace_result } };
    const workspace_generic = try response_buffer.stringifyAlloc(std.testing.allocator, workspace_response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(workspace_generic);
    const workspace_fast = (try workspaceSymbolResponseStringify(std.testing.allocator, .{ .number = 3 }, workspace_result)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(workspace_fast);
    try std.testing.expectEqualStrings(workspace_generic, workspace_fast);
}

test "workspace edit response json" {
    const range: types.Range = .{
        .start = .{ .line = 5, .character = 2 },
        .end = .{ .line = 5, .character = 8 },
    };
    const first_edits = [_]types.TextEdit{
        .{ .range = range, .newText = "renamed" },
        .{ .range = range, .newText = "other" },
    };
    const second_edits = [_]types.TextEdit{
        .{ .range = range, .newText = "third" },
    };
    var edit: types.WorkspaceEdit = .{ .changes = .{} };
    defer edit.changes.?.map.deinit(std.testing.allocator);
    try edit.changes.?.map.putNoClobber(std.testing.allocator, "file:///workspace/src/a.zig", &first_edits);
    try edit.changes.?.map.putNoClobber(std.testing.allocator, "file:///workspace/src/b.zig", &second_edits);
    const Response = lsp.TypedJsonRPCResponse(?types.WorkspaceEdit);
    const response: Response = .{ .id = .{ .number = 4 }, .result_or_error = .{ .result = edit } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = (try workspaceEditResponseStringify(std.testing.allocator, .{ .number = 4 }, edit)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);

    const empty: types.WorkspaceEdit = .{};
    const empty_response: Response = .{ .id = .{ .number = 4 }, .result_or_error = .{ .result = empty } };
    const empty_generic = try response_buffer.stringifyAlloc(std.testing.allocator, empty_response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(empty_generic);
    const empty_fast = (try workspaceEditResponseStringify(std.testing.allocator, .{ .number = 4 }, empty)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(empty_fast);
    try std.testing.expectEqualStrings(empty_generic, empty_fast);
}

test "semantic tokens response json" {
    const data = [_]u32{ 0, 0, 4, 1, 0, 1, 5, 7, 6, 0, 1, 12, 3, 15, 0, 9, 10, 99, 100, 4294967295 };
    const Response = lsp.TypedJsonRPCResponse(?types.semantic_tokens.Result);
    const result: ?types.semantic_tokens.Result = .{ .resultId = "42", .data = &data };
    const response: Response = .{ .id = .{ .number = 9 }, .result_or_error = .{ .result = result } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = try semanticTokensResponseStringify(std.testing.allocator, .{ .number = 9 }, result);
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);

    const null_response: Response = .{ .id = .{ .number = 9 }, .result_or_error = .{ .result = null } };
    const null_generic = try response_buffer.stringifyAlloc(std.testing.allocator, null_response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(null_generic);
    const null_fast = try semanticTokensResponseStringify(std.testing.allocator, .{ .number = 9 }, null);
    defer std.testing.allocator.free(null_fast);
    try std.testing.expectEqualStrings(null_generic, null_fast);
}

test "document symbols response json" {
    const children = [_]types.DocumentSymbol{
        .{
            .name = "method",
            .detail = "fn method(self: @This()) u32",
            .kind = .Method,
            .range = .{
                .start = .{ .line = 2, .character = 4 },
                .end = .{ .line = 4, .character = 5 },
            },
            .selectionRange = .{
                .start = .{ .line = 2, .character = 11 },
                .end = .{ .line = 2, .character = 17 },
            },
            .children = &.{},
        },
    };
    const symbols = [_]types.DocumentSymbol{
        .{
            .name = "Container",
            .kind = .Struct,
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = 5, .character = 2 },
            },
            .selectionRange = .{
                .start = .{ .line = 0, .character = 6 },
                .end = .{ .line = 0, .character = 15 },
            },
            .children = &children,
        },
    };
    const result: ?types.DocumentSymbol.Result = .{ .document_symbols = &symbols };
    const Response = lsp.TypedJsonRPCResponse(?types.DocumentSymbol.Result);
    const response: Response = .{ .id = .{ .number = 7 }, .result_or_error = .{ .result = result } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = (try documentSymbolsResponseStringify(std.testing.allocator, .{ .number = 7 }, result)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);

    // Fields the direct writer does not emit must fall back to the generic
    // serializer instead of being dropped.
    const tagged = [_]types.DocumentSymbol{.{
        .name = "old",
        .kind = .Function,
        .tags = &.{.Deprecated},
        .range = symbols[0].range,
        .selectionRange = symbols[0].selectionRange,
    }};
    try std.testing.expect(try documentSymbolsResponseStringify(std.testing.allocator, .{ .number = 7 }, .{ .document_symbols = &tagged }) == null);
}

test "inlay hints response json" {
    const hints = [_]types.InlayHint{
        .{
            .position = .{ .line = 1, .character = 9 },
            .label = .{ .string = ": usize" },
            .kind = .Type,
            .paddingLeft = false,
            .paddingRight = false,
        },
        .{
            .position = .{ .line = 3, .character = 12 },
            .label = .{ .string = "value:" },
            .kind = .Parameter,
            .tooltip = .{ .markup_content = .{ .kind = .markdown, .value = "```zig\nusize\n```" } },
            .paddingLeft = false,
            .paddingRight = true,
        },
    };
    const result: ?[]const types.InlayHint = &hints;
    const Response = lsp.TypedJsonRPCResponse(?[]const types.InlayHint);
    const response: Response = .{ .id = .{ .number = 8 }, .result_or_error = .{ .result = result } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = (try inlayHintsResponseStringify(std.testing.allocator, .{ .number = 8 }, result)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);

    // Text edits and non-string labels are not emitted by the direct writer.
    const with_edits = [_]types.InlayHint{.{
        .position = hints[0].position,
        .label = .{ .string = ": u8" },
        .textEdits = &.{},
    }};
    try std.testing.expect(try inlayHintsResponseStringify(std.testing.allocator, .{ .number = 8 }, &with_edits) == null);
}

test "folding ranges response json" {
    const ranges = [_]types.FoldingRange{
        .{
            .startLine = 0,
            .endLine = 4,
            .kind = .imports,
            .collapsedText = "@import(...)",
        },
        .{
            .startLine = 7,
            .startCharacter = 3,
            .endLine = 9,
            .endCharacter = 4,
            .kind = .region,
        },
        .{
            .startLine = 12,
            .endLine = 13,
            .kind = .comment,
        },
        .{
            .startLine = 20,
            .endLine = 22,
        },
    };
    const result: ?[]const types.FoldingRange = &ranges;
    const Response = lsp.TypedJsonRPCResponse(?[]const types.FoldingRange);
    const response: Response = .{ .id = .{ .number = 6 }, .result_or_error = .{ .result = result } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = (try foldingRangesResponseStringify(std.testing.allocator, .{ .number = 6 }, result)) orelse return error.FastPathRejected;
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);
}

test "text edits response json" {
    const range: types.Range = .{
        .start = .{ .line = 1, .character = 0 },
        .end = .{ .line = 1, .character = 4 },
    };
    const edits = [_]types.TextEdit{
        .{ .range = range, .newText = "first" },
        .{ .range = range, .newText = "second \"quoted\"" },
    };
    const Response = lsp.TypedJsonRPCResponse(?[]types.TextEdit);
    const response: Response = .{ .id = .{ .number = 5 }, .result_or_error = .{ .result = @constCast(&edits) } };
    const generic = try response_buffer.stringifyAlloc(std.testing.allocator, response, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(generic);
    const fast = try textEditsResponseStringify(std.testing.allocator, .{ .number = 5 }, @constCast(&edits));
    defer std.testing.allocator.free(fast);
    try std.testing.expectEqualStrings(generic, fast);
}
