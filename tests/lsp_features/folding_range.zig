const std = @import("std");
const zls = @import("zls");

const Context = @import("../context.zig").Context;

const types = zls.lsp.types;

test "empty" {
    try testFoldingRange("", &.{});
}

test "container type without members" {
    try testFoldingRange(
        \\const S = struct {};
    , &.{});
    try testFoldingRange(
        \\const S = struct {
        \\};
    , &.{});
    try testFoldingRange(
        \\const S = struct {
        \\    // hello there
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 18, .endLine = 1, .endCharacter = 18 },
    });
}

test "doc comment" {
    try testFoldingRange(
        \\/// hello
        \\/// world
        \\var foo = 5;
    , &.{
        .{ .startLine = 0, .startCharacter = 0, .endLine = 1, .endCharacter = 9, .kind = .comment },
    });
}

test "line comment" {
    try testFoldingRange(
        \\// hello
        \\// world
        \\const value = "// not a comment";
        \\const other = 1; // trailing one
        \\// standalone one
        \\//#region
        \\// inside
        \\//#endregion
        \\//// ordinary
        \\//// comments
    , &.{
        .{ .startLine = 0, .startCharacter = 0, .endLine = 1, .endCharacter = 8, .kind = .comment },
        .{ .startLine = 8, .startCharacter = 0, .endLine = 9, .endCharacter = 13, .kind = .comment },
        .{ .startLine = 5, .startCharacter = 0, .endLine = 7, .endCharacter = 12, .kind = .region },
    });
    try testFoldingRange(
        "// first\r\n// second\r\n\r\n// third\r\n// fourth\r\n",
        &.{
            .{ .startLine = 0, .startCharacter = 0, .endLine = 1, .endCharacter = 9, .kind = .comment },
            .{ .startLine = 3, .startCharacter = 0, .endLine = 4, .endCharacter = 9, .kind = .comment },
        },
    );
}

test "region" {
    try testFoldingRange(
        \\const foo = 0;
        \\//#region
        \\const bar = 1;
        \\//#endregion
        \\const baz = 2;
    , &.{
        .{ .startLine = 1, .startCharacter = 0, .endLine = 3, .endCharacter = 12, .kind = .region },
    });
    try testFoldingRange(
        \\//#region
        \\const foo = 0;
        \\//#region
        \\const bar = 1;
        \\//#endregion
        \\const baz = 2;
        \\//#endregion
    , &.{
        .{ .startLine = 2, .startCharacter = 0, .endLine = 4, .endCharacter = 12, .kind = .region },
        .{ .startLine = 0, .startCharacter = 0, .endLine = 6, .endCharacter = 12, .kind = .region },
    });
}

test "if" {
    try testFoldingRange(
        \\const foo = if (false) {
        \\    // then
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 24, .endLine = 1, .endCharacter = 11 },
    });
    try testFoldingRange(
        \\const foo = if (false) {
        \\    // then
        \\} else {
        \\    // else
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 24, .endLine = 1, .endCharacter = 11 },
        .{ .startLine = 2, .startCharacter = 8, .endLine = 3, .endCharacter = 11 },
    });
    try testFoldingRange(
        \\const foo = if (
        \\    alpha and
        \\    beta
        \\) {
        \\    // then
        \\};
    , &.{
        .{ .startLine = 3, .startCharacter = 3, .endLine = 4, .endCharacter = 11 },
        .{ .startLine = 0, .startCharacter = 16, .endLine = 2, .endCharacter = 8 },
    });
}

test "for/while" {
    try testFoldingRange(
        \\const foo = for ("") |_| {
        \\    // then
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 26, .endLine = 1, .endCharacter = 11 },
    });
    try testFoldingRange(
        \\const foo = for ("") |_| {
        \\    return;
        \\} else {
        \\    // else
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 26, .endLine = 1, .endCharacter = 11 },
        .{ .startLine = 2, .startCharacter = 8, .endLine = 3, .endCharacter = 11 },
    });

    try testFoldingRange(
        \\const foo = while (true) {
        \\    //
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 26, .endLine = 1, .endCharacter = 6 },
    });
    try testFoldingRange(
        \\const foo = while (true) {
        \\    // then
        \\} else {
        \\    //
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 26, .endLine = 1, .endCharacter = 11 },
        .{ .startLine = 2, .startCharacter = 8, .endLine = 3, .endCharacter = 6 },
    });
    try testFoldingRange(
        \\const result = while (
        \\    alpha and
        \\    beta
        \\) {};
    , &.{
        .{ .startLine = 0, .startCharacter = 22, .endLine = 2, .endCharacter = 8 },
    });
    try testFoldingRange(
        \\const result = for (
        \\    first,
        \\    second,
        \\) |a, b| {};
    , &.{
        .{ .startLine = 0, .startCharacter = 20, .endLine = 2, .endCharacter = 10 },
    });
}

test "switch" {
    try testFoldingRange(
        \\const foo = switch (5) {};
    , &.{});
    try testFoldingRange(
        \\const foo = switch (5) {
        \\    0 => {},
        \\    1 => {}
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 24, .endLine = 2, .endCharacter = 11 },
    });
    try testFoldingRange(
        \\const foo = switch (5) {
        \\    0 => {},
        \\    1 => {},
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 24, .endLine = 2, .endCharacter = 12 },
    });
    try testFoldingRange(
        \\const foo = switch (5) {
        \\    0,
        \\    1,
        \\    2,
        \\    3,
        \\    4,
        \\    => {},
        \\    else => {},
        \\};
    , &.{
        .{ .startLine = 1, .startCharacter = 4, .endLine = 5, .endCharacter = 6 },
        .{ .startLine = 0, .startCharacter = 24, .endLine = 7, .endCharacter = 15 },
    });
    try testFoldingRange(
        \\const foo = switch (
        \\    alpha orelse
        \\    beta
        \\) {
        \\    else => {},
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 20, .endLine = 2, .endCharacter = 8 },
        .{ .startLine = 3, .startCharacter = 3, .endLine = 4, .endCharacter = 15 },
    });
}

test "function" {
    try testFoldingRange(
        \\fn main() u32 {
        \\    return 1 + 1;
        \\}
    , &.{
        .{ .startLine = 0, .startCharacter = 15, .endLine = 1, .endCharacter = 17 },
    });
    try testFoldingRange(
        \\fn main(
        \\    a: ?u32,
        \\    b: anytype,
        \\) !u32 {}
    , &.{
        .{ .startLine = 0, .startCharacter = 8, .endLine = 2, .endCharacter = 15 },
    });
    try testFoldingRange(
        \\fn main(
        \\    a: ?u32,
        \\) !u32 {
        \\    return 1 + 1;
        \\}
    , &.{
        .{ .startLine = 0, .startCharacter = 8, .endLine = 1, .endCharacter = 12 },
        .{ .startLine = 2, .startCharacter = 8, .endLine = 3, .endCharacter = 17 },
    });
}

test "function with doc comment" {
    try testFoldingRange(
        \\/// this is
        \\/// a function
        \\fn foo(
        \\    /// this is a parameter
        \\    a: u32,
        \\    ///
        \\    /// this is another parameter
        \\    b: u32,
        \\) void {}
    , &.{
        .{ .startLine = 0, .startCharacter = 0, .endLine = 1, .endCharacter = 14, .kind = .comment },
        .{ .startLine = 5, .startCharacter = 4, .endLine = 6, .endCharacter = 33, .kind = .comment },
        .{ .startLine = 2, .startCharacter = 7, .endLine = 7, .endCharacter = 11 },
    });
}

test "function with multi-line return type" {
    try testFoldingRange(
        \\fn foo(a: u32, b: u32, c: u32) enum {
        \\    d,
        \\    e,
        \\    f,
        \\} {
        \\    _ = a;
        \\    _ = b;
        \\    _ = c;
        \\}
    , &.{
        .{ .startLine = 0, .startCharacter = 37, .endLine = 3, .endCharacter = 6 },
        .{ .startLine = 4, .startCharacter = 3, .endLine = 7, .endCharacter = 10 },
    });
}

test "function with multi-line parameters and return type" {
    try testFoldingRange(
        \\fn foo(
        \\    a: u32,
        \\    b: u32,
        \\    c: u32,
        \\) enum {
        \\    d,
        \\    e,
        \\    f,
        \\} {
        \\    _ = a;
        \\    _ = b;
        \\    _ = c;
        \\}
    , &.{
        .{ .startLine = 0, .startCharacter = 7, .endLine = 3, .endCharacter = 11 },
        .{ .startLine = 4, .startCharacter = 8, .endLine = 7, .endCharacter = 6 },
        .{ .startLine = 8, .startCharacter = 3, .endLine = 11, .endCharacter = 10 },
    });
}

test "nested folding ranges inside function parameter" {
    try testFoldingRange(
        \\fn foo(a: u32, b: u32, c: enum {
        \\    d,
        \\    e,
        \\    f,
        \\}, g: u32) void {
        \\    _ = a;
        \\    _ = b;
        \\    _ = c;
        \\    _ = g;
        \\}
    , &.{
        .{ .startLine = 0, .startCharacter = 7, .endLine = 4, .endCharacter = 9 },
        .{ .startLine = 0, .startCharacter = 32, .endLine = 3, .endCharacter = 6 },
        .{ .startLine = 4, .startCharacter = 17, .endLine = 8, .endCharacter = 10 },
    });
}

test "nested folding ranges inside container types" {
    try testFoldingRange(
        \\const Foo = struct { foo: struct {
        \\    bar: void,
        \\} };
    , &.{
        .{ .startLine = 0, .startCharacter = 34, .endLine = 1, .endCharacter = 14 },
        .{ .startLine = 0, .startCharacter = 20, .endLine = 2, .endCharacter = 0 },
    });
}

test "container decl" {
    try testFoldingRange(
        \\const Foo = struct {
        \\    alpha: u32,
        \\    beta: []const u8,
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 20, .endLine = 2, .endCharacter = 21 },
    });
    try testFoldingRange(
        \\const Foo = struct {
        \\    /// doc comment
        \\    alpha: u32,
        \\    // beta: []const u8,
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 20, .endLine = 3, .endCharacter = 24 },
    });
    try testFoldingRange(
        \\const Foo = packed struct(u32) {
        \\    alpha: u16,
        \\    beta: u16,
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 32, .endLine = 2, .endCharacter = 14 },
    });
    try testFoldingRange(
        \\const Foo = union {
        \\    alpha: u32,
        \\    beta: []const u8,
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 19, .endLine = 2, .endCharacter = 21 },
    });
    try testFoldingRange(
        \\const Foo = union(enum) {
        \\    alpha: u32,
        \\    beta: []const u8,
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 25, .endLine = 2, .endCharacter = 21 },
    });
    try testFoldingRange(
        \\const Foo = struct {
        \\    fn foo() void {}
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 20, .endLine = 1, .endCharacter = 20 },
    });
    try testFoldingRange(
        \\const Foo = struct {
        \\    fn foo() void {}
        \\    fn bar() void {}
        \\    // some comment
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 20, .endLine = 3, .endCharacter = 19 },
    });
    try testFoldingRange(
        \\const Foo = struct {
        \\    // some comment
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 20, .endLine = 1, .endCharacter = 19 },
    });
}

test "error set" {
    try testFoldingRange(
        \\const E = error{
        \\    Foo,
        \\    Bar,
        \\};
    , &.{
        .{ .startLine = 0, .startCharacter = 16, .endLine = 2, .endCharacter = 8 },
    });
}

test "array init" {
    try testFoldingRange(
        \\const foo = .{
        \\    1,
        \\    2,
        \\},
    , &.{
        .{ .startLine = 0, .startCharacter = 14, .endLine = 2, .endCharacter = 6 },
    });
}

test "struct init" {
    try testFoldingRange(
        \\const foo = .{
        \\    .alpha = 1,
        \\    .beta = 2,
        \\},
    , &.{
        .{ .startLine = 0, .startCharacter = 14, .endLine = 2, .endCharacter = 14 },
    });
}

test "builtin" {
    try testFoldingRange(
        \\const foo = @as(
        \\    u32,
        \\    undefined,
        \\);
    , &.{
        .{ .startLine = 0, .startCharacter = 16, .endLine = 2, .endCharacter = 14 },
    });
}

test "call" {
    try testFoldingRange(
        \\extern fn foo(a: bool, b: ?usize) void;
        \\const result = foo(
        \\    false,
        \\    null,
        \\);
    , &.{
        .{ .startLine = 1, .startCharacter = 19, .endLine = 3, .endCharacter = 9 },
    });
}

test "multi-line string literal" {
    try testFoldingRange(
        \\const foo =
        \\    \\hello
        \\    \\world
        \\;
    , &.{
        .{ .startLine = 1, .startCharacter = 4, .endLine = 2, .endCharacter = 11 },
    });
}

test "invalid condition within a `switch`" {
    try testFoldingRange(
        \\switch (a.) {
        \\}
    , &.{});
}

test "weird code" {
    // the expected output is irrelevant, just ensure no crash
    try testFoldingRange(
        \\if ( {fn foo()}
        \\
    ,
        &.{},
    );
}

test "imports" {
    try testFoldingRange(
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\const root = @import("root");
    , &.{
        .{
            .startLine = 0,
            .startCharacter = 0,
            .endLine = 2,
            .endCharacter = 29,
            .kind = .imports,
            .collapsedText = "@import(...)",
        },
    });
}

test "imports with aliases" {
    try testFoldingRange(
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\const foo = @import("foo");
        \\const bar = foo.bar;
        \\
        \\pub fn main() void {}
    , &.{
        .{
            .startLine = 0,
            .startCharacter = 0,
            .endLine = 3,
            .endCharacter = 20,
            .kind = .imports,
            .collapsedText = "@import(...)",
        },
    });
}

test "imports exclude small count" {
    try testFoldingRange(
        \\const std = @import("std");
        \\const builtin = @import("builtin");
    , &.{});
}

test "imports with gap" {
    try testFoldingRange(
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\const root = @import("root");
        \\
        \\pub const foo = 5;
        \\
        \\const foo = @import("foo");
        \\const bar = @import("bar");
        \\const baz = @import("baz");
    , &.{
        .{
            .startLine = 0,
            .startCharacter = 0,
            .endLine = 2,
            .endCharacter = 29,
            .kind = .imports,
            .collapsedText = "@import(...)",
        },
        .{
            .startLine = 6,
            .startCharacter = 0,
            .endLine = 8,
            .endCharacter = 27,
            .kind = .imports,
            .collapsedText = "@import(...)",
        },
    });
}

fn testFoldingRange(source: []const u8, expect: []const types.FoldingRange) !void {
    var ctx: Context = try .init();
    defer ctx.deinit();

    const test_uri = try ctx.addDocument(.{ .source = source });

    const params: types.FoldingRange.Params = .{ .textDocument = .{ .uri = test_uri.raw } };

    const response = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/foldingRange", params) orelse {
        std.debug.print("Server returned `null` as the result\n", .{});
        return error.InvalidResponse;
    };

    try zls.testing.expectEqual(expect, response);
}

test "folding range cache hit matches the first response" {
    var ctx: Context = try .init();
    defer ctx.deinit();

    const test_uri = try ctx.addDocument(.{ .source = 
        \\fn main() void {
        \\    if (true) {
        \\        const value = 1;
        \\        _ = value;
        \\    }
        \\}
    });

    const params: types.FoldingRange.Params = .{ .textDocument = .{ .uri = test_uri.raw } };
    const first = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/foldingRange", params) orelse return error.InvalidResponse;
    const second = try ctx.server.sendRequestSync(ctx.arena.allocator(), "textDocument/foldingRange", params) orelse return error.InvalidResponse;
    try zls.testing.expectEqual(first, second);
}

test "folding ranges replay across trivia edits" {
    const source =
        \\//! module doc
        \\const std = @import("std");
        \\const a = @import("a");
        \\const b = @import("b");
        \\// line comment one
        \\// line comment two
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {
        \\        if (true) {
        \\            return;
        \\        }
        \\    }
        \\};
        \\//#region marker
        \\const value = 1;
        \\//#endregion
    ;
    const edited =
        \\//! module doc
        \\const std = @import("std");
        \\const a = @import("a");
        \\const b = @import("b");
        \\// line comment 1
        \\// line comment two
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {
        \\        if (true) {
        \\            return;
        \\        }
        \\    }
        \\};
        \\//#region marker
        \\const value = 1;
        \\//#endregion
    ;
    const edited_again =
        \\//! module doc
        \\const std = @import("std");
        \\const a = @import("a");
        \\const b = @import("b");
        \\// line comment 1
        \\// line comment two!
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {
        \\        if (true) {
        \\            return;
        \\        }
        \\    }
        \\};
        \\//#region marker
        \\const value = 1;
        \\//#endregion
    ;
    const renamed =
        \\//! module doc
        \\const std = @import("std");
        \\const a = @import("a");
        \\const b = @import("b");
        \\// line comment 1
        \\// line comment two!
        \\const S = struct {
        \\    alpha: u32,
        \\    fn f() void {
        \\        if (true) {
        \\            return;
        \\        }
        \\    }
        \\};
        \\//#region marker
        \\const valu = 1;
        \\//#endregion
    ;

    const Check = struct {
        fn ranges(context: *Context, document: zls.Uri) ![]const types.FoldingRange {
            const params: types.FoldingRange.Params = .{ .textDocument = .{ .uri = document.raw } };
            return (try context.server.sendRequestSync(context.arena.allocator(), "textDocument/foldingRange", params)) orelse &.{};
        }

        fn change(context: *Context, document: zls.Uri, version: i32, text: []const u8) !void {
            _ = try context.server.sendNotificationSync(context.arena.allocator(), "textDocument/didChange", types.TextDocument.DidChangeParams{
                .textDocument = .{ .uri = document.raw, .version = version },
                .contentChanges = &.{.{ .text_document_content_change_whole_document = .{ .text = text } }},
            });
        }

        fn expectMatchesFresh(source_text: []const u8, actual: []const types.FoldingRange) !void {
            var fresh: Context = try .init();
            defer fresh.deinit();
            const fresh_uri = try fresh.addDocument(.{ .source = source_text });
            try zls.testing.expectEqual(try ranges(&fresh, fresh_uri), actual);
        }
    };

    var ctx: Context = try .init();
    defer ctx.deinit();
    const uri = try ctx.addDocument(.{ .source = source });

    const first = try Check.ranges(&ctx, uri);
    try std.testing.expect(first.len != 0);
    try Check.expectMatchesFresh(source, first);

    // Trivia edits shift the token-based ranges; line comments and regions
    // are recomputed.
    try Check.change(&ctx, uri, 421, edited);
    try Check.expectMatchesFresh(edited, try Check.ranges(&ctx, uri));
    try Check.change(&ctx, uri, 422, edited_again);
    try Check.expectMatchesFresh(edited_again, try Check.ranges(&ctx, uri));

    // A token edit bumps the structural generation; ranges are recomputed.
    try Check.change(&ctx, uri, 423, renamed);
    try Check.expectMatchesFresh(renamed, try Check.ranges(&ctx, uri));
}
