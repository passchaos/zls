//! Implementation of [`textDocument/selectionRange`](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_selectionRange)

const std = @import("std");
const Ast = std.zig.Ast;

const DocumentStore = @import("../DocumentStore.zig");
const ast = @import("../ast.zig");
const types = @import("lsp").types;
const offsets = @import("../offsets.zig");

const Mapping = offsets.multiple.IndexToPositionMapping;
const stack_mapping_capacity = 64;
const stack_mapping_bytes = stack_mapping_capacity * @sizeOf(Mapping) + @alignOf(Mapping) - 1;

pub fn generateSelectionRanges(
    arena: std.mem.Allocator,
    handle: *DocumentStore.Handle,
    positions: []const types.Position,
    offset_encoding: offsets.Encoding,
) error{OutOfMemory}!?[]types.SelectionRange {
    const tree = &handle.tree;
    var mapping_allocator_state = std.heap.stackFallback(stack_mapping_bytes, arena);
    const mapping_allocator = mapping_allocator_state.get();
    var mappings: std.ArrayList(Mapping) = .empty;
    defer mappings.deinit(mapping_allocator);
    try mappings.ensureTotalCapacityPrecise(mapping_allocator, stack_mapping_capacity);
    const line_starts = try handle.getLineStarts();
    const result = try arena.alloc(types.SelectionRange, positions.len);
    for (positions, result) |position, *root_selection_range| {
        const source_index = offsets.positionToIndexIndexed(line_starts, handle.tree.source, position, offset_encoding);

        const chain = try collectSelectionChain(arena, tree, source_index);

        var builder: Builder = .init(root_selection_range, &mappings, mapping_allocator);
        if (chain.len == 0) {
            try builder.add(arena, offsets.nodeToLoc(tree, .root));
            continue;
        }
        for (chain) |node| {
            const loc = offsets.nodeToLoc(tree, node);

            switch (tree.nodeTag(node)) {
                // Function parameters are not stored in the AST explicitly, iterate over them
                // manually.
                .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                    var buffer: [1]Ast.Node.Index = undefined;
                    const fn_proto = handle.tree.fullFnProto(&buffer, node).?;
                    var param_it: ast.FnParamIterator = .init(&fn_proto, &handle.tree);
                    while (param_it.next()) |param| {
                        const param_loc = ast.paramLoc(tree, param, true);
                        if (!(param_loc.start <= source_index and source_index <= param_loc.end)) continue;
                        try builder.add(arena, param_loc);
                        break;
                    }
                },
                else => {},
            }

            try builder.add(arena, loc);
        }
    }
    offsets.multiple.indexToPositionWithMappingsIndexed(line_starts, tree.source, mappings.items, offset_encoding);
    return result;
}

/// Returns the nodes enclosing `source_index`, deepest first. Valid trees
/// descend by binary search; error trees keep the sequential walk because
/// recovery can leave children out of source order.
fn collectSelectionChain(arena: std.mem.Allocator, tree: *const Ast, source_index: usize) error{OutOfMemory}![]Ast.Node.Index {
    if (tree.errors.len == 0) {
        const nodes = try ast.nodesOverlappingIndex(arena, tree, source_index);
        // The root is always appended last and is added separately when the
        // chain is empty.
        return nodes[0 .. nodes.len - 1];
    }

    var chain: std.ArrayList(Ast.Node.Index) = .empty;
    var walker: ast.Walker = try .init(arena, tree, .root);
    defer walker.deinit(arena);
    while (try walker.next(arena, tree)) |event| {
        switch (event) {
            .open => |node| {
                const loc = offsets.nodeToLoc(tree, node);
                if (loc.start <= source_index and source_index <= loc.end) {
                    try chain.append(arena, node);
                } else {
                    walker.skip();
                }
            },
            .close => break,
        }
    }
    // The walk pushes parents before children; selection ranges start at the
    // deepest node.
    std.mem.reverse(Ast.Node.Index, chain.items);
    return chain.items;
}

const Builder = struct {
    node: *types.SelectionRange,
    is_node_uninitalized: bool,
    mappings: *std.ArrayList(Mapping),
    mapping_allocator: std.mem.Allocator,

    // `add` must be called at least once afterwards to initalize `root_selection_range`.
    fn init(
        root_selection_range: *types.SelectionRange,
        mappings: *std.ArrayList(Mapping),
        mapping_allocator: std.mem.Allocator,
    ) Builder {
        root_selection_range.* = undefined;
        return .{
            .node = root_selection_range,
            .is_node_uninitalized = true,
            .mappings = mappings,
            .mapping_allocator = mapping_allocator,
        };
    }

    fn add(b: *Builder, arena: std.mem.Allocator, loc: offsets.Loc) error{OutOfMemory}!void {
        const new = if (b.is_node_uninitalized) b.node else try arena.create(types.SelectionRange);
        const current = if (b.is_node_uninitalized) null else b.node;
        new.* = .{
            .range = undefined, // set below
            .parent = null,
        };
        if (current) |c| c.parent = new;
        b.node = new;
        b.is_node_uninitalized = false;
        try b.mappings.appendSlice(b.mapping_allocator, &.{
            .{ .output = &new.range.start, .source_index = loc.start },
            .{ .output = &new.range.end, .source_index = loc.end },
        });
    }
};

test "selection range mappings stay on the stack through the common depth" {
    var mapping_allocator_state = std.heap.stackFallback(stack_mapping_bytes, std.testing.failing_allocator);
    const mapping_allocator = mapping_allocator_state.get();
    var mappings: std.ArrayList(Mapping) = .empty;
    defer mappings.deinit(mapping_allocator);
    try mappings.ensureTotalCapacityPrecise(mapping_allocator, stack_mapping_capacity);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var root: types.SelectionRange = undefined;
    var builder: Builder = .init(&root, &mappings, mapping_allocator);
    for (0..stack_mapping_capacity / 2) |index| {
        try builder.add(arena, .{ .start = index, .end = index + 1 });
    }
    try std.testing.expectEqual(stack_mapping_capacity, mappings.items.len);
    try std.testing.expectError(
        error.OutOfMemory,
        builder.add(arena, .{ .start = stack_mapping_capacity, .end = stack_mapping_capacity + 1 }),
    );
}
