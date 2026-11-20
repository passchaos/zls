const std = @import("std");

/// Grows a `MultiArrayList` to at least `minimum_capacity` without the
/// safe-mode poison fill that `Allocator.alloc` adds. The caller must write
/// every element before it is read, which holds for append-only builders.
pub fn ensureTotalCapacityUnpoisoned(
    allocator: std.mem.Allocator,
    list: anytype,
    minimum_capacity: usize,
) error{OutOfMemory}!void {
    if (minimum_capacity <= list.capacity) return;
    const List = @TypeOf(list.*);
    const new_capacity = List.growCapacity(minimum_capacity);
    const fields = std.enums.values(List.Field);

    comptime var max_alignment: usize = 1;
    inline for (fields) |field| {
        const Field = @typeInfo(@TypeOf(list.items(field))).pointer.child;
        max_alignment = @max(max_alignment, @alignOf(Field));
    }
    const alignment: std.mem.Alignment = .fromByteUnits(max_alignment);

    const new_bytes = allocator.rawAlloc(
        List.capacityInBytes(new_capacity),
        alignment,
        @returnAddress(),
    ) orelse return error.OutOfMemory;

    const old = list.*;
    list.bytes = new_bytes;
    list.capacity = new_capacity;
    // MultiArrayList stores one contiguous array per field, so the used
    // elements are copied field by field.
    inline for (fields) |field| {
        @memcpy(list.items(field)[0..old.len], old.items(field)[0..old.len]);
    }
    if (old.capacity != 0) {
        allocator.rawFree(old.bytes[0..List.capacityInBytes(old.capacity)], alignment, @returnAddress());
    }
}

/// Frees a `MultiArrayList` without the safe-mode poison pass that
/// `Allocator.free` performs over the whole capacity.
pub fn deinitUnpoisoned(allocator: std.mem.Allocator, list: anytype) void {
    if (list.capacity == 0) return;
    const List = @TypeOf(list.*);
    comptime var max_alignment: usize = 1;
    inline for (std.enums.values(List.Field)) |field| {
        const Field = @typeInfo(@TypeOf(list.items(field))).pointer.child;
        max_alignment = @max(max_alignment, @alignOf(Field));
    }
    const alignment: std.mem.Alignment = .fromByteUnits(max_alignment);
    allocator.rawFree(list.bytes[0..List.capacityInBytes(list.capacity)], alignment, @returnAddress());
    list.* = .empty;
}

/// `MultiArrayList.Slice` counterpart of `deinitUnpoisoned`.
pub fn deinitSliceUnpoisoned(allocator: std.mem.Allocator, slice: anytype) void {
    if (slice.capacity == 0) return;
    var list = slice.toMultiArrayList();
    deinitUnpoisoned(allocator, &list);
    slice.* = .empty;
}

/// Frees an `std.ArrayList` without the safe-mode poison pass.
pub fn deinitArrayListUnpoisoned(allocator: std.mem.Allocator, list: anytype) void {
    if (list.capacity != 0) {
        const T = std.meta.Elem(@TypeOf(list.items));
        allocator.rawFree(std.mem.sliceAsBytes(list.allocatedSlice()), .fromByteUnits(@alignOf(T)), @returnAddress());
    }
    list.* = .empty;
}

/// Copies `items` into a raw allocation without the safe-mode poison fill.
pub fn dupeUnpoisoned(allocator: std.mem.Allocator, comptime T: type, items: []const T) error{OutOfMemory}![]T {
    if (items.len == 0) return allocator.alloc(T, 0);
    const bytes = allocator.rawAlloc(
        items.len * @sizeOf(T),
        .fromByteUnits(@alignOf(T)),
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    const result: [*]T = @ptrCast(@alignCast(bytes));
    @memcpy(result[0..items.len], items);
    return result[0..items.len];
}

/// Grows an `std.ArrayList` without the safe-mode poison fill. The caller
/// must write every appended element before it is read.
pub fn ensureArrayListCapacityUnpoisoned(
    allocator: std.mem.Allocator,
    list: anytype,
    minimum_capacity: usize,
) error{OutOfMemory}!void {
    if (minimum_capacity <= list.capacity) return;
    const T = std.meta.Elem(@TypeOf(list.items));
    const new_capacity = std.ArrayList(T).growCapacity(minimum_capacity);
    const new_bytes = allocator.rawAlloc(
        new_capacity * @sizeOf(T),
        .fromByteUnits(@alignOf(T)),
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    const new_items: [*]T = @ptrCast(@alignCast(new_bytes));
    @memcpy(new_items[0..list.items.len], list.items);
    if (list.capacity != 0) {
        allocator.rawFree(std.mem.sliceAsBytes(list.allocatedSlice()), .fromByteUnits(@alignOf(T)), @returnAddress());
    }
    list.items.ptr = new_items;
    list.capacity = new_capacity;
}

/// Grows an `std.array_hash_map` entry storage without the safe-mode poison
/// fill, then lets the map allocate its index header when the requested
/// capacity crosses the linear-scan threshold. Every entry is written before
/// it is read.
pub fn ensureMapCapacityUnpoisoned(
    allocator: std.mem.Allocator,
    map: anytype,
    capacity: usize,
) error{OutOfMemory}!void {
    if (capacity > map.entries.capacity) {
        try ensureTotalCapacityUnpoisoned(allocator, &map.entries, capacity);
    }
    // `capacity()` caps at the linear-scan threshold while no index header
    // exists, so this only allocates the header when the map needs one.
    if (capacity > map.capacity()) {
        try map.ensureTotalCapacity(allocator, capacity);
    }
}

/// Clones an `std.array_hash_map` without poisoning the entry arrays. Maps
/// that already have an index header take the standard clone path.
pub fn cloneMapUnpoisoned(allocator: std.mem.Allocator, map: anytype) error{OutOfMemory}!@TypeOf(map) {
    if (map.index_header != null) return map.clone(allocator);
    var copy: @TypeOf(map) = .empty;
    errdefer if (copy.entries.capacity != 0) copy.entries.deinit(allocator);
    if (map.entries.len != 0) {
        try ensureTotalCapacityUnpoisoned(allocator, &copy.entries, map.entries.len);
        copy.entries.len = map.entries.len;
        inline for (std.enums.values(@TypeOf(map.entries).Field)) |field| {
            @memcpy(copy.entries.items(field), map.entries.items(field));
        }
    }
    return copy;
}

test "unpoisoned token parsing under allocation failure" {
    const source = "const a = 1;\nconst b = 2;\n";
    const Test = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var tokens: std.zig.Ast.TokenList = .empty;
            errdefer if (tokens.capacity != 0) tokens.deinit(allocator);
            try ensureTotalCapacityUnpoisoned(allocator, &tokens, source.len / 8 + 1);
            var tokenizer: std.zig.Tokenizer = .init(source);
            while (true) {
                const token = tokenizer.next();
                if (tokens.len == tokens.capacity)
                    try ensureTotalCapacityUnpoisoned(allocator, &tokens, tokens.len + 1);
                tokens.appendAssumeCapacity(.{ .tag = token.tag, .start = @intCast(token.loc.start) });
                if (token.tag == .eof) break;
            }
            var slice = tokens.slice();
            tokens = .empty;
            errdefer slice.deinit(allocator);
            var tree = try std.zig.Ast.parseTokens(allocator, source, slice, .zig);
            tree.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Test.run, .{});
}

test "unpoisoned growth preserves elements" {
    const Item = struct { large: u64, small: u8, medium: u32 };
    const allocator = std.testing.allocator;
    var list: std.MultiArrayList(Item) = .empty;
    defer list.deinit(allocator);

    for (0..100) |index| {
        if (list.len == list.capacity) try ensureTotalCapacityUnpoisoned(allocator, &list, list.len + 1);
        list.appendAssumeCapacity(.{
            .large = index * 101,
            .small = @intCast(index),
            .medium = @intCast(index * 17),
        });
    }

    try std.testing.expectEqual(@as(usize, 100), list.len);
    for (list.items(.large), list.items(.small), list.items(.medium), 0..) |large, small, medium, index| {
        try std.testing.expectEqual(@as(u64, index) * 101, large);
        try std.testing.expectEqual(@as(u8, @intCast(index)), small);
        try std.testing.expectEqual(@as(u32, @intCast(index * 17)), medium);
    }
}

test "unpoisoned map growth and clone preserve entries" {
    const Context = struct {
        pub fn hash(_: @This(), key: u32) u32 {
            return key;
        }
        pub fn eql(_: @This(), a: u32, b: u32, _: usize) bool {
            return a == b;
        }
    };
    const Map = std.array_hash_map.Custom(u32, u64, Context, true);
    const allocator = std.testing.allocator;

    var map: Map = .empty;
    defer map.deinit(allocator);
    try ensureMapCapacityUnpoisoned(allocator, &map, 2);
    try map.put(allocator, 1, 10);
    try map.put(allocator, 2, 20);

    var small = try cloneMapUnpoisoned(allocator, map);
    defer small.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), small.count());
    try std.testing.expectEqual(@as(?u64, 10), small.get(1));
    try std.testing.expectEqual(@as(?u64, 20), small.get(2));

    // Cross the linear-scan threshold so the index header path is covered.
    try ensureMapCapacityUnpoisoned(allocator, &map, 20);
    for (0..20) |index| try map.put(allocator, @intCast(index), index * 3);

    var large = try cloneMapUnpoisoned(allocator, map);
    defer large.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 20), large.count());
    for (0..20) |index| {
        try std.testing.expectEqual(@as(?u64, index * 3), large.get(@intCast(index)));
    }
}

test "unpoisoned deinit releases storage" {
    const Item = struct { large: u64, small: u8, medium: u32 };
    const allocator = std.testing.allocator;

    var list: std.MultiArrayList(Item) = .empty;
    try ensureTotalCapacityUnpoisoned(allocator, &list, 4);
    list.appendAssumeCapacity(.{ .large = 1, .small = 2, .medium = 3 });
    deinitUnpoisoned(allocator, &list);
    try std.testing.expectEqual(@as(usize, 0), list.capacity);

    var sliced: std.MultiArrayList(Item) = .empty;
    try ensureTotalCapacityUnpoisoned(allocator, &sliced, 2);
    sliced.appendAssumeCapacity(.{ .large = 4, .small = 5, .medium = 6 });
    var slice = sliced.slice();
    deinitSliceUnpoisoned(allocator, &slice);
    try std.testing.expectEqual(@as(usize, 0), slice.capacity);

    var array: std.ArrayList(u32) = .empty;
    try array.append(allocator, 7);
    deinitArrayListUnpoisoned(allocator, &array);
    try std.testing.expectEqual(@as(usize, 0), array.capacity);
}

test "unpoisoned array list growth preserves elements" {
    const Item = struct { large: u64, small: u8 };
    const allocator = std.testing.allocator;
    var list: std.ArrayList(Item) = .empty;
    defer deinitArrayListUnpoisoned(allocator, &list);

    for (0..100) |index| {
        if (list.items.len == list.capacity) {
            try ensureArrayListCapacityUnpoisoned(allocator, &list, list.items.len + 1);
        }
        list.appendAssumeCapacity(.{ .large = index * 7, .small = @intCast(index) });
    }

    try std.testing.expectEqual(@as(usize, 100), list.items.len);
    for (list.items, 0..) |item, index| {
        try std.testing.expectEqual(@as(u64, index) * 7, item.large);
        try std.testing.expectEqual(@as(u8, @intCast(index)), item.small);
    }
}

/// Shrinks a MultiArrayList to its current length. The fields are first
/// compacted within the existing backing allocation so allocators that support
/// in-place shrinking can avoid allocating and copying a second buffer.
pub fn shrinkAndFree(allocator: std.mem.Allocator, list: anytype) error{OutOfMemory}!void {
    if (list.capacity == list.len) return;
    if (list.len == 0) {
        list.clearAndFree(allocator);
        return;
    }

    const List = @TypeOf(list.*);
    const fields = std.enums.values(List.Field);
    const old_slice = list.slice();
    const old_byte_len = List.capacityInBytes(list.capacity);
    const new_byte_len = List.capacityInBytes(list.len);

    comptime var max_alignment: usize = 1;
    inline for (fields) |field| {
        const Field = @typeInfo(@TypeOf(old_slice.items(field))).pointer.child;
        max_alignment = @max(max_alignment, @alignOf(Field));
    }

    // Compact fields toward the beginning in physical allocation order so
    // that unread source data is never overwritten.
    for (0..fields.len) |physical_index| {
        inline for (fields) |field| {
            var field_physical_index: usize = 0;
            inline for (fields) |other| {
                field_physical_index += @intFromBool(
                    @intFromPtr(old_slice.ptrs[@intFromEnum(other)]) <
                        @intFromPtr(old_slice.ptrs[@intFromEnum(field)]),
                );
            }
            if (field_physical_index == physical_index) {
                const Field = @typeInfo(@TypeOf(old_slice.items(field))).pointer.child;
                var destination_offset: usize = 0;
                inline for (fields) |other| {
                    const Other = @typeInfo(@TypeOf(old_slice.items(other))).pointer.child;
                    if (@intFromPtr(old_slice.ptrs[@intFromEnum(other)]) <
                        @intFromPtr(old_slice.ptrs[@intFromEnum(field)]))
                    {
                        destination_offset += @sizeOf(Other) * list.len;
                    }
                }
                const destination: [*]Field = @ptrCast(@alignCast(list.bytes + destination_offset));
                @memmove(destination[0..list.len], old_slice.items(field));
            }
        }
    }

    const alignment: std.mem.Alignment = .fromByteUnits(max_alignment);
    if (allocator.rawResize(list.bytes[0..old_byte_len], alignment, new_byte_len, @returnAddress())) {
        list.capacity = list.len;
        return;
    }

    // Restore the original field layout in reverse physical order before
    // falling back to MultiArrayList's allocating implementation.
    var physical_index = fields.len;
    while (physical_index != 0) {
        physical_index -= 1;
        inline for (fields) |field| {
            var field_physical_index: usize = 0;
            inline for (fields) |other| {
                field_physical_index += @intFromBool(
                    @intFromPtr(old_slice.ptrs[@intFromEnum(other)]) <
                        @intFromPtr(old_slice.ptrs[@intFromEnum(field)]),
                );
            }
            if (field_physical_index == physical_index) {
                const Field = @typeInfo(@TypeOf(old_slice.items(field))).pointer.child;
                var source_offset: usize = 0;
                inline for (fields) |other| {
                    const Other = @typeInfo(@TypeOf(old_slice.items(other))).pointer.child;
                    if (@intFromPtr(old_slice.ptrs[@intFromEnum(other)]) <
                        @intFromPtr(old_slice.ptrs[@intFromEnum(field)]))
                    {
                        source_offset += @sizeOf(Other) * list.len;
                    }
                }
                const source: [*]const Field = @ptrCast(@alignCast(list.bytes + source_offset));
                @memmove(old_slice.items(field), source[0..list.len]);
            }
        }
    }
    try list.setCapacity(allocator, list.len);
}

test "in-place compaction preserves multi-array fields" {
    const Item = struct { large: u64, small: u8, medium: u32 };
    var backing: [2048]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    const allocator = fixed.allocator();

    var list: std.MultiArrayList(Item) = .empty;
    defer list.deinit(allocator);
    try list.ensureTotalCapacity(allocator, 32);
    for (0..11) |index| {
        try list.append(allocator, .{
            .large = index * 101,
            .small = @intCast(index),
            .medium = @intCast(index * 17),
        });
    }

    const bytes_before = fixed.end_index;
    try shrinkAndFree(allocator, &list);
    try std.testing.expectEqual(list.len, list.capacity);
    try std.testing.expect(fixed.end_index < bytes_before);
    try expectTestItems(list);
}

test "multi-array compaction falls back safely" {
    const Item = struct { large: u64, small: u8, medium: u32 };
    var empty: std.MultiArrayList(Item) = .empty;
    try shrinkAndFree(std.testing.allocator, &empty);
    try std.testing.expectEqual(0, empty.capacity);

    var list: std.MultiArrayList(Item) = .empty;
    defer list.deinit(std.testing.allocator);
    try list.ensureTotalCapacity(std.testing.allocator, 32);
    for (0..11) |index| {
        try list.append(std.testing.allocator, .{
            .large = index * 101,
            .small = @intCast(index),
            .medium = @intCast(index * 17),
        });
    }

    const old_capacity = list.capacity;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 0,
        .resize_fail_index = 0,
    });
    try std.testing.expectError(error.OutOfMemory, shrinkAndFree(failing.allocator(), &list));
    try std.testing.expectEqual(old_capacity, list.capacity);
    try expectTestItems(list);

    var fallback = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .resize_fail_index = 0,
    });
    try shrinkAndFree(fallback.allocator(), &list);
    try std.testing.expectEqual(list.len, list.capacity);
    try std.testing.expectEqual(1, fallback.allocations);
    try expectTestItems(list);
}

fn expectTestItems(list: anytype) !void {
    for (0..list.len) |index| {
        try std.testing.expectEqual(@as(u64, index * 101), list.items(.large)[index]);
        try std.testing.expectEqual(@as(u8, @intCast(index)), list.items(.small)[index]);
        try std.testing.expectEqual(@as(u32, @intCast(index * 17)), list.items(.medium)[index]);
    }
}
