//! Field names are immutable within a materialized value. Wide values share
//! this index across copies; small values retain allocation-free linear lookup.
const std = @import("std");
const OpenStringMap = @import("open_string_map.zig").OpenStringMap;
const Index = @This();

names: OpenStringMap = .empty,
/// Whether the indexed fields contained duplicate names. Callers that rely
/// on unique names can reject the value without a separate name map.
has_duplicates: bool = false,
pub const minimum_fields = 16;

pub fn create(allocator: std.mem.Allocator, fields: anytype) error{OutOfMemory}!?*const Index {
    if (fields.len < minimum_fields) return null;
    const index = try allocator.create(Index);
    errdefer allocator.destroy(index);
    index.* = .{};
    errdefer index.names.deinit(allocator);
    try index.names.ensureTotalCapacity(allocator, @intCast(fields.len));
    for (fields, 0..) |field, position| {
        // Match the first entry on malformed input, just like linear lookup.
        const entry = index.names.getOrPutAssumeCapacity(field.name);
        if (entry.found_existing) {
            index.has_duplicates = true;
        } else {
            entry.value.* = @intCast(position);
        }
    }
    return index;
}

/// Same as `create`, for a plain list of names that are already stable.
pub fn createFromNames(allocator: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}!?*const Index {
    if (names.len < minimum_fields) return null;
    const index = try allocator.create(Index);
    errdefer allocator.destroy(index);
    index.* = .{};
    errdefer index.names.deinit(allocator);
    try index.names.ensureTotalCapacity(allocator, @intCast(names.len));
    for (names, 0..) |name, position| {
        const entry = index.names.getOrPutAssumeCapacity(name);
        if (entry.found_existing) {
            index.has_duplicates = true;
        } else {
            entry.value.* = @intCast(position);
        }
    }
    return index;
}

pub fn lookup(index: ?*const Index, fields: anytype, name: []const u8) ?usize {
    if (index) |indexed| return if (indexed.names.get(name)) |position| position else null;
    for (fields, 0..) |field, position| {
        if (std.mem.eql(u8, field.name, name)) return position;
    }
    return null;
}

test "field index keeps linear lookup below the minimum width" {
    const allocator = std.testing.allocator;
    const Field = struct { name: []const u8 };
    const small = [_]Field{ .{ .name = "a" }, .{ .name = "b" } };
    try std.testing.expect((try Index.create(allocator, &small)) == null);
    try std.testing.expectEqual(@as(?usize, 1), Index.lookup(null, &small, "b"));
    try std.testing.expectEqual(@as(?usize, null), Index.lookup(null, &small, "absent"));
}

test "field index preserves the first position for duplicate names" {
    const allocator = std.testing.allocator;
    const Field = struct { name: []const u8 };
    const fields = try allocator.alloc(Field, minimum_fields);
    defer allocator.free(fields);
    for (fields, 0..) |*field, index| {
        field.* = .{ .name = try std.fmt.allocPrint(allocator, "f{d}", .{index}) };
    }
    defer for (fields) |field| allocator.free(field.name);
    allocator.free(fields[minimum_fields - 1].name);
    fields[minimum_fields - 1].name = try allocator.dupe(u8, "f0");
    const index = try Index.create(allocator, fields);
    defer if (index) |created| {
        var names = created.names;
        names.deinit(allocator);
        allocator.destroy(@constCast(created));
    };
    try std.testing.expect(index != null);
    try std.testing.expect(index.?.has_duplicates);
    try std.testing.expectEqual(@as(?usize, 7), Index.lookup(index, fields, "f7"));
    try std.testing.expectEqual(@as(?usize, null), Index.lookup(index, fields, "absent"));
    try std.testing.expectEqual(@as(?usize, 0), Index.lookup(index, fields, "f0"));
}

test "field index reports unique names" {
    const allocator = std.testing.allocator;
    const Field = struct { name: []const u8 };
    var fields: [minimum_fields]Field = undefined;
    for (&fields, 0..) |*field, index| {
        field.* = .{ .name = try std.fmt.allocPrint(allocator, "g{d}", .{index}) };
    }
    defer for (&fields) |field| allocator.free(field.name);
    const index = try Index.create(allocator, &fields);
    defer if (index) |created| {
        var names = created.names;
        names.deinit(allocator);
        allocator.destroy(@constCast(created));
    };
    try std.testing.expect(index != null);
    try std.testing.expect(!index.?.has_duplicates);
}
