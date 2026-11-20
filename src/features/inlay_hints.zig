//! Implementation of [`textDocument/inlayHint`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_inlayHint)

const std = @import("std");
const Ast = std.zig.Ast;
const log = std.log.scoped(.inlay_hint);

const DocumentStore = @import("../DocumentStore.zig");
const Analyser = @import("../analysis.zig");
const types = @import("lsp").types;
const offsets = @import("../offsets.zig");
const tracy = @import("tracy");
const ast = @import("../ast.zig");
const Config = @import("../Config.zig");

const data = @import("version_data");

/// don't show inlay hints for builtin functions whose parameter names carry no
/// meaningful information or are trivial deductible based on the builtin name.
const excluded_builtins_set: std.StaticStringMap(void) = blk: {
    @setEvalBranchQuota(2000);
    break :blk .initComptime(.{
        .{"addrSpaceCast"},
        .{"addWithOverflow"},
        .{"alignCast"},
        .{"alignOf"},
        .{"as"},
        // .{"atomicLoad"},
        // .{"atomicRmw"},
        // .{"atomicStore"},
        .{"bitCast"},
        .{"bitOffsetOf"},
        .{"bitSizeOf"},
        .{"branchHint"},
        .{"breakpoint"}, // no parameters
        // .{"mulAdd"},
        .{"byteSwap"},
        .{"bitReverse"},
        .{"offsetOf"},
        // .{"call"},
        .{"cDefine"},
        .{"cImport"},
        .{"cInclude"},
        .{"clz"},
        // .{"cmpxchgStrong"},
        // .{"cmpxchgWeak"},
        // .{"compileError"},
        .{"compileLog"}, // variadic
        .{"constCast"},
        .{"ctz"},
        .{"cUndef"},
        // .{"cVaArg"},
        // .{"cVaCopy"},
        // .{"cVaEnd"},
        // .{"cVaStart"},
        .{"divExact"},
        .{"divFloor"},
        .{"divTrunc"},
        .{"embedFile"},
        .{"enumFromInt"},
        .{"errorFromInt"},
        .{"errorName"},
        .{"errorReturnTrace"}, // no parameters
        .{"errorCast"},
        // .{"export"},
        // .{"extern"},
        // .{"field"},
        // .{"fieldParentPtr"},
        // .{"FieldType"},
        .{"floatCast"},
        .{"floatFromInt"},
        .{"frameAddress"}, // no parameters
        // .{"hasDecl"},
        // .{"hasField"},
        .{"import"},
        .{"inComptime"}, // no parameters
        .{"intCast"},
        .{"intFromBool"},
        .{"intFromEnum"},
        .{"intFromError"},
        .{"intFromFloat"},
        .{"intFromPtr"},
        .{"max"},
        // .{"memcpy"},
        // .{"memset"},
        .{"min"},
        // .{"wasmMemorySize"},
        // .{"wasmMemoryGrow"},
        .{"mod"},
        .{"mulWithOverflow"},
        // .{"panic"},
        .{"popCount"},
        // .{"prefetch"},
        .{"ptrCast"},
        .{"ptrFromInt"},
        .{"rem"},
        .{"returnAddress"}, // no parameters
        // .{"select"},
        .{"setEvalBranchQuota"},
        .{"setFloatMode"},
        .{"setRuntimeSafety"},
        // .{"shlExact"},
        // .{"shlWithOverflow"},
        // .{"shrExact"},
        // .{"shuffle"},
        .{"sizeOf"},
        // .{"splat"},
        // .{"reduce"},
        .{"src"}, // no parameters
        .{"sqrt"},
        .{"sin"},
        .{"cos"},
        .{"tan"},
        .{"exp"},
        .{"exp2"},
        .{"log"},
        .{"log2"},
        .{"log10"},
        .{"abs"},
        .{"floor"},
        .{"ceil"},
        .{"trunc"},
        .{"round"},
        .{"subWithOverflow"},
        .{"tagName"},
        .{"This"}, // no parameters
        .{"trap"}, // no parameters
        .{"truncate"},
        .{"Type"},
        .{"typeInfo"},
        .{"typeName"},
        .{"TypeOf"}, // variadic
        // .{"unionInit"},
        // .{"Vector"},
        .{"volatileCast"},
        // .{"workGroupId"},
        // .{"workGroupSize"},
        // .{"workItemId"},
    });
};

/// How a hint's source index is derived from `token_index`. Replaying a
/// cached hint recomputes the index from the token, which stays valid across
/// trivia-only edits.
pub const HintIndexKind = enum(u8) {
    token_start,
    token_end,
    previous_token_end,
};

pub const InlayHint = struct {
    index: usize,
    label: []const u8,
    kind: types.InlayHint.Kind,
    tooltip: ?types.MarkupContent,
    token_index: Ast.TokenIndex = 0,
    index_kind: HintIndexKind = .token_start,

    fn lessThan(_: void, lhs: InlayHint, rhs: InlayHint) bool {
        return lhs.index < rhs.index;
    }
};

const Builder = struct {
    arena: std.mem.Allocator,
    analyser: *Analyser,
    config: *const Config,
    handle: *DocumentStore.Handle,
    hints: std.ArrayList(InlayHint) = .empty,
    hover_kind: types.MarkupKind,

    fn appendParameterHint(
        self: *Builder,
        node_tag: Ast.Node.Tag,
        token_index: Ast.TokenIndex,
        label: []const u8,
        tooltip_text: []const u8,
        tooltip_noalias: bool,
        tooltip_comptime: bool,
    ) error{OutOfMemory}!void {
        // adding tooltip_noalias & tooltip_comptime to InlayHint should be enough
        const tooltip: ?types.MarkupContent = tooltip: {
            if (tooltip_text.len == 0) break :tooltip null;
            const prefix = if (tooltip_noalias) "noalias " else if (tooltip_comptime) "comptime " else "";

            const text = switch (self.hover_kind) {
                .markdown => try std.mem.concat(self.arena, u8, &.{ "```zig\n", prefix, tooltip_text, "\n```" }),
                .plaintext, .unknown_value => try std.mem.concat(self.arena, u8, &.{ prefix, tooltip_text }),
            };

            break :tooltip .{
                .kind = self.hover_kind,
                .value = text,
            };
        };

        const index_kind: HintIndexKind = if (node_tag == .multiline_string_literal) .previous_token_end else .token_start;
        try self.appendHint(.{
            .index = switch (index_kind) {
                .previous_token_end => offsets.tokenToLoc(&self.handle.tree, token_index - 1).end,
                else => self.handle.tree.tokenStart(token_index),
            },
            .label = try std.mem.concat(self.arena, u8, &.{ label, ":" }),
            .kind = .Parameter,
            .tooltip = tooltip,
            .token_index = token_index,
            .index_kind = index_kind,
        });
    }

    /// Grows the list by doubling, allocating without the safe-mode poison
    /// fill: every slot is written before it is read, and the arena reclaims
    /// the abandoned buffer.
    fn appendHint(self: *Builder, hint: InlayHint) error{OutOfMemory}!void {
        if (self.hints.items.len == self.hints.capacity) {
            const new_capacity = if (self.hints.capacity == 0) 64 else self.hints.capacity * 2;
            const new_items = try Analyser.allocUninitialized(InlayHint, self.arena, new_capacity);
            @memcpy(new_items[0..self.hints.items.len], self.hints.items);
            self.hints = .{ .items = new_items[0..self.hints.items.len], .capacity = new_capacity };
        }
        self.hints.appendAssumeCapacity(hint);
    }

    fn getInlayHints(self: *Builder, offset_encoding: offsets.Encoding) error{OutOfMemory}![]types.InlayHint {
        const source = self.handle.tree.source;
        const line_starts = if (offsets.isAscii(source)) try self.handle.getLineStarts() else &.{};
        return convertInlayHints(
            self.arena,
            source,
            self.hints.items,
            offset_encoding,
            line_starts,
        );
    }
};

fn convertInlayHints(
    allocator: std.mem.Allocator,
    source: []const u8,
    hints: []InlayHint,
    offset_encoding: offsets.Encoding,
    line_starts: []const usize,
) error{OutOfMemory}![]types.InlayHint {
    if (!std.sort.isSorted(InlayHint, hints, {}, InlayHint.lessThan)) {
        std.mem.sort(InlayHint, hints, {}, InlayHint.lessThan);
    }

    // Every field is written below, so the result array does not need the
    // safe-mode poison fill of a general allocation.
    const converted_hints: []types.InlayHint = if (hints.len == 0) &.{} else blk: {
        const bytes = allocator.rawAlloc(hints.len * @sizeOf(types.InlayHint), .fromByteUnits(@alignOf(types.InlayHint)), @returnAddress()) orelse
            return error.OutOfMemory;
        break :blk @as([*]types.InlayHint, @ptrCast(@alignCast(bytes)))[0..hints.len];
    };
    var last_index: usize = 0;
    var last_position: types.Position = .{ .line = 0, .character = 0 };
    var line: usize = 0;
    for (converted_hints, hints) |*converted_hint, hint| {
        const position = if (line_starts.len != 0) blk: {
            while (line + 1 < line_starts.len and line_starts[line + 1] <= hint.index) : (line += 1) {}
            break :blk types.Position{
                .line = @intCast(line),
                .character = @intCast(hint.index - line_starts[line]),
            };
        } else blk: {
            const advanced = offsets.advancePosition(source, last_position, last_index, hint.index, offset_encoding);
            last_index = hint.index;
            last_position = advanced;
            break :blk advanced;
        };
        converted_hint.* = .{
            .position = position,
            .label = .{ .string = hint.label },
            .kind = hint.kind,
            .tooltip = if (hint.tooltip) |tooltip| .{ .markup_content = tooltip } else null,
            .paddingLeft = false,
            .paddingRight = hint.kind == .Parameter,
        };
    }
    return converted_hints;
}

test "convert inlay hints allocates only the result" {
    const source = "a¶↉🠁\nsecond";
    var hints = [_]InlayHint{
        .{ .index = 11, .label = "second", .kind = .Type, .tooltip = null },
        .{ .index = 1, .label = "first-a", .kind = .Parameter, .tooltip = null },
        .{ .index = 1, .label = "first-b", .kind = .Parameter, .tooltip = null },
    };
    var failing_allocator: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });
    const allocator = failing_allocator.allocator();
    const converted = try convertInlayHints(allocator, source, &hints, .@"utf-16", &.{});
    defer allocator.free(converted);

    try std.testing.expectEqual(@as(usize, 1), failing_allocator.allocations);
    try std.testing.expectEqualStrings("first-a", converted[0].label.string);
    try std.testing.expectEqualStrings("first-b", converted[1].label.string);
    try std.testing.expectEqualStrings("second", converted[2].label.string);
    try std.testing.expectEqual(offsets.indexToPosition(source, 1, .@"utf-16"), converted[0].position);
    try std.testing.expectEqual(offsets.indexToPosition(source, 1, .@"utf-16"), converted[1].position);
    try std.testing.expectEqual(offsets.indexToPosition(source, 11, .@"utf-16"), converted[2].position);
}

/// writes parameter hints into `builder.hints`
fn writeCallHint(
    builder: *Builder,
    /// The function call.
    call: Ast.full.Call,
) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const handle = builder.handle;
    const callee_loc = offsets.nodeToLoc(&handle.tree, call.ast.fn_expr);
    const callee_index = callee_loc.end -| 1;

    const Candidate = struct { parameters: []const Analyser.Type.Data.Parameter };
    var candidates: std.ArrayList(Candidate) = .empty;
    if (handle.tree.nodeTag(call.ast.fn_expr) == .field_access) {
        const lhs_node, const field_token = handle.tree.nodeData(call.ast.fn_expr).node_and_token;
        const field_name = try builder.analyser.identifierTokenName(&handle.tree, field_token) orelse return;

        // Resolve the declaration shape before callsite inference populates
        // context-sensitive caches. It remains the useful fallback when
        // multiple callsites have incompatible concrete argument types.
        const structural_candidate: ?Candidate = structural: {
            const old_collect_callsite_references = builder.analyser.collect_callsite_references;
            builder.analyser.collect_callsite_references = false;
            defer builder.analyser.collect_callsite_references = old_collect_callsite_references;
            const receiver = try builder.analyser.getFieldAccessType(
                handle,
                callee_loc.start,
                callee_loc,
            ) orelse break :structural null;
            const receiver_type = try builder.analyser.resolveDerefType(receiver) orelse receiver;
            if (receiver_type.data == .either) break :structural null;
            const member = try receiver_type.lookupSymbol(builder.analyser, field_name) orelse break :structural null;
            const member_type = try member.resolveType(builder.analyser) orelse break :structural null;
            const fn_ty = try builder.analyser.resolveFuncProtoOfCallable(member_type) orelse break :structural null;
            const has_self_param = try builder.analyser.isInstanceMemberAccess(receiver_type, member, fn_ty);
            const specialized = try builder.analyser.specializeFunctionTypeForCall(handle, call, member_type);
            const specialized_fn_ty = try builder.analyser.resolveFuncProtoOfCallable(specialized) orelse fn_ty;
            break :structural .{
                .parameters = specialized_fn_ty.data.function.parameters[@intFromBool(has_self_param)..],
            };
        };

        var used_callsite_receiver = false;
        if (try builder.analyser.resolveCallsiteFieldAccessType(handle, callee_index, callee_loc)) |callsite_member| {
            if (callsite_member.data != .either) callsite: {
                const specialized = try builder.analyser.specializeFunctionTypeForCall(handle, call, callsite_member);
                const fn_ty = try builder.analyser.resolveFuncProtoOfCallable(specialized) orelse break :callsite;
                const has_self_param = try builder.analyser.hasSelfParam(fn_ty);
                try candidates.append(builder.arena, .{
                    .parameters = fn_ty.data.function.parameters[@intFromBool(has_self_param)..],
                });
                used_callsite_receiver = true;
            }
        }

        // Explicit parameter types can preserve a useful structural `anytype`
        // shape even when callsite inference produces several incompatible
        // concrete receiver types. Prefer that shape when it is unambiguous.
        var used_structural_receiver = used_callsite_receiver;
        if (!used_callsite_receiver) if (structural_candidate) |candidate| {
            try candidates.append(builder.arena, candidate);
            used_structural_receiver = true;
        };

        if (!used_structural_receiver) {
            const lhs = try builder.analyser.resolveTypeOfNode(.of(lhs_node, handle)) orelse return;
            const receiver = try builder.analyser.resolveDerefType(lhs) orelse lhs;
            for (try receiver.getAllTypesWithHandles(builder.analyser)) |receiver_type| {
                const member = try receiver_type.lookupSymbol(builder.analyser, field_name) orelse continue;
                const member_type = try member.resolveType(builder.analyser) orelse continue;
                const fn_ty = try builder.analyser.resolveFuncProtoOfCallable(member_type) orelse continue;
                const has_self_param = try builder.analyser.isInstanceMemberAccess(receiver_type, member, fn_ty);
                const specialized = try builder.analyser.specializeFunctionTypeForCall(handle, call, member_type);
                const specialized_fn_ty = try builder.analyser.resolveFuncProtoOfCallable(specialized) orelse fn_ty;
                try candidates.append(builder.arena, .{
                    .parameters = specialized_fn_ty.data.function.parameters[@intFromBool(has_self_param)..],
                });
            }
        }
    } else {
        const ty = try builder.analyser.resolveTypeOfNode(.of(call.ast.fn_expr, handle)) orelse return;
        for (try ty.getAllTypesWithHandles(builder.analyser)) |resolved_type| {
            const fn_ty = try builder.analyser.resolveFuncProtoOfCallable(resolved_type) orelse continue;
            const specialized = try builder.analyser.specializeFunctionTypeForCall(handle, call, resolved_type);
            const specialized_fn_ty = try builder.analyser.resolveFuncProtoOfCallable(specialized) orelse fn_ty;
            try candidates.append(builder.arena, .{ .parameters = specialized_fn_ty.data.function.parameters });
        }
    }
    if (candidates.items.len == 0) return;

    const arguments = call.ast.params;
    arguments: for (arguments, 0..) |arg, argument_index| {
        var parameter: ?Analyser.Type.Data.Parameter = null;
        var consistent_tooltip = true;
        for (candidates.items) |candidate| {
            if (argument_index >= candidate.parameters.len) continue :arguments;
            const current = candidate.parameters[argument_index];
            const current_name = current.name orelse continue :arguments;
            if (parameter) |expected| {
                if (!std.mem.eql(u8, expected.name.?, current_name)) continue :arguments;
                consistent_tooltip = consistent_tooltip and
                    expected.modifier == current.modifier and
                    expected.type.eql(current.type);
            } else {
                parameter = current;
            }
        }
        const param = parameter orelse continue;
        const parameter_name = param.name.?;

        if (builder.config.inlay_hints_hide_redundant_param_names or builder.config.inlay_hints_hide_redundant_param_names_last_token) dont_skip: {
            const arg_token = if (builder.config.inlay_hints_hide_redundant_param_names_last_token)
                ast.lastToken(&handle.tree, arg)
            else if (builder.config.inlay_hints_hide_redundant_param_names)
                handle.tree.nodeMainToken(arg)
            else
                unreachable;

            if (handle.tree.tokenTag(arg_token) != .identifier) break :dont_skip;
            const arg_token_name = offsets.identifierTokenToNameSlice(&handle.tree, arg_token);
            if (!std.mem.eql(u8, parameter_name, arg_token_name)) break :dont_skip;

            continue;
        }

        const no_alias = consistent_tooltip and if (param.modifier) |m| m == .noalias_param else false;
        const comp_time = consistent_tooltip and if (param.modifier) |m| m == .comptime_param else false;
        const tooltip = if (consistent_tooltip)
            try param.type.stringifyTypeVal(
                builder.analyser,
                .{ .truncate_container_decls = true },
            )
        else
            "";

        try builder.appendParameterHint(
            handle.tree.nodeTag(arg),
            handle.tree.firstToken(arg),
            parameter_name,
            tooltip,
            no_alias,
            comp_time,
        );
    }
}

/// takes parameter nodes from the ast and function parameter names from `Builtin.parameters` and writes parameter hints into `builder.hints`
fn writeBuiltinHint(builder: *Builder, parameters: []const Ast.Node.Index, params: []const data.Builtin.Parameter) error{OutOfMemory}!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const handle = builder.handle;
    const tree = &handle.tree;

    const len = @min(params.len, parameters.len);
    for (params[0..len], parameters[0..len]) |param, parameter| {
        var signature = param.signature;
        if (std.mem.eql(u8, signature, "...")) return;

        var is_comptime = false;
        var is_noalias = false;
        if (std.mem.cutPrefix(u8, signature, "comptime")) |rest| {
            signature = rest;
            is_comptime = true;
        } else if (std.mem.cutPrefix(u8, signature, "noalias")) |rest| {
            signature = rest;
            is_noalias = true;
        }
        signature = std.mem.trimStart(u8, signature, &std.ascii.whitespace);

        const colon_index = std.mem.findScalar(u8, signature, ':');
        const label = signature[0 .. colon_index orelse signature.len];
        const tooltip = if (colon_index) |i| signature[i + 1 ..] else "";

        try builder.appendParameterHint(
            tree.nodeTag(parameter),
            tree.firstToken(parameter),
            label,
            tooltip,
            is_noalias,
            is_comptime,
        );
    }
}

fn typeStrOfNode(builder: *Builder, node: Ast.Node.Index) Analyser.Error!?[]const u8 {
    const resolved_type = try builder.analyser.resolveTypeOfNode(.of(node, builder.handle)) orelse return null;
    return try resolved_type.stringifyTypeOf(
        builder.analyser,
        .{ .truncate_container_decls = true },
    );
}

fn typeStrOfToken(builder: *Builder, token: Ast.TokenIndex) Analyser.Error!?[]const u8 {
    const things = try builder.analyser.lookupSymbolGlobal(
        builder.handle,
        offsets.tokenToSlice(&builder.handle.tree, token),
        builder.handle.tree.tokenStart(token),
    ) orelse return null;
    const resolved_type = try things.resolveType(builder.analyser) orelse return null;
    return try resolved_type.stringifyTypeOf(
        builder.analyser,
        .{ .truncate_container_decls = true },
    );
}

/// Append a hint in the form `: hint`
fn appendTypeHintString(builder: *Builder, type_token_index: Ast.TokenIndex, hint: []const u8) error{OutOfMemory}!void {
    const name = offsets.tokenToSlice(&builder.handle.tree, type_token_index);
    if (std.mem.eql(u8, name, "_")) {
        return;
    }

    try builder.hints.append(builder.arena, .{
        .index = offsets.tokenToLoc(&builder.handle.tree, type_token_index).end,
        .label = try std.mem.concat(builder.arena, u8, &.{ ": ", hint }),
        .tooltip = null,
        .kind = .Type,
        .token_index = type_token_index,
        .index_kind = .token_end,
    });
}

fn inferAppendTypeStr(builder: *Builder, token: Ast.TokenIndex) Analyser.Error!void {
    const type_str = try typeStrOfToken(builder, token) orelse return;
    try appendTypeHintString(builder, token, type_str);
}

fn writeForCaptureHint(builder: *Builder, for_node: Ast.Node.Index) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    const tree = &builder.handle.tree;
    const full_for = ast.fullFor(tree, for_node).?;
    var capture_token = full_for.payload_token;
    for (full_for.ast.inputs) |_| {
        if (capture_token + 1 >= tree.tokens.len) break;
        const capture_is_ref = tree.tokenTag(capture_token) == .asterisk;
        const name_token = capture_token + @intFromBool(capture_is_ref);
        capture_token = name_token + 2;

        if (try typeStrOfToken(builder, name_token)) |type_str| {
            try appendTypeHintString(builder, name_token, type_str);
        }
    }
}

/// takes a Ast.full.Call (a function call), analysis its function expression, finds its declaration and writes parameter hints into `builder.hints`
fn writeCallNodeHint(builder: *Builder, call: Ast.full.Call) Analyser.Error!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    if (call.ast.params.len == 0) return;
    if (builder.config.inlay_hints_exclude_single_argument and call.ast.params.len == 1) return;

    const handle = builder.handle;
    const tree = &handle.tree;

    switch (tree.nodeTag(call.ast.fn_expr)) {
        .identifier, .field_access, .enum_literal => try writeCallHint(builder, call),
        else => {
            log.debug("cannot deduce fn expression with tag '{}'", .{tree.nodeTag(call.ast.fn_expr)});
        },
    }
}

fn writeNodeInlayHint(
    builder: *Builder,
    tree: *const Ast,
    node: Ast.Node.Index,
) Analyser.Error!void {
    switch (tree.nodeTag(node)) {
        .call_one,
        .call_one_comma,
        .call,
        .call_comma,
        => {
            if (!builder.config.inlay_hints_show_parameter_name) return;

            var params: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&params, node).?;
            try writeCallNodeHint(builder, call);
        },
        .local_var_decl,
        .simple_var_decl,
        .global_var_decl,
        .aligned_var_decl,
        => {
            if (!builder.config.inlay_hints_show_variable_type_hints) return;
            const var_decl = builder.handle.tree.fullVarDecl(node).?;
            if (var_decl.ast.type_node != .none) return;

            try appendTypeHintString(
                builder,
                var_decl.ast.mut_token + 1,
                try typeStrOfNode(builder, node) orelse return,
            );
        },
        .assign_destructure => {
            if (!builder.config.inlay_hints_show_variable_type_hints) return;
            const assign_destructure = tree.assignDestructure(node);
            for (assign_destructure.ast.variables) |lhs_node| {
                const var_decl = tree.fullVarDecl(lhs_node) orelse continue;
                if (var_decl.ast.type_node != .none) continue;
                try inferAppendTypeStr(builder, var_decl.ast.mut_token + 1);
            }
        },
        .if_simple,
        .@"if",
        => {
            if (!builder.config.inlay_hints_show_variable_type_hints) return;
            const full_if = builder.handle.tree.fullIf(node).?;
            if (full_if.payload_token) |token| try inferAppendTypeStr(builder, token);
            if (full_if.error_token) |token| try inferAppendTypeStr(builder, token);
        },
        .for_simple,
        .@"for",
        => {
            if (!builder.config.inlay_hints_show_variable_type_hints) return;
            try writeForCaptureHint(builder, node);
        },
        .while_simple,
        .while_cont,
        .@"while",
        => {
            if (!builder.config.inlay_hints_show_variable_type_hints) return;
            const full_while = builder.handle.tree.fullWhile(node).?;
            if (full_while.payload_token) |token| try inferAppendTypeStr(builder, token);
            if (full_while.error_token) |token| try inferAppendTypeStr(builder, token);
        },
        .switch_case_one,
        .switch_case_inline_one,
        .switch_case,
        .switch_case_inline,
        => {
            if (!builder.config.inlay_hints_show_variable_type_hints) return;
            const full_case = builder.handle.tree.fullSwitchCase(node).?;
            if (full_case.payload_token) |token| try inferAppendTypeStr(builder, token);
        },
        .@"catch" => {
            if (!builder.config.inlay_hints_show_variable_type_hints) return;

            const catch_token = tree.nodeMainToken(node) + 2;
            if (catch_token < tree.tokens.len and
                tree.tokenTag(catch_token - 1) == .pipe and
                tree.tokenTag(catch_token) == .identifier)
            {
                try inferAppendTypeStr(builder, catch_token);
            }
        },
        .builtin_call_two,
        .builtin_call_two_comma,
        .builtin_call,
        .builtin_call_comma,
        => {
            if (!builder.config.inlay_hints_show_parameter_name or !builder.config.inlay_hints_show_builtin) return;

            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (name.len < 2 or excluded_builtins_set.has(name[1..])) return;

            var buffer: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, node).?;

            if (params.len == 0) return;

            if (data.builtins.get(name)) |builtin| {
                try writeBuiltinHint(builder, params, builtin.parameters);
            }
        },
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => {
            if (!builder.config.inlay_hints_show_struct_literal_field_type) return;
            var buffer: [2]Ast.Node.Index = undefined;
            const struct_init = tree.fullStructInit(&buffer, node).?;
            for (struct_init.ast.fields) |value_node| { // the node of `value` in `.name = value`
                const name_token = tree.firstToken(value_node) - 2; // math our way two token indexes back to get the `name`
                const name_loc = offsets.tokenToLoc(tree, name_token);
                const name = offsets.locToSlice(tree.source, name_loc);
                const decl = (try builder.analyser.getSymbolEnumLiteral(builder.handle, name_loc.start, name)) orelse continue;
                const ty = try decl.resolveType(builder.analyser) orelse continue;
                const type_str = try ty.stringifyTypeOf(builder.analyser, .{ .truncate_container_decls = true });
                if (type_str.len == 0) continue;
                try appendTypeHintString(
                    builder,
                    name_token,
                    type_str,
                );
            }
        },
        else => {},
    }
}

/// creates a list of `InlayHint`'s from the given document
/// only parameter hints are created
/// only hints in the given loc are created
pub fn writeRangeInlayHint(
    arena: std.mem.Allocator,
    config: *const Config,
    analyser: *Analyser,
    handle: *DocumentStore.Handle,
    loc: offsets.Loc,
    hover_kind: types.MarkupKind,
    offset_encoding: offsets.Encoding,
) Analyser.Error![]types.InlayHint {
    const old_resolve_number_literal_values = analyser.resolve_number_literal_values;
    analyser.resolve_number_literal_values = true;
    defer analyser.resolve_number_literal_values = old_resolve_number_literal_values;

    // Most files produce fewer hints than fit here, so the common case never
    // allocates for the hint list; larger files spill into the arena.
    var inline_hints: [64]InlayHint = undefined;
    var builder: Builder = .{
        .arena = arena,
        .analyser = analyser,
        .config = config,
        .handle = handle,
        .hover_kind = hover_kind,
        .hints = .initBuffer(&inline_hints),
    };

    const nodes = try ast.nodesAtLoc(arena, &handle.tree, loc);

    // Hints depend only on the walked node run, the tree, and the config, so
    // a trivia-only edit can replay them by recomputing positions from the
    // tokens.
    const store = handle.impl.store;
    const config_hash = inlayConfigHash(config);
    const node_first: u32 = if (nodes.len == 0) 0 else @intFromEnum(nodes[0]);
    const node_last: u32 = if (nodes.len == 0) 0 else @intFromEnum(nodes[nodes.len - 1]);
    const node_count: u32 = @intCast(nodes.len);
    if (handle.creation_id != 0) {
        if (store.getInlayHintTokens(handle.creation_id)) |cached| {
            if (cached.structural_generation == handle.structural_generation and
                std.meta.eql(cached.hover_kind, hover_kind) and
                cached.encoding == offset_encoding and
                cached.config_hash == config_hash and
                cached.node_first == node_first and
                cached.node_last == node_last and
                cached.node_count == node_count)
            {
                const hints = try arena.alloc(InlayHint, cached.hints.len);
                for (cached.hints, hints) |cached_hint, *hint| {
                    const token: Ast.TokenIndex = @intCast(cached_hint.token);
                    const index_kind: HintIndexKind = @enumFromInt(cached_hint.index_kind);
                    const index = switch (index_kind) {
                        .token_start => handle.tree.tokenStart(token),
                        .token_end => offsets.tokenToLoc(&handle.tree, token).end,
                        .previous_token_end => offsets.tokenToLoc(&handle.tree, token - 1).end,
                    };
                    hint.* = .{
                        .index = index,
                        .label = cached_hint.label,
                        .kind = cached_hint.kind,
                        .tooltip = if (cached_hint.tooltip_value) |value| .{
                            .kind = cached_hint.tooltip_kind,
                            .value = value,
                        } else null,
                        .token_index = token,
                        .index_kind = index_kind,
                    };
                }
                const source = handle.tree.source;
                const line_starts = if (offsets.isAscii(source)) try handle.getLineStarts() else &.{};
                return try convertInlayHints(arena, source, hints, offset_encoding, line_starts);
            }
        }
    }

    for (nodes) |child| {
        try writeNodeInlayHint(&builder, &handle.tree, child);

        var walker: ast.Walker = try .init(arena, &handle.tree, child);
        defer walker.deinit(arena);
        while (try walker.nextIgnoreClose(arena, &handle.tree)) |node| {
            try writeNodeInlayHint(&builder, &handle.tree, node);
        }
    }

    const result = try builder.getInlayHints(offset_encoding);
    if (handle.creation_id != 0) {
        recordInlayHintTokens(store, handle, config_hash, hover_kind, offset_encoding, node_first, node_last, node_count, builder.hints.items) catch {};
    }
    return result;
}

fn inlayConfigHash(config: *const Config) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&hasher, config.inlay_hints_show_parameter_name);
    std.hash.autoHash(&hasher, config.inlay_hints_show_variable_type_hints);
    std.hash.autoHash(&hasher, config.inlay_hints_show_builtin);
    std.hash.autoHash(&hasher, config.inlay_hints_show_struct_literal_field_type);
    std.hash.autoHash(&hasher, config.inlay_hints_exclude_single_argument);
    std.hash.autoHash(&hasher, config.inlay_hints_hide_redundant_param_names);
    std.hash.autoHash(&hasher, config.inlay_hints_hide_redundant_param_names_last_token);
    return hasher.final();
}

fn recordInlayHintTokens(
    store: *DocumentStore,
    handle: *DocumentStore.Handle,
    config_hash: u64,
    hover_kind: types.MarkupKind,
    encoding: offsets.Encoding,
    node_first: u32,
    node_last: u32,
    node_count: u32,
    hints: []const InlayHint,
) error{OutOfMemory}!void {
    const allocator = store.allocator;
    var string_bytes: usize = 0;
    for (hints) |hint| {
        string_bytes += hint.label.len;
        if (hint.tooltip) |tooltip| string_bytes += tooltip.value.len;
    }
    const strings = try allocator.alloc(u8, string_bytes);
    errdefer allocator.free(strings);
    const cached_hints = try allocator.alloc(DocumentStore.CachedInlayHintToken, hints.len);
    errdefer allocator.free(cached_hints);
    var offset: usize = 0;
    for (hints, cached_hints) |hint, *cached| {
        const label = strings[offset..][0..hint.label.len];
        @memcpy(label, hint.label);
        offset += hint.label.len;
        var tooltip_kind: types.MarkupKind = .plaintext;
        var tooltip_value: ?[]const u8 = null;
        if (hint.tooltip) |tooltip| {
            tooltip_kind = tooltip.kind;
            const value = strings[offset..][0..tooltip.value.len];
            @memcpy(value, tooltip.value);
            offset += tooltip.value.len;
            tooltip_value = value;
        }
        cached.* = .{
            .token = @intCast(hint.token_index),
            .index_kind = @intFromEnum(hint.index_kind),
            .kind = hint.kind,
            .label = label,
            .tooltip_kind = tooltip_kind,
            .tooltip_value = tooltip_value,
        };
    }
    store.putInlayHintTokens(.{
        .creation_id = handle.creation_id,
        .structural_generation = handle.structural_generation,
        .hover_kind = hover_kind,
        .encoding = encoding,
        .config_hash = config_hash,
        .node_first = node_first,
        .node_last = node_last,
        .node_count = node_count,
        .hints = cached_hints,
        .strings = strings,
    });
}
