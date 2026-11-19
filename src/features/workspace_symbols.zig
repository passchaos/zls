//! Implementation of [`workspace/symbol`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#workspace_symbol)

const std = @import("std");
const Ast = std.zig.Ast;

const lsp = @import("lsp");
const types = lsp.types;

const Analyser = @import("../analysis.zig");
const DocumentStore = @import("../DocumentStore.zig");
const offsets = @import("../offsets.zig");
const Server = @import("../Server.zig");
const TrigramStore = @import("../TrigramStore.zig");
const Uri = @import("../Uri.zig");

pub fn handler(server: *Server, arena: std.mem.Allocator, request: types.workspace.Symbol.Params) error{ OutOfMemory, Canceled }!?types.workspace.Symbol.Result {
    var workspace_uri_stack = std.heap.stackFallback(512, server.document_store.allocator);
    const workspace_uri_allocator = workspace_uri_stack.get();
    var workspace_uris: std.ArrayList(Uri.SchemeAndPath) = try .initCapacity(workspace_uri_allocator, server.workspaces.items.len);
    defer workspace_uris.deinit(workspace_uri_allocator);

    for (server.workspaces.items) |workspace| {
        workspace_uris.appendAssumeCapacity(workspace.uri.schemeAndPath());
    }

    const handle_stack_size = 512;
    var handle_stack = std.heap.stackFallback(handle_stack_size, server.document_store.allocator);
    const handle_allocator = handle_stack.get();
    var handles = try server.document_store.loadTrigramStoreList(
        workspace_uris.items,
        handle_allocator,
        handle_stack_size / @sizeOf(*DocumentStore.Handle),
    );
    defer handles.deinit(handle_allocator);

    var symbols: std.ArrayList(types.SymbolInformation) = .empty;
    var declaration_stack = std.heap.stackFallback(512, server.document_store.allocator);
    const declaration_allocator = declaration_stack.get();
    var declaration_buffer: std.ArrayList(TrigramStore.Declaration.Index) = .empty;
    defer declaration_buffer.deinit(declaration_allocator);
    const short_query = if (request.query.len == 0) null else normalizedShortQuery(request.query);
    var prepared_query: ?TrigramStore.Query = if (request.query.len != 0 and short_query == null and handles.items.len > 1) try .init(arena, request.query) else null;
    defer if (prepared_query) |*query| query.deinit(arena);

    for (handles.items) |handle| {
        var analyser: ?Analyser = null;
        defer if (analyser) |*value| value.deinit();
        var last_container_scope: Analyser.Scope.OptionalIndex = .none;
        var last_container_info: ContainerInfo = .{};

        const trigram_store = handle.trigram_store.getCached();

        declaration_buffer.clearRetainingCapacity();
        const declarations = if (request.query.len == 0) all: {
            try declaration_buffer.resize(declaration_allocator, trigram_store.declarations.len);
            for (declaration_buffer.items, 0..) |*declaration, index| {
                declaration.* = @enumFromInt(index);
            }
            break :all declaration_buffer.items;
        } else if (short_query) |query|
            try declarationsForShortQuery(handle, query, declaration_allocator, &declaration_buffer)
        else if (prepared_query) |*query|
            try trigram_store.declarationSliceForPreparedQuery(declaration_allocator, query, &declaration_buffer)
        else
            try trigram_store.declarationSliceForQuery(declaration_allocator, request.query, &declaration_buffer);

        const slice = trigram_store.declarations.slice();
        const names = slice.items(.name);
        const kinds = slice.items(.kind);

        var last_index: usize = 0;
        var last_position: offsets.Position = .{ .line = 0, .character = 0 };
        // The cached declaration line gives the line start directly; scanning
        // back from the file start for every symbol is quadratic. Build the
        // line index only when a cached position is actually used.
        var line_starts: ?[]const usize = null;

        try symbols.ensureUnusedCapacity(arena, declarations.len);
        for (declarations) |declaration| {
            const name_token = names[@intFromEnum(declaration)];
            const cached_position = trigram_store.declarationPosition(declaration);
            const kind = kinds[@intFromEnum(declaration)];

            const start = handle.tree.tokenStart(name_token);
            const raw_name = if (cached_position.name_len) |name_len|
                handle.tree.source[start..][0..name_len]
            else
                handle.tree.tokenSlice(name_token);
            const loc: offsets.Loc = .{ .start = start, .end = start + raw_name.len };
            const name = @import("document_symbol.zig").tokenNameFromSlice(
                raw_name,
                handle.tree.tokenTag(name_token),
            );
            const container_info: ContainerInfo = switch (kind) {
                .container_variable,
                .container_constant,
                .field,
                .container_function,
                => try containerInfoAtIndex(
                    handle,
                    start,
                    &last_container_scope,
                    &last_container_info,
                ),
                .variable, .constant, .function, .test_function => .{},
            };

            const start_position: offsets.Position = if (cached_position.line) |line| blk: {
                if (line_starts == null) line_starts = try handle.getLineStarts();
                const starts = line_starts.?;
                const line_start = if (@as(usize, line) < starts.len and starts[line] <= loc.start)
                    starts[line]
                else
                    if (std.mem.findScalarLast(u8, handle.tree.source[0..loc.start], '\n')) |newline| newline + 1 else 0;
                break :blk offsets.advancePosition(
                    handle.tree.source,
                    .{ .line = line, .character = 0 },
                    line_start,
                    loc.start,
                    server.offset_encoding,
                );
            } else blk: {
                const position = offsets.advancePosition(handle.tree.source, last_position, last_index, loc.start, server.offset_encoding);
                trigram_store.cacheDeclarationLine(declaration, position.line);
                break :blk position;
            };
            const end_position: offsets.Position = if (server.offset_encoding == .@"utf-8" or cached_position.is_ascii)
                .{ .line = start_position.line, .character = start_position.character + @as(u32, @intCast(raw_name.len)) }
            else
                offsets.advancePosition(handle.tree.source, start_position, loc.start, loc.end, server.offset_encoding);
            last_index = loc.end;
            last_position = end_position;

            symbols.appendAssumeCapacity(.{
                .name = name,
                .kind = switch (kind) {
                    .variable => .Variable,
                    .container_variable => .Variable,
                    .constant, .container_constant => .Constant,
                    .field => container_info.field_kind,
                    .function => .Function,
                    .container_function => kind: {
                        if (analyser == null) analyser = server.initAnalyser(arena, handle);
                        break :kind try containerFunctionSymbolKind(&analyser.?, handle, name_token);
                    },
                    .test_function => .Method, // there is no SymbolKind that represents a tests,
                },
                .location = .{
                    .uri = handle.uri.raw,
                    .range = .{
                        .start = start_position,
                        .end = end_position,
                    },
                },
                .containerName = container_info.name,
            });
        }
    }

    return .{ .symbol_informations = symbols.items };
}

const ShortQuery = struct {
    bytes: [2]u8 = undefined,
    len: u2 = 0,
};

fn normalizedShortQuery(query: []const u8) ?ShortQuery {
    var result: ShortQuery = .{};
    for (query) |char| {
        if (char == '_') continue;
        if (result.len == result.bytes.len) return null;
        result.bytes[result.len] = std.ascii.toLower(char);
        result.len += 1;
    }
    return result;
}

fn declarationsForShortQuery(
    handle: *DocumentStore.Handle,
    query: ShortQuery,
    allocator: std.mem.Allocator,
    declaration_buffer: *std.ArrayList(TrigramStore.Declaration.Index),
) error{OutOfMemory}![]const TrigramStore.Declaration.Index {
    if (query.len == 0) return &.{};

    const names = handle.trigram_store.getCached().declarations.items(.name);
    for (names, 0..) |name_token, index| {
        const raw_name = handle.tree.tokenSlice(name_token);
        const strategy: enum { raw, smart }, const name = switch (handle.tree.tokenTag(name_token)) {
            .string_literal => .{ .raw, raw_name[1 .. raw_name.len - 1] },
            .identifier => if (std.mem.startsWith(u8, raw_name, "@\""))
                .{ .raw, raw_name[2 .. raw_name.len - 1] }
            else
                .{ .smart, raw_name },
            else => unreachable,
        };
        if (!shortQueryMatches(name, strategy == .smart, query)) continue;
        try declaration_buffer.append(allocator, @enumFromInt(index));
    }
    return declaration_buffer.items;
}

fn shortQueryMatches(name: []const u8, ignore_underscores: bool, query: ShortQuery) bool {
    var matched: u2 = 0;
    for (name) |raw_char| {
        if (ignore_underscores and raw_char == '_') continue;
        const char = std.ascii.toLower(raw_char);
        if (char == query.bytes[matched]) {
            matched += 1;
            if (matched == query.len) return true;
        } else {
            matched = @intFromBool(char == query.bytes[0]);
        }
    }
    return false;
}

const ContainerInfo = struct {
    name: ?[]const u8 = null,
    field_kind: types.SymbolKind = .Field,
};

fn containerInfoAtIndex(
    handle: *DocumentStore.Handle,
    source_index: usize,
    last_scope: *Analyser.Scope.OptionalIndex,
    last_info: *ContainerInfo,
) error{OutOfMemory}!ContainerInfo {
    const document_scope = try handle.getDocumentScope();
    var scope = Analyser.innermostScopeAtIndex(document_scope, source_index);
    while (!document_scope.getScopeTag(scope).isContainer()) {
        scope = document_scope.getScopeParent(scope).unwrap() orelse return .{};
    }
    if (scope == .root) return .{};
    if (last_scope.unwrap() == scope) return last_info.*;

    const tree = &handle.tree;
    const container_node = document_scope.getScopeAstNode(scope) orelse return .{};
    const container_loc = offsets.nodeToLoc(tree, container_node);
    var ancestor = document_scope.getScopeParent(scope);
    const name = name: while (ancestor.unwrap()) |ancestor_scope| : (ancestor = document_scope.getScopeParent(ancestor_scope)) {
        for (document_scope.getScopeDeclarationsConst(ancestor_scope)) |declaration_index| {
            const declaration = document_scope.declarations.get(@intFromEnum(declaration_index));
            const declaration_node = switch (declaration) {
                .ast_node => |node| node,
                else => continue,
            };
            if (!declarationContainsLoc(tree, declaration_node, container_loc)) continue;
            const name_token = declaration.nameToken(tree);
            break :name @import("document_symbol.zig").tokenNameMaybeQuotes(tree, name_token);
        }
    } else null;

    last_scope.* = scope.toOptional();
    last_info.* = .{
        .name = name,
        .field_kind = if (tree.tokenTag(tree.nodeMainToken(container_node)) == .keyword_enum) .EnumMember else .Field,
    };
    return last_info.*;
}

fn declarationContainsLoc(tree: *const Ast, node: Ast.Node.Index, inner: offsets.Loc) bool {
    switch (tree.nodeTag(node)) {
        .global_var_decl,
        .local_var_decl,
        .simple_var_decl,
        .aligned_var_decl,
        .container_field,
        .container_field_init,
        .container_field_align,
        .fn_proto,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto_simple,
        .fn_decl,
        => {},
        else => return false,
    }
    const outer = offsets.nodeToLoc(tree, node);
    return outer.start <= inner.start and inner.end <= outer.end;
}

fn containerFunctionSymbolKind(
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    name_token: std.zig.Ast.TokenIndex,
) Analyser.Error!types.SymbolKind {
    const source_index = handle.tree.tokenStart(name_token);
    const container_type = try analyser.innermostContainer(handle, source_index);
    const container = switch (container_type.data) {
        .container => |container| container,
        else => return .Function,
    };
    if (container.scope_handle.scope == .root) return .Function;

    const name = try analyser.identifierTokenName(&handle.tree, name_token) orelse return .Function;
    const declaration = try analyser.lookupSymbolContainer(container_type, name, .other) orelse return .Function;
    if (declaration.nameToken() != name_token) return .Function;

    const func_type = try declaration.resolveType(analyser) orelse return .Function;
    if (!func_type.isFunc()) return .Function;
    return if (analyser.firstParamIs(func_type, container_type)) .Method else .Function;
}
