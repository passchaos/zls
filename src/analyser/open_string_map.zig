//! A string-keyed open-addressing map that skips the allocator's poison pass
//! for its entry array. Keys are borrowed slices; entries are never removed,
//! so lookups stop at the first empty control byte. Used for indexes that are
//! built once and read many times, such as field and completion name tables.
const std = @import("std");

pub const OpenStringMap = @This();

/// One byte per slot: zero means empty, non-zero means occupied.
control: []u8 = &.{},
entries: []Entry = &.{},
mask: usize = 0,
len: u32 = 0,

pub const Entry = struct {
    key: []const u8 = &.{},
    value: u32 = 0,
};

pub const empty: OpenStringMap = .{};

pub const GetOrPutResult = struct {
    found_existing: bool,
    value: *u32,
};

fn hashName(name: []const u8) usize {
    return @truncate(std.hash.Wyhash.hash(0, name));
}

/// Compare short keys without the out-of-line `mem.eql` call. Field and
/// completion names are usually well under 16 bytes, and the same word
/// comparison is used for the equality case on every probe.
inline fn keyEquals(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.len == 0 or a.ptr == b.ptr) return true;
    if (a.len <= 16) {
        if (a.len < 4) {
            const x = (a[0] ^ b[0]) | (a[a.len - 1] ^ b[a.len - 1]) | (a[a.len / 2] ^ b[a.len / 2]);
            return x == 0;
        }
        var x: u32 = 0;
        for ([_]usize{ 0, a.len - 4, (a.len / 8) * 4, a.len - 4 - ((a.len / 8) * 4) }) |n| {
            x |= @as(u32, @bitCast(a[n..][0..4].*)) ^ @as(u32, @bitCast(b[n..][0..4].*));
        }
        return x == 0;
    }
    return std.mem.eql(u8, a, b);
}

fn allocEntries(allocator: std.mem.Allocator, n: usize) error{OutOfMemory}![]Entry {
    const bytes = allocator.rawAlloc(n * @sizeOf(Entry), .fromByteUnits(@alignOf(Entry)), @returnAddress()) orelse
        return error.OutOfMemory;
    return @as([*]Entry, @ptrCast(@alignCast(bytes)))[0..n];
}

fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    const bytes: [*]u8 = @ptrCast(entries.ptr);
    allocator.rawFree(
        bytes[0 .. entries.len * @sizeOf(Entry)],
        .fromByteUnits(@alignOf(Entry)),
        @returnAddress(),
    );
}

pub fn count(self: *const OpenStringMap) u32 {
    return self.len;
}

pub fn deinit(self: *OpenStringMap, allocator: std.mem.Allocator) void {
    if (self.mask == 0) return;
    freeEntries(allocator, self.entries);
    allocator.free(self.control);
    self.* = .{};
}

pub fn get(self: *const OpenStringMap, name: []const u8) ?u32 {
    if (self.mask == 0) return null;
    var slot = hashName(name) & self.mask;
    while (self.control[slot] != 0) : (slot = (slot + 1) & self.mask) {
        if (keyEquals(self.entries[slot].key, name)) return self.entries[slot].value;
    }
    return null;
}

pub fn contains(self: *const OpenStringMap, name: []const u8) bool {
    return self.get(name) != null;
}

/// Insert `name` or return the existing slot. The map must already have room
/// for one more entry.
pub fn getOrPutAssumeCapacity(self: *OpenStringMap, name: []const u8) GetOrPutResult {
    std.debug.assert(self.mask != 0);
    var slot = hashName(name) & self.mask;
    while (self.control[slot] != 0) : (slot = (slot + 1) & self.mask) {
        if (keyEquals(self.entries[slot].key, name))
            return .{ .found_existing = true, .value = &self.entries[slot].value };
    }
    self.control[slot] = 1;
    self.entries[slot] = .{ .key = name };
    self.len += 1;
    return .{ .found_existing = false, .value = &self.entries[slot].value };
}

/// Ensure the map can hold `expected` entries at a load of at most one half.
pub fn ensureTotalCapacity(self: *OpenStringMap, allocator: std.mem.Allocator, expected: u32) error{OutOfMemory}!void {
    if (self.mask != 0 and expected <= (self.mask + 1) / 2) return;
    const needed = @max(@as(usize, expected), 8);
    const capacity = std.math.ceilPowerOfTwo(usize, needed * 2) catch return error.OutOfMemory;
    if (self.mask != 0 and capacity <= self.mask + 1) return;

    const control = try allocator.alloc(u8, capacity);
    errdefer allocator.free(control);
    @memset(control, 0);
    const entries = try allocEntries(allocator, capacity);
    errdefer freeEntries(allocator, entries);

    var map: OpenStringMap = .{ .control = control, .entries = entries, .mask = capacity - 1 };
    if (self.mask != 0) {
        var i: usize = 0;
        while (i <= self.mask) : (i += 1) {
            if (self.control[i] == 0) continue;
            const entry = self.entries[i];
            var slot = hashName(entry.key) & map.mask;
            while (map.control[slot] != 0) : (slot = (slot + 1) & map.mask) {}
            map.control[slot] = 1;
            map.entries[slot] = entry;
            map.len += 1;
        }
        freeEntries(allocator, self.entries);
        allocator.free(self.control);
    }
    self.* = map;
}

pub fn ensureUnusedCapacity(self: *OpenStringMap, allocator: std.mem.Allocator, additional: u32) error{OutOfMemory}!void {
    if (self.mask != 0 and self.len + additional <= (self.mask + 1) / 2) return;
    try self.ensureTotalCapacity(allocator, self.len + additional);
}

test "open string map inserts, finds, and grows" {
    const allocator = std.testing.allocator;
    var map: OpenStringMap = .empty;
    defer map.deinit(allocator);

    try map.ensureTotalCapacity(allocator, 3);
    for ([_][]const u8{ "a", "bb", "ccc" }, 0..) |name, index| {
        const entry = map.getOrPutAssumeCapacity(name);
        try std.testing.expect(!entry.found_existing);
        entry.value.* = @intCast(index);
    }
    try std.testing.expectEqual(@as(?u32, 0), map.get("a"));
    try std.testing.expectEqual(@as(?u32, 2), map.get("ccc"));
    try std.testing.expectEqual(@as(?u32, null), map.get("dddd"));

    const duplicate = map.getOrPutAssumeCapacity("bb");
    try std.testing.expect(duplicate.found_existing);
    try std.testing.expectEqual(@as(u32, 1), duplicate.value.*);

    try map.ensureUnusedCapacity(allocator, 100);
    var name_buffers: [100][16]u8 = undefined;
    for (0..100) |index| {
        const name = try std.fmt.bufPrint(&name_buffers[index], "name-{d}", .{index});
        const entry = map.getOrPutAssumeCapacity(name);
        if (!entry.found_existing) entry.value.* = @intCast(100 + index);
    }
    try std.testing.expectEqual(@as(?u32, 2), map.get("ccc"));
    try std.testing.expectEqual(@as(u32, 103), map.count());
}
