//! Implementation of [`textDocument/documentSymbol`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_documentSymbol)

const std = @import("std");
const Ast = std.zig.Ast;

const types = @import("lsp").types;
const offsets = @import("../offsets.zig");
const ast = @import("../ast.zig");
const analysis = @import("../analysis.zig");
const DocumentStore = @import("../DocumentStore.zig");
const tracy = @import("tracy");

const Symbol = struct {
    name_token: Ast.TokenIndex,
    /// Token range of the declaration, so a replay can rebuild `loc` from the
    /// current tree instead of storing byte offsets.
    first_token: Ast.TokenIndex,
    last_token: Ast.TokenIndex,
    detail: ?[]const u8 = null,
    kind: types.SymbolKind,
    loc: offsets.Loc,
    selection_loc: offsets.Loc,
    children: std.ArrayList(Symbol),
    /// Index in the flat output buffer, assigned while converting.
    flat_index: u32 = undefined,
};

const PositionTarget = struct {
    source_index: u32,
    /// `document symbol index * 4`, plus the position field index.
    output_slot: u32,

    fn lessThan(_: void, lhs: PositionTarget, rhs: PositionTarget) bool {
        return lhs.source_index < rhs.source_index;
    }
};

const stack_mapping_capacity = 64;

comptime {
    std.debug.assert(@sizeOf(PositionTarget) == 8);
}

pub fn tokenNameMaybeQuotes(tree: *const Ast, token: Ast.TokenIndex) []const u8 {
    const source = tree.source;
    const start = tree.tokenStart(token);
    // `tokenSlice` re-tokenizes identifiers to find their end; a plain
    // identifier is just its symbol characters.
    if (tree.tokenTag(token) == .identifier and start < source.len and source[start] != '@') {
        var end = start;
        while (end < source.len and offsets.isSymbolChar(source[end])) end += 1;
        return source[start..end];
    }
    return tokenNameFromSlice(tree.tokenSlice(token), tree.tokenTag(token));
}

pub fn tokenNameFromSlice(token_slice: []const u8, tag: std.zig.Token.Tag) []const u8 {
    switch (tag) {
        .identifier => return token_slice,
        .string_literal => {
            const name = token_slice[1 .. token_slice.len - 1];
            const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
            // LSP spec requires that a symbol name not be empty or consisting only of whitespace,
            // don't trim the quotes in that case so there's something to present.
            // Leading and trailing whitespace might cause ambiguity depending on how the client shows symbols
            // so compensate for that as well
            if (name.len == 0 or name.len != trimmed.len)
                return token_slice;

            return name;
        },
        else => unreachable,
    }
}

test tokenNameFromSlice {
    try std.testing.expectEqualStrings("identifier", tokenNameFromSlice("identifier", .identifier));
    try std.testing.expectEqualStrings("quoted name", tokenNameFromSlice("\"quoted name\"", .string_literal));
    try std.testing.expectEqualStrings("\"\"", tokenNameFromSlice("\"\"", .string_literal));
    try std.testing.expectEqualStrings("\" padded \"", tokenNameFromSlice("\" padded \"", .string_literal));
}

pub const DocumentSymbols = struct {
    symbols: []types.DocumentSymbol,
    /// False when the symbols were replayed from the token cache; their
    /// detail strings borrow that cache, so the result must not be stored in
    /// the encoded result cache.
    cacheable: bool,
};

pub fn getDocumentSymbols(
    analyser: *analysis,
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    encoding: offsets.Encoding,
) analysis.Error!DocumentSymbols {
    const tree = &handle.tree;

    // Symbols depend only on the tree, so a trivia-only edit can replay them
    // by rebuilding locations from the tokens.
    if (handle.creation_id != 0) {
        if (handle.impl.store.getDocumentSymbolTokens(handle.creation_id)) |cached| {
            if (cached.structural_generation == handle.structural_generation) {
                var symbols: std.ArrayList(Symbol) = .empty;
                var index: usize = 0;
                try appendCachedSymbols(arena, tree, cached.symbols, &index, &symbols, cached.root_count);
                std.debug.assert(index == cached.symbols.len);
                const line_starts = if (offsets.isAscii(tree.source)) try handle.getLineStarts() else &.{};
                return .{
                    .symbols = try convertSymbols(arena, tree, symbols.items, cached.symbols.len, encoding, line_starts),
                    .cacheable = false,
                };
            }
        }
    }

    var symbols: std.ArrayList(Symbol) = .empty;
    var total_symbol_count: usize = 0;

    const StackEntry = struct {
        current_symbols: *std.ArrayList(Symbol),
        last_var_decl_name_token: Ast.OptionalTokenIndex,
        parent_container: Ast.Node.Index,
    };
    // The walk cannot nest deeper than the AST node count.
    const stack_storage = try analysis.allocUninitialized(StackEntry, arena, @max(tree.nodes.len, 1));
    var stack_len: usize = 1;
    stack_storage[0] = .{
        .current_symbols = &symbols,
        .last_var_decl_name_token = .none,
        .parent_container = .root,
    };

    var walker: ast.Walker = try .init(arena, tree, .root);
    defer walker.deinit(arena);
    while (try walker.next(arena, tree)) |event| {
        const node = switch (event) {
            .open => |node| node,
            .close => {
                stack_len -= 1;
                continue;
            },
        };

        stack_storage[stack_len] = stack_storage[stack_len - 1];
        stack_len += 1;
        const stack_entry: *StackEntry = &stack_storage[stack_len - 1];

        const symbol: Symbol = switch (tree.nodeTag(node)) {
            .global_var_decl,
            .local_var_decl,
            .simple_var_decl,
            .aligned_var_decl,
            => blk: {
                if (!ast.isContainer(tree, walker.parentNode())) continue;

                const var_decl = tree.fullVarDecl(node).?;
                const var_decl_name_token = var_decl.ast.mut_token + 1;

                stack_entry.last_var_decl_name_token = .fromToken(var_decl_name_token);

                const kind: types.SymbolKind = switch (tree.tokenTag(tree.nodeMainToken(node))) {
                    .keyword_var => .Variable,
                    .keyword_const => .Constant,
                    else => unreachable,
                };

                break :blk .{
                    .name_token = var_decl_name_token,
                    .first_token = tree.firstToken(node),
                    .last_token = ast.lastToken(tree, node),
                    .detail = null,
                    .kind = kind,
                    .loc = offsets.nodeToLoc(tree, node),
                    .selection_loc = offsets.tokenToLoc(tree, var_decl_name_token),
                    .children = .empty,
                };
            },

            .test_decl => blk: {
                const test_name_token = tree.nodeData(node).opt_token_and_node[0].unwrap() orelse continue;

                break :blk .{
                    .name_token = test_name_token,
                    .first_token = tree.firstToken(node),
                    .last_token = ast.lastToken(tree, node),
                    .kind = .Method, // there is no SymbolKind that represents a tests
                    .loc = offsets.nodeToLoc(tree, node),
                    .selection_loc = offsets.tokenToLoc(tree, test_name_token),
                    .children = .empty,
                };
            },

            .fn_proto,
            .fn_proto_multi,
            .fn_proto_one,
            .fn_proto_simple,
            .fn_decl,
            => |tag| blk: {
                if (tag != .fn_decl and tree.nodeTag(walker.parentNode()) == .fn_decl) continue;
                var buffer: [1]Ast.Node.Index = undefined;
                const fn_info = tree.fullFnProto(&buffer, node).?;
                const name_token = fn_info.name_token orelse continue;
                const kind: types.SymbolKind = if (stack_entry.parent_container == .root)
                    .Function
                else kind: {
                    const func_type = try analyser.resolveTypeOfNode(.of(node, handle)) orelse break :kind .Function;
                    if (!func_type.isFunc()) break :kind .Function;
                    const container_type = try analyser.innermostContainer(handle, tree.tokenStart(fn_info.ast.fn_token));
                    break :kind if (analyser.firstParamIs(func_type, container_type)) .Method else .Function;
                };

                break :blk .{
                    .name_token = name_token,
                    .first_token = tree.firstToken(node),
                    .last_token = ast.lastToken(tree, node),
                    .detail = analysis.getFunctionSignature(tree, fn_info),
                    .kind = kind,
                    .loc = offsets.nodeToLoc(tree, node),
                    .selection_loc = offsets.tokenToLoc(tree, name_token),
                    .children = .empty,
                };
            },

            .container_field_init,
            .container_field_align,
            .container_field,
            => blk: {
                const container_kind = switch (tree.nodeTag(stack_entry.parent_container)) {
                    .root => .keyword_struct,
                    .container_decl,
                    .container_decl_trailing,
                    .container_decl_arg,
                    .container_decl_arg_trailing,
                    .container_decl_two,
                    .container_decl_two_trailing,
                    => tree.tokenTag(tree.nodeMainToken(stack_entry.parent_container)),
                    .tagged_union,
                    .tagged_union_trailing,
                    .tagged_union_enum_tag,
                    .tagged_union_enum_tag_trailing,
                    .tagged_union_two,
                    .tagged_union_two_trailing,
                    => .keyword_union,
                    else => unreachable,
                };

                const kind: types.SymbolKind = switch (container_kind) {
                    .keyword_struct => .Field,
                    .keyword_union => .Field,
                    .keyword_enum => .EnumMember,
                    .keyword_opaque => continue,
                    else => unreachable,
                };

                var container_field = tree.fullContainerField(node).?;
                switch (container_kind) {
                    .keyword_struct => {},
                    .keyword_enum, .keyword_union => container_field.convertToNonTupleLike(tree),
                    else => unreachable,
                }
                if (container_field.ast.tuple_like) continue;

                const decl_name_token = container_field.ast.main_token;

                if (tree.tokenTag(decl_name_token) != .identifier) {
                    _ = ast.identifierTokenFromIdentifierNode; // possibly related
                    continue;
                }

                const guessed_container_name = if (stack_entry.last_var_decl_name_token.unwrap()) |name_token|
                    offsets.identifierTokenToNameSlice(tree, name_token)
                else
                    null;

                break :blk .{
                    .name_token = decl_name_token,
                    .first_token = tree.firstToken(node),
                    .last_token = ast.lastToken(tree, node),
                    .detail = guessed_container_name,
                    .kind = kind,
                    .loc = offsets.nodeToLoc(tree, node),
                    .selection_loc = offsets.tokenToLoc(tree, decl_name_token),
                    .children = .empty,
                };
            },
            .container_decl,
            .container_decl_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            => {
                stack_entry.parent_container = node;
                continue;
            },
            else => continue,
        };

        switch (tree.tokenTag(symbol.name_token)) {
            .identifier, .string_literal => {},
            else => unreachable,
        }

        try stack_entry.current_symbols.append(arena, symbol);
        stack_entry.current_symbols = &stack_entry.current_symbols.items[stack_entry.current_symbols.items.len - 1].children;
        total_symbol_count += 1;
    }

    std.debug.assert(stack_len == 0);

    // For ASCII sources the cached line index gives each position without
    // scanning the gaps between mappings.
    const line_starts = if (offsets.isAscii(tree.source)) try handle.getLineStarts() else &.{};
    const result = try convertSymbols(
        arena,
        tree,
        symbols.items,
        total_symbol_count,
        encoding,
        line_starts,
    );
    if (handle.creation_id != 0) {
        recordDocumentSymbols(handle, symbols.items) catch {};
    }
    return .{ .symbols = result, .cacheable = true };
}

/// Rebuilds the symbol tree from a cached pre-order list.
fn appendCachedSymbols(
    arena: std.mem.Allocator,
    tree: *const Ast,
    cached: []const DocumentStore.CachedDocumentSymbol,
    index: *usize,
    out: *std.ArrayList(Symbol),
    count: u32,
) error{OutOfMemory}!void {
    try out.ensureTotalCapacity(arena, out.items.len + count);
    for (0..count) |_| {
        const data = cached[index.*];
        index.* += 1;
        var children: std.ArrayList(Symbol) = .empty;
        try appendCachedSymbols(arena, tree, cached, index, &children, data.child_count);
        const first: Ast.TokenIndex = @intCast(data.first_token);
        const last: Ast.TokenIndex = @intCast(data.last_token);
        const name_token: Ast.TokenIndex = @intCast(data.name_token);
        out.appendAssumeCapacity(.{
            .name_token = name_token,
            .first_token = first,
            .last_token = last,
            .detail = data.detail,
            .kind = data.kind,
            .loc = .{
                .start = tree.tokenStart(first),
                .end = offsets.tokenToLoc(tree, last).end,
            },
            .selection_loc = offsets.tokenToLoc(tree, name_token),
            .children = children,
        });
    }
}

fn countCachedSymbols(symbols: []const Symbol, count: *usize, detail_bytes: *usize) void {
    for (symbols) |symbol| {
        count.* += 1;
        if (symbol.detail) |detail| detail_bytes.* += detail.len;
        countCachedSymbols(symbol.children.items, count, detail_bytes);
    }
}

fn writeCachedSymbols(
    symbols: []const Symbol,
    cached: []DocumentStore.CachedDocumentSymbol,
    index: *usize,
    strings: []u8,
    string_offset: *usize,
) void {
    for (symbols) |symbol| {
        var detail: ?[]const u8 = null;
        if (symbol.detail) |text| {
            const copy = strings[string_offset.*..][0..text.len];
            @memcpy(copy, text);
            string_offset.* += text.len;
            detail = copy;
        }
        cached[index.*] = .{
            .name_token = @intCast(symbol.name_token),
            .first_token = @intCast(symbol.first_token),
            .last_token = @intCast(symbol.last_token),
            .kind = symbol.kind,
            .child_count = @intCast(symbol.children.items.len),
            .detail = detail,
        };
        index.* += 1;
        writeCachedSymbols(symbol.children.items, cached, index, strings, string_offset);
    }
}

fn recordDocumentSymbols(handle: *DocumentStore.Handle, root_symbols: []const Symbol) error{OutOfMemory}!void {
    const store = handle.impl.store;
    var count: usize = 0;
    var detail_bytes: usize = 0;
    countCachedSymbols(root_symbols, &count, &detail_bytes);
    if (count == 0) return;
    const allocator = store.allocator;
    const strings = try allocator.alloc(u8, detail_bytes);
    errdefer allocator.free(strings);
    const cached = try allocator.alloc(DocumentStore.CachedDocumentSymbol, count);
    errdefer allocator.free(cached);
    var index: usize = 0;
    var string_offset: usize = 0;
    writeCachedSymbols(root_symbols, cached, &index, strings, &string_offset);
    std.debug.assert(index == count and string_offset == detail_bytes);
    store.putDocumentSymbolTokens(.{
        .creation_id = handle.creation_id,
        .structural_generation = handle.structural_generation,
        .root_count = @intCast(root_symbols.len),
        .symbols = cached,
        .strings = strings,
    });
}

/// converts `Symbol` to `types.DocumentSymbol`
fn convertSymbols(
    arena: std.mem.Allocator,
    tree: *const Ast,
    root_symbols: []Symbol,
    total_symbol_count: usize,
    encoding: offsets.Encoding,
    line_starts: []const usize,
) error{OutOfMemory}![]types.DocumentSymbol {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    // Every symbol is written below, so reserve the exact output slice without
    // the allocator's uninitialized fill or per-slice clears.
    const symbol_buffer = try analysis.allocUninitialized(types.DocumentSymbol, arena, total_symbol_count);
    var symbol_count: usize = 0;

    const mapping_count = std.math.mul(usize, total_symbol_count, 4) catch return error.OutOfMemory;
    if (mapping_count > std.math.maxInt(u32)) return error.OutOfMemory;
    var stack_mappings: [stack_mapping_capacity]PositionTarget = undefined;
    const heap_mappings = if (mapping_count > stack_mappings.len)
        try analysis.allocUninitialized(PositionTarget, arena, mapping_count)
    else
        null;
    defer if (heap_mappings) |mappings| arena.free(mappings);
    const mappings = heap_mappings orelse stack_mappings[0..mapping_count];
    var mapping_index: usize = 0;

    const root_document_symbols = symbol_buffer[0..root_symbols.len];
    symbol_count = root_symbols.len;

    const QueueEntry = struct { symbols: []Symbol, outputs: []types.DocumentSymbol, output_start: usize };
    var queue: std.ArrayList(QueueEntry) = .empty;
    defer queue.deinit(arena);
    try queue.append(arena, .{ .symbols = root_symbols, .outputs = root_document_symbols, .output_start = 0 });

    while (queue.pop()) |item| {
        for (item.symbols, item.outputs, 0..) |*symbol, *document_symbol, sibling_index| {
            const symbol_children = symbol.children.items;
            const children_start = symbol_count;
            const document_symbol_children = symbol_buffer[symbol_count..][0..symbol_children.len];
            symbol_count += symbol_children.len;
            symbol.flat_index = @intCast(item.output_start + sibling_index);
            try queue.append(arena, .{
                .symbols = symbol_children,
                .outputs = document_symbol_children,
                .output_start = children_start,
            });

            document_symbol.* = .{
                .name = tokenNameMaybeQuotes(tree, symbol.name_token),
                .detail = symbol.detail,
                .kind = symbol.kind,
                // will be set later through the mapping below
                .range = undefined,
                .selectionRange = undefined,
                .children = document_symbol_children,
            };
        }
    }
    std.debug.assert(symbol_count == total_symbol_count);

    // Emit mappings in source order so the position pass can skip sorting:
    // a symbol's range start, its selection, its children, then the ends.
    for (root_symbols) |*symbol| emitSymbolMappings(symbol, mappings, &mapping_index);
    std.debug.assert(mapping_index == mappings.len);

    writePositions(tree.source, symbol_buffer, mappings, encoding, line_starts);

    return root_document_symbols;
}

fn emitSymbolMappings(symbol: *const Symbol, mappings: []PositionTarget, mapping_index: *usize) void {
    const output_slot: u32 = @intCast(symbol.flat_index * 4);
    // The selection is the declaration's name token, which precedes the
    // body or initializer that holds any child symbols.
    mappings[mapping_index.*..][0..3].* = .{
        .{ .source_index = @intCast(symbol.loc.start), .output_slot = output_slot },
        .{ .source_index = @intCast(symbol.selection_loc.start), .output_slot = output_slot + 1 },
        .{ .source_index = @intCast(symbol.selection_loc.end), .output_slot = output_slot + 2 },
    };
    mapping_index.* += 3;
    for (symbol.children.items) |*child| emitSymbolMappings(child, mappings, mapping_index);
    mappings[mapping_index.*] = .{ .source_index = @intCast(symbol.loc.end), .output_slot = output_slot + 3 };
    mapping_index.* += 1;
}

fn writePositions(
    source: []const u8,
    symbols: []types.DocumentSymbol,
    mappings: []PositionTarget,
    encoding: offsets.Encoding,
    line_starts: []const usize,
) void {
    if (!std.sort.isSorted(PositionTarget, mappings, {}, PositionTarget.lessThan)) {
        std.mem.sort(PositionTarget, mappings, {}, PositionTarget.lessThan);
    }

    var last_index: usize = 0;
    var last_position: offsets.Position = .{ .line = 0, .character = 0 };
    var line: usize = 0;
    for (mappings) |mapping| {
        const source_index: usize = mapping.source_index;
        const position = if (line_starts.len != 0) blk: {
            while (line + 1 < line_starts.len and line_starts[line + 1] <= source_index) : (line += 1) {}
            break :blk offsets.Position{
                .line = @intCast(line),
                .character = @intCast(source_index - line_starts[line]),
            };
        } else blk: {
            const advanced = offsets.advancePosition(source, last_position, last_index, source_index, encoding);
            last_index = source_index;
            last_position = advanced;
            break :blk advanced;
        };

        const symbol = &symbols[mapping.output_slot / 4];
        switch (mapping.output_slot % 4) {
            0 => symbol.range.start = position,
            1 => symbol.selectionRange.start = position,
            2 => symbol.selectionRange.end = position,
            3 => symbol.range.end = position,
            else => unreachable,
        }
    }
}

test "convert document symbols uses stack mappings for small batches" {
    const source = "const foo = 1;";
    var tree = try Ast.parse(std.testing.allocator, source, .zig);
    defer tree.deinit(std.testing.allocator);

    const node = tree.rootDecls()[0];
    const name_token = tree.fullVarDecl(node).?.ast.mut_token + 1;
    var symbols = [_]Symbol{.{
        .name_token = name_token,
        .first_token = tree.firstToken(node),
        .last_token = ast.lastToken(&tree, node),
        .kind = .Constant,
        .loc = offsets.nodeToLoc(&tree, node),
        .selection_loc = offsets.tokenToLoc(&tree, name_token),
        .children = .empty,
    }};

    var failing_allocator: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 2 });
    const allocator = failing_allocator.allocator();
    const result = try convertSymbols(allocator, &tree, &symbols, symbols.len, .@"utf-16", &.{});
    defer allocator.free(result);

    try std.testing.expectEqual(@as(usize, 2), failing_allocator.allocations);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("foo", result[0].name);
    try std.testing.expectEqual(
        offsets.locToRange(source, symbols[0].loc, .@"utf-16"),
        result[0].range,
    );
    try std.testing.expectEqual(
        offsets.locToRange(source, symbols[0].selection_loc, .@"utf-16"),
        result[0].selectionRange,
    );
}
