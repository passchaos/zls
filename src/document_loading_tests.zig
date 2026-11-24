const std = @import("std");

/// Keep the document-loading concurrency tests separate from the store.
pub fn Tests(comptime Store: type, comptime HandleFuture: type) type {
    return struct {
        const Uri = @import("Uri.zig");
        const Operation = enum { lookup, iterate, symbols };

        fn awaitDocument(store: *Store, uri: Uri, operation: Operation) !void {
            switch (operation) {
                .lookup => try std.testing.expect(try store.getOrLoadHandle(uri) == null),
                .iterate => {
                    var iterator: Store.HandleIterator = .{ .store = store };
                    try std.testing.expect(iterator.next() == null);
                },
                .symbols => {
                    var handles = try store.loadTrigramStoreList(&.{}, std.testing.allocator, 0);
                    defer handles.deinit(std.testing.allocator);
                    try std.testing.expectEqual(0, handles.items.len);
                },
            }
        }

        test "pending document loads release the store mutex" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            for (std.enums.values(Operation)) |operation| {
                // Failed loads carry no live Handle, so this fixture needs no
                // compiler configuration or diagnostics transport.
                var store: Store = .{
                    .io = io,
                    .allocator = allocator,
                    .config = undefined,
                    .diagnostics_collection = undefined,
                };
                defer store.deinit();
                const uri = try Uri.parse(allocator, "file:///zls-pending-load-test.zig");
                const future = try allocator.create(HandleFuture);
                future.* = .{ .event = .unset, .handle = undefined, .err = error.FileNotFound };
                try store.handles.put(allocator, uri, future);

                var worker = try std.Io.concurrent(io, awaitDocument, .{ &store, uri, operation });
                defer worker.cancel(io) catch {};
                // Wait for the actual future wait, rather than assuming a
                // scheduler delay is enough to put the reader in position.
                var attempts: usize = 0;
                while (@atomicLoad(std.Io.Event, &future.event, .acquire) != .waiting and attempts < 1000) : (attempts += 1) {
                    try std.Io.sleep(io, .fromMilliseconds(1), .awake);
                }
                const was_waiting = @atomicLoad(std.Io.Event, &future.event, .acquire) == .waiting;
                const lock_available = store.mutex.tryLock();
                if (lock_available) {
                    // Concurrent loads can relocate the map while a reader
                    // awaits a document. It must reacquire entry pointers.
                    store.handles.ensureUnusedCapacity(allocator, 128) catch |err| {
                        store.mutex.unlock(io);
                        future.event.set(io);
                        return err;
                    };
                    store.mutex.unlock(io);
                }
                // Always release the reader, including on the old broken
                // implementation, so a regression fails instead of hanging.
                future.event.set(io);
                try worker.await(io);
                try std.testing.expect(was_waiting);
                try std.testing.expect(lock_available);
            }
        }
    };
}
