const std = @import("std");
const lsp = @import("lsp");

pub fn Tests(comptime Collection: type) type {
    return struct {
        const DelayedTransport = struct {
            transport: lsp.Transport = .{ .vtable = &.{
                .readJsonMessage = read,
                .writeJsonMessage = write,
            } },
            mutex: std.Io.Mutex = .init,
            first_entered: std.Io.Event = .unset,
            release_first: std.Io.Event = .unset,
            second_written: std.Io.Event = .unset,
            call_count: std.atomic.Value(u32) = .init(0),
            messages: std.ArrayList([]u8) = .empty,

            fn read(_: *lsp.Transport, _: std.Io, _: std.mem.Allocator) lsp.Transport.ReadError![]u8 {
                return error.EndOfStream;
            }

            fn write(transport: *lsp.Transport, io: std.Io, message: []const u8) lsp.Transport.WriteError!void {
                const self: *DelayedTransport = @fieldParentPtr("transport", transport);
                const call = self.call_count.fetchAdd(1, .monotonic);
                if (call == 0) {
                    // Delay before taking the transport's write lock, as a
                    // publisher can be descheduled between snapshot and I/O.
                    self.first_entered.set(io);
                    self.release_first.waitUncancelable(io);
                }
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const owned = std.testing.allocator.dupe(u8, message) catch return error.Unexpected;
                self.messages.append(std.testing.allocator, owned) catch {
                    std.testing.allocator.free(owned);
                    return error.Unexpected;
                };
                if (call != 0) self.second_written.set(io);
            }

            fn deinit(self: *DelayedTransport) void {
                for (self.messages.items) |message| std.testing.allocator.free(message);
                self.messages.deinit(std.testing.allocator);
            }
        };

        test "diagnostic publication preserves snapshot order" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var transport: DelayedTransport = .{};
            defer transport.deinit();
            var collection: Collection = .{
                .io = io,
                .allocator = allocator,
                .transport = &transport.transport,
            };
            defer collection.deinit();
            var wip: std.zig.ErrorBundle.Wip = undefined;
            try wip.init(allocator);
            defer wip.deinit();
            const location = try wip.addSourceLocation(.{
                .src_path = try wip.addString("/project/main.zig"),
                .line = 44,
                .column = 20,
                .span_start = 20,
                .span_main = 20,
                .span_end = 24,
                .source_line = try wip.addString("    tools: ?[]Tool null,"),
            });
            try wip.addRootErrorMessage(.{
                .msg = try wip.addString("expected ',' after field"),
                .src_loc = location,
            });
            var bundle = try wip.toOwnedBundle("");
            defer bundle.deinit(allocator);
            try collection.pushErrorBundle(.parse, 1, null, bundle);

            var old_publisher = try std.Io.concurrent(io, Collection.publishDiagnostics, .{&collection});
            defer old_publisher.cancel(io) catch {};
            try transport.first_entered.wait(io);
            defer transport.release_first.set(io);

            // The corrected source produces an empty diagnostic set while
            // the previous error's notification has not reached the client.
            try collection.pushErrorBundle(.parse, 2, null, .empty);
            var new_publisher = try std.Io.concurrent(io, Collection.publishDiagnostics, .{&collection});
            defer new_publisher.cancel(io) catch {};
            // Give the newer publisher a chance to overtake the delayed one.
            // Serialization blocks it, so timing out is expected after the fix.
            transport.second_written.waitTimeout(io, .{ .duration = .{
                .raw = .fromMilliseconds(200),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return err,
            };
            transport.release_first.set(io);
            try old_publisher.await(io);
            try new_publisher.await(io);
            try std.testing.expectEqual(2, transport.messages.items.len);
            const last = try std.json.parseFromSlice(std.json.Value, allocator, transport.messages.items[1], .{});
            defer last.deinit();
            const diagnostics = last.value.object.get("params").?.object.get("diagnostics").?.array.items;
            try std.testing.expectEqual(0, diagnostics.len);
        }
    };
}
