//! Implementation of [`textDocument/completion`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_completion)

const std = @import("std");
const Ast = std.zig.Ast;
const log = std.log.scoped(.completions);

const Server = @import("../Server.zig");
const DocumentStore = @import("../DocumentStore.zig");
const types = @import("lsp").types;
const Analyser = @import("../analysis.zig");
const ast = @import("../ast.zig");
const offsets = @import("../offsets.zig");
const tracy = @import("tracy");
const Uri = @import("../Uri.zig");
const DocumentScope = @import("../DocumentScope.zig");
const analyser_completions = @import("../analyser/completions.zig");
const partial_calls = @import("completion_partial_call.zig");
const recovery = @import("completion_recovery.zig");
const member_names = @import("../analyser/member_names.zig");

const InternPool = @import("../analyser/InternPool.zig");
const version_data = @import("version_data");
const snippets = @import("../snippets.zig");

const Builder = struct {
    server: *Server,
    analyser: *Analyser,
    arena: std.mem.Allocator,
    orig_handle: *DocumentStore.Handle,
    source_index: usize,
    completions: Completions,
    cached_prepare_function_completion_result: ?PrepareFunctionCompletionResult = null,
    /// Insert and replace ranges shared by every completion item.
    cached_completion_ranges: ?CompletionRanges = null,
    /// Number of leading items that are fully prepared for the response (edit,
    /// filter text, detail, sort text).
    prepared_completion_end: ?usize = null,
    use_snippets: bool,
    recovering_identifier: bool = false,
    /// Last handle whose document name was checked for a cimport, so wide
    /// completion lists do not re-parse the same URI path per declaration.
    last_cimport_handle: ?*DocumentStore.Handle = null,
    last_is_cimport: bool = false,

    const CompletionRanges = struct {
        insert: types.Range,
        replace: types.Range,
    };

    /// Computes the edit ranges on first use so wide field lists can finish
    /// their items in place.
    fn completionRanges(builder: *Builder) CompletionRanges {
        if (builder.cached_completion_ranges) |ranges| return ranges;
        const handle = builder.orig_handle;
        const source = handle.tree.source;
        const source_index = builder.source_index;
        const identifier_loc = prepareCompletionLoc(&handle.tree, source_index);
        const start_position = if (handle.getLineStarts()) |line_starts|
            offsets.indexToPositionIndexed(line_starts, source, identifier_loc.start, builder.server.offset_encoding)
        else |_|
            offsets.indexToPosition(source, identifier_loc.start, builder.server.offset_encoding);
        const ranges: CompletionRanges = .{
            .insert = .{
                .start = start_position,
                .end = offsets.advancePosition(source, start_position, identifier_loc.start, source_index, builder.server.offset_encoding),
            },
            .replace = .{
                .start = start_position,
                .end = offsets.advancePosition(source, start_position, identifier_loc.start, identifier_loc.end, builder.server.offset_encoding),
            },
        };
        builder.cached_completion_ranges = ranges;
        return ranges;
    }
};

pub const Completions = struct {
    /// Items in insertion order. Wide completions allocate thousands of
    /// entries, so the buffer grows without the allocator's poison pass.
    items_list: std.ArrayListUnmanaged(types.completion.Item) = .empty,
    /// Label to item index, preserving the first item per label.
    label_index: @import("../analyser/open_string_map.zig").OpenStringMap = .empty,
    /// False while items appended with `appendUniqueAssumeCapacity` have not
    /// been added to `label_index`. Queries rebuild it first.
    labels_indexed: bool = true,

    pub const empty: Completions = .{};

    pub fn items(completions: Completions) []types.completion.Item {
        return completions.items_list.items;
    }

    pub fn count(completions: Completions) usize {
        return completions.items_list.items.len;
    }

    pub fn contains(completions: *Completions, allocator: std.mem.Allocator, label: []const u8) bool {
        completions.ensureLabelIndex(allocator) catch return false;
        return completions.label_index.contains(label);
    }

    pub fn getPtr(completions: *Completions, allocator: std.mem.Allocator, label: []const u8) ?*types.completion.Item {
        completions.ensureLabelIndex(allocator) catch return null;
        const index = completions.label_index.get(label) orelse return null;
        return &completions.items_list.items[@intCast(index)];
    }

    /// Bring `label_index` up to date with items appended as unique labels.
    fn ensureLabelIndex(completions: *Completions, allocator: std.mem.Allocator) !void {
        if (completions.labels_indexed) return;
        const entries = completions.items_list.items;
        completions.label_index = .empty;
        try completions.label_index.ensureTotalCapacity(allocator, @intCast(entries.len));
        var written: usize = 0;
        for (entries) |item| {
            const gop = completions.label_index.getOrPutAssumeCapacity(item.label);
            if (!gop.found_existing) {
                gop.value.* = @intCast(written);
                completions.items_list.items[written] = item;
                written += 1;
            } else {
                mergeItem(&completions.items_list.items[gop.value.*], item);
            }
        }
        completions.items_list.items.len = written;
        completions.labels_indexed = true;
    }

    fn ensureItemCapacity(
        list: *std.ArrayListUnmanaged(types.completion.Item),
        allocator: std.mem.Allocator,
        additional_count: usize,
    ) !void {
        const needed = list.items.len + additional_count;
        if (list.capacity < needed) {
            // Every slot is written before it is read, so skip the poison pass
            // on both the new buffer and the discarded one.
            const new_capacity = @max(needed, list.capacity + list.capacity / 2 + 8);
            const new_items = try Analyser.allocUninitialized(types.completion.Item, allocator, new_capacity);
            @memcpy(new_items[0..list.items.len], list.items);
            if (list.capacity != 0) {
                const old_bytes: []u8 = @ptrCast(list.allocatedSlice());
                allocator.rawFree(old_bytes, .fromByteUnits(@alignOf(types.completion.Item)), @returnAddress());
            }
            list.* = .{ .items = new_items[0..list.items.len], .capacity = new_capacity };
        }
    }

    pub fn ensureUnusedCapacity(
        completions: *Completions,
        allocator: std.mem.Allocator,
        additional_count: usize,
    ) !void {
        try ensureItemCapacity(&completions.items_list, allocator, additional_count);
        if (!completions.labels_indexed) try completions.ensureLabelIndex(allocator);
        try completions.label_index.ensureUnusedCapacity(allocator, @intCast(additional_count));
    }

    /// Reserve item slots for labels that are unique within the list. The
    /// label index stays untouched, so a wide unique list never allocates it;
    /// queries rebuild the index on demand. The reserved slots are zeroed so
    /// field items can fill only their three used fields.
    pub fn ensureUnusedCapacityUnique(
        completions: *Completions,
        allocator: std.mem.Allocator,
        additional_count: usize,
    ) !void {
        try ensureItemCapacity(&completions.items_list, allocator, additional_count);
        const list = &completions.items_list;
        const start = list.items.len;
        @memset(std.mem.sliceAsBytes(list.allocatedSlice()[start..][0..additional_count]), 0);
    }

    pub fn append(
        completions: *Completions,
        allocator: std.mem.Allocator,
        item: types.completion.Item,
    ) !void {
        try completions.ensureUnusedCapacity(allocator, 1);
        completions.appendAssumeCapacity(item);
    }

    pub fn appendSlice(
        completions: *Completions,
        allocator: std.mem.Allocator,
        slice: []const types.completion.Item,
    ) !void {
        try completions.ensureUnusedCapacity(allocator, slice.len);
        for (slice) |item|
            completions.appendAssumeCapacity(item);
    }

    /// Append an item whose label is unique within the list so far. The label
    /// index is not updated; queries rebuild it on demand.
    pub fn appendUniqueAssumeCapacity(
        completions: *Completions,
        item: types.completion.Item,
    ) void {
        completions.items_list.appendAssumeCapacity(item);
        completions.labels_indexed = false;
    }

    /// Reserve a slot for an item whose label is unique within the list so
    /// far, so wide lists can fill the slot without copying a temporary item.
    pub fn addOneUniqueAssumeCapacity(completions: *Completions) *types.completion.Item {
        completions.labels_indexed = false;
        return completions.items_list.addOneAssumeCapacity();
    }

    pub fn appendAssumeCapacity(
        completions: *Completions,
        item: types.completion.Item,
    ) void {
        std.debug.assert(completions.labels_indexed);
        const gop = completions.label_index.getOrPutAssumeCapacity(item.label);

        if (!gop.found_existing) {
            completions.items_list.appendAssumeCapacity(item);
            gop.value.* = @intCast(completions.items_list.items.len - 1);
            return;
        }

        mergeItem(&completions.items_list.items[@intCast(gop.value.*)], item);
    }

    fn mergeItem(ptr: *types.completion.Item, item: types.completion.Item) void {
        const keep_detail = eqlSlices(u8, ptr.detail, item.detail);
        const keep_label_details =
            if (item.labelDetails) |item_details|
                if (ptr.labelDetails) |ptr_details|
                    eqlSlices(u8, ptr_details.detail, item_details.detail) and
                        eqlSlices(u8, ptr_details.description, item_details.description)
                else
                    false
            else
                false;
        const keep_text_edit = eqlCompletionTextEdits(ptr.textEdit, item.textEdit);

        ptr.deprecated = ptr.deprecated orelse item.deprecated;
        ptr.tags = ptr.tags orelse item.tags;
        if (!keep_detail) ptr.detail = null;
        if (!keep_label_details) ptr.labelDetails = null;
        if (!keep_text_edit) {
            ptr.insertText = null;
            ptr.insertTextFormat = .PlainText;
            ptr.textEdit = null;
        }
    }

    fn eqlSlices(comptime T: type, a: ?[]const T, b: ?[]const T) bool {
        return (a == null and b == null) or
            (a != null and b != null and std.mem.eql(T, a.?, b.?));
    }

    fn eqlCompletionTextEdits(a: ?types.completion.Item.TextEdit, b: ?types.completion.Item.TextEdit) bool {
        if (a == null or b == null) return a == null and b == null;
        return switch (a.?) {
            .text_edit => |a_edit| switch (b.?) {
                .text_edit => |b_edit| std.meta.eql(a_edit.range, b_edit.range) and
                    std.mem.eql(u8, a_edit.newText, b_edit.newText),
                .insert_replace_edit => false,
            },
            .insert_replace_edit => |a_edit| switch (b.?) {
                .text_edit => false,
                .insert_replace_edit => |b_edit| std.meta.eql(a_edit.insert, b_edit.insert) and
                    std.meta.eql(a_edit.replace, b_edit.replace) and
                    std.mem.eql(u8, a_edit.newText, b_edit.newText),
            },
        };
    }
};

fn typeToCompletion(builder: *Builder, ty: Analyser.Type) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    try builder.completions.ensureUnusedCapacity(builder.arena, 2);

    switch (ty.data) {
        .pointer => |info| switch (info.size) {
            .one, .c => {
                if (ty.is_type_val) return;

                builder.completions.appendAssumeCapacity(.{
                    .label = "*",
                    .kind = .Operator,
                    .detail = try info.elem_ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = false }),
                });

                if (info.size == .c) {
                    builder.completions.appendAssumeCapacity(.{
                        .label = "?",
                        .kind = .Operator,
                        .detail = try ty.stringifyTypeOf(builder.analyser, .{ .truncate_container_decls = false }),
                    });
                    return;
                }

                if (try builder.analyser.resolveDerefType(ty)) |child_ty| {
                    try typeToCompletion(builder, child_ty);
                }
            },
            .slice => {
                if (ty.is_type_val) return;

                builder.completions.appendAssumeCapacity(.{
                    .label = "len",
                    .detail = "usize",
                    .kind = .Field,
                });

                var many_ptr_ty = ty;
                many_ptr_ty.is_type_val = true;
                many_ptr_ty.data.pointer.size = .many;
                builder.completions.appendAssumeCapacity(.{
                    .label = "ptr",
                    .kind = .Field,
                    .detail = try many_ptr_ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = false }),
                });
            },
            .many => {},
        },
        .array => |info| {
            if (ty.is_type_val) return;
            builder.completions.appendAssumeCapacity(.{
                .label = "len",
                .detail = if (info.elem_count) |count|
                    try std.fmt.allocPrint(builder.arena, "usize = {}", .{count})
                else
                    "usize",
                .kind = .Field,
            });
        },
        .vector => |info| {
            if (ty.is_type_val) return;
            builder.completions.appendAssumeCapacity(.{
                .label = "len",
                .detail = try std.fmt.allocPrint(builder.arena, "usize = {}", .{info.len}),
                .kind = .Field,
            });
        },
        .tuple => |elem_ty_slice| {
            if (ty.is_type_val) return;
            try builder.completions.ensureUnusedCapacity(builder.arena, elem_ty_slice.types.len);
            for (elem_ty_slice.types, 0..) |elem_ty, i| {
                builder.completions.appendAssumeCapacity(.{
                    .label = try std.fmt.allocPrint(builder.arena, "@\"{}\"", .{i}),
                    .kind = .Field,
                    .detail = try elem_ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = false }),
                });
            }
        },
        .optional => |child_ty| {
            if (ty.is_type_val) return;
            builder.completions.appendAssumeCapacity(.{
                .label = "?",
                .kind = .Operator,
                .detail = try child_ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = false }),
            });
        },
        .container => {
            var decls: std.ArrayList(Analyser.DeclWithHandle) = .empty;
            try builder.analyser.collectDeclarationsOfContainer(ty, builder.orig_handle, !ty.is_type_val, &decls);

            for (decls.items) |decl_with_handle| {
                try declToCompletion(builder, decl_with_handle);
            }
        },
        .ip_index => |payload| {
            const generated = builder.analyser.generatedFields(payload.type);
            const first_item = builder.completions.count();
            // Generated containers keep a cached presentation block; passing
            // it lets dot completions finish each item in one pass.
            const presentation: ?analyser_completions.ItemPreparation = if (generated != null) blk: {
                const block = builder.analyser.store.getCachedGeneratedDetails(@intFromEnum(payload.type)) orelse break :blk null;
                const ranges = builder.completionRanges();
                break :blk .{
                    .block = block,
                    .insert = ranges.insert,
                    .replace = ranges.replace,
                    .supports_insert_replace = builder.server.client_capabilities.supports_completion_insert_replace_support,
                    .max_detail_length = builder.server.client_capabilities.max_detail_length,
                };
            } else null;
            const result = try analyser_completions.dotCompletions(
                builder.arena,
                &builder.completions,
                builder.analyser.ip,
                payload.index orelse try builder.analyser.ip.getUnknown(payload.type),
                generated != null,
                first_item == 0,
                presentation,
            );
            if (generated) |fields| {
                if (!result.presentation_applied) {
                    // A plain struct appends exactly one item per field, in
                    // field order, so the label index lookup can be skipped.
                    const zipped = result.appended_fields_in_order and builder.completions.count() - first_item == fields.len;
                    try generatedFieldDetails(builder, payload.type, fields, zipped, first_item);
                }
            }
            // Everything appended so far is finished; the response loop can
            // skip it as long as nothing else is added afterwards.
            if (result.presentation_applied and result.prepared_start.? == 0) {
                builder.prepared_completion_end = builder.completions.count();
            }
        },
        .either => |either_entries| {
            for (either_entries) |entry| {
                const entry_ty: Analyser.Type = .{ .data = entry.type_data, .is_type_val = ty.is_type_val };
                try typeToCompletion(builder, entry_ty);
            }
        },
        .comptime_value => |value| switch (value.data) {
            .optional => |payload| if (payload) |item| try typeToCompletion(builder, item.runtimeTypeValue(builder.analyser)),
            else => try typeToCompletion(builder, try value.ty.instanceUnchecked(builder.analyser)),
        },
        .anytype_parameter => |info| {
            if (info.type_from_callsite_references) |t| {
                try typeToCompletion(builder, t.*);
            }
        },
        .enum_value => |value| {
            var enum_instance = value.enum_type.*;
            enum_instance.is_type_val = false;
            try typeToCompletion(builder, enum_instance);
        },
        .string_value => |value| {
            const string_instance = try value.string_type.instanceTypeVal(builder.analyser) orelse return;
            try typeToCompletion(builder, string_instance);
        },
        .type_info_value => |value| try typeToCompletion(builder, value.value_type.*),
        .function,
        .error_union,
        .union_tag,
        .compile_error,
        .type_parameter,
        => {},
    }
}

/// Whether printing this container in full would produce a huge detail.
fn wideContainer(ty: Analyser.Type, analyser: *Analyser) bool {
    const maximum_fields = 16;
    if (ty.ipIndex()) |index| {
        return switch (analyser.ip.indexToKey(index)) {
            .struct_type => |struct_index| analyser.ip.getStruct(struct_index).fields.count() > maximum_fields,
            .union_type => |union_index| analyser.ip.getUnion(union_index).fields.count() > maximum_fields,
            .enum_type => |enum_index| analyser.ip.getEnum(enum_index).fields.count() > maximum_fields,
            else => false,
        };
    }
    if (ty.data == .container) {
        const scope_handle = ty.data.container.scope_handle;
        const tree = &scope_handle.handle.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        const decl = tree.fullContainerDecl(&buffer, scope_handle.toNode()) orelse return false;
        return decl.ast.members.len > maximum_fields;
    }
    return false;
}

/// Raw source text of a declaration name token. Plain identifiers are
/// delimited by symbol characters, so they can be sliced directly instead of
/// re-running the tokenizer; escaped identifiers and builtins keep the
/// tokenizer path.
fn declarationNameSlice(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) []const u8 {
    if (tree.tokenTag(token) != .identifier) return tree.tokenSlice(token);
    const source = tree.source;
    const start = tree.tokenStart(token);
    if (start < source.len and source[start] != '@') {
        var end = start;
        while (end < source.len and offsets.isSymbolChar(source[end])) end += 1;
        return source[start..end];
    }
    return tree.tokenSlice(token);
}

fn declToCompletion(builder: *Builder, decl_handle: Analyser.DeclWithHandle) Analyser.Error!void {
    const name = declarationNameSlice(&decl_handle.handle.tree, decl_handle.nameToken());

    if (builder.last_cimport_handle != decl_handle.handle) {
        builder.last_cimport_handle = decl_handle.handle;
        builder.last_is_cimport = std.mem.eql(u8, std.Io.Dir.path.basename(decl_handle.handle.uri.raw), "cimport.zig");
    }
    if (builder.last_is_cimport) {
        if (std.mem.startsWith(u8, name, "_")) return;
        const exclusions: std.StaticStringMap(void) = .initComptime(.{
            .{ "linux", {} },
            .{ "unix", {} },
            .{ "WIN32", {} },
            .{ "WINNT", {} },
            .{ "WIN64", {} },
        });
        if (exclusions.has(name)) return;
    }

    var doc_comments_buffer: [3][]const u8 = undefined;
    var doc_comments: std.ArrayList([]const u8) = .initBuffer(&doc_comments_buffer);

    // Function signatures are formatted from the resolved prototype; anytype
    // parameters inside a `@TypeOf(...)` parameter type print as `anytype`
    // either way, so skip the callsite scan that would resolve them.
    const maybe_resolved_ty = blk: {
        const is_function_decl = decl_handle.decl == .ast_node and
            decl_handle.handle.tree.nodeTag(decl_handle.decl.ast_node) == .fn_decl;
        if (!is_function_decl) break :blk try decl_handle.resolveType(builder.analyser);
        const old_callsite = builder.analyser.collect_callsite_references;
        builder.analyser.collect_callsite_references = false;
        defer builder.analyser.collect_callsite_references = old_callsite;
        break :blk try decl_handle.resolveType(builder.analyser);
    };

    // A resolved function type already carries this declaration's doc
    // comments, so reuse them instead of scanning the tokens again.
    var resolved_function_docs: ?[]const u8 = null;
    if (maybe_resolved_ty) |resolve_ty| {
        if (resolve_ty.data == .function) resolved_function_docs = resolve_ty.data.function.doc_comments;
    }
    if (resolved_function_docs) |docs| {
        doc_comments.appendAssumeCapacity(docs);
    } else if (try decl_handle.docComments(builder.arena)) |docs| {
        doc_comments.appendAssumeCapacity(docs);
    }
    if (try builder.analyser.resolveVarDeclAlias(decl_handle)) |definition_decl| {
        if (try definition_decl.docComments(builder.arena)) |definition_docs| {
            if (!containsString(doc_comments.items, definition_docs)) {
                doc_comments.appendAssumeCapacity(definition_docs);
            }
        }
    }

    if (maybe_resolved_ty) |resolve_ty| {
        if (try resolve_ty.docComments(builder.arena)) |docs| {
            if (!containsString(doc_comments.items, docs)) {
                doc_comments.appendAssumeCapacity(docs);
            }
        }
    }

    const documentation: ?types.Documentation = if (doc_comments.items.len > 0) .{
        .markup_content = .{
            .kind = if (builder.server.client_capabilities.completion_doc_supports_md) .markdown else .plaintext,
            // A single block is already allocated; only multiple blocks need
            // to be joined into a new string.
            .value = if (doc_comments.items.len == 1)
                doc_comments.items[0]
            else
                try std.mem.join(builder.arena, "\n\n", doc_comments.items),
        },
    } else null;

    try builder.completions.ensureUnusedCapacity(builder.arena, 1);

    const compile_error_message = blk: {
        if (!builder.server.client_capabilities.supports_completion_deprecated_old and
            !builder.server.client_capabilities.supports_completion_deprecated_tag) break :blk null;

        const resolved_ty = maybe_resolved_ty orelse break :blk null;
        if (resolved_ty.data != .compile_error) break :blk null;

        const node_with_handle = resolved_ty.data.compile_error;
        const tree = &node_with_handle.handle.tree;

        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node_with_handle.node) orelse break :blk null;
        if (params.len != 1) break :blk null;

        if (tree.nodeTag(params[0]) == .string_literal) {
            const literal = tree.tokenSlice(tree.nodeMainToken(params[0]));
            break :blk literal[1 .. literal.len - 1];
        }
        break :blk "";
    };

    switch (decl_handle.decl) {
        .ast_node,
        .function_parameter,
        .optional_payload,
        .error_union_payload,
        .error_union_error,
        .for_loop_payload,
        .assign_destructure,
        .switch_payload,
        .switch_inline_tag_payload,
        => {
            var kind: types.completion.Item.Kind = blk: {
                const parent_is_type_val = if (decl_handle.container_type) |container_ty| container_ty.is_type_val else null;
                if (decl_handle.decl == .ast_node)
                    switch (decl_handle.handle.tree.nodeTag(decl_handle.decl.ast_node)) {
                        .container_field_init,
                        .container_field_align,
                        .container_field,
                        => {
                            if (!(parent_is_type_val orelse true)) break :blk .Field;
                        },
                        else => {},
                    };
                break :blk if (decl_handle.isConst()) .Constant else .Variable;
            };

            var is_deprecated: bool = false;
            if (maybe_resolved_ty) |ty| {
                if (try builder.analyser.resolveFuncProtoOfCallable(ty)) |func_ty| blk: {
                    const can_have_implicit_self = decl_handle.decl != .ast_node or
                        !decl_handle.handle.tree.nodeTag(decl_handle.decl.ast_node).isContainerField();
                    var item = try functionTypeCompletion(builder, name, decl_handle.container_type, can_have_implicit_self, ty, func_ty) orelse break :blk;
                    item.documentation = documentation;
                    builder.completions.appendAssumeCapacity(item);
                    return;
                } else if (ty.isEnumType(builder.analyser)) {
                    if (ty.is_type_val) {
                        kind = .Enum;
                    } else {
                        kind = .EnumMember;
                    }
                } else if (ty.is_type_val and ty.isStructType(builder.analyser) or ty.isUnionType()) {
                    kind = .Struct;
                } else if (decl_handle.decl == .function_parameter and ty.isMetaType()) {
                    kind = .TypeParameter;
                } else if (ty.isEnumLiteral()) {
                    kind = .EnumMember;
                } else if (ty.data == .compile_error) {
                    is_deprecated = true;
                }
            }

            const detail = if (maybe_resolved_ty) |ty| blk: {
                // Wide containers would print every field into the detail; keep
                // the declaration form for those so the response stays small.
                const truncate_container = if (ty.is_type_val)
                    wideContainer(ty, builder.analyser)
                else
                    wideContainer(try ty.typeOf(builder.analyser), builder.analyser);
                if (ty.ipIndex()) |index| {
                    if (ty.is_type_val and !builder.analyser.ip.isUnknown(index)) {
                        break :blk try ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = truncate_container });
                    }
                }
                break :blk try ty.stringifyTypeOf(builder.analyser, .{ .truncate_container_decls = truncate_container });
            } else null;

            const label_details: ?types.completion.Item.LabelDetails = blk: {
                if (!builder.server.client_capabilities.label_details_support) break :blk null;

                break :blk .{ .description = detail };
            };

            builder.completions.appendAssumeCapacity(.{
                .label = name,
                .kind = kind,
                .documentation = if (compile_error_message) |message| .{
                    .markup_content = .{
                        .kind = if (builder.server.client_capabilities.completion_doc_supports_md) .markdown else .plaintext,
                        .value = message,
                    },
                } else documentation,
                .detail = detail,
                .labelDetails = label_details,
                .deprecated = if (compile_error_message != null and builder.server.client_capabilities.supports_completion_deprecated_old) true else null,
                .tags = if (compile_error_message != null and builder.server.client_capabilities.supports_completion_deprecated_tag) &.{.Deprecated} else null,
            });
        },
        .label => {
            builder.completions.appendAssumeCapacity(.{
                .label = name,
                .kind = .Text,
            });
        },
        .error_token => {
            builder.completions.appendAssumeCapacity(.{
                .label = name,
                .kind = .Constant,
                .documentation = documentation,
                .detail = try std.fmt.allocPrint(builder.arena, "error.{s}", .{name}),
            });
        },
    }
}

fn containsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

const FunctionCompletionDisplay = struct {
    label_details: ?types.completion.Item.LabelDetails,
    detail: []const u8,
};

fn functionCompletionDisplay(
    builder: *Builder,
    callable_ty: Analyser.Type,
    func_ty: Analyser.Type,
    skip_first_param: bool,
) error{OutOfMemory}!FunctionCompletionDisplay {
    const info = func_ty.data.function;
    const label_details: ?types.completion.Item.LabelDetails = blk: {
        if (!builder.server.client_capabilities.label_details_support) break :blk null;

        const detail = try builder.analyser.stringifyFunction(.{
            .info = info,
            .include_fn_keyword = false,
            .include_name = false,
            .skip_first_param = skip_first_param,
            .parameters = if (builder.server.config_manager.config.completion_label_details)
                .{ .show = .{
                    .include_modifiers = true,
                    .include_names = true,
                    .include_types = true,
                } }
            else
                .collapse,
            .include_return_type = false,
            .snippet_placeholders = false,
        });

        const description = try info.return_value.stringifyTypeOf(
            builder.analyser,
            .{ .truncate_container_decls = true },
        );

        break :blk .{
            .detail = detail,
            .description = description,
        };
    };

    const detail = if (try builder.analyser.resolveDerefType(callable_ty) != null)
        try callable_ty.stringifyTypeOf(builder.analyser, .{ .truncate_container_decls = false })
    else
        try builder.analyser.stringifyFunction(.{
            .info = info,
            .include_fn_keyword = true,
            .include_name = false,
            .parameters = .{ .show = .{
                .include_modifiers = true,
                .include_names = true,
                .include_types = true,
            } },
            .include_return_type = true,
            .snippet_placeholders = false,
        });

    return .{ .label_details = label_details, .detail = detail };
}

fn functionTypeCompletion(
    builder: *Builder,
    func_name: []const u8,
    parent_container_ty: ?Analyser.Type,
    can_have_implicit_self: bool,
    callable_ty: Analyser.Type,
    func_ty: Analyser.Type,
) Analyser.Error!?types.completion.Item {
    std.debug.assert(func_ty.isFunc());

    const info = func_ty.data.function;

    const config = &builder.server.config_manager.config;

    const has_self_param = if (!can_have_implicit_self)
        false
    else if (parent_container_ty) |container_ty| blk: {
        if (container_ty.is_type_val) break :blk false;
        break :blk builder.analyser.firstParamIs(func_ty, try container_ty.typeOf(builder.analyser));
    } else false;

    var insert_range, var replace_range, const new_text_format, const partial_call = try prepareFunctionCompletion(builder);
    var insert_text_format: types.InsertTextFormat = switch (new_text_format) {
        .only_name => .PlainText,
        .snippet => .Snippet,
    };

    const new_text = if (partial_call) |call| partial: {
        const parameters = info.parameters[@intFromBool(has_self_param)..];
        if (try createPartialFunctionSnippet(builder, func_name, parameters, info.has_varargs, call.arguments)) |snippet| {
            insert_range = call.range;
            replace_range = call.range;
            insert_text_format = .Snippet;
            break :partial snippet;
        }
        break :partial func_name;
    } else switch (new_text_format) {
        .only_name => func_name,
        .snippet => snippet: {
            std.debug.assert(builder.use_snippets);

            if (config.enable_argument_placeholders) {
                break :snippet try builder.analyser.stringifyFunction(.{
                    .info = info,
                    .include_fn_keyword = false,
                    .include_name = true,
                    .override_name = func_name,
                    .skip_first_param = has_self_param,
                    .parameters = .{ .show = .{
                        .include_modifiers = true,
                        .include_names = true,
                        .include_types = true,
                    } },
                    .include_return_type = false,
                    .snippet_placeholders = true,
                });
            }

            if (info.parameters.len -| @intFromBool(has_self_param) == 0 and !info.has_varargs) {
                break :snippet try std.fmt.allocPrint(builder.arena, "{f}()", .{Analyser.fmtEscapedSnippet(func_name)});
            } else {
                break :snippet try std.fmt.allocPrint(builder.arena, "{f}(${{1:}})", .{Analyser.fmtEscapedSnippet(func_name)});
            }
        },
    };
    const kind: types.completion.Item.Kind = if (func_ty.isTypeFunc())
        .Struct
    else if (has_self_param)
        .Method
    else
        .Function;

    const display = try functionCompletionDisplay(builder, callable_ty, func_ty, has_self_param);

    return .{
        .label = func_name,
        .labelDetails = display.label_details,
        .kind = kind,
        .detail = display.detail,
        .insertTextFormat = insert_text_format,
        .textEdit = createTextEdit(builder, .{ .newText = new_text, .insert = insert_range, .replace = replace_range }),
    };
}

fn labelDeclToCompletion(builder: *Builder, decl_handle: Analyser.DeclWithHandle) error{OutOfMemory}!void {
    std.debug.assert(decl_handle.decl == .label);

    try builder.completions.append(builder.arena, .{
        .label = declarationNameSlice(&decl_handle.handle.tree, decl_handle.nameToken()),
        .kind = .Text,
    });
}

fn completeLabel(builder: *Builder) error{OutOfMemory}!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    try Analyser.iterateLabels(builder.orig_handle, builder.source_index, labelDeclToCompletion, builder);
    if (builder.completions.count() != 0) return;

    const tree = &builder.orig_handle.tree;
    var scope_labels: std.ArrayList(?Ast.TokenIndex) = .empty;
    defer scope_labels.deinit(builder.arena);

    for (tree.tokens.items(.tag), 0..) |tag, token_usize| {
        const token: Ast.TokenIndex = @intCast(token_usize);
        if (tree.tokenStart(token) >= builder.source_index) break;
        switch (tag) {
            .l_brace => try scope_labels.append(builder.arena, labelBeforeScopeBrace(tree, token)),
            .r_brace => _ = scope_labels.pop(),
            else => {},
        }
    }

    for (scope_labels.items) |label_token| {
        const token = label_token orelse continue;
        try builder.completions.append(builder.arena, .{
            .label = declarationNameSlice(tree, token),
            .kind = .Text,
        });
    }
}

fn labelBeforeScopeBrace(tree: *const Ast, lbrace: Ast.TokenIndex) ?Ast.TokenIndex {
    if (lbrace >= 2 and
        tree.tokenTag(lbrace - 2) == .identifier and
        tree.tokenTag(lbrace - 1) == .colon)
    {
        return lbrace - 2;
    }

    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    var token = lbrace;
    while (token > 0) {
        token -= 1;
        switch (tree.tokenTag(token)) {
            .r_paren => paren_depth += 1,
            .l_paren => {
                if (paren_depth == 0) return null;
                paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => {
                if (bracket_depth == 0) return null;
                bracket_depth -= 1;
            },
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0) return null;
                brace_depth -= 1;
            },
            .keyword_for, .keyword_while, .keyword_switch => {
                if (paren_depth != 0 or bracket_depth != 0 or brace_depth != 0) continue;
                if (token < 2 or
                    tree.tokenTag(token - 2) != .identifier or
                    tree.tokenTag(token - 1) != .colon) return null;
                return token - 2;
            },
            else => {},
        }
    }
    return null;
}

const SnippetKind = enum { generic, top_level };

/// Static snippet, keyword, and primitive completions, merged and deduped by
/// label at comptime. Later code only appends and filters against the items
/// that were already present.
fn mergedSnippetItems(comptime with_snippets: bool, comptime kind: SnippetKind) []const types.completion.Item {
    comptime {
        @setEvalBranchQuota(100_000);
        const snippet_items: []const snippets.Item = if (with_snippets) switch (kind) {
            .generic => snippets.generic,
            .top_level => snippets.top_level,
        } else &.{};
        var items: [snippet_items.len + std.zig.Token.keywords.keys().len + std.zig.primitives.names.keys().len]types.completion.Item = undefined;
        var len: usize = 0;
        for (snippet_items) |item| {
            if (findLabel(items[0..len], item.label) != null) continue;
            items[len] = .{
                .label = item.label,
                .kind = .Snippet,
                .detail = item.snippet,
                .insertText = item.snippet,
                .insertTextFormat = .Snippet,
            };
            len += 1;
        }
        for (std.zig.Token.keywords.keys(), std.zig.Token.keywords.values()) |name, tag| {
            if (findLabel(items[0..len], name) != null) continue;
            const keyword_snippet = if (with_snippets) snippets.keywords.get(tag) else null;
            items[len] = .{
                .label = name,
                .kind = .Keyword,
                .detail = keyword_snippet,
                .insertText = keyword_snippet,
                .insertTextFormat = if (keyword_snippet != null) .Snippet else null,
            };
            len += 1;
        }
        for (std.zig.primitives.names.keys()) |name| {
            if (findLabel(items[0..len], name) != null) continue;
            items[len] = .{ .label = name, .kind = .Keyword };
            len += 1;
        }
        const final = items[0..len].*;
        return &final;
    }
}

fn findLabel(items: []const types.completion.Item, label: []const u8) ?usize {
    for (items, 0..) |item, index| {
        if (item.label.len == label.len and std.mem.eql(u8, item.label, label)) return index;
    }
    return null;
}

const static_snippet_items_generic = mergedSnippetItems(true, .generic);
const static_snippet_items_top_level = mergedSnippetItems(true, .top_level);
const static_snippet_items_plain = mergedSnippetItems(false, .generic);

fn staticSnippetItems(use_snippets: bool, kind: SnippetKind) []const types.completion.Item {
    return if (use_snippets) switch (kind) {
        .generic => static_snippet_items_generic,
        .top_level => static_snippet_items_top_level,
    } else static_snippet_items_plain;
}

fn populateSnippedCompletions(builder: *Builder, kind: SnippetKind) error{OutOfMemory}!void {
    const static_items: []const types.completion.Item = staticSnippetItems(builder.use_snippets, kind);
    const first = builder.completions.count();
    try builder.completions.ensureUnusedCapacity(builder.arena, static_items.len);
    if (first <= 16) {
        // A short existing list is cheaper to scan than to index every static
        // label; the static list is already deduped among itself.
        const existing = builder.completions.items()[0..first];
        for (static_items) |item| {
            if (findLabel(existing, item.label) != null) continue;
            builder.completions.appendUniqueAssumeCapacity(item);
        }
        return;
    }
    for (static_items) |item| try builder.completions.append(builder.arena, item);
}

fn createTextEdit(builder: *Builder, edit: types.completion.Item.InsertReplaceEdit) types.completion.Item.TextEdit {
    std.debug.assert(edit.insert.start.line == edit.insert.end.line); // text edit range must be a single line
    std.debug.assert(edit.replace.start.line == edit.replace.end.line); // text edit range must be a single line
    std.debug.assert(offsets.orderPosition(edit.insert.start, edit.replace.start) == .eq); // insert and replace text edits must start at the same position
    std.debug.assert(edit.insert.end.character <= edit.replace.end.character); // insert text edit must be a prefix of the replace text edit
    if (builder.server.client_capabilities.supports_completion_insert_replace_support) {
        return .{ .insert_replace_edit = edit };
    } else {
        return .{ .text_edit = .{ .newText = edit.newText, .range = edit.insert } };
    }
}

fn prepareCompletionLoc(tree: *const Ast, source_index: usize) offsets.Loc {
    const fallback_loc: offsets.Loc = .{ .start = source_index, .end = source_index };
    const token = switch (offsets.sourceIndexToTokenIndex(tree, source_index)) {
        .none => return fallback_loc,
        .one => |token| token,
        .between => |data| switch (tree.tokenTag(data.left)) {
            .identifier, .builtin, .invalid => data.left,
            else => |tag| if (ast.isKeyword(tag)) data.left else data.right,
        },
    };
    switch (tree.tokenTag(token)) {
        .identifier, .builtin => |tag| {
            if (tag == .builtin and tree.tokenStart(token) == source_index) return fallback_loc;
            const token_loc = offsets.tokenToLoc(tree, token);
            std.debug.assert(token_loc.start <= source_index and source_index <= token_loc.end);
            return offsets.identifierIndexToLoc(tree.source, token_loc.start, if (tag == .builtin) .name else .full);
        },
        else => |token_tag| {
            if (token_tag != .invalid and !ast.isKeyword(token_tag))
                return fallback_loc;

            const start: usize, var end: usize = start: {
                const token_start = tree.tokenStart(token);
                if (std.mem.startsWith(u8, tree.source[token_start..], "@\"")) {
                    break :start .{ token_start, token_start + 2 };
                } else if (std.mem.startsWith(u8, tree.source[token_start..], "@") or std.mem.startsWith(u8, tree.source[token_start..], ".")) {
                    const start = @min(token_start + 1, source_index);
                    break :start .{ start, start };
                } else {
                    break :start .{ token_start, token_start };
                }
            };
            end = @max(end, source_index);

            while (end < tree.source.len and offsets.isSymbolChar(tree.source[end])) {
                end += 1;
            }

            return .{ .start = start, .end = end };
        },
    }
}

const FunctionCompletionFormat = enum { snippet, only_name };
const PrepareFunctionCompletionResult = struct { types.Range, types.Range, FunctionCompletionFormat, ?partial_calls.PartialCall };

fn prepareFunctionCompletion(builder: *Builder) Analyser.Error!PrepareFunctionCompletionResult {
    if (builder.cached_prepare_function_completion_result) |result| return result;

    const tree = &builder.orig_handle.tree;
    const source = tree.source;
    const source_index = builder.source_index;

    const identifier_loc = prepareCompletionLoc(tree, source_index);
    var insert_loc: offsets.Loc = .{ .start = identifier_loc.start, .end = source_index };
    var replace_loc: offsets.Loc = .{ .start = identifier_loc.start, .end = identifier_loc.end };

    var format: FunctionCompletionFormat = .only_name;
    const has_existing_call = partial_calls.hasCall(source, identifier_loc.end);

    const insert_can_be_snippet = builder.use_snippets and std.mem.startsWith(u8, source[insert_loc.end..], "()");
    const replace_can_be_snippet = builder.use_snippets and std.mem.startsWith(u8, source[replace_loc.end..], "()");

    if (insert_can_be_snippet and replace_can_be_snippet) {
        insert_loc.end += 2;
        replace_loc.end += 2;
        format = .snippet;
    } else if (insert_can_be_snippet or replace_can_be_snippet) {
        // snippet completions would be possible but insert and replace would need different `newText`
    } else if (builder.use_snippets and !has_existing_call) {
        if (!try completionExpectsFunctionValue(builder)) format = .snippet;
    }

    const line_starts = try builder.orig_handle.getLineStarts();
    const insert_range = offsets.locToRangeIndexed(line_starts, source, insert_loc, builder.server.offset_encoding);
    const replace_range = offsets.locToRangeIndexed(line_starts, source, replace_loc, builder.server.offset_encoding);
    const partial_call = if (builder.use_snippets and
        builder.server.config_manager.config.enable_argument_placeholders and
        format == .only_name and
        has_existing_call)
        try partial_calls.parse(builder.arena, source, identifier_loc, builder.server.offset_encoding)
    else
        null;

    builder.cached_prepare_function_completion_result = .{ insert_range, replace_range, format, partial_call };
    return builder.cached_prepare_function_completion_result.?;
}

fn completionExpectsFunctionValue(builder: *Builder) Analyser.Error!bool {
    const tree = &builder.orig_handle.tree;
    const nodes = try ast.nodesOverlappingIndex(builder.arena, tree, builder.source_index);
    if (nodes.len < 2) return false;
    // An unannotated variable infers its type from the expression being
    // completed; that inference is not a callable destination constraint.
    var context_index: usize = 1;
    while (context_index + 1 < nodes.len and tree.nodeTag(nodes[context_index]) == .grouped_expression) : (context_index += 1) {}
    if (tree.fullVarDecl(nodes[context_index])) |decl| {
        if (decl.ast.type_node == .none) return false;
    }
    var expected = try builder.analyser.resolveExpressionTypeFromAncestors(builder.orig_handle, nodes[0], nodes[1..]) orelse return false;
    if (expected.is_type_val) expected = try expected.instanceTypeVal(builder.analyser) orelse return false;
    expected = try builder.analyser.resolveOptionalUnwrap(expected) orelse expected;
    expected = try builder.analyser.resolveDerefType(expected) orelse expected;
    if (expected.isFunc()) return true;
    const expected_type = try expected.typeOf(builder.analyser);
    const type_index = expected_type.ipIndex() orelse return false;
    return builder.analyser.ip.zigTypeTag(type_index) == .@"fn";
}

fn createPartialFunctionSnippet(
    builder: *Builder,
    function_name: []const u8,
    parameters: []const Analyser.Type.Data.Parameter,
    has_varargs: bool,
    arguments: []const []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (arguments.len > parameters.len and !has_varargs) return null;

    var snippet: std.ArrayList(u8) = .empty;
    try snippet.print(builder.arena, "{f}(", .{Analyser.fmtEscapedSnippet(function_name)});
    var placeholder_index: usize = 1;
    const slot_count = @max(parameters.len, arguments.len);
    for (0..slot_count) |index| {
        if (index != 0) try snippet.appendSlice(builder.arena, ", ");
        const argument = if (index < arguments.len) arguments[index] else "";
        if (argument.len != 0) {
            try partial_calls.appendSnippetLiteral(&snippet, builder.arena, argument);
            continue;
        }
        if (index >= parameters.len) {
            std.debug.assert(has_varargs);
            try snippet.print(builder.arena, "${{{d}:...}}", .{placeholder_index});
            placeholder_index += 1;
            continue;
        }
        const parameter = parameters[index];
        const parameter_text = try builder.analyser.stringifyParameter(.{
            .info = parameter,
            .include_modifier = true,
            .include_name = true,
            .include_type = true,
        });
        try snippet.print(builder.arena, "${{{d}:{f}}}", .{ placeholder_index, Analyser.fmtEscapedSnippet(parameter_text) });
        placeholder_index += 1;
    }
    try snippet.append(builder.arena, ')');
    return snippet.items;
}

fn completeBuiltin(builder: *Builder) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const config = &builder.server.config_manager.config;
    const use_placeholders = builder.use_snippets and config.enable_argument_placeholders;

    const insert_range, const replace_range, const new_text_format, const partial_call = try prepareFunctionCompletion(builder);

    try builder.completions.ensureUnusedCapacity(builder.arena, version_data.builtins.kvs.len);
    for (version_data.builtins.keys(), version_data.builtins.values()) |name, builtin| {
        var item_insert_range = insert_range;
        var item_replace_range = replace_range;
        var insert_text_format: types.InsertTextFormat = switch (new_text_format) {
            .only_name => .PlainText,
            .snippet => .Snippet,
        };
        const new_text = if (partial_call) |call| partial: {
            const has_varargs = builtin.parameters.len != 0 and
                std.mem.eql(u8, builtin.parameters[builtin.parameters.len - 1].signature, "...");
            if (use_placeholders and (call.arguments.len <= builtin.parameters.len or has_varargs)) {
                var snippet: std.ArrayList(u8) = .empty;
                try snippet.print(builder.arena, "{s}(", .{name});
                var placeholder_index: usize = 1;
                const slot_count = @max(builtin.parameters.len, call.arguments.len);
                for (0..slot_count) |index| {
                    if (index != 0) try snippet.appendSlice(builder.arena, ", ");
                    const argument = if (index < call.arguments.len) call.arguments[index] else "";
                    if (argument.len != 0) {
                        try partial_calls.appendSnippetLiteral(&snippet, builder.arena, argument);
                    } else {
                        const signature = if (index < builtin.parameters.len) builtin.parameters[index].signature else "...";
                        try snippet.print(builder.arena, "${{{d}:{f}}}", .{ placeholder_index, Analyser.fmtEscapedSnippet(signature) });
                        placeholder_index += 1;
                    }
                }
                try snippet.append(builder.arena, ')');
                item_insert_range = call.range;
                item_replace_range = call.range;
                insert_text_format = .Snippet;
                break :partial snippet.items;
            }
            break :partial name;
        } else switch (new_text_format) {
            .only_name => name,
            .snippet => snippet: {
                std.debug.assert(builder.use_snippets);
                // The generated snippet is not being escaped here because we can
                // assume that the builtin name has no characters that need to be escaped.
                if (builtin.parameters.len == 0) break :snippet try std.fmt.allocPrint(builder.arena, "{s}()", .{name});
                if (use_placeholders) {
                    var snippet: std.ArrayList(u8) = .empty;
                    try snippet.print(builder.arena, "{s}(", .{name});
                    for (builtin.parameters, 1..) |param, i| {
                        if (i != 1) try snippet.appendSlice(builder.arena, ", ");
                        try snippet.print(builder.arena, "${{{d}:{f}}}", .{ i, Analyser.fmtEscapedSnippet(param.signature) });
                    }
                    try snippet.append(builder.arena, ')');
                    break :snippet snippet.items;
                }
                break :snippet try std.fmt.allocPrint(builder.arena, "{s}(${{1:}})", .{name});
            },
        };
        const detail = try Analyser.renderBuiltinFunctionSignature(
            builder.arena,
            name,
            builtin,
            builtin.parameters.len > 3,
        );

        builder.completions.appendAssumeCapacity(.{
            .label = name,
            .kind = .Function,
            .filterText = name[1..],
            .detail = detail,
            .insertTextFormat = insert_text_format,
            .textEdit = createTextEdit(builder, .{ .newText = new_text[1..], .insert = item_insert_range, .replace = item_replace_range }),
            .documentation = .{
                .markup_content = .{
                    .kind = if (builder.server.client_capabilities.completion_doc_supports_md) .markdown else .plaintext,
                    .value = builtin.documentation,
                },
            },
        });
    }
}

fn completeGlobal(builder: *Builder) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var decls: std.ArrayList(Analyser.DeclWithHandle) = .empty;
    try builder.analyser.collectAllSymbolsAtSourceIndex(builder.orig_handle, builder.source_index, &decls);
    // Reserve the item list and label index once instead of growing both
    // through every declaration. Include the snippet items appended after the
    // loop so the list never has to copy every declaration to grow.
    try builder.completions.ensureUnusedCapacity(
        builder.arena,
        decls.items.len + staticSnippetItems(builder.use_snippets, .generic).len,
    );
    for (decls.items) |decl_with_handle| {
        // A placeholder makes malformed initializers syntactically valid.
        // Keep their enclosing variables hidden while filling that hole;
        // actual container declarations can still refer to themselves.
        if (builder.recovering_identifier and decl_with_handle.decl == .ast_node) {
            const tree = &decl_with_handle.handle.tree;
            const node = decl_with_handle.decl.ast_node;
            if (tree.fullVarDecl(node)) |decl| {
                const loc = offsets.nodeToLoc(tree, node);
                if (loc.start <= builder.source_index and builder.source_index <= loc.end) {
                    const init_node = decl.ast.init_node.unwrap() orelse continue;
                    if (!ast.isContainer(tree, init_node)) continue;
                }
            }
        }
        try declToCompletion(builder, decl_with_handle);
    }
    try populateSnippedCompletions(builder, .generic);
}

fn completeFieldAccess(builder: *Builder, loc: offsets.Loc) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (try fieldAccessType(builder, loc)) |ty| {
        try typeToCompletion(builder, ty);
    }
    if (builder.completions.items().len != 0) return;

    var declarations: std.ArrayList(Analyser.DeclWithHandle) = .empty;
    try builder.analyser.collectHasDeclGuardedDeclarations(
        builder.orig_handle,
        builder.source_index,
        loc,
        null,
        &declarations,
    );
    for (declarations.items) |declaration| {
        try declToCompletion(builder, declaration);
    }
}

/// Resolve the field access type, reusing a cached resolution across repeated
/// requests at the same cursor.
fn fieldAccessType(builder: *Builder, loc: offsets.Loc) Analyser.Error!?Analyser.Type {
    const analyser = builder.analyser;
    const handle = builder.orig_handle;
    const source = handle.tree.source;
    const store = analyser.store;
    const key: DocumentStore.FieldAccessTypeCacheKey = .{
        .uri_hash = handle.uri.hash(),
        .source_index = builder.source_index,
        .loc_start = loc.start,
        .loc_end = loc.end,
        .source_ptr = @intFromPtr(source.ptr),
        .source_len = source.len,
        .source_hash = handle.getSourceHash(),
        .generation = store.getAnalysisGeneration(),
    };
    if (store.getCachedFieldAccessType(key)) |cached| {
        try analyser.ensureGeneratedContainerState(cached);
        return cached.result;
    }
    const ty = try analyser.getFieldAccessType(handle, builder.source_index, loc);
    if (ty) |resolved| {
        // Only interned results with persistent metadata survive the request.
        if (analyser.cacheableFieldAccessType(resolved)) |cached| {
            store.putCachedFieldAccessType(key, cached) catch {};
        }
    }
    return ty;
}

const max_score: usize = 9;

fn kindToSortScore(kind: types.completion.Item.Kind) usize {
    return switch (kind) {
        .Operator => 1,
        .Field, .EnumMember => 2,
        // Field with default value => 3
        .Method => 4,
        .Variable => 5,
        .Function => 6,
        .Text, // used for labels
        .Constant,
        .Struct,
        .Enum,
        .TypeParameter,
        => 6,
        .Snippet => 7,
        .Keyword => 8,

        // Used for `@import` completions. Must be set in `completeFileSystemStringLiteral`.
        .Module => unreachable,
        .Folder => unreachable,
        .File => unreachable,

        else => unreachable,
    };
}

fn itemSortScore(item: *const types.completion.Item) usize {
    // Completion items have two ways to mark deprecation; we need to check both.
    const deprecated: bool = item.deprecated orelse if (item.tags) |tags|
        std.mem.findScalar(types.completion.Item.Tag, tags, .Deprecated) != null
    else
        false;

    if (deprecated) {
        return max_score;
    } else {
        return kindToSortScore(item.kind.?);
    }
}

/// Assign field details to generated items, reusing a cached detail block
/// when the container was rendered before.
fn generatedFieldDetails(
    builder: *Builder,
    container: InternPool.Index,
    fields: []const Analyser.GeneratedField,
    zipped: bool,
    first_item: usize,
) error{OutOfMemory}!void {
    const key: u32 = @intFromEnum(container);
    if (builder.analyser.store.getCachedGeneratedDetails(key)) |cached| {
        if (cached.starts.len == fields.len + 1 and cached.sort_starts.len == fields.len + 1) {
            assignGeneratedFieldPresentation(builder, fields, cached, zipped, first_item);
            return;
        }
    }
    if (try cacheGeneratedFieldDetails(builder, key, fields)) |cached| {
        assignGeneratedFieldPresentation(builder, fields, cached, zipped, first_item);
        return;
    }

    // Fallback: render into the request arena.
    var last_type: ?InternPool.Index = null;
    var last_type_text: []const u8 = &.{};
    var total: usize = 0;
    for (fields) |field| {
        const type_text = try generatedFieldTypeText(builder, field, &last_type, &last_type_text);
        total += fieldDetailLength(field.name, type_text, field.alignment);
    }
    const detail_buffer = try builder.arena.alloc(u8, total);
    var offset: usize = 0;
    last_type = null;
    last_type_text = &.{};
    for (fields, 0..) |field, index| {
        const type_text = try generatedFieldTypeText(builder, field, &last_type, &last_type_text);
        const start = offset;
        offset = writeFieldDetail(detail_buffer, offset, field.name, type_text, field.alignment);
        const item: ?*types.completion.Item = if (zipped)
            &builder.completions.items()[first_item + index]
        else
            builder.completions.getPtr(builder.arena, field.name);
        if (item) |found| found.detail = detail_buffer[start..offset];
    }
}

fn assignGeneratedFieldPresentation(
    builder: *Builder,
    fields: []const Analyser.GeneratedField,
    cached: DocumentStore.CachedGeneratedDetails,
    zipped: bool,
    first_item: usize,
) void {
    for (fields, 0..) |field, index| {
        const item: ?*types.completion.Item = if (zipped)
            &builder.completions.items()[first_item + index]
        else
            builder.completions.getPtr(builder.arena, field.name);
        if (item) |found| {
            found.detail = cached.bytes[cached.starts[index]..cached.starts[index + 1]];
            found.sortText = cached.sort_bytes[cached.sort_starts[index]..cached.sort_starts[index + 1]];
        }
    }
}

/// Render generated field details and sort texts into persistent storage and
/// cache them. Returns null when the fields are not cacheable or caching
/// failed.
fn cacheGeneratedFieldDetails(
    builder: *Builder,
    key: u32,
    fields: []const Analyser.GeneratedField,
) error{OutOfMemory}!?DocumentStore.CachedGeneratedDetails {
    // Only interned field types render the same text in every request.
    for (fields) |field| {
        if (field.ty.ipIndex() == null) return null;
    }
    const score = kindToSortScore(.Field);
    var last_type: ?InternPool.Index = null;
    var last_type_text: []const u8 = &.{};
    var detail_total: usize = 0;
    var sort_total: usize = 0;
    for (fields) |field| {
        const type_text = try generatedFieldTypeText(builder, field, &last_type, &last_type_text);
        detail_total += fieldDetailLength(field.name, type_text, field.alignment);
        sort_total += sortTextLength(score, try generatedFieldLabel(builder.arena, field.name));
    }
    const gpa = builder.analyser.store.allocator;
    const detail_bytes = gpa.alloc(u8, detail_total) catch return null;
    errdefer gpa.free(detail_bytes);
    const detail_starts = gpa.alloc(usize, fields.len + 1) catch {
        gpa.free(detail_bytes);
        return null;
    };
    errdefer gpa.free(detail_starts);
    const sort_bytes = gpa.alloc(u8, sort_total) catch {
        gpa.free(detail_bytes);
        gpa.free(detail_starts);
        return null;
    };
    errdefer gpa.free(sort_bytes);
    const sort_starts = gpa.alloc(usize, fields.len + 1) catch {
        gpa.free(detail_bytes);
        gpa.free(detail_starts);
        gpa.free(sort_bytes);
        return null;
    };
    errdefer gpa.free(sort_starts);
    var detail_offset: usize = 0;
    var sort_offset: usize = 0;
    last_type = null;
    last_type_text = &.{};
    for (fields, 0..) |field, index| {
        detail_starts[index] = detail_offset;
        sort_starts[index] = sort_offset;
        const type_text = try generatedFieldTypeText(builder, field, &last_type, &last_type_text);
        detail_offset = writeFieldDetail(detail_bytes, detail_offset, field.name, type_text, field.alignment);
        const label = try generatedFieldLabel(builder.arena, field.name);
        const sort_length = sortTextLength(score, label);
        writeSortText(sort_bytes[sort_offset..][0..sort_length], score, label);
        sort_offset += sort_length;
    }
    detail_starts[fields.len] = detail_offset;
    sort_starts[fields.len] = sort_offset;
    const block: DocumentStore.CachedGeneratedDetails = .{
        .bytes = detail_bytes,
        .starts = detail_starts,
        .sort_bytes = sort_bytes,
        .sort_starts = sort_starts,
    };
    builder.analyser.store.putCachedGeneratedDetails(key, block) catch {
        gpa.free(detail_bytes);
        gpa.free(detail_starts);
        gpa.free(sort_bytes);
        gpa.free(sort_starts);
        return null;
    };
    return block;
}

/// Completion label for a raw field name, matching the label the dot
/// completion produced.
fn generatedFieldLabel(arena: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    return if (std.zig.isValidId(name)) name else try std.fmt.allocPrint(arena, "{f}", .{std.zig.fmtId(name)});
}

/// Type text for a generated field, reusing the previous text for runs of the
/// same interned type.
fn generatedFieldTypeText(
    builder: *Builder,
    field: Analyser.GeneratedField,
    last_type: *?InternPool.Index,
    last_type_text: *[]const u8,
) error{OutOfMemory}![]const u8 {
    const type_index = field.ty.ipIndex() orelse
        return try field.ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = true });
    if (last_type.*) |cached_index| {
        if (cached_index == type_index) return last_type_text.*;
    }
    const text = try field.ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = true });
    last_type.* = type_index;
    last_type_text.* = text;
    return text;
}

inline fn decimalDigits(value: u32) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (remaining /= 10) digits += 1;
    return digits;
}

inline fn fieldDetailLength(name: []const u8, type_text: []const u8, alignment: u16) usize {
    return name.len + 2 + type_text.len + if (alignment != 0) 8 + decimalDigits(alignment) else 0;
}

inline fn writeFieldDetail(buffer: []u8, offset: usize, name: []const u8, type_text: []const u8, alignment: u16) usize {
    var at = offset;
    @memcpy(buffer[at..][0..name.len], name);
    at += name.len;
    buffer[at] = ':';
    buffer[at + 1] = ' ';
    at += 2;
    if (alignment != 0) {
        const prefix = "align(";
        @memcpy(buffer[at..][0..prefix.len], prefix);
        at += prefix.len;
        var digits_buffer: [8]u8 = undefined;
        const digits = std.fmt.bufPrint(&digits_buffer, "{d}", .{alignment}) catch unreachable;
        @memcpy(buffer[at..][0..digits.len], digits);
        at += digits.len;
        buffer[at] = ')';
        buffer[at + 1] = ' ';
        at += 2;
    }
    @memcpy(buffer[at..][0..type_text.len], type_text);
    return at + type_text.len;
}

inline fn sortTextLength(score: usize, label: []const u8) usize {
    return (if (score < 10) 1 else decimalDigits(@intCast(score))) + 1 + label.len;
}

inline fn writeSortText(text: []u8, score: usize, label: []const u8) void {
    var at: usize = 0;
    if (score < 10) {
        // Scores are kind ranks; nearly every item has a single digit.
        text[at] = '0' + @as(u8, @intCast(score));
        at += 1;
    } else {
        const digits = std.fmt.bufPrint(text[at..], "{d}", .{score}) catch unreachable;
        at += digits.len;
    }
    text[at] = '_';
    at += 1;
    @memcpy(text[at..][0..label.len], label);
}

fn generateSortText(allocator: std.mem.Allocator, score: usize, label: []const u8) ![]const u8 {
    const text = try allocator.alloc(u8, sortTextLength(score, label));
    writeSortText(text, score, label);
    return text;
}

/// Bump-allocates sort texts for wide completion lists in a few large chunks
/// instead of one allocation per item.
const SortTextBuffer = struct {
    allocator: std.mem.Allocator,
    chunk: []u8 = &.{},
    used: usize = 0,

    fn reserve(buffer: *SortTextBuffer, len: usize) ![]u8 {
        if (buffer.chunk.len - buffer.used < len) {
            buffer.chunk = try buffer.allocator.alloc(u8, @max(len, 1024));
            buffer.used = 0;
        }
        const slice = buffer.chunk[buffer.used..][0..len];
        buffer.used += len;
        return slice;
    }
};

fn collectUsedMembersSet(builder: *Builder, likely: EnumLiteralContext.Likely, dot_token_index: Ast.TokenIndex) error{OutOfMemory}!std.BufSet {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    switch (likely) {
        .struct_field, .switch_case => {},
        else => return .init(builder.arena),
    }
    const tree = &builder.orig_handle.tree;

    var used_members_set: std.BufSet = .init(builder.arena);

    var depth: usize = 0;
    var i: Ast.TokenIndex = @max(dot_token_index, 2);
    while (i >= 2) : (i -= 1) {
        switch (tree.tokenTag(i)) {
            .r_brace => {
                depth += 1;
            },
            .l_brace => {
                if (depth == 0) break;
                depth -= 1;
            },
            .equal, .equal_angle_bracket_right, .comma => {
                if (depth > 0) continue;
                if (i - 2 != dot_token_index and tree.tokenTag(i - 1) == .identifier and tree.tokenTag(i - 2) == .period) {
                    try used_members_set.insert(tree.tokenSlice(i - 1));
                    i -= 1;
                }
            },
            else => {},
        }
    }
    depth = 0;
    i = @max(dot_token_index, 2);
    while (i < tree.tokens.len) : (i += 1) {
        switch (tree.tokenTag(i)) {
            .l_brace => {
                depth += 1;
            },
            .r_brace => {
                if (depth == 0) break;
                depth -= 1;
            },
            .equal, .equal_angle_bracket_right, .comma => {
                if (depth > 0) continue;
                // The current token is being replaced. Only other member
                // occurrences make its name unavailable for completion.
                if (i - 2 != dot_token_index and tree.tokenTag(i - 1) == .identifier and tree.tokenTag(i - 2) == .period) {
                    try used_members_set.insert(tree.tokenSlice(i - 1));
                }
            },
            else => {},
        }
    }

    return used_members_set;
}

fn completeDot(builder: *Builder, loc: offsets.Loc) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const tree = &builder.orig_handle.tree;

    const dot_token_index = offsets.sourceIndexToTokenIndex(tree, loc.start).pickPreferred(&.{.period}, tree) orelse return;
    if (dot_token_index < 2) return;

    const nodes = try ast.nodesOverlappingIndexIncludingParseErrors(builder.arena, tree, loc.start);
    var dot_context = getEnumLiteralContext(tree, dot_token_index, nodes) orelse return;
    if (dot_context.likely == .struct_field and tree.tokenTag(dot_token_index - 1) != .number_literal) {
        var has_array_init = false;
        var has_struct_init = false;
        for (nodes) |node| {
            switch (tree.nodeTag(node)) {
                .array_init,
                .array_init_comma,
                .array_init_one,
                .array_init_one_comma,
                => has_array_init = true,
                .struct_init,
                .struct_init_comma,
                .struct_init_one,
                .struct_init_one_comma,
                .struct_init_dot,
                .struct_init_dot_comma,
                .struct_init_dot_two,
                .struct_init_dot_two_comma,
                => has_struct_init = true,
                else => {},
            }
        }
        if (has_array_init and !has_struct_init) dot_context.likely = .decl_literal;
    }
    if (dot_context.likely == .invalid) return;
    const used_members_set = try collectUsedMembersSet(builder, dot_context.likely, dot_token_index);
    const containers = try collectContainerNodes(builder, builder.orig_handle, dot_context);
    const call_function = if (dot_context.likely == .enum_arg)
        try resolveEnclosingCallFunction(builder, nodes)
    else
        null;
    for (containers) |container| {
        if (dot_context.likely == .enum_arg and
            container.data == .ip_index and
            container.isEnumType(builder.analyser))
        {
            try typeToCompletion(builder, container);
            for (builder.completions.items()) |*item| {
                if (item.kind != .EnumMember) continue;
                try enrichEnumLiteralCompletionFromSource(builder, container, call_function, item);
            }
            continue;
        }
        try collectContainerFields(builder, dot_context.likely, container, used_members_set);
    }
}

fn resolveEnclosingCallFunction(
    builder: *Builder,
    nodes: []const Ast.Node.Index,
) Analyser.Error!?Analyser.Type {
    const handle = builder.orig_handle;
    for (nodes) |node| {
        var buffer: [1]Ast.Node.Index = undefined;
        const call = handle.tree.fullCall(&buffer, node) orelse continue;
        const contains_cursor = for (call.ast.params) |argument| {
            const argument_loc = offsets.nodeToLoc(&handle.tree, argument);
            if (argument_loc.start <= builder.source_index and builder.source_index <= argument_loc.end) break true;
        } else false;
        if (!contains_cursor) continue;

        const callable = try builder.analyser.resolveTypeOfNode(.of(call.ast.fn_expr, handle)) orelse continue;
        var function = try builder.analyser.resolveFuncProtoOfCallable(callable) orelse continue;
        if (function.is_type_val) continue;
        function = try builder.analyser.resolveFunctionTypeFromCall(handle, call, function);
        return function;
    }
    return null;
}

fn methodReceiverMatchesCallContainer(method: Analyser.Type, call_function: ?Analyser.Type) bool {
    const function = call_function orelse return false;
    if (function.data != .function or method.data != .function) return false;
    if (method.data.function.parameters.len == 0) return false;
    const call_container = function.data.function.container_type;
    if (call_container.data != .container) return false;
    const receiver = method.data.function.parameters[0].type;
    for (call_container.data.container.bound_params.values()) |bound| {
        if (bound.eql(receiver)) return true;
    }
    return false;
}

/// `std.meta.FieldEnum` and `std.meta.DeclEnum` preserve the names of their
/// source members but erase the source declarations from the generated enum.
/// Recover that declaration here so a method selector such as `.read` carries
/// the same signature and documentation that users would see on the original
/// contract field.
fn enrichEnumLiteralCompletionFromSource(
    builder: *Builder,
    enum_type: Analyser.Type,
    call_function: ?Analyser.Type,
    item: *types.completion.Item,
) Analyser.Error!void {
    var declarations: std.ArrayList(Analyser.DeclWithHandle) = .empty;
    try builder.analyser.collectSequentialEnumSourceDeclarations(enum_type, item.label, &declarations);
    var selected_decl: ?Analyser.DeclWithHandle = null;
    var selected_resolved_ty: ?Analyser.Type = null;
    var selected_func_ty: ?Analyser.Type = null;
    var selected_matches_context = false;
    var selected_has_unknown = true;
    for (declarations.items) |decl| {
        const resolved_ty = try decl.resolveType(builder.analyser) orelse continue;
        const func_ty = try builder.analyser.resolveFuncProtoOfCallable(resolved_ty) orelse continue;
        const info = func_ty.data.function;
        const has_unknown = builder.analyser.hasUnknownType(info.return_value.*) or for (info.parameters) |parameter| {
            if (builder.analyser.hasUnknownType(parameter.type)) break true;
        } else false;
        const matches_context = methodReceiverMatchesCallContainer(func_ty, call_function);
        if (selected_decl == null or
            (!selected_matches_context and matches_context) or
            (selected_matches_context == matches_context and selected_has_unknown and !has_unknown))
        {
            selected_decl = decl;
            selected_resolved_ty = resolved_ty;
            selected_func_ty = func_ty;
            selected_matches_context = matches_context;
            selected_has_unknown = has_unknown;
        }
    }
    const decl = selected_decl orelse return;
    const resolved_ty = selected_resolved_ty.?;
    const func_ty = selected_func_ty.?;
    const display = try functionCompletionDisplay(builder, resolved_ty, func_ty, false);

    if (selected_has_unknown) {
        const type_node = try decl.typeDeclarationNode() orelse return;
        item.detail = offsets.nodeToSlice(&type_node.handle.tree, type_node.node);
        item.labelDetails = null;
    } else {
        item.detail = display.detail;
        item.labelDetails = display.label_details;
    }
    if (try decl.docComments(builder.arena)) |docs| {
        item.documentation = .{ .markup_content = .{
            .kind = if (builder.server.client_capabilities.completion_doc_supports_md) .markdown else .plaintext,
            .value = docs,
        } };
    }
}

fn completeError(builder: *Builder, loc: offsets.Loc) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const tree = &builder.orig_handle.tree;
    const err_token_index = offsets.sourceIndexToTokenIndex(tree, loc.start).pickPreferred(&.{.keyword_error}, tree) orelse return;
    if (err_token_index < 2) return;
    const dot_token_index = err_token_index + 1;

    const nodes = try ast.nodesOverlappingIndexIncludingParseErrors(builder.arena, tree, loc.start);
    var used_members_set: std.BufSet = .init(builder.arena);
    if (getSwitchOrStructInitContext(tree, dot_token_index, nodes)) |dot_context| {
        used_members_set = try collectUsedMembersSet(builder, dot_context.likely, dot_token_index);
        const containers = try collectContainerNodes(builder, builder.orig_handle, dot_context);
        for (containers) |container| {
            try collectErrorSetNames(builder, container, used_members_set);
        }
    }
    if (builder.completions.items().len != 0) return;

    var declarations: std.ArrayList(Analyser.DeclWithHandle) = .empty;
    try builder.analyser.collectErrorTokenDeclarations(builder.orig_handle, null, &declarations);
    for (declarations.items) |declaration| {
        const name = try builder.analyser.identifierTokenName(
            &declaration.handle.tree,
            declaration.nameToken(),
        ) orelse continue;
        if (used_members_set.contains(name)) continue;
        const escaped_name = try std.fmt.allocPrint(builder.arena, "{f}", .{std.zig.fmtId(name)});
        try builder.completions.append(builder.arena, .{
            .label = try std.fmt.allocPrint(builder.arena, "error.{s}", .{escaped_name}),
            .filterText = name,
            .insertText = escaped_name,
            .kind = .Constant,
            .documentation = if (try declaration.docComments(builder.arena)) |docs| .{
                .markup_content = .{
                    .kind = if (builder.server.client_capabilities.completion_doc_supports_md) .markdown else .plaintext,
                    .value = docs,
                },
            } else null,
        });
    }
}

fn errorAccessLocAtIndex(tree: *const Ast, source_index: usize) ?offsets.Loc {
    const name_token = offsets.sourceIndexToTokenIndex(tree, source_index).pickPreferred(&.{.identifier}, tree) orelse return null;
    if (name_token < 2 or
        tree.tokenTag(name_token - 1) != .period or
        tree.tokenTag(name_token - 2) != .keyword_error)
    {
        return null;
    }
    return offsets.tokenToLoc(tree, name_token - 2);
}

fn collectErrorSetNames(
    builder: *Builder,
    container: Analyser.Type,
    omit_members: std.BufSet,
) Analyser.Error!void {
    const ip = builder.analyser.ip;
    const key = switch (container.data) {
        .ip_index => |info| ip.indexToKey(info.type),
        else => return,
    };
    if (key != .error_set_type) return;
    const names = key.error_set_type.names;
    for (0..names.len) |idx| {
        const str = names.at(@intCast(idx), ip);
        const name = try std.fmt.allocPrint(builder.arena, "{f}", .{str.fmt(ip.io, &ip.string_pool)});
        if (omit_members.contains(name)) continue;
        try builder.completions.append(builder.arena, .{
            .label = try std.fmt.allocPrint(builder.arena, "error.{s}", .{name}),
            .filterText = name,
            .insertText = name,
            .kind = .Constant,
        });
    }
}

/// Asserts that `pos_context` is one of the following:
///  - `.import_string_literal`
///  - `.cinclude_string_literal`
///  - `.embedfile_string_literal`
///  - `.string_literal`
fn completeFileSystemStringLiteral(builder: *Builder, pos_context: Analyser.PositionContext) Analyser.Error!void {
    const io = builder.server.io;

    const store = &builder.server.document_store;
    const source = builder.orig_handle.tree.source;

    if (pos_context == .string_literal and !DocumentStore.isBuildFile(builder.orig_handle.uri)) return;

    const string_content_loc = pos_context.stringLiteralContentLoc(source);

    if (builder.source_index < string_content_loc.start or string_content_loc.end < builder.source_index) return;

    const previous_separator_index: ?usize = blk: {
        var index: usize = builder.source_index;
        break :blk while (index > string_content_loc.start) : (index -= 1) {
            if (std.Io.Dir.path.isSep(source[index - 1])) break index - 1;
        } else null;
    };

    const next_separator_index: ?usize = for (builder.source_index..string_content_loc.end) |index| {
        if (std.Io.Dir.path.isSep(source[index])) break index;
    } else null;

    const completing = offsets.locToSlice(source, .{ .start = string_content_loc.start, .end = previous_separator_index orelse string_content_loc.start });

    const after_separator_index = if (previous_separator_index) |index| index + 1 else string_content_loc.start;
    const insert_loc: offsets.Loc = .{ .start = after_separator_index, .end = builder.source_index };
    const replace_loc: offsets.Loc = .{ .start = after_separator_index, .end = next_separator_index orelse string_content_loc.end };

    const line_starts = try builder.orig_handle.getLineStarts();
    const insert_range = offsets.locToRangeIndexed(line_starts, source, insert_loc, builder.server.offset_encoding);
    const replace_range = offsets.locToRangeIndexed(line_starts, source, replace_loc, builder.server.offset_encoding);

    if (pos_context == .import_string_literal) {
        try builder.completions.ensureUnusedCapacity(builder.arena, 2);
        if (store.config.zig_lib_dir) |zig_lib_dir| {
            builder.completions.appendAssumeCapacity(.{
                .label = "std",
                .kind = .Module,
                .detail = zig_lib_dir.path,
                .sortText = "1",
            });
        }
        if (store.config.builtin_path) |builtin_path| {
            builder.completions.appendAssumeCapacity(.{
                .label = "builtin",
                .kind = .Module,
                .detail = builtin_path,
                .sortText = "2",
            });
        }

        if (!DocumentStore.supports_build_system) {
            // no build system modules
        } else if (DocumentStore.isBuildFile(builder.orig_handle.uri)) blk: {
            const build_file = store.getBuildFile(builder.orig_handle.uri) orelse break :blk;
            const build_config = build_file.tryLockConfig(store.io) orelse break :blk;
            defer build_file.unlockConfig(store.io);

            try builder.completions.ensureUnusedCapacity(builder.arena, build_config.dependencies.map.count());
            for (build_config.dependencies.map.keys(), build_config.dependencies.map.values()) |name, path| {
                try builder.completions.append(builder.arena, .{
                    .label = name,
                    .kind = .Module,
                    .detail = path,
                    .sortText = try generateSortText(builder.arena, 4, name),
                });
            }
        } else switch (try builder.orig_handle.getAssociatedBuildFile(store)) {
            .none, .unresolved => {},
            .resolved => |resolved| blk: {
                const build_config = resolved.build_file.tryLockConfig(store.io) orelse break :blk;
                defer resolved.build_file.unlockConfig(store.io);

                const module = build_config.modules.map.get(resolved.root_source_file) orelse break :blk;

                try builder.completions.ensureUnusedCapacity(builder.arena, 1 + module.import_table.map.count());

                builder.completions.appendAssumeCapacity(.{
                    .label = "root",
                    .kind = .Module,
                    .detail = try builder.arena.dupe(u8, resolved.root_source_file),
                    .sortText = "3",
                });

                for (module.import_table.map.keys(), module.import_table.map.values()) |name, root_source_file| {
                    builder.completions.appendAssumeCapacity(.{
                        .label = try builder.arena.dupe(u8, name),
                        .kind = .Module,
                        .detail = try builder.arena.dupe(u8, root_source_file),
                        .sortText = try generateSortText(builder.arena, 4, name),
                    });
                }
            },
        }

        const string_content_range = offsets.locToRange(source, .{ .start = insert_loc.start, .end = string_content_loc.end }, builder.server.offset_encoding);

        // completions on module replace the entire string literal
        for (builder.completions.items()) |*item| {
            if (item.kind == .Module and item.textEdit == null) {
                item.textEdit = createTextEdit(builder, .{ .newText = item.label, .insert = insert_range, .replace = string_content_range });
            }
        }
    }

    var search_paths: std.ArrayList([]const u8) = .empty;
    if (std.Io.Dir.path.isAbsolute(completing) and pos_context != .import_string_literal) {
        try search_paths.append(builder.arena, completing);
    } else if (pos_context == .cinclude_string_literal) {
        if (!DocumentStore.supports_build_system) return;
        _ = store.collectIncludeDirs(builder.arena, builder.orig_handle, &search_paths) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                log.err("failed to resolve include paths: {}", .{err});
                return;
            },
        };
    } else blk: {
        const document_path = builder.orig_handle.uri.toFsPath(builder.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedScheme => break :blk,
        };
        try search_paths.append(builder.arena, std.Io.Dir.path.dirname(document_path).?);
    }

    for (search_paths.items) |path| {
        if (!std.Io.Dir.path.isAbsolute(path)) continue;
        const dir_path = if (std.Io.Dir.path.isAbsolute(completing)) path else try std.Io.Dir.path.join(builder.arena, &.{ path, completing });

        var iterable_dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer iterable_dir.close(io);
        var it = iterable_dir.iterateAssumeFirstIteration();

        while (it.next(io)) |opt_entry| {
            const entry = opt_entry orelse break;
            const expected_extension = switch (pos_context) {
                .import_string_literal => ".zig",
                .cinclude_string_literal => ".h",
                .embedfile_string_literal => null,
                .string_literal => null,
                else => unreachable,
            };
            switch (entry.kind) {
                .file => if (expected_extension) |expected| {
                    const actual_extension = std.Io.Dir.path.extension(entry.name);
                    if (!std.mem.eql(u8, actual_extension, expected)) continue;
                },
                .directory => {},
                else => continue,
            }

            const label = try builder.arena.dupe(u8, entry.name);
            const insert_text = if (entry.kind == .directory)
                if (next_separator_index == null)
                    try std.fmt.allocPrint(builder.arena, "{s}/", .{entry.name})
                else
                    label
            else
                label;

            const score: usize = if (entry.kind == .file) 6 else 5;
            const item_insert_range = if (entry.kind == .file and
                expected_extension != null and
                std.mem.endsWith(u8, source[insert_loc.start..replace_loc.end], expected_extension.?))
                replace_range
            else
                insert_range;

            try builder.completions.append(builder.arena, .{
                .label = label,
                .kind = if (entry.kind == .file) .File else .Folder,
                .detail = if (pos_context == .cinclude_string_literal) path else null,
                .textEdit = createTextEdit(builder, .{ .newText = insert_text, .insert = item_insert_range, .replace = replace_range }),
                .sortText = try generateSortText(builder.arena, score, label),
            });
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        }
    }
}

fn completeMemberNameString(builder: *Builder) Analyser.Error!bool {
    const info = try member_names.context(builder.analyser, builder.orig_handle, builder.source_index) orelse return false;
    const source = builder.orig_handle.tree.source;
    const insert = offsets.locToRange(source, .{ .start = info.content.start, .end = builder.source_index }, builder.server.offset_encoding);
    const replace = offsets.locToRange(source, info.content, builder.server.offset_encoding);
    for (try member_names.collect(builder.analyser, builder.orig_handle, info)) |member| {
        const encoded = try std.fmt.allocPrint(builder.arena, "{f}", .{std.zig.fmtString(member.name)});
        try builder.completions.append(builder.arena, .{
            .label = member.name,
            .kind = if (member.is_field) .Field else .Constant,
            .textEdit = createTextEdit(builder, .{ .newText = encoded, .insert = insert, .replace = replace }),
        });
    }
    return true;
}

pub fn completionAtIndex(
    server: *Server,
    analyser: *Analyser,
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    source_index: usize,
) Analyser.Error!?types.completion.List {
    // The position context is a pure function of the tree and cursor; compute
    // it once for the regular completion and the recovery decision below.
    const pos_context = if (handle.tree.errors.len == 0)
        null
    else
        try Analyser.getPositionContext(arena, &handle.tree, source_index, false);
    const regular_completion = try completionAtIndexInternal(server, analyser, arena, handle, source_index, false, pos_context);
    if (handle.tree.errors.len == 0) return regular_completion;

    const following_source = std.mem.trimStart(u8, handle.tree.source[source_index..], " \t\r\n");
    const missing_callee = (pos_context.? == .enum_literal or pos_context.? == .field_access) and std.mem.startsWith(u8, following_source, "(");
    if ((regular_completion == null or pos_context.? == .var_access or pos_context.? == .empty or missing_callee) and
        (source_index == 0 or !offsets.isSymbolChar(handle.tree.source[source_index - 1])) and
        (source_index == handle.tree.source.len or !offsets.isSymbolChar(handle.tree.source[source_index])))
    {
        switch (pos_context.?) {
            .field_access, .enum_literal, .var_access, .empty => {
                if (try completionWithIdentifierSnapshot(server, arena, handle, source_index)) |completed| return completed;
            },
            else => {},
        }
    }
    const call_result_field_access = switch (pos_context.?) {
        .field_access => |loc| std.mem.indexOfScalar(u8, offsets.locToSlice(handle.tree.source, loc), ')') != null,
        else => false,
    };
    if (regular_completion != null and
        pos_context.? != .var_access and
        pos_context.? != .empty and
        !call_result_field_access)
    {
        return regular_completion;
    }

    const recovered_completion = try completionWithPrefixSnapshot(server, arena, handle, source_index);
    if (regular_completion == null) return recovered_completion;

    return try mergeCompletionLists(
        arena,
        if (call_result_field_access) recovered_completion else regular_completion,
        if (call_result_field_access) regular_completion else recovered_completion,
    );
}

fn completionAtIndexInternal(
    server: *Server,
    analyser: *Analyser,
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    source_index: usize,
    recovering_identifier: bool,
    /// Position context already computed for this tree and cursor.
    pos_context_override: ?Analyser.PositionContext,
) Analyser.Error!?types.completion.List {
    std.debug.assert(source_index <= handle.tree.source.len);

    var builder: Builder = .{
        .server = server,
        .analyser = analyser,
        .arena = arena,
        .orig_handle = handle,
        .source_index = source_index,
        .recovering_identifier = recovering_identifier,
        .completions = .empty,
        .use_snippets = server.config_manager.config.enable_snippets and server.client_capabilities.supports_snippets,
    };
    const source = handle.tree.source;

    const line_until_index = offsets.lineSliceUntilIndex(source, source_index);

    if (line_until_index.len == 0 or std.zig.isValidId(line_until_index)) {
        try populateSnippedCompletions(&builder, .top_level);
        return .{ .isIncomplete = false, .items = builder.completions.items() };
    }

    const pos_context = pos_context_override orelse
        try Analyser.getPositionContext(arena, &handle.tree, source_index, false);
    switch (pos_context) {
        .builtin => try completeBuiltin(&builder),
        .var_access => if (errorAccessLocAtIndex(&handle.tree, source_index)) |loc|
            try completeError(&builder, loc)
        else
            try completeGlobal(&builder),
        .empty => try completeGlobal(&builder),
        .field_access => |loc| try completeFieldAccess(&builder, loc),
        .enum_literal => |loc| try completeDot(&builder, loc),
        .error_access => |loc| try completeError(&builder, loc),
        .label_access, .label_decl => try completeLabel(&builder),
        .import_string_literal,
        .cinclude_string_literal,
        .embedfile_string_literal,
        => try completeFileSystemStringLiteral(&builder, pos_context),
        .string_literal => if (!try completeMemberNameString(&builder)) try completeFileSystemStringLiteral(&builder, pos_context),
        .test_doctest_name => {
            builder.use_snippets = false;
            try completeGlobal(&builder);
        },
        else => return null,
    }

    const completions = builder.completions.items();
    if (completions.len == 0) return null;

    // Both edits start at the identifier; the builder caches the conversion
    // so wide field lists can share it.
    const ranges = builder.completionRanges();
    const insert_range = ranges.insert;
    const replace_range = ranges.replace;

    // The edit ranges are shared by every item; validate them once instead of
    // repeating the assertions (and the client-capability branch) per item.
    std.debug.assert(insert_range.start.line == insert_range.end.line);
    std.debug.assert(replace_range.start.line == replace_range.end.line);
    std.debug.assert(offsets.orderPosition(insert_range.start, replace_range.start) == .eq);
    std.debug.assert(insert_range.end.character <= replace_range.end.character);
    const supports_insert_replace = server.client_capabilities.supports_completion_insert_replace_support;

    var sort_text_buffer: SortTextBuffer = .{ .allocator = arena };
    // Items finished by the dot completion pass already carry their edit,
    // detail, and sort text; skip them when they cover the whole list.
    const response_start: usize = if (builder.prepared_completion_end) |end|
        (if (end == completions.len) end else 0)
    else
        0;
    for (completions[response_start..]) |*item| {
        if (item.textEdit == null) {
            const new_text = item.insertText orelse item.label;
            item.textEdit = if (supports_insert_replace)
                .{ .insert_replace_edit = .{
                    .newText = new_text,
                    .insert = insert_range,
                    .replace = replace_range,
                } }
            else
                .{ .text_edit = .{ .newText = new_text, .range = insert_range } };
        }
        item.insertText = null;
        // https://github.com/microsoft/language-server-protocol/issues/898#issuecomment-593968008
        item.filterText = item.filterText orelse item.label;

        if (item.detail) |det| {
            if (det.len > server.client_capabilities.max_detail_length) {
                item.detail = det[0..server.client_capabilities.max_detail_length];
            }
        }

        if (item.sortText == null) {
            const score = itemSortScore(item);
            const text = try sort_text_buffer.reserve(sortTextLength(score, item.label));
            writeSortText(text, score, item.label);
            item.sortText = text;
        }
    }

    return .{ .isIncomplete = false, .items = completions };
}

/// Fill an empty expression/member slot so the AST keeps lexical scopes,
/// switch captures, chained accesses, and declaration-literal calls intact.
fn completionWithIdentifierSnapshot(
    server: *Server,
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    source_index: usize,
) Analyser.Error!?types.completion.List {
    const cache = try cachedSnapshotTree(server, .identifier, handle, source_index, true) orelse return null;

    var snapshot = DocumentStore.Handle.initAnalysisSnapshot(handle, cache.tree);
    snapshot.document_scope_override = &cache.scope;
    snapshot.line_starts = cache.line_starts;
    defer snapshot.deinitAnalysisSnapshot(server.allocator);
    var analyser = server.initAnalyser(arena, &snapshot);
    defer analyser.deinit();

    const result = try completionAtIndexInternal(server, &analyser, arena, &snapshot, source_index + recovery.identifier_placeholder.len, true, null) orelse return null;
    recovery.restoreIdentifierRanges(@constCast(result.items), offsets.indexToPositionIndexed(cache.line_starts, cache.source, source_index, server.offset_encoding));
    return result;
}

const SnapshotKind = enum { identifier, prefix };

/// Parse a recovery source, reusing the previous parse while the document
/// bytes and cursor stay unchanged. Repeated completion requests at one
/// position otherwise re-parse the whole file every time.
fn cachedSnapshotTree(
    server: *Server,
    kind: SnapshotKind,
    handle: *DocumentStore.Handle,
    source_index: usize,
    reject_errors: bool,
) Analyser.Error!?*Server.CompletionSnapshotCache {
    const cache_ptr = switch (kind) {
        .identifier => &server.completion_identifier_snapshot,
        .prefix => &server.completion_prefix_snapshot,
    };
    const source_hash = handle.getSourceHash();
    if (cache_ptr.*) |*cache| {
        if (cache.handle == handle and cache.source_index == source_index and cache.source_hash == source_hash) {
            return cache;
        }
        cache.tree.deinit(server.allocator);
        server.allocator.free(cache.source);
        server.allocator.free(cache.line_starts);
        cache.scope.deinit(server.allocator);
        cache_ptr.* = null;
    }
    const source: [:0]const u8 = switch (kind) {
        .identifier => try recovery.createIdentifierSource(server.allocator, handle.tree.source, source_index),
        .prefix => blk: {
            // The prefix builder uses arena-style scratch allocations; keep
            // them in a temporary arena and copy the result for the cache.
            var scratch: std.heap.ArenaAllocator = .init(server.allocator);
            defer scratch.deinit();
            const built = try recovery.createPrefixSource(scratch.allocator(), handle.tree.source, source_index);
            break :blk try server.allocator.dupeZ(u8, built);
        },
    };
    const line_starts = offsets.lineStarts(server.allocator, source) catch |err| {
        server.allocator.free(source);
        return err;
    };
    var tree = Ast.parse(server.allocator, source, .zig) catch |err| {
        server.allocator.free(line_starts);
        server.allocator.free(source);
        return err;
    };
    if (reject_errors and tree.errors.len != 0) {
        tree.deinit(server.allocator);
        server.allocator.free(line_starts);
        server.allocator.free(source);
        return null;
    }
    cache_ptr.* = .{
        .handle = handle,
        .source_index = source_index,
        .source_hash = source_hash,
        .source = source,
        .tree = tree,
        .line_starts = line_starts,
    };
    return &cache_ptr.*.?;
}

/// The Zig parser can lose the current scope when valid tokens after an
/// incomplete expression are interpreted as part of that expression. Parse a
/// cursor-prefix snapshot so those future tokens cannot corrupt completion.
fn completionWithPrefixSnapshot(
    server: *Server,
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    source_index: usize,
) Analyser.Error!?types.completion.List {
    const prefix_cache = try cachedSnapshotTree(server, .prefix, handle, source_index, false) orelse return null;

    var prefix_handle = DocumentStore.Handle.initAnalysisSnapshot(handle, prefix_cache.tree);
    prefix_handle.document_scope_override = &prefix_cache.scope;
    prefix_handle.line_starts = prefix_cache.line_starts;
    defer prefix_handle.deinitAnalysisSnapshot(server.allocator);
    var prefix_analyser = server.initAnalyser(arena, &prefix_handle);
    defer prefix_analyser.deinit();

    return try completionAtIndexInternal(server, &prefix_analyser, arena, &prefix_handle, source_index, false, null);
}

fn mergeCompletionLists(
    arena: std.mem.Allocator,
    preferred: ?types.completion.List,
    fallback: ?types.completion.List,
) error{OutOfMemory}!?types.completion.List {
    if (preferred == null) return fallback;
    if (fallback == null) return preferred;

    var completions: Completions = .empty;
    try completions.appendSlice(arena, preferred.?.items);
    for (fallback.?.items) |item| {
        if (completions.contains(arena, item.label)) continue;
        try completions.append(arena, item);
    }
    return .{
        .isIncomplete = preferred.?.isIncomplete or fallback.?.isIncomplete,
        .items = completions.items(),
    };
}

fn callExpressionBeforeAssignment(tree: *const Ast, equal_token: Ast.TokenIndex) bool {
    if (equal_token == 0 or tree.tokenTag(equal_token - 1) != .r_paren) return false;

    var token = equal_token - 1;
    var depth: usize = 0;
    while (true) : (token -= 1) {
        switch (tree.tokenTag(token)) {
            .r_paren => depth += 1,
            .l_paren => {
                depth -= 1;
                if (depth == 0) break;
            },
            else => {},
        }
        if (token == 0) return false;
    }

    while (token != 0) {
        token -= 1;
        switch (tree.tokenTag(token)) {
            .colon => return false,
            .semicolon, .l_brace, .r_brace, .equal, .comma => return true,
            else => {},
        }
    }
    return true;
}

// <--------------------------------------------------------------------------->
//               completions/enum_literal.zig staging area
// <--------------------------------------------------------------------------->

const EnumLiteralContext = struct {
    const Likely = enum {
        /// `mye: Enum = .`, `abc.field = .`, `f(.{.field = .`
        enum_literal,
        /// Same as above, but`f() = .` or `identifier.f() = .` are ignored, ie lhs of `=` is a fn call
        enum_assignment,
        /// `return .`
        enum_return,
        /// `break .` or `break :blk .`
        enum_break,
        /// `continue :blk .`
        enum_continue,
        // `==`, `!=`
        enum_comparison,
        /// the enum is a fn arg, eg `f(.`
        enum_arg,
        /// `S{.`, `var s:S = .{.`, `f(.{.` or `a.f(.{.`
        struct_field,
        /// A declaration literal used as an array element, e.g. `[_]S{ .init() }`.
        decl_literal,
        switch_case,
        invalid,

        fn allowsDeclLiterals(likely: Likely) bool {
            return switch (likely) {
                .enum_assignment,
                .enum_return,
                .enum_break,
                .enum_continue,
                .enum_arg,
                .decl_literal,
                => true,
                else => false,
            };
        }
    };
    likely: Likely,
    type_info: union(enum) {
        identifier_token_index: Ast.TokenIndex,
        expr_node_index: Ast.Node.Index,
    } = .{ .identifier_token_index = 0 },
    fn_arg_index: usize = 0,
    need_ret_type: bool = false,
};

fn getEnumLiteralContext(
    tree: *const Ast,
    dot_token_index: Ast.TokenIndex,
    nodes: []const Ast.Node.Index,
) ?EnumLiteralContext {
    // Allow using `1.` (parser workaround)
    var token_index = if (tree.tokenTag(dot_token_index - 1) == .number_literal)
        (dot_token_index - 2)
    else if (tree.tokenTag(dot_token_index - 1) == .keyword_try)
        (dot_token_index - 2)
    else
        (dot_token_index - 1);
    if (token_index == 0) return null;

    var dot_context: EnumLiteralContext = .{ .likely = .enum_literal };

    switch (tree.tokenTag(token_index)) {
        .equal => {
            const equal_token = token_index;
            token_index -= 1;
            if (callExpressionBeforeAssignment(tree, equal_token)) {
                dot_context.likely = .invalid;
                return dot_context;
            }
            dot_context.need_ret_type = tree.tokenTag(token_index) == .r_paren;
            dot_context.likely = .enum_assignment;
            dot_context.type_info = .{ .identifier_token_index = token_index };
        },
        .keyword_return => {
            dot_context.type_info = .{ .expr_node_index = getReturnTypeNode(tree, nodes) orelse return null };
            dot_context.likely = .enum_return;
        },
        .keyword_break => {
            const i = ast.indexOfBreakTarget(tree, nodes, null) orelse return null;
            dot_context = getEnumLiteralContext(tree, tree.firstToken(nodes[i]), nodes[i + 1 ..]) orelse return null;
            dot_context.likely = .enum_break;
        },
        .identifier => {
            if (tree.isTokenPrecededByTags(token_index, &.{ .keyword_break, .colon })) {
                const break_label = tree.tokenSlice(token_index);
                const i = ast.indexOfBreakTarget(tree, nodes, break_label) orelse return null;
                dot_context = getEnumLiteralContext(tree, tree.firstToken(nodes[i]), nodes[i + 1 ..]) orelse return null;
                dot_context.likely = .enum_break;
            } else if (tree.isTokenPrecededByTags(token_index, &.{ .keyword_continue, .colon })) {
                const continue_label = tree.tokenSlice(token_index);
                const ancestor_switch = for (nodes) |node| {
                    if (tree.fullSwitch(node)) |switch_node| {
                        const switch_label_token = switch_node.label_token orelse continue;
                        const switch_label = tree.tokenSlice(switch_label_token);
                        if (std.mem.eql(u8, continue_label, switch_label)) {
                            break switch_node;
                        }
                    }
                } else {
                    return null;
                };
                dot_context.type_info = .{ .expr_node_index = ancestor_switch.ast.condition };
                dot_context.likely = .enum_continue;
            }
        },
        .equal_equal, .bang_equal => {
            token_index -= 1;
            dot_context.likely = .enum_comparison;
            dot_context.type_info = .{ .identifier_token_index = token_index };
        },
        .l_brace, .comma, .l_paren => {
            dot_context = getSwitchOrStructInitContext(tree, dot_token_index, nodes) orelse return null;
        },
        else => return null,
    }
    return dot_context;
}

/// Looks for an identifier that can be passed to `collectContainerNodes()`
/// Returns the token index of the identifier
/// If the identifier is a `fn_name`, `fn_arg_index` is the index of the fn's param
fn getSwitchOrStructInitContext(
    tree: *const Ast,
    dot_index: Ast.TokenIndex,
    nodes: []const Ast.Node.Index,
) ?EnumLiteralContext {
    // at least 3 tokens should be present, `x{.`
    if (dot_index < 2) return null;
    // pedantic check (can be removed if the "generic exit" conditions below are made to cover more/all cases)
    if (tree.tokenTag(dot_index) != .period) return null;
    var upper_index = dot_index - 1;
    // This prevents completions popping up for `x{.field.`
    if (tree.tokenTag(upper_index) == .identifier) return null;
    // This prevents completions popping up for `x{.field = .`, ie it would suggest `field` again
    // in this case `fn completeDot` would still provide enum completions
    if (tree.tokenTag(upper_index) == .equal) return null;

    var likely: EnumLiteralContext.Likely = .struct_field;

    var fn_arg_index: usize = 0;
    var need_ret_type: bool = false;

    // The following logic is weird because we assume at least one .l_brace and/or .l_paren
    // => a couple of helpful constants:
    const even = 1; // we haven't found an opening brace or paren so the count is even
    const one_opening = 0; // an unmatched opening brace or paren makes the depth 0

    // look for .identifier followed by .l_brace, skipping matches at braces_depth 'even'+
    var braces_depth: i32 = even;
    var parens_depth: i32 = even;
    find_identifier: while (upper_index > 0) : (upper_index -= 1) {
        switch (tree.tokenTag(upper_index)) {
            .r_brace => braces_depth += 1,
            .l_brace => {
                braces_depth -= 1;
                if (braces_depth != one_opening) continue;
                upper_index -= 1;
                switch (tree.tokenTag(upper_index)) {
                    // `S{.`
                    .identifier => break :find_identifier,
                    // anon struct init `.{.`
                    .period => {
                        if (upper_index < 3) return null;
                        upper_index -= 1;
                        if (tree.tokenTag(upper_index) == .ampersand) upper_index -= 1; // `&.{.`
                        switch (tree.tokenTag(upper_index)) {
                            .keyword_break => { // `break .{.`
                                const i = ast.indexOfBreakTarget(tree, nodes, null) orelse return null;
                                upper_index = tree.firstToken(nodes[i]);
                                upper_index -= 1;
                            },
                            .identifier => {
                                if (tree.isTokenPrecededByTags(upper_index, &.{ .keyword_break, .colon })) { // `break :blk .{.`
                                    const break_label = tree.tokenSlice(upper_index);
                                    const i = ast.indexOfBreakTarget(tree, nodes, break_label) orelse return null;
                                    upper_index = tree.firstToken(nodes[i]);
                                    upper_index -= 1;
                                } else if (tree.isTokenPrecededByTags(upper_index, &.{ .keyword_continue, .colon })) { // `continue :blk .{.`
                                    const continue_label = tree.tokenSlice(upper_index);
                                    const ancestor_switch = for (nodes) |node| {
                                        if (tree.fullSwitch(node)) |switch_node| {
                                            const switch_label_token = switch_node.label_token orelse continue;
                                            const switch_label = tree.tokenSlice(switch_label_token);
                                            if (std.mem.eql(u8, continue_label, switch_label)) {
                                                break switch_node;
                                            }
                                        }
                                    } else {
                                        return null;
                                    };
                                    return .{
                                        .likely = likely,
                                        .type_info = .{ .expr_node_index = ancestor_switch.ast.condition },
                                        .fn_arg_index = fn_arg_index,
                                        .need_ret_type = need_ret_type,
                                    };
                                }
                            },
                            else => {},
                        }
                        if (tree.tokenTag(upper_index) == .equal) { // `= .{.`
                            upper_index -= 1; // eat the `=`
                            switch (tree.tokenTag(upper_index)) {
                                .identifier, // `const s: S = .{.`, `S{.name = .`
                                .period_asterisk, //  `s.* = .{.`
                                => break :find_identifier,
                                .r_paren => {
                                    need_ret_type = true;
                                    var token_index = upper_index -| 1;
                                    var nested_parens_depth: u32 = 1;
                                    while (token_index > 0) : (token_index -= 1) {
                                        switch (tree.tokenTag(token_index)) {
                                            .r_paren => nested_parens_depth += 1,
                                            .l_paren => {
                                                nested_parens_depth -= 1;
                                                if (nested_parens_depth == 0) {
                                                    if (tree.tokenTag(token_index - 1) != .identifier) return null;
                                                    upper_index = token_index - 1;
                                                    break :find_identifier;
                                                }
                                            },
                                            else => {},
                                        }
                                    }
                                    return null;
                                },
                                else => return null,
                            }
                        }
                        if (tree.tokenTag(upper_index) == .keyword_return) { // `return .{.`
                            return .{
                                .likely = likely,
                                .type_info = .{ .expr_node_index = getReturnTypeNode(tree, nodes) orelse return null },
                                .fn_arg_index = fn_arg_index,
                                .need_ret_type = need_ret_type,
                            };
                        }
                        // We never return from this branch/condition to the `find_identifier: while ..` loop, so reset and reuse these
                        fn_arg_index = 0;
                        braces_depth = even; // not actually looking for/expecting an uneven number of braces, just making use of the helpful const
                        parens_depth = even;
                        while (upper_index > 0) : (upper_index -= 1) {
                            switch (tree.tokenTag(upper_index)) {
                                .r_brace => braces_depth += 1,
                                .l_brace => {
                                    braces_depth -= 1;
                                    if (braces_depth == one_opening) return null;
                                },
                                .r_paren => parens_depth += 1,
                                .l_paren => {
                                    parens_depth -= 1;
                                    if (parens_depth == one_opening and switch (tree.tokenTag(upper_index - 1)) {
                                        .identifier,
                                        .builtin,
                                        => true,
                                        else => false,
                                    }) {
                                        upper_index -= 1;
                                        break :find_identifier;
                                    }
                                },
                                .comma => if (braces_depth == even and parens_depth == even) { // those only matter when outside of braces and before final '('
                                    fn_arg_index += 1;
                                },
                                .semicolon => return null, // generic exit; maybe also .keyword_(var/const)
                                else => {},
                            }
                        }
                        return null;
                    },
                    // The opening brace is preceded by a r_paren => evaluate
                    .r_paren => {
                        need_ret_type = true;
                        if (upper_index < 1) return null;
                        var token_index = upper_index - 1; // if `switch` we need the last token of the condition
                        parens_depth = even;
                        // Walk backwards counting parens until one_opening then check the preceding token's tag
                        while (token_index > 0) : (token_index -= 1) {
                            switch (tree.tokenTag(token_index)) {
                                .r_paren => parens_depth += 1,
                                .l_paren => {
                                    parens_depth -= 1;
                                    if (parens_depth == one_opening)
                                        switch (tree.tokenTag(token_index - 1)) {
                                            .keyword_switch => {
                                                likely = .switch_case;
                                                upper_index -= 1; // eat the switch's .r_paren
                                                break :find_identifier;
                                            },
                                            .identifier,
                                            // .builtin, // `@f(){.`
                                            => {
                                                upper_index = token_index - 1; // the fn name
                                                break :find_identifier;
                                            },
                                            else => return null,
                                        };
                                },
                                .semicolon => return null,
                                else => {},
                            }
                        }
                    },
                    else => return null,
                }
            },
            // We're fishing for a `f(some, other{}, .<cursor>enum)`
            .r_paren => parens_depth += 1,
            .l_paren => {
                parens_depth -= 1;
                if (parens_depth != one_opening) continue;
                if (braces_depth != even) return null;
                upper_index -= 1;
                switch (tree.tokenTag(upper_index)) {
                    // `f(.`
                    .identifier,
                    .builtin,
                    .keyword_addrspace,
                    .keyword_callconv,
                    => {
                        likely = .enum_arg;
                        break :find_identifier;
                    },
                    else => return null,
                }
            },
            .comma => if (braces_depth == even and parens_depth == even) { // those only matter when outside of braces and before final '('
                fn_arg_index += 1;
            },
            // Have we arrived at an .identifier matching the criteria?
            .identifier => switch (tree.tokenTag(upper_index + 1)) {
                .l_brace => if (braces_depth == one_opening) break :find_identifier, // `S{.`
                .l_paren => if (braces_depth == even and parens_depth == one_opening) { // `f(.`
                    likely = .enum_arg;
                    break :find_identifier;
                },
                else => {},
            },
            // Exit conditions; generic exit, maybe also .keyword_(var/const)
            .semicolon => if (braces_depth < even) return null, // the braces_depth check handles switch case blocks, ie `.a => {..;}, .`
            else => {},
        }
    }
    // Token zero is a valid type anchor for an initializer at the beginning of
    // a file. Only treat it as an exhausted search when it is not an identifier.
    if (upper_index == 0 and tree.tokenTag(upper_index) != .identifier) return null;

    return .{
        .likely = likely,
        .type_info = .{ .identifier_token_index = upper_index },
        .fn_arg_index = fn_arg_index,
        .need_ret_type = need_ret_type,
    };
}

fn getReturnTypeNode(tree: *const Ast, nodes: []const Ast.Node.Index) ?Ast.Node.Index {
    var func_buf: [1]Ast.Node.Index = undefined;
    for (nodes) |node| {
        const func = tree.fullFnProto(&func_buf, node) orelse continue;
        return func.ast.return_type.unwrap();
    }
    return null;
}

fn hasFieldAssignmentAtCursor(builder: *Builder) bool {
    const tree = &builder.orig_handle.tree;
    return switch (offsets.sourceIndexToTokenIndex(tree, builder.source_index)) {
        .none => |data| if (data.right) |right| tree.tokenTag(right) == .equal else false,
        .one => |token| token + 1 < tree.tokens.len and tree.tokenTag(token + 1) == .equal,
        .between => |data| tree.tokenTag(data.right) == .equal,
    };
}

/// Given a Type that is a container, adds it's `.container_field*`s to completions
fn collectContainerFields(
    builder: *Builder,
    likely: EnumLiteralContext.Likely,
    container: Analyser.Type,
    omit_members: std.BufSet,
) Analyser.Error!void {
    if ((likely == .enum_comparison or likely == .switch_case) and
        !container.isEnumType(builder.analyser) and
        !container.isTaggedUnion())
    {
        return;
    }

    const info = switch (container.data) {
        .container => |info| info,
        .ip_index => |payload| {
            if (likely != .struct_field) return;
            const type_index = if (container.is_type_val) payload.index orelse return else payload.type;
            const fields = builder.analyser.generatedFields(type_index) orelse return;
            for (fields) |field| {
                if (omit_members.contains(field.name)) continue;
                const detail = if (field.alignment != 0)
                    try std.fmt.allocPrint(builder.arena, "align({d}) {s}", .{
                        field.alignment,
                        try field.ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = false }),
                    })
                else
                    try field.ty.stringifyTypeVal(builder.analyser, .{ .truncate_container_decls = false });
                try builder.completions.append(builder.arena, .{
                    .label = field.name,
                    .kind = .Field,
                    .detail = detail,
                    .insertTextFormat = if (builder.use_snippets) .Snippet else .PlainText,
                    .insertText = if (builder.use_snippets and !hasFieldAssignmentAtCursor(builder))
                        try std.fmt.allocPrint(builder.arena, "{f} = $0", .{Analyser.fmtEscapedSnippet(field.name)})
                    else
                        field.name,
                    .sortText = try generateSortText(builder.arena, kindToSortScore(.Field), field.name),
                });
            }
            return;
        },
        else => return,
    };

    const scope_handle = info.scope_handle;
    const document_scope = try scope_handle.handle.getDocumentScope();
    const scope_decls = document_scope.getScopeDeclarationsConst(scope_handle.scope);

    for (scope_decls) |decl_index| {
        const decl = document_scope.declarations.get(@intFromEnum(decl_index));
        if (decl != .ast_node) continue;
        const decl_handle: Analyser.DeclWithHandle = .{ .decl = decl, .handle = scope_handle.handle, .container_type = container };
        const maybe_resolved_ty = try decl_handle.resolveType(builder.analyser);
        const tree = &scope_handle.handle.tree;

        const name = offsets.tokenToSlice(tree, decl.nameToken(tree));
        if (omit_members.contains(name)) continue;

        switch (tree.nodeTag(decl.ast_node)) {
            .container_field_init,
            .container_field_align,
            .container_field,
            => {
                const field = tree.fullContainerField(decl.ast_node).?;

                const kind: types.completion.Item.Kind =
                    if (field.ast.tuple_like) .EnumMember else .Field;
                if (likely == .decl_literal and kind == .Field) continue;

                const insert_text, const insert_text_format: types.InsertTextFormat = insert_text: {
                    if (likely != .struct_field and likely != .enum_comparison and likely != .switch_case and kind == .Field) {
                        if (container.isTaggedUnion() and
                            maybe_resolved_ty != null and
                            maybe_resolved_ty.?.data == .ip_index and
                            maybe_resolved_ty.?.data.ip_index.type != .unknown_type and
                            builder.analyser.ip.onePossibleValue(maybe_resolved_ty.?.data.ip_index.type) != .none)
                        {
                            break :insert_text .{ name, .PlainText };
                        }

                        if (!builder.use_snippets) {
                            break :insert_text .{
                                try std.fmt.allocPrint(builder.arena, "{{ .{s} = ", .{name}),
                                .PlainText,
                            };
                        }

                        break :insert_text .{
                            try std.fmt.allocPrint(builder.arena, "{{ .{f} = $1 \\}}$0", .{Analyser.fmtEscapedSnippet(name)}),
                            .Snippet,
                        };
                    }

                    if (!builder.use_snippets)
                        break :insert_text .{ name, .PlainText };

                    if (kind == .EnumMember or likely == .enum_comparison or likely == .switch_case)
                        break :insert_text .{ name, .PlainText };

                    if (hasFieldAssignmentAtCursor(builder))
                        break :insert_text .{ name, .PlainText };

                    break :insert_text .{
                        try std.fmt.allocPrint(builder.arena, "{f} = ", .{Analyser.fmtEscapedSnippet(name)}),
                        .Snippet,
                    };
                };

                var score = kindToSortScore(kind);

                const detail = detail: {
                    const type_str = if (maybe_resolved_ty) |ty|
                        try ty.stringifyTypeOf(builder.analyser, .{ .truncate_container_decls = false })
                    else if (field.ast.type_expr.unwrap()) |type_expr| typ: {
                        const type_str = offsets.nodeToSlice(tree, type_expr);
                        if (std.mem.eql(u8, name, type_str) and kind == .EnumMember) break :detail null;
                        break :typ type_str;
                    } else break :detail null;
                    if (field.ast.value_expr.unwrap()) |value_expr| {
                        if (kind == .Field) score += 1;
                        const value_str = offsets.nodeToSlice(tree, value_expr);
                        break :detail try std.fmt.allocPrint(builder.arena, "{s} = {s}", .{ type_str, value_str });
                    } else {
                        break :detail try std.fmt.allocPrint(builder.arena, "{s}", .{type_str});
                    }
                };

                try builder.completions.append(builder.arena, .{
                    .label = name,
                    .kind = kind,
                    .detail = detail,
                    .insertTextFormat = insert_text_format,
                    .insertText = insert_text,
                    .sortText = try generateSortText(builder.arena, score, name),
                });
            },
            .global_var_decl,
            .local_var_decl,
            .simple_var_decl,
            .aligned_var_decl,
            => {
                if (container.data != .container) continue;
                if (!likely.allowsDeclLiterals()) continue;
                // decl literal
                var expected_ty = maybe_resolved_ty orelse continue;
                expected_ty = try expected_ty.typeOf(builder.analyser);
                expected_ty = expected_ty.resolveDeclLiteralResultType();
                if (expected_ty.data != .container) continue;
                if (!expected_ty.data.container.scope_handle.eql(container.data.container.scope_handle)) continue;
                try declToCompletion(builder, decl_handle);
            },
            .fn_proto,
            .fn_proto_multi,
            .fn_proto_one,
            .fn_proto_simple,
            .fn_decl,
            => {
                if (container.data != .container) continue;
                if (!likely.allowsDeclLiterals()) continue;
                // decl literal
                const resolved_ty = maybe_resolved_ty orelse continue;
                var expected_ty = try builder.analyser.resolveReturnType(resolved_ty) orelse continue;
                expected_ty = expected_ty.resolveDeclLiteralResultType();
                if (expected_ty.data != .container) continue;
                if (!expected_ty.data.container.scope_handle.eql(container.data.container.scope_handle)) continue;
                const completion_item = try functionTypeCompletion(builder, name, container, true, resolved_ty, resolved_ty) orelse continue;
                try builder.completions.append(builder.arena, completion_item);
            },
            else => {},
        }
    }
}

/// Resolves `identifier`/`path.to.identifier` at `source_index`
/// If the `identifier` is a container `fn_arg_index` is unused
/// If the `identifier` is a `fn_name`/`identifier.fn_name`, tries to resolve
///         `fn_name`'s `fn_arg_index`'s param type
fn collectContainerNodes(
    builder: *Builder,
    handle: *DocumentStore.Handle,
    dot_context: EnumLiteralContext,
) Analyser.Error![]Analyser.Type {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const gpa = builder.analyser.gpa;

    var types_with_handles: Analyser.Type.ArraySet = .empty;
    const token_index = switch (dot_context.type_info) {
        .identifier_token_index => |token| token,
        .expr_node_index => |node| {
            if (try builder.analyser.resolveTypeOfNode(.of(node, handle))) |resolved| {
                const ty = if (resolved.data == .enum_value)
                    try resolved.data.enum_value.enum_type.instanceTypeVal(builder.analyser) orelse resolved
                else
                    resolved;
                _ = try ty.getAllTypesWithHandlesArraySet(builder.analyser, &types_with_handles);
            }
            return types_with_handles.keys();
        },
    };
    const source_index = offsets.tokenToLoc(&handle.tree, token_index).end;
    const nodes = try ast.nodesOverlappingIndexIncludingParseErrors(gpa, &handle.tree, source_index);
    defer gpa.free(nodes);

    switch (handle.tree.nodeTag(nodes[0])) {
        .field_access => {
            if (try builder.analyser.resolveTypeOfNode(.of(nodes[0], handle))) |resolved| {
                var ty = try builder.analyser.specializeFunctionTypeAtCallPrefix(
                    handle,
                    builder.source_index,
                    offsets.nodeToLoc(&handle.tree, nodes[0]),
                    dot_context.fn_arg_index,
                    resolved,
                );
                ty = if (dot_context.need_ret_type)
                    try builder.analyser.specializeFunctionTypeAtCall(handle, source_index -| 1, null, resolved)
                else
                    ty;
                try collectFieldAccessTypes(builder, dot_context, ty, &types_with_handles);
                return types_with_handles.keys();
            }
        },
        else => {},
    }

    if (nodes.len > 1) {
        switch (handle.tree.nodeTag(nodes[1])) {
            .global_var_decl,
            .local_var_decl,
            .simple_var_decl,
            .aligned_var_decl,
            => {
                const var_decl = handle.tree.fullVarDecl(nodes[1]).?;
                if (nodes[0].toOptional() == var_decl.ast.type_node) {
                    if (try builder.analyser.resolveTypeOfNode(.of(nodes[0], handle))) |ty| {
                        _ = try ty.getAllTypesWithHandlesArraySet(builder.analyser, &types_with_handles);
                        return types_with_handles.keys();
                    }
                }
            },
            else => {},
        }
    }

    const position_context = try Analyser.getPositionContext(builder.arena, &handle.tree, source_index, false);
    switch (position_context) {
        .var_access => |loc| try collectVarAccessContainerNodes(builder, handle, loc, dot_context, &types_with_handles),
        .field_access => |loc| try collectFieldAccessContainerNodes(builder, handle, loc, dot_context, &types_with_handles),
        .enum_literal => |loc| try collectEnumLiteralContainerNodes(builder, handle, loc, nodes, &types_with_handles),
        .builtin => |loc| try collectBuiltinContainerNodes(builder, handle, loc, dot_context, &types_with_handles),
        .keyword => |token| try collectKeywordFnContainerNodes(builder, token, dot_context, &types_with_handles),
        else => {},
    }
    return types_with_handles.keys();
}

fn resolveBuiltinFnArg(
    analyser: *Analyser,
    arg_index: usize,
    /// Includes leading `@`
    name: []const u8,
) Analyser.Error!?Analyser.Type {
    const builtin = version_data.builtins.get(name) orelse return null;
    if (arg_index >= builtin.parameters.len) return null;
    const param = builtin.parameters[arg_index];
    const colon_index = std.mem.findScalar(u8, param.signature, ':') orelse return null;
    const builtin_name = param.signature[colon_index + 2 ..];
    return analyser.instanceStdBuiltinType(builtin_name);
}

fn collectBuiltinContainerNodes(
    builder: *Builder,
    handle: *DocumentStore.Handle,
    loc: offsets.Loc,
    dot_context: EnumLiteralContext,
    types_with_handles: *Analyser.Type.ArraySet,
) Analyser.Error!void {
    const name = handle.tree.source[loc.start..loc.end];
    if (dot_context.need_ret_type) {
        const builtin = version_data.builtins.get(name) orelse return;
        var return_type = try builder.analyser.resolveLangrefType(builtin.return_type) orelse return;
        return_type = try return_type.instanceTypeVal(builder.analyser) orelse return_type;
        _ = try return_type.getAllTypesWithHandlesArraySet(builder.analyser, types_with_handles);
    } else if (try resolveBuiltinFnArg(
        builder.analyser,
        dot_context.fn_arg_index,
        name,
    )) |ty| {
        _ = try ty.getAllTypesWithHandlesArraySet(builder.analyser, types_with_handles);
    }
}

fn collectVarAccessContainerNodes(
    builder: *Builder,
    handle: *DocumentStore.Handle,
    loc: offsets.Loc,
    dot_context: EnumLiteralContext,
    types_with_handles: *Analyser.Type.ArraySet,
) Analyser.Error!void {
    const analyser = builder.analyser;

    const symbol_name = handle.tree.source[loc.start..loc.end];
    const symbol_decl = try analyser.lookupSymbolGlobal(handle, symbol_name, loc.end) orelse {
        if (dot_context.likely == .switch_case) {
            if (try recoverCatchCaptureErrorSet(builder, handle, loc)) |error_set| {
                _ = try error_set.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
            }
        }
        return;
    };
    const result = try symbol_decl.resolveType(analyser) orelse return;
    var type_expr = try analyser.resolveDerefType(result) orelse result;
    type_expr = try analyser.specializeFunctionTypeAtCallPrefix(
        handle,
        builder.source_index,
        loc,
        dot_context.fn_arg_index,
        type_expr,
    );
    if (dot_context.need_ret_type) {
        type_expr = try analyser.specializeFunctionTypeAtCall(handle, loc.end -| 1, null, type_expr);
    }
    if (!type_expr.isFunc()) {
        _ = try type_expr.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
        return;
    }

    const info = type_expr.data.function;

    if (dot_context.likely == .enum_comparison or dot_context.need_ret_type) { // => we need f()'s return type
        var node_type = info.return_value.*;
        if (try analyser.resolveUnwrapErrorUnionType(node_type, .payload)) |unwrapped| node_type = unwrapped;
        _ = try node_type.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
        return;
    }
    const param_index = dot_context.fn_arg_index;
    if (param_index >= info.parameters.len) return;
    const param_type = info.parameters[param_index].type;
    _ = try param_type.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
}

/// Recovers the capture in a catch-expression switch when Zig's parser drops
/// the catch node after an incomplete switch case at the cursor.
fn recoverCatchCaptureErrorSet(
    builder: *Builder,
    handle: *DocumentStore.Handle,
    condition_loc: offsets.Loc,
) Analyser.Error!?Analyser.Type {
    const tree = &handle.tree;
    const condition_token = offsets.sourceIndexToTokenIndex(tree, condition_loc.start).pickPreferred(&.{.identifier}, tree) orelse return null;
    if (condition_token < 3 or
        tree.tokenTag(condition_token - 1) != .l_paren or
        tree.tokenTag(condition_token - 2) != .keyword_switch)
    {
        return null;
    }
    const switch_token = condition_token - 2;
    const capture_token: Ast.TokenIndex = switch (tree.tokenTag(switch_token - 1)) {
        .pipe => if (switch_token >= 4 and
            tree.tokenTag(switch_token - 2) == .identifier and
            tree.tokenTag(switch_token - 3) == .pipe and
            tree.tokenTag(switch_token - 4) == .keyword_catch)
            switch_token - 2
        else
            return null,
        .l_brace => if (switch_token >= 5 and
            tree.tokenTag(switch_token - 2) == .pipe and
            tree.tokenTag(switch_token - 3) == .identifier and
            tree.tokenTag(switch_token - 4) == .pipe and
            tree.tokenTag(switch_token - 5) == .keyword_catch)
            switch_token - 3
        else
            return null,
        else => return null,
    };
    const catch_token = capture_token - 2;
    const capture_name = try builder.analyser.identifierTokenName(tree, capture_token) orelse return null;
    const condition_name = try builder.analyser.identifierTokenName(tree, condition_token) orelse return null;
    if (!std.mem.eql(u8, capture_name, condition_name)) return null;

    const lhs_end = offsets.tokenToLoc(tree, catch_token - 1).end;
    const nodes = try ast.nodesOverlappingIndexIncludingParseErrors(builder.arena, tree, lhs_end -| 1);
    for (nodes) |node| {
        if (offsets.nodeToLoc(tree, node).end != lhs_end) continue;
        const lhs_type = try builder.analyser.resolveTypeOfNode(.of(node, handle)) orelse continue;
        if (try builder.analyser.resolveUnwrapErrorUnionType(lhs_type, .error_set)) |error_set| return error_set;
    }
    return null;
}

fn collectFieldAccessTypes(
    builder: *Builder,
    dot_context: EnumLiteralContext,
    ty: Analyser.Type,
    types_with_handles: *Analyser.Type.ArraySet,
) error{OutOfMemory}!void {
    const analyser = builder.analyser;

    var node_type = ty;
    // Unwrap `identifier.opt_enum_field = .` or `identifier.opt_cont_field = .{.`
    if (dot_context.likely == .enum_assignment or dot_context.likely == .struct_field) {
        if (try analyser.resolveOptionalUnwrap(node_type)) |unwrapped| node_type = unwrapped;
    }
    if (!node_type.isFunc()) {
        _ = try node_type.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
        return;
    }

    const info = node_type.data.function;

    if (dot_context.need_ret_type) { // => we need f()'s return type
        node_type = info.return_value.*;
        if (try analyser.resolveUnwrapErrorUnionType(node_type, .payload)) |unwrapped| node_type = unwrapped;
        _ = try node_type.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
        return;
    }
    const has_self_param = try analyser.hasSelfParam(node_type);
    const params = info.parameters;
    const param_index = dot_context.fn_arg_index + @intFromBool(has_self_param);
    if (param_index >= params.len) return;
    const param_type = params[param_index].type;
    _ = try param_type.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
}

fn collectFieldAccessContainerNodes(
    builder: *Builder,
    handle: *DocumentStore.Handle,
    loc: offsets.Loc,
    dot_context: EnumLiteralContext,
    types_with_handles: *Analyser.Type.ArraySet,
) Analyser.Error!void {
    const analyser = builder.analyser;
    const arena = builder.arena;

    // Compound field accesses may not end in an identifier, for example
    // `abc.method() == .` or `abc.xyz.*`. Resolve the complete expression in
    // those cases instead of trying to look up one final member declaration.
    const name_loc = offsets.identifierLocFromIndex(&handle.tree, loc.end) orelse {
        const result = try analyser.getFieldAccessType(handle, loc.end, loc) orelse return;
        const container = try analyser.resolveDerefType(result) orelse result;
        if (try analyser.resolveUnwrapErrorUnionType(container, .payload)) |unwrapped| {
            if (unwrapped.isEnumType(analyser) or unwrapped.isUnionType()) {
                _ = try unwrapped.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
                return;
            }
        }
        // if (dot_context.likely == .enum_literal and !(container.isEnumType() or container.isUnionType())) return;
        _ = try container.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
        return;
    };
    const name = offsets.locToSlice(handle.tree.source, name_loc);
    const decls = try analyser.getSymbolFieldAccesses(arena, handle, loc.end, loc, name) orelse return;
    for (decls) |decl| {
        var ty = try decl.resolveType(analyser) orelse continue;
        ty = try analyser.specializeFunctionTypeAtCallPrefix(
            handle,
            builder.source_index,
            loc,
            dot_context.fn_arg_index,
            ty,
        );
        if (dot_context.need_ret_type) {
            ty = try analyser.specializeFunctionTypeAtCall(handle, loc.end -| 1, null, ty);
        }
        try collectFieldAccessTypes(builder, dot_context, ty, types_with_handles);
    }
}

fn collectEnumLiteralContainerNodes(
    builder: *Builder,
    handle: *DocumentStore.Handle,
    loc: offsets.Loc,
    nodes: []const Ast.Node.Index,
    types_with_handles: *Analyser.Type.ArraySet,
) Analyser.Error!void {
    const analyser = builder.analyser;
    const alleged_field_name = offsets.locToSlice(handle.tree.source, offsets.identifierIndexToLoc(handle.tree.source, loc.start + 1, .name));
    const dot_index = offsets.sourceIndexToTokenIndex(&handle.tree, loc.start).pickPreferred(&.{.period}, &handle.tree) orelse return;
    const el_dot_context = getSwitchOrStructInitContext(&handle.tree, dot_index, nodes) orelse return;
    const containers = try collectContainerNodes(builder, handle, el_dot_context);
    for (containers) |container| {
        const container_instance = try container.instanceTypeVal(analyser) orelse container;
        const member_decl = try container_instance.lookupSymbol(analyser, alleged_field_name) orelse continue;
        var member_type = try member_decl.resolveType(analyser) orelse continue;
        // Unwrap `x{ .fld_w_opt_type =`
        if (try analyser.resolveOptionalUnwrap(member_type)) |unwrapped| member_type = unwrapped;
        _ = try member_type.getAllTypesWithHandlesArraySet(analyser, types_with_handles);
    }
}

fn collectKeywordFnContainerNodes(
    builder: *Builder,
    token: Ast.TokenIndex,
    dot_context: EnumLiteralContext,
    types_with_handles: *Analyser.Type.ArraySet,
) Analyser.Error!void {
    const builtin_type_name: []const u8 = name: {
        switch (builder.orig_handle.tree.tokenTag(token)) {
            .keyword_addrspace => switch (dot_context.fn_arg_index) {
                0 => break :name "AddressSpace",
                else => return,
            },
            .keyword_callconv => switch (dot_context.fn_arg_index) {
                0 => break :name "CallingConvention",
                else => return,
            },
            else => return,
        }
    };
    const ty = try builder.analyser.instanceStdBuiltinType(builtin_type_name) orelse return;
    _ = try ty.getAllTypesWithHandlesArraySet(builder.analyser, types_with_handles);
}
