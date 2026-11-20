//! Implementation of:
//! - [`textDocument/declaration`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_declaration)
//! - [`textDocument/definition`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_definition)
//! - [`textDocument/typeDefinition`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_typeDefinition)
//! - [`textDocument/implementation`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_implementation) (same behaviour as `textDocument/definition`)

const std = @import("std");
const log = std.log.scoped(.goto);

const Server = @import("../Server.zig");
const lsp = @import("lsp");
const types = lsp.types;
const offsets = @import("../offsets.zig");
const Uri = @import("../Uri.zig");
const tracy = @import("tracy");

const Analyser = @import("../analysis.zig");
const member_names = @import("../analyser/member_names.zig");
const DocumentStore = @import("../DocumentStore.zig");

fn definitionLinkEql(lhs: types.Definition.Link, rhs: types.Definition.Link) bool {
    return std.mem.eql(u8, lhs.targetUri, rhs.targetUri) and
        std.meta.eql(lhs.targetRange, rhs.targetRange) and
        std.meta.eql(lhs.targetSelectionRange, rhs.targetSelectionRange);
}

fn appendUniqueDefinitionLink(
    arena: std.mem.Allocator,
    links: *std.ArrayList(types.Definition.Link),
    link: types.Definition.Link,
) error{OutOfMemory}!void {
    for (links.items) |existing| {
        if (definitionLinkEql(existing, link)) return;
    }
    try links.append(arena, link);
}

pub const GotoKind = enum {
    declaration,
    definition,
    type_definition,
};

fn gotoDefinitionSymbol(
    analyser: *Analyser,
    name_range: types.Range,
    decl_handle: Analyser.DeclWithHandle,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const token_handle = switch (kind) {
        .declaration => try decl_handle.definitionToken(analyser, false),
        .definition => try decl_handle.definitionToken(analyser, true),
        .type_definition => blk: {
            if (try decl_handle.resolveType(analyser)) |ty| {
                var resolved_ty = ty;
                while (true) {
                    resolved_ty =
                        try analyser.resolveUnwrapErrorUnionType(resolved_ty, .payload) orelse
                        try analyser.resolveDerefType(resolved_ty) orelse
                        try analyser.resolveOptionalUnwrap(resolved_ty) orelse break;
                }
                if (resolved_ty.typeDefinitionToken()) |token_handle| break :blk token_handle;
            }
            const type_declaration = try decl_handle.typeDeclarationNode() orelse
                try captureSourceTypeDeclarationNode(analyser, decl_handle) orelse return null;

            const target_range = offsets.nodeToRange(&type_declaration.handle.tree, type_declaration.node, offset_encoding);
            return .{
                .originSelectionRange = name_range,
                .targetUri = type_declaration.handle.uri.raw,
                .targetRange = target_range,
                .targetSelectionRange = target_range,
            };
        },
    };
    const target_range = offsets.tokenToRange(&token_handle.handle.tree, token_handle.token, offset_encoding);

    return .{
        .originSelectionRange = name_range,
        .targetUri = token_handle.handle.uri.raw,
        .targetRange = target_range,
        .targetSelectionRange = target_range,
    };
}

fn captureSourceTypeDeclarationNode(
    analyser: *Analyser,
    decl_handle: Analyser.DeclWithHandle,
) Analyser.Error!?Analyser.NodeWithHandle {
    const condition = switch (decl_handle.decl) {
        .optional_payload => |payload| payload.condition,
        .error_union_payload => |payload| payload.condition,
        else => return null,
    };
    const tree = &decl_handle.handle.tree;
    var source_decl = switch (tree.nodeTag(condition)) {
        .field_access => blk: {
            const lhs_node, const field_token = tree.nodeData(condition).node_and_token;
            const lhs = try analyser.resolveTypeOfNode(.{
                .node_handle = .of(lhs_node, decl_handle.handle),
                .container_type = decl_handle.container_type,
            }) orelse return null;
            const field_name = try analyser.identifierTokenName(tree, field_token) orelse return null;
            break :blk try lhs.lookupSymbol(analyser, field_name) orelse return null;
        },
        else => try analyser.resolveDeclarationOfNode(.{
            .node_handle = .of(condition, decl_handle.handle),
            .container_type = decl_handle.container_type,
        }) orelse return null,
    };
    source_decl = try analyser.resolveVarDeclAlias(source_decl) orelse source_decl;
    return try source_decl.typeDeclarationNode();
}

fn gotoDefinitionLabel(
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    pos_index: usize,
    loc: offsets.Loc,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_loc = offsets.identifierLocFromIndex(&handle.tree, pos_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    const decl = (try Analyser.lookupLabel(handle, name, pos_index)) orelse return null;
    return try gotoDefinitionSymbol(analyser, offsets.locToRange(handle.tree.source, loc, offset_encoding), decl, kind, offset_encoding);
}

fn gotoDefinitionGlobal(
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    pos_index: usize,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_token, const name_loc = offsets.identifierTokenAndLocFromIndex(&handle.tree, pos_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    const is_escaped_identifier = handle.tree.source[handle.tree.tokenStart(name_token)] == '@';

    if (!is_escaped_identifier) {
        if (std.mem.eql(u8, name, "_")) return null;
        if (std.zig.isPrimitive(name)) return null;
    }

    const decl = (try analyser.lookupSymbolGlobal(handle, name, pos_index)) orelse return null;
    return try gotoDefinitionSymbol(analyser, offsets.tokenToRange(&handle.tree, name_token, offset_encoding), decl, kind, offset_encoding);
}

fn gotoDefinitionStructInit(
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    source_index: usize,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (kind == .declaration) return null;

    const token = offsets.sourceIndexToTokenIndex(&handle.tree, source_index).pickPreferred(&.{.period}, &handle.tree) orelse return null;
    if (token + 1 >= handle.tree.tokens.len) return null;
    if (handle.tree.tokenTag(token + 1) != .l_brace) return null;

    const resolved_type = try analyser.resolveStructInitType(handle, source_index) orelse return null;
    const token_handle = resolved_type.typeDefinitionToken() orelse return null;
    const target_range = offsets.tokenToRange(&token_handle.handle.tree, token_handle.token, offset_encoding);
    return .{
        .originSelectionRange = offsets.tokenToRange(&handle.tree, token, offset_encoding),
        .targetUri = token_handle.handle.uri.raw,
        .targetRange = target_range,
        .targetSelectionRange = target_range,
    };
}

fn gotoDefinitionEnumLiteral(
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    source_index: usize,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_token, const name_loc = offsets.identifierTokenAndLocFromIndex(&handle.tree, source_index) orelse {
        return gotoDefinitionStructInit(analyser, handle, source_index, kind, offset_encoding);
    };
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    if (try analyser.getSymbolEnumLiteral(handle, source_index, name)) |decl| {
        return try gotoDefinitionSymbol(analyser, offsets.tokenToRange(&handle.tree, name_token, offset_encoding), decl, kind, offset_encoding);
    }
    const container_type = try analyser.resolveStructInitType(handle, source_index) orelse return null;
    if (kind != .type_definition) {
        if (try Analyser.field_sources.source(analyser, container_type, name)) |target| {
            const target_range = offsets.tokenToRange(&target.handle.tree, target.token, offset_encoding);
            return .{
                .originSelectionRange = offsets.tokenToRange(&handle.tree, name_token, offset_encoding),
                .targetUri = target.handle.uri.raw,
                .targetRange = target_range,
                .targetSelectionRange = target_range,
            };
        }
    }
    if (kind == .declaration) return null;

    // A computed field name may have no source token. Its concrete type is
    // still useful for navigation when provenance is unavailable.
    var property_type = try analyser.resolvePropertyType(container_type, name) orelse return null;
    while (true) {
        property_type =
            try analyser.resolveUnwrapErrorUnionType(property_type, .payload) orelse
            try analyser.resolveDerefType(property_type) orelse
            try analyser.resolveOptionalUnwrap(property_type) orelse break;
    }
    const target = property_type.typeDefinitionToken() orelse return null;
    const target_range = offsets.tokenToRange(&target.handle.tree, target.token, offset_encoding);
    return .{
        .originSelectionRange = offsets.tokenToRange(&handle.tree, name_token, offset_encoding),
        .targetUri = target.handle.uri.raw,
        .targetRange = target_range,
        .targetSelectionRange = target_range,
    };
}

fn gotoDefinitionError(
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    source_index: usize,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?types.Definition.Link {
    const name_token, const name_loc = offsets.identifierTokenAndLocFromIndex(&handle.tree, source_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    var declarations: std.ArrayList(Analyser.DeclWithHandle) = .empty;
    try analyser.collectErrorTokenDeclarations(handle, name, &declarations);
    if (declarations.items.len == 0) return null;
    const declaration = declarations.items[0];
    return gotoDefinitionSymbol(
        analyser,
        offsets.tokenToRange(&handle.tree, name_token, offset_encoding),
        declaration,
        kind,
        offset_encoding,
    );
}

fn isErrorAccessToken(handle: *DocumentStore.Handle, source_index: usize) bool {
    const name_token = offsets.sourceIndexToTokenIndex(&handle.tree, source_index).pickPreferred(&.{.identifier}, &handle.tree) orelse return false;
    return name_token >= 2 and
        handle.tree.tokenTag(name_token - 1) == .period and
        handle.tree.tokenTag(name_token - 2) == .keyword_error;
}

fn gotoDefinitionBuiltin(
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    loc: offsets.Loc,
    offset_encoding: offsets.Encoding,
) error{OutOfMemory}!?types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const tree = &handle.tree;
    const name_loc = offsets.tokenIndexToLoc(tree.source, loc.start);
    const name = offsets.locToSlice(tree.source, name_loc);
    if (std.mem.eql(u8, name, "@cImport")) {
        if (!DocumentStore.supports_build_system) return null;

        const index = for (handle.cimports.items(.node), 0..) |cimport_node, index| {
            const main_token = tree.nodeMainToken(cimport_node);
            if (loc.start == tree.tokenStart(main_token)) break index;
        } else return null;
        const hash = handle.cimports.items(.hash)[index];

        const result = analyser.store.cimports.get(hash) orelse return null;
        const target_range: types.Range = .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 0, .character = 0 },
        };
        switch (result) {
            .failure => return null,
            .success => |uri| return .{
                .originSelectionRange = offsets.locToRange(tree.source, name_loc, offset_encoding),
                .targetUri = uri.raw,
                .targetRange = target_range,
                .targetSelectionRange = target_range,
            },
        }
    } else if (std.mem.eql(u8, name, "@This")) {
        const ty = try analyser.innermostContainer(handle, name_loc.start);
        const definition = ty.typeDefinitionToken() orelse return null;
        const token_loc = offsets.tokenToLoc(tree, definition.token);
        const target_range = offsets.locToRange(tree.source, token_loc, offset_encoding);
        return .{
            .originSelectionRange = offsets.locToRange(tree.source, name_loc, offset_encoding),
            .targetUri = handle.uri.raw,
            .targetRange = target_range,
            .targetSelectionRange = target_range,
        };
    }

    return null;
}

fn gotoDefinitionFieldAccess(
    analyser: *Analyser,
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    source_index: usize,
    loc: offsets.Loc,
    kind: GotoKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?[]const types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const name_token, const name_loc = offsets.identifierTokenAndLocFromIndex(&handle.tree, source_index) orelse return null;
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    const held_loc = offsets.locMerge(loc, name_loc);
    var accesses: std.ArrayList(Analyser.DeclWithHandle) = .empty;
    var property_types: std.ArrayList(Analyser.Type) = .empty;
    try analyser.getSymbolFieldAccessesArrayList(
        arena,
        handle,
        source_index,
        held_loc,
        name,
        &accesses,
        &property_types,
    );
    var locs: std.ArrayList(types.Definition.Link) = .empty;

    for (accesses.items) |access| {
        if (try gotoDefinitionSymbol(analyser, offsets.tokenToRange(&handle.tree, name_token, offset_encoding), access, kind, offset_encoding)) |link|
            try appendUniqueDefinitionLink(arena, &locs, link);
    }

    if (locs.items.len == 0 and kind != .type_definition) {
        if (try analyser.getFieldAccessType(handle, source_index, held_loc)) |ty| {
            const container = try analyser.resolveDerefType(ty) orelse ty;
            for (try container.getAllTypesWithHandles(analyser)) |possible| {
                const target = try Analyser.field_sources.source(analyser, possible, name) orelse continue;
                const target_range = offsets.tokenToRange(&target.handle.tree, target.token, offset_encoding);
                try appendUniqueDefinitionLink(arena, &locs, .{
                    .originSelectionRange = offsets.tokenToRange(&handle.tree, name_token, offset_encoding),
                    .targetUri = target.handle.uri.raw,
                    .targetRange = target_range,
                    .targetSelectionRange = target_range,
                });
            }
        }
    }

    // Runtime-created aggregate types (for example `@Struct`) have fields in
    // the InternPool but no source declaration node. In that case, use the
    // generated field's concrete type declaration as the most useful target.
    if (locs.items.len == 0 and kind != .declaration) {
        for (property_types.items) |property_type| {
            var resolved_type = property_type;
            while (true) {
                resolved_type =
                    try analyser.resolveUnwrapErrorUnionType(resolved_type, .payload) orelse
                    try analyser.resolveDerefType(resolved_type) orelse
                    try analyser.resolveOptionalUnwrap(resolved_type) orelse break;
            }
            const target = resolved_type.typeDefinitionToken() orelse continue;
            const target_range = offsets.tokenToRange(&target.handle.tree, target.token, offset_encoding);
            try appendUniqueDefinitionLink(arena, &locs, .{
                .originSelectionRange = offsets.tokenToRange(&handle.tree, name_token, offset_encoding),
                .targetUri = target.handle.uri.raw,
                .targetRange = target_range,
                .targetSelectionRange = target_range,
            });
        }
    }

    if (locs.items.len == 0) {
        var declarations: std.ArrayList(Analyser.DeclWithHandle) = .empty;
        try analyser.collectHasDeclGuardedDeclarations(handle, source_index, loc, name, &declarations);
        for (declarations.items) |declaration| {
            if (try gotoDefinitionSymbol(analyser, offsets.tokenToRange(&handle.tree, name_token, offset_encoding), declaration, kind, offset_encoding)) |link|
                try appendUniqueDefinitionLink(arena, &locs, link);
        }
    }

    if (locs.items.len == 0)
        return null;

    return try locs.toOwnedSlice(arena);
}

test "deduplicate identical definition links" {
    var links: std.ArrayList(types.Definition.Link) = .empty;
    defer links.deinit(std.testing.allocator);
    const link: types.Definition.Link = .{
        .originSelectionRange = .{ .start = .{ .line = 3, .character = 2 }, .end = .{ .line = 3, .character = 6 } },
        .targetUri = "file:///impl.zig",
        .targetRange = .{ .start = .{ .line = 10, .character = 4 }, .end = .{ .line = 12, .character = 5 } },
        .targetSelectionRange = .{ .start = .{ .line = 10, .character = 7 }, .end = .{ .line = 10, .character = 11 } },
    };
    try appendUniqueDefinitionLink(std.testing.allocator, &links, link);
    try appendUniqueDefinitionLink(std.testing.allocator, &links, link);
    try std.testing.expectEqual(@as(usize, 1), links.items.len);
}

fn gotoDefinitionString(
    document_store: *DocumentStore,
    arena: std.mem.Allocator,
    pos_context: Analyser.PositionContext,
    handle: *DocumentStore.Handle,
    offset_encoding: offsets.Encoding,
) Analyser.Error!?[]const types.Definition.Link {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const io = document_store.io;

    const loc = pos_context.stringLiteralContentLoc(handle.tree.source);
    if (loc.start == loc.end) return null;
    const import_str = offsets.locToSlice(handle.tree.source, loc);

    const result: DocumentStore.UriFromImportStringResult = switch (pos_context) {
        .import_string_literal,
        .embedfile_string_literal,
        => try document_store.uriFromImportStr(arena, handle, import_str),
        .cinclude_string_literal => blk: {
            if (!DocumentStore.supports_build_system) return null;

            if (std.Io.Dir.path.isAbsolute(import_str)) {
                break :blk .{ .one = try .fromPath(arena, import_str) };
            }

            var include_dirs: std.ArrayList([]const u8) = .empty;
            _ = try document_store.collectIncludeDirs(arena, handle, &include_dirs);
            for (include_dirs.items) |dir| {
                const path = try std.Io.Dir.path.join(arena, &.{ dir, import_str });
                std.Io.Dir.accessAbsolute(io, path, .{}) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => {},
                };
                break :blk .{ .one = try .fromPath(arena, path) };
            }
            return null;
        },
        else => unreachable,
    };

    const target_range: types.Range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 0, .character = 0 },
    };
    switch (result) {
        .none => return null,
        .one => |uri| return try arena.dupe(types.Definition.Link, &.{.{
            .originSelectionRange = offsets.locToRange(handle.tree.source, loc, offset_encoding),
            .targetUri = uri.raw,
            .targetRange = target_range,
            .targetSelectionRange = target_range,
        }}),
        .many => |uris| {
            const links = try arena.alloc(types.Definition.Link, uris.len);
            for (links, uris) |*link, uri| {
                link.* = .{
                    .originSelectionRange = offsets.locToRange(handle.tree.source, loc, offset_encoding),
                    .targetUri = uri.raw,
                    .targetRange = target_range,
                    .targetSelectionRange = target_range,
                };
            }
            return links;
        },
    }
}

pub fn gotoHandler(
    server: *Server,
    arena: std.mem.Allocator,
    kind: GotoKind,
    request: types.Definition.Params,
) Server.Error!?types.Definition.Result {
    const document_uri = Uri.parse(arena, request.textDocument.uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    const handle = server.document_store.getHandle(document_uri) orelse return null;
    if (handle.tree.mode == .zon) return null;

    var analyser = server.initAnalyser(arena, handle);
    defer analyser.deinit();

    const source_index = offsets.positionToIndexIndexed(try handle.getLineStarts(), handle.tree.source, request.position, server.offset_encoding);
    const pos_context = try Analyser.getPositionContext(arena, &handle.tree, source_index, true);

    const response: types.Definition.Link = blk: switch (pos_context) {
        .builtin => |loc| try gotoDefinitionBuiltin(&analyser, handle, loc, server.offset_encoding),
        .var_access => if (isErrorAccessToken(handle, source_index))
            try gotoDefinitionError(&analyser, handle, source_index, kind, server.offset_encoding)
        else
            try gotoDefinitionGlobal(&analyser, handle, source_index, kind, server.offset_encoding),
        .test_doctest_name => try gotoDefinitionGlobal(&analyser, handle, source_index, kind, server.offset_encoding),
        .label_access, .label_decl => |loc| try gotoDefinitionLabel(&analyser, handle, source_index, loc, kind, server.offset_encoding),
        .enum_literal => try gotoDefinitionEnumLiteral(&analyser, handle, source_index, kind, server.offset_encoding),
        .error_access => try gotoDefinitionError(&analyser, handle, source_index, kind, server.offset_encoding),

        .field_access => |loc| {
            const links = try gotoDefinitionFieldAccess(&analyser, arena, handle, source_index, loc, kind, server.offset_encoding) orelse return null;
            if (server.client_capabilities.supports_textDocument_definition_linkSupport) {
                return .{ .definition_links = links };
            }
            switch (links.len) {
                0 => unreachable,
                1 => break :blk links[0],
                else => return null,
            }
        },
        .import_string_literal,
        .cinclude_string_literal,
        .embedfile_string_literal,
        => {
            const links = try gotoDefinitionString(&server.document_store, arena, pos_context, handle, server.offset_encoding) orelse return null;
            if (server.client_capabilities.supports_textDocument_definition_linkSupport) {
                return .{ .definition_links = links };
            }
            switch (links.len) {
                0 => unreachable,
                1 => break :blk links[0],
                else => return null,
            }
        },

        .string_literal => {
            const info = try member_names.context(&analyser, handle, source_index) orelse return null;
            const raw = handle.tree.source[info.content.start - 1 .. info.content.end + 1];
            const name = std.zig.string_literal.parseAlloc(arena, raw) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            var links: std.ArrayList(types.Definition.Link) = .empty;
            const origin = offsets.locToRange(handle.tree.source, info.content, server.offset_encoding);
            for (try member_names.collect(&analyser, handle, info)) |member| {
                if (!std.mem.eql(u8, name, member.name)) continue;
                if (kind == .type_definition) {
                    if (member.declaration) |declaration| {
                        if (try gotoDefinitionSymbol(&analyser, origin, declaration, kind, server.offset_encoding)) |link|
                            try appendUniqueDefinitionLink(arena, &links, link);
                    }
                } else {
                    const target = member.source orelse continue;
                    const range = offsets.tokenToRange(&target.handle.tree, target.token, server.offset_encoding);
                    try appendUniqueDefinitionLink(arena, &links, .{
                        .originSelectionRange = origin,
                        .targetUri = target.handle.uri.raw,
                        .targetRange = range,
                        .targetSelectionRange = range,
                    });
                }
            }
            if (links.items.len == 0) return null;
            if (server.client_capabilities.supports_textDocument_definition_linkSupport)
                return .{ .definition_links = links.items };
            if (links.items.len != 1) return null;
            break :blk links.items[0];
        },
        .number_literal,
        .char_literal,
        .parens_expr,
        .keyword,
        .comment,
        .other,
        .empty,
        => return null,
    } orelse return null;

    if (server.client_capabilities.supports_textDocument_definition_linkSupport) {
        return .{
            .definition_links = try arena.dupe(types.Definition.Link, &.{response}),
        };
    }

    return .{ .definition = .{ .location = .{
        .uri = response.targetUri,
        .range = response.targetSelectionRange,
    } } };
}
