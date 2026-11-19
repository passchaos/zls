//! Completions based on a `InternPool.Index`.
//! This is not the main implementation of code completions of ZLS!

const std = @import("std");
const InternPool = @import("InternPool.zig");
const DocumentStore = @import("../DocumentStore.zig");
const types = @import("lsp").types;
const Completions = @import("../features/completions.zig").Completions;

const FieldNameStrings = struct { label: []const u8, raw: []const u8 };

/// Resolve a field name's label and raw text. Generated containers keep a
/// stable block of both, so this fallback only runs for source containers.
fn fieldNameStrings(
    arena: std.mem.Allocator,
    ip: *InternPool,
    name: InternPool.String,
) error{OutOfMemory}!FieldNameStrings {
    // The stable slice survives this request, so completion items can borrow
    // it instead of copying every name out of the string pool.
    const raw = try ip.stableStringSlice(name);
    const label = if (std.zig.isValidId(raw)) raw else try std.fmt.allocPrint(arena, "{f}", .{ip.fmtId(name)});
    return .{ .label = label, .raw = raw };
}

/// Join a field name and its formatted type as `name: type`.
pub fn fieldDetail(arena: std.mem.Allocator, name: []const u8, type_text: []const u8) error{OutOfMemory}![]const u8 {
    const text = try arena.alloc(u8, name.len + 2 + type_text.len);
    @memcpy(text[0..name.len], name);
    text[name.len] = ':';
    text[name.len + 1] = ' ';
    @memcpy(text[name.len + 2 ..], type_text);
    return text;
}

fn appendCompletion(completions: *Completions, unique: bool, item: types.completion.Item) void {
    if (unique) completions.appendUniqueAssumeCapacity(item) else completions.appendAssumeCapacity(item);
}

/// Reserve field item slots. Unique-label lists skip the label index, which
/// they never query.
fn ensureFieldCapacity(completions: *Completions, arena: std.mem.Allocator, count: usize, unique: bool) !void {
    if (unique) {
        try completions.ensureUnusedCapacityUnique(arena, count);
    } else {
        try completions.ensureUnusedCapacity(arena, count);
    }
}

/// Append a field item, filling a reserved slot for unique-label lists so the
/// wide generated-field loops do not copy a large temporary item.
fn appendFieldCompletion(
    completions: *Completions,
    unique: bool,
    label: []const u8,
    detail: ?[]const u8,
    sort_text: ?[]const u8,
    text_edit: ?types.completion.Item.TextEdit,
) void {
    if (unique) {
        // Unique field slots were zeroed when reserved; write only the fields
        // this item uses instead of a full `Item` literal.
        const slot = completions.addOneUniqueAssumeCapacity();
        slot.label = label;
        slot.kind = .Field;
        slot.detail = detail;
        slot.sortText = sort_text;
        slot.textEdit = text_edit;
    } else {
        completions.appendAssumeCapacity(.{
            .label = label,
            .kind = .Field,
            .detail = detail,
            .sortText = sort_text,
            .textEdit = text_edit,
        });
    }
}

/// Everything needed to finish a generated container's items in the dot
/// completion pass, so the response loop can skip them entirely.
pub const ItemPreparation = struct {
    block: DocumentStore.CachedGeneratedDetails,
    insert: types.Range,
    replace: types.Range,
    supports_insert_replace: bool,
    max_detail_length: usize,
};

inline fn preparationValid(preparation: ?ItemPreparation, field_count: usize) bool {
    const prep = preparation orelse return false;
    return prep.block.starts.len == field_count + 1 and prep.block.sort_starts.len == field_count + 1;
}

inline fn preparedDetail(prep: ItemPreparation, index: usize) []const u8 {
    const block = prep.block;
    const detail = block.bytes[block.starts[index]..block.starts[index + 1]];
    return if (detail.len > prep.max_detail_length) detail[0..prep.max_detail_length] else detail;
}

inline fn preparedSortText(prep: ItemPreparation, index: usize) []const u8 {
    const block = prep.block;
    return block.sort_bytes[block.sort_starts[index]..block.sort_starts[index + 1]];
}

inline fn preparedTextEdit(prep: ItemPreparation, label: []const u8) types.completion.Item.TextEdit {
    return if (prep.supports_insert_replace)
        .{ .insert_replace_edit = .{ .newText = label, .insert = prep.insert, .replace = prep.replace } }
    else
        .{ .text_edit = .{ .newText = label, .range = prep.insert } };
}

pub const DotCompletionsResult = struct {
    /// One item was appended per container field, in field order.
    appended_fields_in_order: bool = false,
    /// Cached detail and sort text were written for the container's fields.
    presentation_applied: bool = false,
    /// Index of the first fully prepared item when the presentation applied.
    prepared_start: ?usize = null,
};

/// generates a list of dot completions for the given typed-value in `index`
/// the given `index` must belong to the given InternPool
pub fn dotCompletions(
    arena: std.mem.Allocator,
    completions: *Completions,
    ip: *InternPool,
    index: InternPool.Index,
    /// Callers that overwrite field details afterwards can skip building them.
    skip_field_details: bool,
    /// Set when the produced labels are unique within the whole list, which
    /// lets the label index be rebuilt lazily instead of on every append.
    unique_labels: bool,
    /// Cached detail, sort text, and edit for a generated container's fields.
    presentation: ?ItemPreparation,
) error{OutOfMemory}!DotCompletionsResult {
    std.debug.assert(index != .none);
    // Set when one item was appended per container field, in field order, so
    // callers can pair generated fields with items without comparing labels.
    var appended_fields_in_order = false;
    var presentation_applied = false;
    var prepared_start: ?usize = null;

    const val: InternPool.Index = index;
    const ty: InternPool.Index = ip.typeOf(index);

    const inner_ty, const is_indirect = switch (ip.indexToKey(ty)) {
        .pointer_type => |pointer_info| switch (pointer_info.flags.size) {
            .one => blk: {
                try completions.append(arena, .{
                    .label = "*",
                    .kind = .Operator,
                    .detail = try std.fmt.allocPrint(arena, "{f}", .{pointer_info.elem_type.fmt(ip)}),
                });
                break :blk .{ pointer_info.elem_type, true };
            },
            else => .{ ty, false },
        },
        else => .{ ty, false },
    };

    switch (ip.indexToKey(inner_ty)) {
        .simple_type => |simple| switch (simple) {
            .type => {
                if (val == .none) return .{};

                const namespace = ip.getNamespace(val);
                if (namespace != .none) {
                    // TODO lookup in namespace
                }

                switch (ip.indexToKey(val)) {
                    .error_set_type => |error_set_info| {
                        const names = try error_set_info.names.dupe(arena, ip);
                        try completions.ensureUnusedCapacity(arena, names.len);
                        for (names) |name| {
                            appendCompletion(completions, unique_labels, .{
                                .label = try std.fmt.allocPrint(arena, "{f}", .{ip.fmtId(name)}),
                                .kind = .Constant,
                                .detail = try std.fmt.allocPrint(arena, "error.{f}", .{ip.fmtId(name)}),
                            });
                        }
                    },
                    .union_type => {}, // TODO
                    .enum_type => |enum_index| {
                        const enum_info = ip.getEnum(enum_index);
                        try completions.ensureUnusedCapacity(arena, enum_info.fields.count());
                        for (enum_info.fields.keys()) |name| {
                            appendCompletion(completions, unique_labels, .{
                                .label = try std.fmt.allocPrint(arena, "{f}", .{name.fmt(ip.io, &ip.string_pool)}),
                                .kind = .EnumMember,
                                // include field.val?
                            });
                        }
                    },
                    else => {},
                }
            },
            else => {},
        },
        .pointer_type => |pointer_info| switch (pointer_info.flags.size) {
            .one, .many => {},
            .c => {
                if (!is_indirect) {
                    try completions.appendSlice(arena, &.{
                        .{
                            .label = "*",
                            .kind = .Operator,
                            .detail = try std.fmt.allocPrint(arena, "{f}", .{pointer_info.elem_type.fmt(ip)}),
                        },
                        .{
                            .label = "?",
                            .kind = .Operator,
                            .detail = try std.fmt.allocPrint(arena, "{f}", .{inner_ty.fmt(ip)}),
                        },
                    });
                }
            },
            .slice => {
                var slice_ptr_info = pointer_info;
                slice_ptr_info.flags.size = .many;
                const slice_ptr_ty = try ip.get(.{ .pointer_type = slice_ptr_info });

                try completions.appendSlice(arena, &.{
                    .{
                        .label = "ptr",
                        .kind = .Field,
                        .detail = try std.fmt.allocPrint(arena, "{f}", .{slice_ptr_ty.fmt(ip)}),
                    },
                    .{
                        .label = "len",
                        .kind = .Field,
                        .detail = "usize",
                    },
                });
            },
        },
        .array_type => |array_info| {
            try completions.append(arena, .{
                .label = "len",
                .kind = .Field,
                .detail = try std.fmt.allocPrint(arena, "usize = {d}", .{array_info.len}),
            });
        },
        .struct_type => |struct_index| {
            const struct_info = ip.getStruct(struct_index);
            try ensureFieldCapacity(completions, arena, struct_info.fields.count(), unique_labels);
            appended_fields_in_order = unique_labels;
            const prepared = preparationValid(presentation, struct_info.fields.count());
            presentation_applied = prepared;
            const stable_names = if (ip.generatedFieldNames(inner_ty)) |block|
                if (block.names.len == struct_info.fields.count()) block else null
            else
                null;
            if (prepared) prepared_start = completions.count();
            // Wide generated structs repeat the same field type thousands of
            // times; format each run of equal types once.
            var last_type: InternPool.Index = .none;
            var last_type_text: []const u8 = &.{};
            for (struct_info.fields.keys(), struct_info.fields.values(), 0..) |name, field, i| {
                const strings: FieldNameStrings = if (stable_names) |block|
                    .{ .label = block.labels[i], .raw = block.names[i] }
                else
                    try fieldNameStrings(arena, ip, name);
                const detail: ?[]const u8 = if (prepared) preparedDetail(presentation.?, i) else if (skip_field_details) null else if (!field.is_comptime and field.alignment == 0 and field.default_value == .none) blk: {
                    if (field.ty != last_type) {
                        last_type = field.ty;
                        last_type_text = try std.fmt.allocPrint(arena, "{f}", .{field.ty.fmt(ip)});
                    }
                    break :blk try fieldDetail(arena, strings.raw, last_type_text);
                } else try std.fmt.allocPrint(arena, "{s}: {f}", .{ strings.raw, fmtFieldDetail(ip, field) });
                appendFieldCompletion(
                    completions,
                    unique_labels,
                    strings.label,
                    detail,
                    if (prepared) preparedSortText(presentation.?, i) else null,
                    if (prepared) preparedTextEdit(presentation.?, strings.label) else null,
                );
            }
        },
        .optional_type => |optional_info| {
            try completions.append(arena, .{
                .label = "?",
                .kind = .Operator,
                .detail = try std.fmt.allocPrint(arena, "{f}", .{optional_info.payload_type.fmt(ip)}),
            });
        },
        .enum_type => |enum_index| {
            const enum_info = ip.getEnum(enum_index);
            try ensureFieldCapacity(completions, arena, enum_info.fields.count(), unique_labels);
            appended_fields_in_order = unique_labels;
            const prepared = preparationValid(presentation, enum_info.fields.count());
            presentation_applied = prepared;
            const stable_names = if (ip.generatedFieldNames(inner_ty)) |block|
                if (block.names.len == enum_info.fields.count()) block else null
            else
                null;
            if (prepared) prepared_start = completions.count();
            for (enum_info.fields.keys(), enum_info.values.keys(), 0..) |name, field_value, i| {
                const strings: FieldNameStrings = if (stable_names) |block|
                    .{ .label = block.labels[i], .raw = block.names[i] }
                else
                    try fieldNameStrings(arena, ip, name);
                const detail: ?[]const u8 = if (prepared) preparedDetail(presentation.?, i) else try std.fmt.allocPrint(arena, "{f}", .{field_value.fmt(ip)});
                appendFieldCompletion(
                    completions,
                    unique_labels,
                    strings.label,
                    detail,
                    if (prepared) preparedSortText(presentation.?, i) else null,
                    if (prepared) preparedTextEdit(presentation.?, strings.label) else null,
                );
            }
        },
        .union_type => |union_index| {
            const union_info = ip.getUnion(union_index);
            try ensureFieldCapacity(completions, arena, union_info.fields.count(), unique_labels);
            appended_fields_in_order = unique_labels;
            const prepared = preparationValid(presentation, union_info.fields.count());
            presentation_applied = prepared;
            const stable_names = if (ip.generatedFieldNames(inner_ty)) |block|
                if (block.names.len == union_info.fields.count()) block else null
            else
                null;
            if (prepared) prepared_start = completions.count();
            var last_type: InternPool.Index = .none;
            var last_type_text: []const u8 = &.{};
            for (union_info.fields.keys(), union_info.fields.values(), 0..) |name, field, i| {
                const strings: FieldNameStrings = if (stable_names) |block|
                    .{ .label = block.labels[i], .raw = block.names[i] }
                else
                    try fieldNameStrings(arena, ip, name);
                const detail: ?[]const u8 = if (prepared) preparedDetail(presentation.?, i) else if (skip_field_details) null else if (field.alignment == 0) blk: {
                    if (field.ty != last_type) {
                        last_type = field.ty;
                        last_type_text = try std.fmt.allocPrint(arena, "{f}", .{field.ty.fmt(ip)});
                    }
                    break :blk try fieldDetail(arena, strings.label, last_type_text);
                } else try std.fmt.allocPrint(arena, "{s}: align({d}) {f}", .{ strings.label, field.alignment, field.ty.fmt(ip) });
                appendFieldCompletion(
                    completions,
                    unique_labels,
                    strings.label,
                    detail,
                    if (prepared) preparedSortText(presentation.?, i) else null,
                    if (prepared) preparedTextEdit(presentation.?, strings.label) else null,
                );
            }
        },
        .tuple_type => |tuple_info| {
            std.debug.assert(tuple_info.types.len == tuple_info.values.len);
            const tuple_types = try tuple_info.types.dupe(arena, ip);

            try completions.ensureUnusedCapacity(arena, tuple_info.types.len);
            for (tuple_types, 0..) |tuple_ty, i| {
                appendCompletion(completions, unique_labels, .{
                    .label = try std.fmt.allocPrint(arena, "@\"{d}\"", .{i}),
                    .kind = .Field,
                    .detail = try std.fmt.allocPrint(arena, "{f}", .{tuple_ty.fmt(ip)}),
                });
            }
        },
        .int_type,
        .error_set_type,
        .error_union_type,
        .function_type,
        .vector_type,
        .anyframe_type,
        => {},

        .simple_value,
        .int_u64_value,
        .int_i64_value,
        .int_big_value,
        .float_16_value,
        .float_32_value,
        .float_64_value,
        .float_80_value,
        .float_128_value,
        .float_comptime_value,
        => {},

        .optional_value,
        .slice,
        .aggregate,
        .union_value,
        .error_value,
        .null_value,
        .undefined_value,
        .unknown_value,
        => {},
    }
    return .{
        .appended_fields_in_order = appended_fields_in_order,
        .presentation_applied = presentation_applied,
        .prepared_start = prepared_start,
    };
}

const FormatFieldDetail = struct {
    ip: *InternPool,
    item: InternPool.Struct.Field,
};

fn formatFieldDetail(ctx: FormatFieldDetail, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const field = ctx.item;
    if (field.is_comptime) {
        try writer.writeAll("comptime ");
    }
    if (field.alignment != 0) {
        try writer.print("align({d}) ", .{field.alignment});
    }
    try writer.print("{f}", .{field.ty.fmt(ctx.ip)});
    if (field.default_value != .none) {
        try writer.print(" = {f},", .{field.default_value.fmt(ctx.ip)});
    }
}

pub fn fmtFieldDetail(ip: *InternPool, field: InternPool.Struct.Field) std.fmt.Alt(FormatFieldDetail, formatFieldDetail) {
    return .{ .data = .{ .ip = ip, .item = field } };
}

test "dotCompletions - primitives" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ip: InternPool = try .init(io, gpa);
    defer ip.deinit(gpa);

    try testCompletion(&ip, .bool_type, &.{});
    try testCompletion(&ip, .bool_true, &.{});
    try testCompletion(&ip, .zero_comptime_int, &.{});
    try testCompletion(&ip, .unknown_type, &.{});
    try testCompletion(&ip, .unknown_unknown, &.{});
}

test "dotCompletions - optional types" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ip: InternPool = try .init(io, gpa);
    defer ip.deinit(gpa);

    const @"?u32" = try ip.get(.{ .optional_type = .{ .payload_type = .u32_type } });
    try testCompletion(&ip, try ip.getUnknown(@"?u32"), &.{
        .{
            .label = "?",
            .kind = .Operator,
            .detail = "u32",
        },
    });
}

test "dotCompletions - array types" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ip: InternPool = try .init(io, gpa);
    defer ip.deinit(gpa);

    const @"[3]u32" = try ip.get(.{ .array_type = .{ .child = .u32_type, .len = 3 } });
    const @"[1]u8" = try ip.get(.{ .array_type = .{ .child = .u8_type, .len = 1 } });

    try testCompletion(&ip, try ip.getUnknown(@"[3]u32"), &.{
        .{
            .label = "len",
            .kind = .Field,
            .detail = "usize = 3",
        },
    });
    try testCompletion(&ip, try ip.getUnknown(@"[1]u8"), &.{
        .{
            .label = "len",
            .kind = .Field,
            .detail = "usize = 1",
        },
    });
}

test "dotCompletions - pointer types" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ip: InternPool = try .init(io, gpa);
    defer ip.deinit(gpa);

    const @"*u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = .u32_type,
        .flags = .{
            .size = .one,
        },
    } });
    const @"[]u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = .u32_type,
        .flags = .{
            .size = .slice,
        },
    } });
    const @"[]const u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = .u32_type,
        .flags = .{
            .size = .slice,
            .is_const = true,
        },
    } });
    const @"[*c]u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = .u32_type,
        .flags = .{
            .size = .c,
        },
    } });
    const @"[:0]const u8" = try ip.get(.{ .pointer_type = .{
        .elem_type = .u8_type,
        .sentinel = .zero_u8,
        .flags = .{
            .size = .slice,
            .is_const = true,
        },
    } });

    try testCompletion(&ip, try ip.getUnknown(@"*u32"), &.{
        .{
            .label = "*",
            .kind = .Operator,
            .detail = "u32",
        },
    });
    try testCompletion(&ip, try ip.getUnknown(@"[]u32"), &.{
        .{
            .label = "ptr",
            .kind = .Field,
            .detail = "[*]u32",
        },
        .{
            .label = "len",
            .kind = .Field,
            .detail = "usize",
        },
    });
    try testCompletion(&ip, try ip.getUnknown(@"[]const u32"), &.{
        .{
            .label = "ptr",
            .kind = .Field,
            .detail = "[*]const u32",
        },
        .{
            .label = "len",
            .kind = .Field,
            .detail = "usize",
        },
    });
    try testCompletion(&ip, try ip.getUnknown(@"[*c]u32"), &.{
        .{
            .label = "*",
            .kind = .Operator,
            .detail = "u32",
        },
        .{
            .label = "?",
            .kind = .Operator,
            .detail = "[*c]u32",
        },
    });
    try testCompletion(&ip, try ip.getUnknown(@"[:0]const u8"), &.{
        .{
            .label = "ptr",
            .kind = .Field,
            .detail = "[*:0]const u8",
        },
        .{
            .label = "len",
            .kind = .Field,
            .detail = "usize",
        },
    });
}

test "dotCompletions - single pointer indirection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ip: InternPool = try .init(io, gpa);
    defer ip.deinit(gpa);

    const @"[1]u32" = try ip.get(.{ .array_type = .{ .child = .u32_type, .len = 1 } });
    const @"*[1]u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = @"[1]u32",
        .flags = .{
            .size = .one,
        },
    } });
    const @"[*c]u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = .u32_type,
        .flags = .{
            .size = .c,
        },
    } });
    const @"**[1]u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = @"*[1]u32",
        .flags = .{
            .size = .one,
        },
    } });
    const @"[*][1]u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = @"[1]u32",
        .flags = .{
            .size = .many,
        },
    } });
    const @"*[*c]u32" = try ip.get(.{ .pointer_type = .{
        .elem_type = @"[*c]u32",
        .flags = .{
            .size = .one,
        },
    } });

    try testCompletion(&ip, try ip.getUnknown(@"*[1]u32"), &.{
        .{
            .label = "*",
            .kind = .Operator,
            .detail = "[1]u32",
        },
        .{
            .label = "len",
            .kind = .Field,
            .detail = "usize = 1",
        },
    });
    try testCompletion(&ip, try ip.getUnknown(@"**[1]u32"), &.{
        .{
            .label = "*",
            .kind = .Operator,
            .detail = "*[1]u32",
        },
    });
    try testCompletion(&ip, try ip.getUnknown(@"[*][1]u32"), &.{});

    try testCompletion(&ip, try ip.getUnknown(@"*[*c]u32"), &.{
        .{
            .label = "*",
            .kind = .Operator,
            .detail = "[*c]u32",
        },
    });
}

fn testCompletion(
    ip: *InternPool,
    index: InternPool.Index,
    expected: []const types.completion.Item,
) !void {
    const gpa = std.testing.allocator;
    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    var completions: Completions = .empty;

    _ = try dotCompletions(arena, &completions, ip, index, false, false, null);

    try std.testing.expectEqualDeep(expected, completions.items());
}
