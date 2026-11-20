//! Optional bulk-owned storage for a document's AST and derived indexes.
const std = @import("std");

const AnalysisArena = @This();

arena: ?*std.heap.ArenaAllocator = null,
/// False for the view handed to the previous handle so its deinit releases
/// neither the arena nor the derived structures inside it.
owned: bool = true,

pub const none: AnalysisArena = .{};

/// Bound on the capacity a reset keeps; larger arenas release everything.
const retained_capacity_limit = 16 * 1024 * 1024;

pub fn init(
    owner_allocator: std.mem.Allocator,
    backing_allocator: ?std.mem.Allocator,
) error{OutOfMemory}!AnalysisArena {
    const backing = backing_allocator orelse return .none;
    const arena = try owner_allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(backing);
    return .{ .arena = arena };
}

/// A non-owning view of the same storage.
pub fn borrow(self: AnalysisArena) AnalysisArena {
    return .{ .arena = self.arena, .owned = false };
}

/// Releases the contents but keeps the backing chunks for the next document
/// version, so an edit does not re-fault every page.
pub fn reset(self: AnalysisArena) void {
    const arena = self.arena orelse return;
    _ = arena.reset(.{ .retain_with_limit = retained_capacity_limit });
}

pub fn allocator(self: AnalysisArena, fallback: std.mem.Allocator) std.mem.Allocator {
    return if (self.arena) |arena| arena.allocator() else fallback;
}

pub fn isActive(self: AnalysisArena) bool {
    return self.arena != null;
}

pub fn sameStorage(a: AnalysisArena, b: AnalysisArena) bool {
    return a.arena == b.arena;
}

pub fn deinit(self: *AnalysisArena, owner_allocator: std.mem.Allocator) void {
    const arena = self.arena orelse {
        self.* = undefined;
        return;
    };
    if (self.owned) {
        arena.deinit();
        owner_allocator.destroy(arena);
    }
    self.* = undefined;
}

test "optional arena ownership" {
    var none_instance: AnalysisArena = try .init(std.testing.allocator, null);
    try std.testing.expect(!none_instance.isActive());
    try std.testing.expectEqual(std.testing.allocator, none_instance.allocator(std.testing.allocator));
    none_instance.deinit(std.testing.allocator);

    var arena_instance: AnalysisArena = try .init(std.testing.allocator, std.testing.allocator);
    defer arena_instance.deinit(std.testing.allocator);
    try std.testing.expect(arena_instance.isActive());
    try std.testing.expect(arena_instance.sameStorage(arena_instance));
    _ = try arena_instance.allocator(std.testing.allocator).alloc(u8, 1024);
}
