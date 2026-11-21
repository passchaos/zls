const std = @import("std");
const zls = @import("zls");

const Context = @import("../context.zig").Context;

const types = zls.lsp.types;

const allocator: std.mem.Allocator = std.testing.allocator;

test "container decl" {
    try testDocumentSymbol(
        \\const S = struct {
        \\    fn f() void {}
        \\};
    ,
        \\Constant S
        \\  Function f (fn f() void)
    );
    try testDocumentSymbol(
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {}
        \\};
    ,
        \\Constant S
        \\  Field alpha (S)
        \\  Function f (fn f() void)
    );
}

test "container methods" {
    try testDocumentSymbol(
        \\const S = struct {
        \\    fn create() S {}
        \\    fn byValue(_: S) void {}
        \\    fn byPointer(_: *const S) void {}
        \\    fn genericSelf(_: anytype) void {}
        \\};
    ,
        \\Constant S
        \\  Function create (fn create() S)
        \\  Method byValue (fn byValue(_: S) void)
        \\  Method byPointer (fn byPointer(_: *const S) void)
        \\  Method genericSelf (fn genericSelf(_: anytype) void)
    );
}

test "tuple" {
    try testDocumentSymbol(
        \\const S = struct {
        \\    []const u8,
        \\    u32,
        \\};
    ,
        \\Constant S
    );
}

test "union" {
    try testDocumentSymbol(
        \\const U = union {
        \\    alpha: u32,
        \\    beta,
        \\};
    ,
        \\Constant U
        \\  Field alpha (U)
        \\  Field beta (U)
    );
}

test "enum" {
    try testDocumentSymbol(
        \\const E = enum {
        \\    alpha,
        \\    beta,
        \\};
    ,
        \\Constant E
        \\  EnumMember alpha (E)
        \\  EnumMember beta (E)
    );
}

test "invalid tuple-like container" {
    try testDocumentSymbol(
        \\const E = enum {
        \\    '=',
        \\};
    ,
        \\Constant E
    );
    try testDocumentSymbol(
        \\const E = enum {
        \\    @src
        \\};
    ,
        \\Constant E
    );
    try testDocumentSymbol(
        \\const U = union {
        \\    '=',
        \\};
    ,
        \\Constant U
    );
    try testDocumentSymbol(
        \\const U = union(enum) {
        \\    '=',
        \\};
    ,
        \\Constant U
    );
}

test "extern function" {
    try testDocumentSymbol(
        \\fn foo() void;
    ,
        \\Function foo (fn foo() void)
    );
}

test "test decl" {
    try testDocumentSymbol(
        \\test foo {}
        \\test "bar" {}
        \\test {}
    ,
        \\Method foo
        \\Method bar
    );
}

test "root container field" {
    try testDocumentSymbol(
        \\foo: u32,
    ,
        \\Field foo
    );
}

// https://github.com/zigtools/zls/issues/1583
test "builtin" {
    try testDocumentSymbol(
        \\comptime {
        \\    @abs();
        \\    @foo();
        \\    @foo
        \\}
        \\
    ,
        \\
    );
}

// https://github.com/zigtools/zls/issues/986
test "nested struct with self" {
    try testDocumentSymbol(
        \\const Foo = struct {
        \\    const Self = @This();
        \\    pub fn foo() !Self {}
        \\    const Bar = union {};
        \\};
    ,
        \\Constant Foo
        \\  Constant Self
        \\  Function foo (fn foo() !Self)
        \\  Constant Bar
    );
}

test "invalid top level enum literal" {
    try testDocumentSymbol(
        \\.foo: u32,
    ,
        \\
    );
}

test "decl names that are empty or contain whitespace return non-empty document symbol" {
    try testDocumentSymbol(
        \\test "" {}
        \\test "          " {}
        \\test " a " {}
        \\const @"" = 0;
        \\const @"   " = 0;
        \\const @" a " = 0;
    ,
        \\Method ""
        \\Method "          "
        \\Method " a "
        \\Constant @""
        \\Constant @"   "
        \\Constant @" a "
    );
}

test "nested function declarations" {
    try testDocumentSymbol(
        \\fn outer(_: struct {
        \\    fn foo() void {}
        \\}) void {
        \\    _ = struct {
        \\        fn inner() void {
        \\            //
        \\        }
        \\    };
        \\}
    ,
        \\Function outer (fn outer(_: struct {
        \\    fn foo() void {}
        \\}) void)
        \\  Function foo (fn foo() void)
        \\  Function inner (fn inner() void)
    );
}

fn testDocumentSymbol(source: []const u8, expected: []const u8) !void {
    var ctx: Context = try .init();
    defer ctx.deinit();

    const test_uri = try ctx.addDocument(.{ .source = source });

    const params: types.DocumentSymbol.Params = .{
        .textDocument = .{ .uri = test_uri.raw },
    };

    const response = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/documentSymbol", params) orelse {
        std.debug.print("Server returned `null` as the result\n", .{});
        return error.InvalidResponse;
    };

    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(allocator);

    var stack_buffer: [16][]const types.DocumentSymbol = undefined;
    var stack: std.ArrayList([]const types.DocumentSymbol) = .initBuffer(&stack_buffer);
    stack.appendAssumeCapacity(response.document_symbols);

    while (stack.items.len > 0) {
        const depth = stack.items.len - 1;
        const top = stack.items[depth];
        if (top.len > 0) {
            try actual.appendNTimes(allocator, ' ', depth * 2);
            try actual.print(allocator, "{t} {s}", .{ top[0].kind, top[0].name });
            if (top[0].detail) |detail| try actual.print(allocator, " ({s})", .{detail});
            try actual.append(allocator, '\n');
            if (top[0].children) |children| {
                try stack.appendBounded(children);
            }
            stack.items[depth] = top[1..];
        } else {
            _ = stack.pop();
        }
    }
    _ = actual.pop(); // Final \n

    try std.testing.expectEqualStrings(expected, actual.items);
}

fn expectSameSymbols(expected: []const types.DocumentSymbol, actual: []const types.DocumentSymbol) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_symbol, actual_symbol| {
        try std.testing.expectEqualStrings(expected_symbol.name, actual_symbol.name);
        try std.testing.expectEqual(expected_symbol.kind, actual_symbol.kind);
        try std.testing.expectEqual(expected_symbol.range.start.line, actual_symbol.range.start.line);
        try std.testing.expectEqual(expected_symbol.range.end.character, actual_symbol.range.end.character);
        if (expected_symbol.detail) |detail| {
            try std.testing.expectEqualStrings(detail, actual_symbol.detail.?);
        } else {
            try std.testing.expect(actual_symbol.detail == null);
        }
        if (expected_symbol.children) |children| {
            try expectSameSymbols(children, actual_symbol.children.?);
        } else {
            try std.testing.expect(actual_symbol.children == null);
        }
    }
}

test "document symbol cache hit matches the first response" {
    var ctx: Context = try .init();
    defer ctx.deinit();

    const test_uri = try ctx.addDocument(.{ .source = 
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {}
        \\};
    });

    const params: types.DocumentSymbol.Params = .{
        .textDocument = .{ .uri = test_uri.raw },
    };
    const first = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/documentSymbol", params) orelse return error.InvalidResponse;
    const second = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/documentSymbol", params) orelse return error.InvalidResponse;
    try expectSameSymbols(first.document_symbols, second.document_symbols);
}

test "document symbol cache is invalidated by edits" {
    var ctx: Context = try .init();
    defer ctx.deinit();

    const test_uri = try ctx.addDocument(.{ .source = 
        \\const S = struct {
        \\    alpha: u32,
        \\};
    });
    const params: types.DocumentSymbol.Params = .{ .textDocument = .{ .uri = test_uri.raw } };

    const first = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/documentSymbol", params) orelse return error.InvalidResponse;
    try std.testing.expectEqualStrings("alpha", first.document_symbols[0].children.?[0].name);

    try ctx.server.sendNotificationSync(ctx.arena.allocator(), "textDocument/didChange", types.TextDocument.DidChangeParams{
        .textDocument = .{ .uri = test_uri.raw, .version = 2 },
        .contentChanges = &.{.{ .text_document_content_change_whole_document = .{ .text = 
        \\const S = struct {
        \\    beta: u32,
        \\};
        } }},
    });

    const second = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/documentSymbol", params) orelse return error.InvalidResponse;
    try std.testing.expectEqualStrings("beta", second.document_symbols[0].children.?[0].name);
}

test "document symbols replay across trivia edits" {
    const source =
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {}
        \\};
        \\// comment
    ;
    const edited =
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {}
        \\};
        \\// edited comment
    ;
    const renamed =
        \\const S = struct {
        \\    alpha: u32,
        \\    fn g() void {}
        \\};
        \\// edited comment
    ;

    const Check = struct {
        fn request(context: *Context, document: zls.Uri) ![]const types.DocumentSymbol {
            const params: types.DocumentSymbol.Params = .{ .textDocument = .{ .uri = document.raw } };
            const response = try context.server.sendRequestSync(context.arena.allocator(), "textDocument/documentSymbol", params) orelse
                return error.InvalidResponse;
            return response.document_symbols;
        }

        fn change(context: *Context, document: zls.Uri, version: i32, text: []const u8) !void {
            _ = try context.server.sendNotificationSync(context.arena.allocator(), "textDocument/didChange", types.TextDocument.DidChangeParams{
                .textDocument = .{ .uri = document.raw, .version = version },
                .contentChanges = &.{.{ .text_document_content_change_whole_document = .{ .text = text } }},
            });
        }

        fn expectMatchesFresh(source_text: []const u8, actual: []const types.DocumentSymbol) !void {
            var fresh: Context = try .init();
            defer fresh.deinit();
            const fresh_uri = try fresh.addDocument(.{ .source = source_text });
            try expectSameSymbols(try request(&fresh, fresh_uri), actual);
        }
    };

    var ctx: Context = try .init();
    defer ctx.deinit();
    const uri = try ctx.addDocument(.{ .source = source });

    const first = try Check.request(&ctx, uri);
    try std.testing.expect(first.len != 0);
    try Check.expectMatchesFresh(source, first);

    // A comment edit keeps the structural generation and replays the symbols.
    try Check.change(&ctx, uri, 421, edited);
    try Check.expectMatchesFresh(edited, try Check.request(&ctx, uri));

    // Renaming a function changes the tree; symbols are recomputed.
    try Check.change(&ctx, uri, 422, renamed);
    try Check.expectMatchesFresh(renamed, try Check.request(&ctx, uri));
}
