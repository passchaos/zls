//! Stores all Scopes and Declarations/Symbols inside a Zig source file.

const std = @import("std");
const ast = @import("ast.zig");
const Ast = std.zig.Ast;
const tracy = @import("tracy");
const offsets = @import("offsets.zig");
const multi_array_list = @import("multi_array_list.zig");

const DocumentScope = @This();

scopes: std.MultiArrayList(Scope),
declarations: std.MultiArrayList(Declaration),
/// Borrowed from the AST used to build this scope and valid for the same lifetime.
source: []const u8,
/// used for looking up a child declaration in a given scope
declaration_lookup_map: DeclarationLookupMap,
/// Lazily built set of declaration name tokens, used to decide whether an
/// identifier edit can reuse the scope.
declaration_name_tokens: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty,
/// Declarations whose source spelling contains an escape sequence.
/// Consulted only after the direct declaration lookup misses.
escaped_declarations: std.ArrayList(Declaration.Index),
extra: std.ArrayList(u32),

/// Every `index` inside this `ArrayhashMap` is equivalent to a `Declaration.Index`
/// This means that every declaration is only the child of a single scope
pub const DeclarationLookupMap = std.array_hash_map.Custom(
    DeclarationLookupKey,
    void,
    DeclarationLookupContext,
    false,
);

pub const DeclarationLookup = struct {
    pub const Kind = enum { field, other, label };
    scope: Scope.Index,
    name: []const u8,
    kind: Kind,
};

const DeclarationLookupKey = struct {
    scope: Scope.Index,
    name_loc: Scope.SmallLoc,
    kind: DeclarationLookup.Kind,
};

comptime {
    std.debug.assert(@sizeOf(DeclarationLookupKey) == 16);
}

pub const DeclarationLookupContext = struct {
    source: []const u8,
    /// `Wyhash.hash(0, name)` when the caller already computed it for the
    /// query, so repeated scope lookups of one name hash it once.
    name_hash: ?u32 = null,

    fn name(context: @This(), lookup: anytype) []const u8 {
        return switch (@TypeOf(lookup)) {
            DeclarationLookup => lookup.name,
            DeclarationLookupKey => context.source[lookup.name_loc.start..lookup.name_loc.end],
            else => @compileError("unsupported declaration lookup type"),
        };
    }

    pub fn hash(context: @This(), lookup: anytype) u32 {
        const seed = @as(u64, @intFromEnum(lookup.scope)) |
            (@as(u64, @intFromEnum(lookup.kind)) << 32);
        const name_hash = context.name_hash orelse
            @as(u32, @truncate(std.hash.Wyhash.hash(0, context.name(lookup))));
        var mixed = seed ^ @as(u64, name_hash);
        mixed *%= 0x9E3779B97F4A7C15;
        mixed ^= mixed >> 29;
        return @truncate(mixed);
    }

    pub fn eql(context: @This(), a: anytype, b: DeclarationLookupKey, b_index: usize) bool {
        _ = b_index;
        return a.scope == b.scope and a.kind == b.kind and std.mem.eql(u8, context.name(a), context.name(b));
    }
};

pub const Declaration = union(enum) {
    /// Index of the ast node.
    /// Can have one of the following tags:
    ///   - `.container_field`
    ///   - `.fn_proto`
    ///   - `.fn_decl`
    ///   - `.var_decl`
    ast_node: Ast.Node.Index,
    /// Function parameter
    function_parameter: Param,
    /// - `if (condition) |identifier| {}`
    /// - `while (condition) |identifier| {}`
    optional_payload: struct {
        identifier: Ast.TokenIndex,
        condition: Ast.Node.Index,
    },
    /// - `for (condition) |identifier| {}`
    /// - `for (..., condition, ...) |..., identifier, ...| {}`
    for_loop_payload: struct {
        identifier: Ast.TokenIndex,
        condition: Ast.Node.Index,
    },
    /// - `if (condition) |identifier| {} else |_| {}`
    /// - `while (condition) |identifier| {} else |_| {}`
    error_union_payload: struct {
        identifier: Ast.TokenIndex,
        condition: Ast.Node.Index,
    },
    /// - `if (condition) |_| {} else |identifier| {}`
    /// - `while (condition) |_| {} else |identifier| {}`
    /// - `condition catch |identifier| {}`
    /// - `errdefer |identifier| {}` (condition is `.none`)
    error_union_error: struct {
        identifier: Ast.TokenIndex,
        condition: Ast.Node.OptionalIndex,
    },
    assign_destructure: AssignDestructure,
    /// - `switch (condition) { .case => |value| {} }`
    switch_payload: Switch,
    /// - `switch (condition) { inline .case => |_, tag| {} }`
    /// - `switch (condition) { inline else => |_, tag| {} }`
    switch_inline_tag_payload: Switch,
    label: struct {
        identifier: Ast.TokenIndex,
        block: Ast.Node.Index,
    },
    /// always an identifier
    /// used as child declarations of an error set declaration
    error_token: Ast.TokenIndex,

    comptime {
        for (std.meta.fields(Declaration)) |field| {
            std.debug.assert(@sizeOf(field.type) <= 8); // a Declaration without the union tag must be less than 8 bytes
        }
    }

    pub const Param = struct {
        param_index: u16,
        func: Ast.Node.Index,

        pub fn get(self: Param, tree: *const Ast) ?Ast.full.FnProto.Param {
            var buffer: [1]Ast.Node.Index = undefined;
            const func = tree.fullFnProto(&buffer, self.func).?;
            var param_index: u16 = 0;
            var it: ast.FnParamIterator = .init(&func, tree);
            while (it.next()) |param| : (param_index += 1) {
                if (self.param_index == param_index) return param;
            }
            return null;
        }
    };

    pub const AssignDestructure = struct {
        /// tag is .assign_destructure
        node: Ast.Node.Index,
        index: u32,

        pub fn getVarDeclNode(self: AssignDestructure, tree: *const Ast) Ast.Node.Index {
            const extra_index = tree.nodeData(self.node).extra_and_node[0];
            return @enumFromInt(tree.extra_data[@intFromEnum(extra_index) + 1 ..][self.index]);
        }

        pub fn getFullVarDecl(self: AssignDestructure, tree: *const Ast) Ast.full.VarDecl {
            return tree.fullVarDecl(self.getVarDeclNode(tree)).?;
        }
    };

    pub const Switch = struct {
        /// tag is `.@"switch"` or `.switch_comma`
        node: Ast.Node.Index,
        /// is guaranteed to have a payload_token
        case_index: u32,

        pub fn getCase(self: Switch, tree: *const Ast) Ast.full.SwitchCase {
            const extra_index = tree.nodeData(self.node).node_and_extra[1];
            const cases = tree.extraDataSlice(tree.extraData(extra_index, Ast.Node.SubRange), Ast.Node.Index);
            return tree.fullSwitchCase(cases[self.case_index]).?;
        }
    };

    pub const Index = enum(u32) {
        _,

        pub fn toOptional(index: Index) OptionalIndex {
            return @enumFromInt(@intFromEnum(index));
        }
    };

    pub const OptionalIndex = enum(u32) {
        none = std.math.maxInt(u32),
        _,

        pub fn unwrap(index: OptionalIndex) ?Index {
            if (index == .none) return null;
            return @enumFromInt(@intFromEnum(index));
        }
    };

    pub fn eql(a: Declaration, b: Declaration) bool {
        return std.meta.eql(a, b);
    }

    /// Returns a `.identifier` or `.builtin` token.
    pub fn nameToken(decl: Declaration, tree: *const Ast) Ast.TokenIndex {
        return switch (decl) {
            .ast_node => |node| {
                const token_index = switch (tree.nodeTag(node)) {
                    .local_var_decl,
                    .global_var_decl,
                    .simple_var_decl,
                    .aligned_var_decl,
                    => tree.nodeMainToken(node) + 1,
                    .fn_proto,
                    .fn_proto_multi,
                    .fn_proto_one,
                    .fn_proto_simple,
                    .fn_decl,
                    // The name token of a function declaration is the
                    // identifier right after the `fn` keyword.
                    => tree.nodeMainToken(node) + 1,

                    .container_field,
                    .container_field_init,
                    .container_field_align,
                    => tree.nodeMainToken(node),

                    else => unreachable,
                };

                switch (tree.tokenTag(token_index)) {
                    .identifier, .builtin => return token_index,
                    else => unreachable,
                }
            },
            .function_parameter => |payload| payload.get(tree).?.name_token.?,
            .optional_payload => |payload| payload.identifier,
            .error_union_payload => |payload| payload.identifier,
            .error_union_error => |payload| payload.identifier,
            .for_loop_payload => |payload| payload.identifier,
            .label => |payload| payload.identifier,
            .error_token => |error_token| error_token,
            .assign_destructure => |payload| {
                const var_decl_node = payload.getVarDeclNode(tree);
                const varDecl = tree.fullVarDecl(var_decl_node).?;
                return varDecl.ast.mut_token + 1;
            },
            .switch_payload,
            .switch_inline_tag_payload,
            => |payload| {
                const case = payload.getCase(tree);
                const payload_token = case.payload_token.?;
                return payload_token + @intFromBool(tree.tokenTag(payload_token) == .asterisk) + @as(Ast.TokenIndex, 2) * @intFromBool(decl == .switch_inline_tag_payload);
            },
        };
    }
};

pub const Scope = struct {
    pub const Tag = enum(u3) {
        /// `tree.nodeTag(ast_node)` is ContainerDecl or Root or ErrorSetDecl
        container,
        /// `tree.nodeTag(ast_node)` is FnProto
        function,
        /// `tree.nodeTag(ast_node)` is Block
        block,
        other,

        pub fn isContainer(self: @This()) bool {
            return switch (self) {
                .container => true,
                .block, .function, .other => false,
            };
        }
    };

    pub const Data = packed union {
        ast_node: Ast.Node.Index,
    };

    pub const SmallLoc = packed struct {
        start: u32,
        end: u32,
    };

    pub const ChildScopes = union {
        pub const small_size = 2;

        small: [small_size]Scope.OptionalIndex,
        other: struct {
            start: u32,
            end: u32,
        },
    };

    pub const ChildDeclarations = union {
        pub const small_size = 2;

        small: [small_size]Declaration.OptionalIndex,
        other: struct {
            start: u32,
            end: u32,
        },
    };

    data: packed struct(u64) {
        tag: Tag,
        is_child_scopes_small: bool,
        is_child_decls_small: bool,
        /// Set for function scopes whose parameters can contribute comptime
        /// bindings (`type` parameters and explicit `comptime` parameters).
        has_comptime_params: bool,
        _: u26 = undefined,
        data: Data,
    },
    // offsets.Loc store `usize` instead of `u32`
    // zig only allows files up to `std.math.maxInt(u32)` bytes to do this kind of optimization.
    loc: SmallLoc,
    parent_scope: OptionalIndex,
    // child scopes have contiguous indices
    // used only by the `EnclosingScopeIterator`
    child_scopes: ChildScopes,
    child_declarations: ChildDeclarations,

    pub const Index = enum(u32) {
        root,
        _,

        pub fn toOptional(index: Index) OptionalIndex {
            return @enumFromInt(@intFromEnum(index));
        }
    };

    pub const OptionalIndex = enum(u32) {
        root,
        none = std.math.maxInt(u32),
        _,

        pub fn unwrap(index: OptionalIndex) ?Index {
            if (index == .none) return null;
            return @enumFromInt(@intFromEnum(index));
        }
    };
};

const ScopeContext = struct {
    allocator: std.mem.Allocator,
    tree: *const Ast,
    doc_scope: *DocumentScope,

    current_scope: Scope.OptionalIndex = .none,
    child_scopes_scratch: std.ArrayList(Scope.Index) = .empty,
    child_declarations_scratch: std.ArrayList(Declaration.Index) = .empty,

    fn deinit(context: *ScopeContext) void {
        context.child_scopes_scratch.deinit(context.allocator);
        context.child_declarations_scratch.deinit(context.allocator);
    }

    const PushedScope = struct {
        context: *ScopeContext,

        scope: Scope.Index,

        scopes_start: u32,
        declarations_start: u32,

        fn pushDeclaration(
            pushed: PushedScope,
            identifier_token: Ast.TokenIndex,
            declaration: Declaration,
            kind: DeclarationLookup.Kind,
        ) error{OutOfMemory}!void {
            std.debug.assert((declaration == .label) == (kind == .label));
            const name_loc = offsets.identifierTokenToNameLoc(pushed.context.tree, identifier_token);
            const name = offsets.locToSlice(pushed.context.tree.source, name_loc);
            if (std.mem.eql(u8, name, "_")) return;
            defer std.debug.assert(pushed.context.doc_scope.declarations.len == pushed.context.doc_scope.declaration_lookup_map.count());

            if (@import("builtin").mode == .Debug) {
                // Check that nameToken works
                std.debug.assert(identifier_token == declaration.nameToken(pushed.context.tree));
            }

            const context = pushed.context;
            const doc_scope = context.doc_scope;
            const allocator = context.allocator;

            const lookup: DeclarationLookup = .{
                .scope = pushed.scope,
                .name = name,
                .kind = kind,
            };
            const lookup_context: DeclarationLookupContext = .{ .source = doc_scope.source };
            const gop = try doc_scope.declaration_lookup_map.getOrPutContextAdapted(allocator, lookup, lookup_context, lookup_context);
            if (gop.found_existing) return;
            gop.key_ptr.* = .{
                .scope = pushed.scope,
                .name_loc = locToSmallLoc(name_loc),
                .kind = kind,
            };
            errdefer _ = doc_scope.declaration_lookup_map.popContext(lookup_context);

            try doc_scope.declarations.append(allocator, declaration);
            errdefer _ = doc_scope.declarations.pop();
            const declaration_index: Declaration.Index = @enumFromInt(doc_scope.declarations.len - 1);
            if (std.mem.findScalar(u8, name, '\\') != null) {
                try doc_scope.escaped_declarations.append(allocator, declaration_index);
            }

            const data = &doc_scope.scopes.items(.data)[@intFromEnum(pushed.scope)];
            const child_declarations = &doc_scope.scopes.items(.child_declarations)[@intFromEnum(pushed.scope)];

            if (!data.is_child_decls_small) {
                try context.child_declarations_scratch.append(allocator, declaration_index);
                return;
            }

            for (&child_declarations.small) |*scd| {
                if (scd.* == .none) {
                    scd.* = declaration_index.toOptional();
                    break;
                }
            } else {
                data.is_child_decls_small = false;

                try context.child_declarations_scratch.ensureUnusedCapacity(allocator, Scope.ChildDeclarations.small_size + 1);
                context.child_declarations_scratch.appendSliceAssumeCapacity(@ptrCast(&child_declarations.small));
                context.child_declarations_scratch.appendAssumeCapacity(declaration_index);
            }
        }

        fn finalize(pushed: PushedScope) error{OutOfMemory}!void {
            const context = pushed.context;
            const allocator = context.allocator;

            const slice = context.doc_scope.scopes.slice();
            const data = slice.items(.data)[@intFromEnum(pushed.scope)];

            if (!data.is_child_decls_small) {
                const declaration_start = context.doc_scope.extra.items.len;
                try context.doc_scope.extra.appendSlice(allocator, @ptrCast(context.child_declarations_scratch.items[pushed.declarations_start..]));
                const declaration_end = context.doc_scope.extra.items.len;
                context.child_declarations_scratch.items.len = pushed.declarations_start;

                slice.items(.child_declarations)[@intFromEnum(pushed.scope)] = .{
                    .other = .{
                        .start = @intCast(declaration_start),
                        .end = @intCast(declaration_end),
                    },
                };
            }

            if (!data.is_child_scopes_small) {
                const scope_start = context.doc_scope.extra.items.len;
                try context.doc_scope.extra.appendSlice(allocator, @ptrCast(context.child_scopes_scratch.items[pushed.scopes_start..]));
                const scope_end = context.doc_scope.extra.items.len;
                context.child_scopes_scratch.items.len = pushed.scopes_start;

                slice.items(.child_scopes)[@intFromEnum(pushed.scope)] = .{
                    .other = .{
                        .start = @intCast(scope_start),
                        .end = @intCast(scope_end),
                    },
                };
            }

            std.debug.assert(context.current_scope.unwrap().? == pushed.scope);
            context.current_scope = context.doc_scope.getScopeParent(pushed.scope);

            std.debug.assert(context.doc_scope.declarations.len == context.doc_scope.declaration_lookup_map.count());
        }
    };

    fn startScope(context: *ScopeContext, tag: Scope.Tag, data: Scope.Data, loc: Scope.SmallLoc) error{OutOfMemory}!PushedScope {
        try context.doc_scope.scopes.append(context.allocator, .{
            .data = .{
                .tag = tag,
                .is_child_scopes_small = true,
                .is_child_decls_small = true,
                .has_comptime_params = false,
                .data = data,
            },
            .loc = loc,
            .parent_scope = context.current_scope,
            .child_scopes = .{
                .small = @splat(.none),
            },
            .child_declarations = .{
                .small = @splat(.none),
            },
        });
        const new_scope_index: Scope.Index = @enumFromInt(context.doc_scope.scopes.len - 1);
        if (context.current_scope.unwrap()) |parent_scope| {
            try context.pushChildScope(parent_scope, new_scope_index);
        }

        context.current_scope = new_scope_index.toOptional();
        return .{
            .context = context,
            .scope = context.current_scope.unwrap().?,
            .scopes_start = @intCast(context.child_scopes_scratch.items.len),
            .declarations_start = @intCast(context.child_declarations_scratch.items.len),
        };
    }

    fn pushChildScope(
        context: *ScopeContext,
        scope_index: Scope.Index,
        child_scope_index: Scope.Index,
    ) error{OutOfMemory}!void {
        const doc_scope = context.doc_scope;
        const allocator = context.allocator;

        const data = &doc_scope.scopes.items(.data)[@intFromEnum(scope_index)];
        const child_scopes = &doc_scope.scopes.items(.child_scopes)[@intFromEnum(scope_index)];

        if (!data.is_child_scopes_small) {
            try context.child_scopes_scratch.append(allocator, child_scope_index);
            return;
        }

        for (&child_scopes.small) |*scd| {
            if (scd.* == .none) {
                scd.* = child_scope_index.toOptional();
                break;
            }
        } else {
            data.is_child_scopes_small = false;

            try context.child_scopes_scratch.ensureUnusedCapacity(allocator, Scope.ChildScopes.small_size + 1);
            context.child_scopes_scratch.appendSliceAssumeCapacity(@ptrCast(&child_scopes.small));
            context.child_scopes_scratch.appendAssumeCapacity(child_scope_index);
        }
    }
};

pub fn init(allocator: std.mem.Allocator, tree: *const Ast) error{OutOfMemory}!DocumentScope {
    return initWithDeclarationCapacity(allocator, tree, 0);
}

/// Initializes a document scope with an initial capacity for declarations and
/// their lookup entries. The capacity is only a hint; both containers grow as
/// needed.
pub fn initWithDeclarationCapacity(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    declaration_capacity: usize,
) error{OutOfMemory}!DocumentScope {
    // Scopes used to be estimated from the declaration count, but block-heavy
    // files have more scopes than declarations. Callers that can sample the
    // tag mix pass a dedicated estimate.
    return initWithCapacities(allocator, tree, declaration_capacity, declaration_capacity / 2);
}

/// Like `initWithDeclarationCapacity` but with an independent scope estimate.
/// Both capacities are hints; the containers still grow as needed.
pub fn initWithCapacities(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    declaration_capacity: usize,
    scope_capacity: usize,
) error{OutOfMemory}!DocumentScope {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var document_scope: DocumentScope = .{
        .scopes = .empty,
        .declarations = .empty,
        .source = tree.source,
        .declaration_lookup_map = .empty,
        .escaped_declarations = .empty,
        .extra = .empty,
    };
    errdefer document_scope.deinit(allocator);
    // Every slot is written before it is read, so the pre-sized lists are
    // allocated without the safe-mode poison fill. Declarations get twice
    // the sampled estimate because the sample undercounts parameters; the
    // raw allocation makes the extra capacity free at build time.
    document_scope.declarations = try initUnpoisonedList(Declaration, allocator, declaration_capacity * 2);
    // Scope-heavy files (many blocks) need more slots than their declaration
    // count suggests, and every growth poisons the whole new capacity.
    document_scope.scopes = try initUnpoisonedList(Scope, allocator, scope_capacity);
    const LookupMap = @TypeOf(document_scope.declaration_lookup_map);
    document_scope.declaration_lookup_map.entries = try initUnpoisonedList(LookupMap.Data, allocator, declaration_capacity * 2);
    try document_scope.declaration_lookup_map.ensureTotalCapacityContext(
        allocator,
        declaration_capacity * 2,
        .{ .source = tree.source },
    );

    var context: ScopeContext = .{
        .allocator = allocator,
        .tree = tree,
        .doc_scope = &document_scope,
    };
    defer context.deinit();
    switch (tree.mode) {
        .zig => try walkContainerDecl(&context, tree, .root),
        .zon => {
            const root_node = tree.nodeData(.root).node;
            const new_scope = try context.startScope(
                .container,
                .{ .ast_node = root_node },
                .{ .start = 0, .end = @intCast(tree.source.len) },
            );
            try walkNode(&context, tree, root_node);
            try new_scope.finalize();
        },
    }

    return document_scope;
}

/// Pre-allocates a `MultiArrayList` with the capacity that
/// `ensureTotalCapacity(requested)` would have grown to, skipping the
/// safe-mode poison fill that `Allocator.alloc` would add.
fn initUnpoisonedList(comptime T: type, allocator: std.mem.Allocator, requested_capacity: usize) error{OutOfMemory}!std.MultiArrayList(T) {
    if (requested_capacity == 0) return .empty;
    const List = std.MultiArrayList(T);
    const capacity = List.growCapacity(requested_capacity);
    const bytes = allocator.rawAlloc(
        List.capacityInBytes(capacity),
        .fromByteUnits(@alignOf(T)),
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    return .{ .bytes = bytes, .capacity = capacity };
}

pub fn shrinkToFit(scope: *DocumentScope, allocator: std.mem.Allocator) error{OutOfMemory}!void {
    scope.extra.shrinkAndFree(allocator, scope.extra.items.len);
    try multi_array_list.shrinkAndFree(allocator, &scope.declarations);
    try multi_array_list.shrinkAndFree(allocator, &scope.scopes);
    try multi_array_list.shrinkAndFree(allocator, &scope.declaration_lookup_map.entries);
    scope.escaped_declarations.shrinkAndFree(allocator, scope.escaped_declarations.items.len);
}

pub fn deinit(scope: *DocumentScope, allocator: std.mem.Allocator) void {
    multi_array_list.deinitUnpoisoned(allocator, &scope.scopes);
    multi_array_list.deinitUnpoisoned(allocator, &scope.declarations);
    scope.declaration_lookup_map.deinit(allocator);
    scope.declaration_name_tokens.deinit(allocator);
    multi_array_list.deinitArrayListUnpoisoned(allocator, &scope.escaped_declarations);
    multi_array_list.deinitArrayListUnpoisoned(allocator, &scope.extra);
}

/// Shifts every scope and declaration-name location at or after `threshold`
/// by `delta` bytes. Used when an edit inside trivia changes the source
/// length without changing the token stream or the AST.
pub fn shiftLocationsAfter(scope: *DocumentScope, threshold: usize, delta: i64) void {
    for (scope.scopes.items(.loc)) |*loc| {
        if (loc.start >= threshold) loc.start = shiftSmallLoc(loc.start, delta);
        if (loc.end >= threshold) loc.end = shiftSmallLoc(loc.end, delta);
    }
    for (scope.declaration_lookup_map.entries.items(.key)) |*key| {
        if (key.name_loc.start >= threshold) key.name_loc.start = shiftSmallLoc(key.name_loc.start, delta);
        if (key.name_loc.end >= threshold) key.name_loc.end = shiftSmallLoc(key.name_loc.end, delta);
    }
}

fn shiftSmallLoc(value: u32, delta: i64) u32 {
    return @intCast(@as(i64, value) + delta);
}

/// Re-hashes the declaration lookup map after a declaration name changed.
/// The entry order matches the declarations list, so clearing and re-inserting
/// the same keys keeps the declaration-index correspondence.
pub fn rebuildDeclarationLookup(scope: *DocumentScope) void {
    const map = &scope.declaration_lookup_map;
    const keys = map.keys();
    map.clearRetainingCapacity();
    const context: DeclarationLookupContext = .{ .source = scope.source };
    for (keys) |key| map.putAssumeCapacityContext(key, {}, context);
    std.debug.assert(map.count() == scope.declarations.len);
}

/// Returns whether `token` names a declaration in this scope.
pub fn hasDeclarationName(
    scope: *DocumentScope,
    tree: *const Ast,
    token: Ast.TokenIndex,
    allocator: std.mem.Allocator,
) error{OutOfMemory}!bool {
    if (scope.declaration_name_tokens.count() == 0 and scope.declarations.len != 0) {
        try scope.declaration_name_tokens.ensureTotalCapacity(allocator, @intCast(scope.declarations.len));
        for (0..scope.declarations.len) |index| {
            scope.declaration_name_tokens.putAssumeCapacity(scope.declarations.get(index).nameToken(tree), {});
        }
    }
    return scope.declaration_name_tokens.contains(token);
}

fn locToSmallLoc(loc: offsets.Loc) Scope.SmallLoc {
    return .{
        .start = @intCast(loc.start),
        .end = @intCast(loc.end),
    };
}

/// Similar to `walkNode` but also returns a new scope.
/// Asserts that `node_idx != .root`
/// Caller must finalize the scope
fn walkNodeEnsureScope(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
    start_token: Ast.TokenIndex,
) error{OutOfMemory}!ScopeContext.PushedScope {
    std.debug.assert(node_idx != .root);
    switch (tree.nodeTag(node_idx)) {
        .block,
        .block_semicolon,
        .block_two,
        .block_two_semicolon,
        => {
            // special case where we reuse the block scope
            return try walkBlockNodeKeepOpen(context, tree, node_idx, start_token);
        },
        else => {
            const new_scope = try context.startScope(
                .other,
                undefined,
                locToSmallLoc(offsets.tokensToLoc(tree, start_token, ast.lastToken(tree, node_idx))),
            );
            try walkNode(context, tree, node_idx);
            return new_scope;
        },
    }
}

fn walkNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const tag = tree.nodeTag(node_idx);
    try switch (tag) {
        .root => return,
        .container_decl,
        .container_decl_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => walkContainerDecl(context, tree, node_idx),
        .error_set_decl => walkErrorSetNode(context, tree, node_idx),
        .fn_proto,
        .fn_proto_one,
        .fn_proto_simple,
        .fn_proto_multi,
        .fn_decl,
        => walkFuncNode(context, tree, node_idx),
        .block,
        .block_semicolon,
        .block_two,
        .block_two_semicolon,
        => walkBlockNode(context, tree, node_idx),
        .@"if",
        .if_simple,
        => walkIfNode(context, tree, node_idx),
        .@"catch" => walkCatchNode(context, tree, node_idx),
        .@"while",
        .while_simple,
        .while_cont,
        => walkWhileNode(context, tree, node_idx),
        .@"for",
        .for_simple,
        => walkForNode(context, tree, node_idx),
        .@"switch",
        .switch_comma,
        => walkSwitchNode(context, tree, node_idx),
        .@"errdefer" => walkErrdeferNode(context, tree, node_idx),

        .@"defer",
        .bool_not,
        .negation,
        .bit_not,
        .negation_wrap,
        .address_of,
        .@"try",
        .optional_type,
        .deref,
        .@"suspend",
        .@"resume",
        .@"comptime",
        .@"nosuspend",
        => walkUnaryOpNode(context, tree, node_idx),

        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        .assign,
        .merge_error_sets,
        .mul,
        .div,
        .mod,
        .array_mult,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .array_cat,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .bit_and,
        .bit_xor,
        .bit_or,
        .@"orelse",
        .bool_and,
        .bool_or,
        .array_type,
        .array_access,
        .array_init_one,
        .array_init_one_comma,
        .switch_range,
        .error_union,
        .container_field_align,
        => walkBinOpNode(context, tree, node_idx),

        .array_init_dot_two,
        .array_init_dot_two_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .builtin_call_two,
        .builtin_call_two_comma,
        => walkOptNodeAndOptNode(context, tree, node_idx),

        .struct_init_one,
        .struct_init_one_comma,
        .call_one,
        .call_one_comma,
        .switch_case_one,
        .switch_case_inline_one,
        .container_field_init,
        .for_range,
        => walkNodeAndOptNode(context, tree, node_idx),

        .global_var_decl,
        .local_var_decl,
        .simple_var_decl,
        .aligned_var_decl,
        .assign_destructure,
        .array_type_sentinel,
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type,
        .ptr_type_bit_range,
        .slice_open,
        .slice,
        .slice_sentinel,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        .call,
        .call_comma,
        .switch_case,
        .switch_case_inline,
        .builtin_call,
        .builtin_call_comma,
        .container_field,
        .asm_simple,
        .@"asm",

        .grouped_expression,
        .field_access,
        .unwrap_optional,
        .@"return",
        .test_decl,
        .@"break",
        .anyframe_type,
        => walkOtherNode(context, tree, node_idx),

        .asm_output,
        .asm_input,
        => unreachable,

        .@"continue",
        .anyframe_literal,
        .char_literal,
        .number_literal,
        .unreachable_literal,
        .identifier,
        .enum_literal,
        .string_literal,
        .multiline_string_literal,
        .error_value,
        => return,
    };
}

noinline fn walkContainerDecl(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const tracy_zone = tracy.trace(@src());
    defer tracy_zone.end();

    var buf: [2]Ast.Node.Index = undefined;
    const container_decl = tree.fullContainerDecl(&buf, node_idx).?;

    const scope = try context.startScope(
        .container,
        .{ .ast_node = node_idx },
        locToSmallLoc(offsets.nodeToLoc(tree, node_idx)),
    );

    for (container_decl.ast.members) |decl| {
        try walkNode(context, tree, decl);

        switch (tree.nodeTag(decl)) {
            .test_decl,
            .@"comptime",
            => continue,

            .container_field,
            .container_field_init,
            .container_field_align,
            => {
                const main_token = tree.nodeMainToken(decl);
                if (tree.tokenTag(main_token) != .identifier) continue;

                const is_struct = node_idx == .root or tree.tokenTag(container_decl.ast.main_token) == .keyword_struct;
                if (tree.tokenTag(main_token + 1) != .colon) {
                    // Tuple-like fields have no name of their own. Structs and
                    // the root skip them; other containers treat a bare
                    // identifier type as the field name.
                    if (is_struct) continue;
                    const type_expr = switch (tree.nodeTag(decl)) {
                        .container_field, .container_field_align => tree.nodeData(decl).node_and_node[0],
                        .container_field_init => tree.nodeData(decl).node_and_opt_node[0],
                        else => unreachable,
                    };
                    if (tree.nodeTag(type_expr) != .identifier) continue;
                }
                try scope.pushDeclaration(main_token, .{ .ast_node = decl }, .field);
            },
            .fn_proto,
            .fn_proto_multi,
            .fn_proto_one,
            .fn_proto_simple,
            .fn_decl,
            => {
                // The main token is the `fn` keyword for every function tag,
                // and a named function's name follows it directly.
                const name_token = tree.nodeMainToken(decl) + 1;
                if (tree.tokenTag(name_token) != .identifier) continue;
                try scope.pushDeclaration(name_token, .{ .ast_node = decl }, .other);
            },
            .local_var_decl,
            .global_var_decl,
            .simple_var_decl,
            .aligned_var_decl,
            => {
                // The main token of a var declaration is its `const`/`var`
                // keyword and the name follows it directly.
                const name_token = tree.nodeMainToken(decl) + 1;
                try scope.pushDeclaration(name_token, .{ .ast_node = decl }, .other);
            },

            else => unreachable,
        }
    }

    try scope.finalize();
}

noinline fn walkErrorSetNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const scope = try context.startScope(
        .container,
        .{ .ast_node = node_idx },
        locToSmallLoc(offsets.nodeToLoc(tree, node_idx)),
    );

    const lbrace, const rbrace = tree.nodeData(node_idx).token_and_token;
    for (lbrace + 1..rbrace) |tok_i| {
        if (tree.tokenTag(@intCast(tok_i)) != .identifier) continue;
        const identifier_token: Ast.TokenIndex = @intCast(tok_i);

        try scope.pushDeclaration(identifier_token, .{ .error_token = identifier_token }, .other);
    }

    try scope.finalize();
}

noinline fn walkFuncNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    var buf: [1]Ast.Node.Index = undefined;
    const func = tree.fullFnProto(&buf, node_idx).?;

    const scope = try context.startScope(
        .function,
        .{ .ast_node = node_idx },
        locToSmallLoc(offsets.nodeToLoc(tree, node_idx)),
    );

    var param_index: u16 = 0;
    var has_comptime_params = false;
    var it: ast.FnParamIterator = .init(&func, tree);
    while (it.next()) |param| : (param_index += 1) {
        if (param.name_token) |name_token| {
            try scope.pushDeclaration(
                name_token,
                .{ .function_parameter = .{ .param_index = param_index, .func = node_idx } },
                .other,
            );
        }
        if (param.type_expr) |type_expr| {
            if (param.name_token != null and !has_comptime_params) {
                const is_meta_type = tree.nodeTag(type_expr) == .identifier and
                    std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(type_expr)), "type");
                const is_explicit_comptime = if (param.comptime_noalias) |modifier|
                    tree.tokenTag(modifier) == .keyword_comptime
                else
                    false;
                has_comptime_params = is_meta_type or is_explicit_comptime;
            }
            try walkNode(context, tree, type_expr);
        }
    }
    context.doc_scope.scopes.items(.data)[@intFromEnum(scope.scope)].has_comptime_params = has_comptime_params;

    if (func.ast.return_type.unwrap()) |return_type| {
        try walkNode(context, tree, return_type);
    }

    if (tree.nodeTag(node_idx) == .fn_decl) {
        // Visit the function body
        try walkNode(context, tree, tree.nodeData(node_idx).node_and_node[1]);
    }

    try scope.finalize();
}

noinline fn walkBlockNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const pushed_scope = try walkBlockNodeKeepOpen(context, tree, node_idx, tree.firstToken(node_idx));
    try pushed_scope.finalize();
}

fn walkBlockNodeKeepOpen(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
    start_token: Ast.TokenIndex,
) error{OutOfMemory}!ScopeContext.PushedScope {
    const last_token = ast.lastToken(tree, node_idx);

    const scope = try context.startScope(
        .block,
        .{ .ast_node = node_idx },
        locToSmallLoc(offsets.tokensToLoc(tree, start_token, last_token)),
    );

    if (ast.blockLabel(tree, node_idx)) |label_token| {
        try scope.pushDeclaration(
            label_token,
            .{ .label = .{ .identifier = label_token, .block = node_idx } },
            .label,
        );
    }

    var buffer: [2]Ast.Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, node_idx).?;

    for (statements) |idx| {
        try walkNode(context, tree, idx);
        switch (tree.nodeTag(idx)) {
            .global_var_decl,
            .local_var_decl,
            .aligned_var_decl,
            .simple_var_decl,
            => {
                const name_token = tree.nodeMainToken(idx) + 1;
                try scope.pushDeclaration(name_token, .{ .ast_node = idx }, .other);
            },
            .assign_destructure => {
                const assign_destructure = tree.assignDestructure(idx);

                for (assign_destructure.ast.variables, 0..) |lhs_node, i| {
                    const var_decl = tree.fullVarDecl(lhs_node) orelse continue;
                    const name_token = var_decl.ast.mut_token + 1;
                    try scope.pushDeclaration(
                        name_token,
                        .{ .assign_destructure = .{ .node = idx, .index = @intCast(i) } },
                        .other,
                    );
                }
            },
            else => continue,
        }
    }

    return scope;
}

noinline fn walkIfNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const if_node = ast.fullIf(tree, node_idx).?;

    try walkNode(context, tree, if_node.ast.cond_expr);

    if (if_node.payload_token) |payload_token| {
        const name_token = payload_token + @intFromBool(tree.tokenTag(payload_token) == .asterisk);

        const decl: Declaration = if (if_node.error_token != null)
            .{ .error_union_payload = .{ .identifier = name_token, .condition = if_node.ast.cond_expr } }
        else
            .{ .optional_payload = .{ .identifier = name_token, .condition = if_node.ast.cond_expr } };

        const then_scope = try walkNodeEnsureScope(context, tree, if_node.ast.then_expr, name_token);
        try then_scope.pushDeclaration(name_token, decl, .other);
        try then_scope.finalize();
    } else {
        try walkNode(context, tree, if_node.ast.then_expr);
    }

    if (if_node.ast.else_expr.unwrap()) |else_expr| {
        if (if_node.error_token) |error_token| {
            const else_scope = try walkNodeEnsureScope(context, tree, else_expr, error_token);
            try else_scope.pushDeclaration(
                error_token,
                .{ .error_union_error = .{ .identifier = error_token, .condition = if_node.ast.cond_expr.toOptional() } },
                .other,
            );
            try else_scope.finalize();
        } else {
            try walkNode(context, tree, else_expr);
        }
    }
}

noinline fn walkCatchNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const lhs, const rhs = tree.nodeData(node_idx).node_and_node;
    try walkNode(context, tree, lhs);

    const catch_token = tree.nodeMainToken(node_idx) + 2;
    if (catch_token < tree.tokens.len and
        tree.tokenTag(catch_token - 1) == .pipe and
        tree.tokenTag(catch_token) == .identifier)
    {
        const expr_scope = try walkNodeEnsureScope(context, tree, rhs, catch_token);
        try expr_scope.pushDeclaration(
            catch_token,
            .{ .error_union_error = .{ .identifier = catch_token, .condition = lhs.toOptional() } },
            .other,
        );
        try expr_scope.finalize();
    } else {
        try walkNode(context, tree, rhs);
    }
}

/// label_token: inline_token while (cond_expr) |payload_token| : (cont_expr) then_expr else |error_token| else_expr
noinline fn walkWhileNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const while_node = ast.fullWhile(tree, node_idx).?;

    try walkNode(context, tree, while_node.ast.cond_expr);

    const payload_declaration, const payload_name_token = if (while_node.payload_token) |payload_token| blk: {
        const name_token = payload_token + @intFromBool(tree.tokenTag(payload_token) == .asterisk);

        const decl: Declaration = if (while_node.error_token != null)
            .{ .error_union_payload = .{ .identifier = name_token, .condition = while_node.ast.cond_expr } }
        else
            .{ .optional_payload = .{ .identifier = name_token, .condition = while_node.ast.cond_expr } };
        break :blk .{ decl, name_token };
    } else .{ null, null };

    if (while_node.ast.cont_expr.unwrap()) |cont_expr| {
        if (payload_declaration) |decl| {
            const cont_scope = try walkNodeEnsureScope(context, tree, cont_expr, tree.firstToken(cont_expr));
            try cont_scope.pushDeclaration(payload_name_token.?, decl, .other);
            try cont_scope.finalize();
        } else {
            try walkNode(context, tree, cont_expr);
        }
    }

    if (payload_declaration != null or while_node.label_token != null) {
        const then_start = while_node.payload_token orelse tree.firstToken(while_node.ast.then_expr);
        const then_scope = try walkNodeEnsureScope(context, tree, while_node.ast.then_expr, then_start);

        if (while_node.label_token) |label| {
            try then_scope.pushDeclaration(
                label,
                .{ .label = .{ .identifier = label, .block = while_node.ast.then_expr } },
                .label,
            );
        }
        if (payload_declaration) |decl| {
            try then_scope.pushDeclaration(payload_name_token.?, decl, .other);
        }

        try then_scope.finalize();
    } else {
        try walkNode(context, tree, while_node.ast.then_expr);
    }

    if (while_node.ast.else_expr.unwrap()) |else_expr| {
        if (while_node.label_token != null or while_node.error_token != null) {
            const else_start = while_node.error_token orelse tree.firstToken(else_expr);
            const else_scope = try walkNodeEnsureScope(context, tree, else_expr, else_start);

            if (while_node.label_token) |label| {
                try else_scope.pushDeclaration(
                    label,
                    .{ .label = .{ .identifier = label, .block = while_node.ast.then_expr } },
                    .label,
                );
            }

            if (while_node.error_token) |error_token| {
                try else_scope.pushDeclaration(
                    error_token,
                    .{ .error_union_error = .{ .identifier = error_token, .condition = while_node.ast.cond_expr.toOptional() } },
                    .other,
                );
            }

            try else_scope.finalize();
        } else {
            try walkNode(context, tree, else_expr);
        }
    }
}

/// label_token: inline_token for (inputs) |capture_tokens| then_expr else else_expr
noinline fn walkForNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const for_node = ast.fullFor(tree, node_idx).?;

    for (for_node.ast.inputs) |input_node| {
        try walkNode(context, tree, input_node);
    }

    const then_scope = try walkNodeEnsureScope(context, tree, for_node.ast.then_expr, for_node.payload_token);

    var capture_token = for_node.payload_token;
    for (for_node.ast.inputs) |input| {
        if (capture_token + 1 >= tree.tokens.len) break;
        const capture_is_ref = tree.tokenTag(capture_token) == .asterisk;
        const name_token = capture_token + @intFromBool(capture_is_ref);
        capture_token = name_token + 2;

        if (tree.tokenTag(name_token) != .identifier) break;
        try then_scope.pushDeclaration(
            name_token,
            .{ .for_loop_payload = .{ .identifier = name_token, .condition = input } },
            .other,
        );
    }

    if (for_node.label_token) |label_token| {
        try then_scope.pushDeclaration(
            for_node.label_token.?,
            .{ .label = .{ .identifier = label_token, .block = for_node.ast.then_expr } },
            .label,
        );
    }

    try then_scope.finalize();

    if (for_node.ast.else_expr.unwrap()) |else_expr| {
        if (for_node.label_token) |label_token| {
            const else_scope = try walkNodeEnsureScope(context, tree, else_expr, tree.firstToken(else_expr));
            try else_scope.pushDeclaration(
                for_node.label_token.?,
                .{ .label = .{ .identifier = label_token, .block = else_expr } },
                .label,
            );
            try else_scope.finalize();
        } else {
            try walkNode(context, tree, else_expr);
        }
    }
}

noinline fn walkSwitchNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const full = tree.fullSwitch(node_idx).?;

    const switch_scope = if (full.label_token) |label_token| blk: {
        const scope = try context.startScope(
            .other,
            .{ .ast_node = node_idx },
            locToSmallLoc(offsets.nodeToLoc(tree, node_idx)),
        );
        try scope.pushDeclaration(
            label_token,
            .{ .label = .{ .identifier = label_token, .block = node_idx } },
            .label,
        );
        break :blk scope;
    } else null;

    try walkNode(context, tree, full.ast.condition);

    for (full.ast.cases, 0..) |case, case_index| {
        const switch_case: Ast.full.SwitchCase = tree.fullSwitchCase(case).?;

        for (switch_case.ast.values) |case_value| {
            try walkNode(context, tree, case_value);
        }

        if (switch_case.payload_token) |payload_token| {
            const name_token = payload_token + @intFromBool(tree.tokenTag(payload_token) == .asterisk);

            const expr_scope = try walkNodeEnsureScope(context, tree, switch_case.ast.target_expr, name_token);
            try expr_scope.pushDeclaration(
                name_token,
                .{ .switch_payload = .{ .node = node_idx, .case_index = @intCast(case_index) } },
                .other,
            );
            if (name_token + 2 < tree.tokens.len and
                tree.tokenTag(name_token + 1) == .comma and
                tree.tokenTag(name_token + 2) == .identifier)
            {
                try expr_scope.pushDeclaration(
                    name_token + 2,
                    .{ .switch_inline_tag_payload = .{ .node = node_idx, .case_index = @intCast(case_index) } },
                    .other,
                );
            }
            try expr_scope.finalize();
        } else {
            try walkNode(context, tree, switch_case.ast.target_expr);
        }
    }
    if (switch_scope) |scope| try scope.finalize();
}

noinline fn walkErrdeferNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    const opt_payload_token, const rhs = tree.nodeData(node_idx).opt_token_and_node;

    if (opt_payload_token.unwrap()) |payload_token| {
        const expr_scope = try walkNodeEnsureScope(context, tree, rhs, payload_token);
        try expr_scope.pushDeclaration(
            payload_token,
            .{ .error_union_error = .{ .identifier = payload_token, .condition = .none } },
            .other,
        );
        try expr_scope.finalize();
    } else {
        return try walkNode(context, tree, rhs);
    }
}

noinline fn walkUnaryOpNode(context: *ScopeContext, tree: *const Ast, node_idx: Ast.Node.Index) error{OutOfMemory}!void {
    try walkNode(context, tree, tree.nodeData(node_idx).node);
}

noinline fn walkBinOpNode(context: *ScopeContext, tree: *const Ast, node_idx: Ast.Node.Index) error{OutOfMemory}!void {
    const lhs, const rhs = tree.nodeData(node_idx).node_and_node;
    try walkNode(context, tree, lhs);
    try walkNode(context, tree, rhs);
}

noinline fn walkOptNodeAndOptNode(context: *ScopeContext, tree: *const Ast, node_idx: Ast.Node.Index) error{OutOfMemory}!void {
    const opt_lhs, const opt_rhs = tree.nodeData(node_idx).opt_node_and_opt_node;
    if (opt_lhs.unwrap()) |lhs| try walkNode(context, tree, lhs);
    if (opt_rhs.unwrap()) |rhs| try walkNode(context, tree, rhs);
}

noinline fn walkNodeAndOptNode(context: *ScopeContext, tree: *const Ast, node_idx: Ast.Node.Index) error{OutOfMemory}!void {
    const lhs, const opt_rhs = tree.nodeData(node_idx).node_and_opt_node;
    try walkNode(context, tree, lhs);
    if (opt_rhs.unwrap()) |rhs| try walkNode(context, tree, rhs);
}

noinline fn walkOtherNode(
    context: *ScopeContext,
    tree: *const Ast,
    node_idx: Ast.Node.Index,
) error{OutOfMemory}!void {
    var it: ast.Iterator = .init(tree, node_idx);
    while (it.next(tree)) |child| try walkNode(context, tree, child);
}

// Lookup

pub fn getScopeHasComptimeParams(doc_scope: *const DocumentScope, scope: Scope.Index) bool {
    return doc_scope.scopes.items(.data)[@intFromEnum(scope)].has_comptime_params;
}

pub fn getScopeTag(
    doc_scope: *const DocumentScope,
    scope: Scope.Index,
) Scope.Tag {
    return doc_scope.scopes.items(.data)[@intFromEnum(scope)].tag;
}

pub fn getScopeLoc(doc_scope: *const DocumentScope, scope: Scope.Index) offsets.Loc {
    const loc = doc_scope.scopes.items(.loc)[@intFromEnum(scope)];
    return .{ .start = loc.start, .end = loc.end };
}

pub fn getScopeParent(
    doc_scope: *const DocumentScope,
    scope: Scope.Index,
) Scope.OptionalIndex {
    return doc_scope.scopes.items(.parent_scope)[@intFromEnum(scope)];
}

pub fn getScopeAstNode(
    doc_scope: *const DocumentScope,
    scope: Scope.Index,
) ?Ast.Node.Index {
    const slice = doc_scope.scopes.slice();

    const data = slice.items(.data)[@intFromEnum(scope)];

    return switch (data.tag) {
        .container, .function, .block => data.data.ast_node,
        .other => null,
    };
}

pub fn getScopeDeclaration(
    doc_scope: *const DocumentScope,
    lookup: DeclarationLookup,
) Declaration.OptionalIndex {
    return if (doc_scope.declaration_lookup_map.getIndexAdapted(lookup, DeclarationLookupContext{ .source = doc_scope.source })) |idx|
        @enumFromInt(idx)
    else
        .none;
}

/// Like `getScopeDeclaration`, but reuses a `Wyhash.hash(0, name)` the caller
/// computed once for several scope lookups of the same name.
pub fn getScopeDeclarationHashed(
    doc_scope: *const DocumentScope,
    lookup: DeclarationLookup,
    name_hash: u32,
) Declaration.OptionalIndex {
    return if (doc_scope.declaration_lookup_map.getIndexAdapted(lookup, DeclarationLookupContext{
        .source = doc_scope.source,
        .name_hash = name_hash,
    })) |idx|
        @enumFromInt(idx)
    else
        .none;
}

pub fn getDeclarationLookup(
    doc_scope: *const DocumentScope,
    declaration: Declaration.Index,
) DeclarationLookup {
    const key = doc_scope.declaration_lookup_map.keys()[@intFromEnum(declaration)];
    return .{
        .scope = key.scope,
        .name = doc_scope.source[key.name_loc.start..key.name_loc.end],
        .kind = key.kind,
    };
}

pub fn getEscapedDeclarationsConst(doc_scope: *const DocumentScope) []const Declaration.Index {
    return doc_scope.escaped_declarations.items;
}

pub fn getScopeDeclarationsConst(
    doc_scope: *const DocumentScope,
    scope: Scope.Index,
) []const Declaration.Index {
    const slice = doc_scope.scopes.slice();

    if (slice.items(.data)[@intFromEnum(scope)].is_child_decls_small) {
        const small = &slice.items(.child_declarations)[@intFromEnum(scope)].small;

        for (0..Scope.ChildDeclarations.small_size) |idx| {
            if (small[idx] == .none) {
                return @ptrCast(small[0..idx]);
            }
        }

        return @ptrCast(small[0..Scope.ChildDeclarations.small_size]);
    } else {
        const other = slice.items(.child_declarations)[@intFromEnum(scope)].other;
        return @ptrCast(doc_scope.extra.items[other.start..other.end]);
    }
}

pub fn getScopeChildScopesConst(
    doc_scope: *const DocumentScope,
    scope: Scope.Index,
) []const Scope.Index {
    const slice = doc_scope.scopes.slice();

    if (slice.items(.data)[@intFromEnum(scope)].is_child_scopes_small) {
        const small = &slice.items(.child_scopes)[@intFromEnum(scope)].small;

        for (0..Scope.ChildScopes.small_size) |idx| {
            if (small[idx] == .none) {
                return @ptrCast(small[0..idx]);
            }
        }

        return @ptrCast(small[0..Scope.ChildScopes.small_size]);
    } else {
        const other = slice.items(.child_scopes)[@intFromEnum(scope)].other;
        return @ptrCast(doc_scope.extra.items[other.start..other.end]);
    }
}

test "child scope inline and spill storage" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\const Inline = struct {
        \\    fn one() void {}
        \\    fn two() void {}
        \\};
        \\const Spill = struct {
        \\    fn one() void {}
        \\    fn two() void {}
        \\    fn three() void {}
        \\};
    ;
    var tree = try Ast.parse(allocator, source, .zig);
    defer tree.deinit(allocator);
    var document_scope = try DocumentScope.init(allocator, &tree);
    defer document_scope.deinit(allocator);

    var found_inline = false;
    var found_spill = false;
    const data = document_scope.scopes.items(.data);
    for (0..document_scope.scopes.len) |index| {
        const scope: Scope.Index = @enumFromInt(index);
        const count = document_scope.getScopeChildScopesConst(scope).len;
        if (count == Scope.ChildScopes.small_size) {
            try std.testing.expect(data[index].is_child_scopes_small);
            found_inline = true;
        } else if (count == Scope.ChildScopes.small_size + 1) {
            try std.testing.expect(!data[index].is_child_scopes_small);
            found_spill = true;
        }
    }
    try std.testing.expect(found_inline);
    try std.testing.expect(found_spill);
}

test DeclarationLookupContext {
    const allocator = std.testing.allocator;
    const source = "alpha beta";
    const scopes = [_]Scope.Index{ .root, @enumFromInt(1), @enumFromInt(42) };
    const kinds = std.enums.values(DeclarationLookup.Kind);
    const names = [_]struct { []const u8, Scope.SmallLoc }{
        .{ "alpha", .{ .start = 0, .end = 5 } },
        .{ "beta", .{ .start = 6, .end = 10 } },
    };
    const context: DeclarationLookupContext = .{ .source = source };

    var map: DeclarationLookupMap = .empty;
    defer map.deinit(allocator);
    try map.ensureTotalCapacityContext(allocator, scopes.len * kinds.len * names.len, context);

    for (scopes) |scope| {
        for (kinds) |kind| {
            for (names) |name| {
                const lookup: DeclarationLookup = .{ .scope = scope, .name = name[0], .kind = kind };
                const gop = map.getOrPutAssumeCapacityAdapted(lookup, context);
                try std.testing.expect(!gop.found_existing);
                gop.key_ptr.* = .{ .scope = scope, .name_loc = name[1], .kind = kind };
            }
        }
    }

    try std.testing.expectEqual(scopes.len * kinds.len * names.len, map.count());
    for (scopes) |scope| {
        for (kinds) |kind| {
            for (names) |name| {
                const lookup: DeclarationLookup = .{
                    .scope = scope,
                    .name = name[0],
                    .kind = kind,
                };
                try std.testing.expect(map.containsAdapted(lookup, context));
            }
        }
    }
    const missing: DeclarationLookup = .{ .scope = .root, .name = "missing", .kind = .other };
    try std.testing.expect(!map.containsAdapted(missing, context));
}

test "DocumentScope.init handles every allocation failure" {
    const source: [:0]const u8 =
        \\const Container = struct {
        \\    const @"escaped\x21" = 1;
        \\    value: u32,
        \\    fn method(self: @This()) u32 {
        \\        return self.value;
        \\    }
        \\};
    ;
    var tree = try Ast.parse(std.testing.allocator, source, .zig);
    defer tree.deinit(std.testing.allocator);

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn init(allocator: std.mem.Allocator, ast_tree: *const Ast) !void {
            var document_scope = try DocumentScope.init(allocator, ast_tree);
            defer document_scope.deinit(allocator);
        }
    }.init, .{&tree});

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn init(allocator: std.mem.Allocator, ast_tree: *const Ast) !void {
            var document_scope = try DocumentScope.initWithDeclarationCapacity(allocator, ast_tree, 32);
            defer document_scope.deinit(allocator);
        }
    }.init, .{&tree});
}

test "DocumentScope.shrinkToFit preserves lookups" {
    const allocator = std.testing.allocator;
    const source: [:0]const u8 =
        \\const Container = struct {
        \\    value: u32,
        \\    fn method(self: @This()) u32 {
        \\        return self.value;
        \\    }
        \\};
    ;
    var tree = try Ast.parse(allocator, source, .zig);
    defer tree.deinit(allocator);
    var document_scope = try DocumentScope.init(allocator, &tree);
    defer document_scope.deinit(allocator);

    const count = document_scope.declaration_lookup_map.count();
    try document_scope.shrinkToFit(allocator);
    try std.testing.expectEqual(count, document_scope.declaration_lookup_map.count());
    try std.testing.expectEqual(count, document_scope.declaration_lookup_map.capacity());
    try std.testing.expectEqual(document_scope.scopes.len, document_scope.scopes.capacity);
    try std.testing.expectEqual(document_scope.declarations.len, document_scope.declarations.capacity);

    const root_lookup: DeclarationLookup = .{ .scope = .root, .name = "Container", .kind = .other };
    try std.testing.expect(document_scope.getScopeDeclaration(root_lookup) != .none);
}
