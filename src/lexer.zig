// SIGNAL [guard(guard_param)]/ {func1(param1) func2(param2)}
//
// {
//      "SIGNAL": {
//          "name": "SIGNAL",
//          "guards": {
//              "guard(params)": {
//                  "guard_func": "guard",
//                  "guard_param": "guard_param",
//                  "funcs": [
//                     ["func1, "param1"],
//                     ["func2, "param2"]
//                  ],
//                  "target": "state_x",
//                  "target_title": "X",
//                  "target_type": "normal"
//              }
//          }
//      }
// }

const std = @import("std");
const json = std.json;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

// zig fmt: off
pub const TokenFormat = enum {
    ID,
    PARAM,
    START,
    LSQUARE,
    RSQUARE,
    NOT,
    SLASH,
    SLASH_PLUS,
    LCURLY,
    RCURLY,
    COMMENT,
    ENTRY,
    EXIT,
    INIT,
    EOL,
    VOID};
// zig fmt: on

pub const Token = struct {
    format: TokenFormat = .START,
    slice: []const u8 = "",
    row: u32 = 0,
    col: u32 = 0,

    pub fn start(self: *Token, format: TokenFormat, row: u32, col: u32) void {
        self.format = format;
        self.row = row;
        self.col = col;
    }
};

fn handle_keywords(s: []const u8) TokenFormat {
    if (std.mem.eql(u8, "not", s)) return .NOT;

    if (std.mem.eql(u8, "entry", s)) return .ENTRY;

    if (std.mem.eql(u8, "exit", s)) return .EXIT;

    if (std.mem.eql(u8, "init", s)) return .INIT;

    return .ID;
}

/// The position of the last error described by error_desc in this thread,
/// so callers can point at it (e.g. the GUI marks the line). Reset it
/// before parsing.
pub threadlocal var error_pos: ?struct { row: u32, col: u32 } = null;

/// Construct a user friendly error text. Also sets error_pos.
///
/// Example:
/// txt =
///     "SIGNAL1 [guard()]/ func()\n"
///     "SIGNAL2/ ()\n"
///
/// msg = "Expected identifier"
/// row = 1
/// col = 9
///
/// Result:
///     Expected identifier at row 1 column 9:
///     SIGNAL1 [guard()]/ func()
///     SIGNAL2/ ()
///     _________^
pub fn error_desc(
    gpa: Allocator,
    txt: []const u8,
    msg: []const u8,
    row: u32,
    col: u32,
) ![]u8 {
    error_pos = .{ .row = row, .col = col };

    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(gpa);

    try result.print(gpa, "{s} at row {d} column {d}:\n", .{
        msg,
        row,
        col,
    });

    var current_row: u32 = 0;
    var i: usize = 0;

    while (i < txt.len) {
        const line_start = i;

        // Find the end of the current line.
        while (i < txt.len and txt[i] != '\n') : (i += 1) {}

        // Copy the line, without its newline.
        try result.appendSlice(gpa, txt[line_start..i]);
        try result.append(gpa, '\n');

        // Insert the marker after the marked row.
        if (current_row == row) {
            for (0..col) |_| {
                try result.append(gpa, '_');
            }
            try result.appendSlice(gpa, "^\n");
        }

        // Skip the newline.
        if (i < txt.len and txt[i] == '\n') {
            i += 1;
        }

        current_row += 1;
    }

    // An error at the end of a text that ends with a newline is on the
    // empty last row, which the loop does not visit.
    if (row >= current_row) {
        try result.append(gpa, '\n');
        for (0..col) |_| {
            try result.append(gpa, '_');
        }
        try result.appendSlice(gpa, "^\n");
    }

    return try result.toOwnedSlice(gpa);
}

test "error_desc" {
    const gpa = std.testing.allocator;

    const desc = try error_desc(gpa, "SIG1/ f()\nSIG2/ ()\nSIG3", "Expected identifier", 1, 6);
    defer gpa.free(desc);
    try std.testing.expectEqualStrings(
        "Expected identifier at row 1 column 6:\nSIG1/ f()\nSIG2/ ()\n______^\nSIG3\n",
        desc,
    );

    // At the end of a text ending with a newline: the empty last row.
    const at_end = try error_desc(gpa, "entry/ f(\n", "Expected a )", 1, 0);
    defer gpa.free(at_end);
    try std.testing.expectEqualStrings("Expected a ) at row 1 column 0:\nentry/ f(\n\n^\n", at_end);
}

pub fn lexer(gpa: Allocator, txt: []const u8, error_str: ?*[]const u8) !std.ArrayList(Token) {
    var tokens = try std.ArrayList(Token).initCapacity(gpa, txt.len / 2);
    errdefer tokens.deinit(gpa);

    var row: u32 = 0;
    var col: u32 = 0;
    var token_start: u32 = 0;
    var paren_cnt: u32 = 0;

    var token: Token = .{};

    var i: u32 = 0;
    loop: while (i <= txt.len) : (i += 1) { // Out of bound index limit is by design. We insert a 0 after the last char.
        const c: u8 = if (i == txt.len) 0 else txt[i]; // Place a virtual 0 at the end, so prongs terminate properly.
        const c_next: ?u8 = if ((i + 1) < txt.len) txt[i + 1] else null;
        sw: switch (token.format) {
            .START => switch (c) {
                ' ', '\t' => {},
                '\n' => {
                    token.start(.EOL, row, col);
                    token.slice = txt[i .. i + 1];
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);

                    row += 1;
                    col = 0;
                    continue :loop; // Continue here to prevent increasing col
                },
                'a'...'z', 'A'...'Z', '_' => {
                    token.start(.ID, row, col);
                    token_start = i;
                },
                '(' => {
                    token.start(.PARAM, row, col + 1);
                    token_start = i + 1;
                    paren_cnt = 1;
                },
                '[' => {
                    token.start(.LSQUARE, row, col);
                    token.slice = txt[i .. i + 1];
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                },
                ']' => {
                    token.start(.RSQUARE, row, col);
                    token.slice = txt[i .. i + 1];
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                },
                '{' => {
                    token.start(.LCURLY, row, col);
                    token.slice = txt[i .. i + 1];
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                },
                '}' => {
                    token.start(.RCURLY, row, col);
                    token.slice = txt[i .. i + 1];
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                },
                '/' => {
                    if ((c_next != null) and c_next == '/') {
                        token.start(.COMMENT, row, col);
                        token_start = i + 2;
                    } else if ((c_next != null) and c_next == '+') {
                        token.start(.SLASH_PLUS, row, col);
                        token_start = i;
                    } else {
                        token.start(.SLASH, row, col);
                        token.slice = txt[i .. i + 1];
                        try tokens.append(gpa, token);
                        token.start(.START, row, col);
                    }
                },
                // ';' separates function calls in a "{ ... }" group, as in C.
                0, '\r', ';' => {},
                else => {
                    if (error_str != null) {
                        const msg = if (std.ascii.isPrint(c))
                            try std.fmt.allocPrint(gpa, "Unexpected character '{c}'", .{c})
                        else
                            "Unexpected character";
                        error_str.?.* = try error_desc(gpa, txt, msg, row, col);
                    }
                    return error.UnexpectedCharacter;
                },
            },
            .ID => switch (c) {
                'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
                else => {
                    token.slice = txt[token_start..i];
                    token.format = handle_keywords(token.slice);
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                    continue :sw .START;
                },
            },
            .PARAM => switch (c) {
                '(' => paren_cnt += 1,
                '\n' => {
                    row += 1;
                    col = 0;
                    continue :loop; // Continue here to prevent increasing col
                },
                ')' => {
                    paren_cnt -= 1;
                    if (paren_cnt == 0) {
                        // The ')' ends the token; it is not looked at again.
                        token.slice = txt[token_start..i];
                        try tokens.append(gpa, token);
                        token.start(.START, row, col);
                    }
                },
                0 => {
                    if (error_str != null) {
                        error_str.?.* = try error_desc(gpa, txt, "Expected a )", row, col);
                    }
                    return error.UnexpectedEOF;
                },
                else => {},
            },
            .COMMENT => switch (c) {
                0, '\n' => {
                    token.slice = txt[token_start..i];
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                    continue :sw .START;
                },
                else => {},
            },
            .SLASH_PLUS => switch (c) {
                '+' => {
                    // The '+' ends the token; it is not looked at again.
                    token.slice = txt[token_start .. i + 1];
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                },
                else => {},
            },
            else => {},
        }
        col += 1;
    }

    try tokens.append(gpa, .{ .format = .VOID, .slice = "", .col = col, .row = row });

    return tokens;
}

test "lexer" {
    var t = try lexer(std.testing.allocator, " func(a(b)) \n  foo(45+56)   ", null);
    defer t.deinit(std.testing.allocator);

    try std.testing.expectEqual(TokenFormat.ID, t.items[0].format);
    try std.testing.expectEqualSlices(u8, "func", t.items[0].slice);
    try std.testing.expectEqual(0, t.items[0].row);
    try std.testing.expectEqual(1, t.items[0].col);
    try std.testing.expectEqual(TokenFormat.PARAM, t.items[1].format);
    try std.testing.expectEqualSlices(u8, "a(b)", t.items[1].slice);
    try std.testing.expectEqual(0, t.items[1].row);
    try std.testing.expectEqual(6, t.items[1].col);
    try std.testing.expectEqual(TokenFormat.EOL, t.items[2].format);
    try std.testing.expectEqual(TokenFormat.ID, t.items[3].format);
    try std.testing.expectEqualSlices(u8, "foo", t.items[3].slice);
    try std.testing.expectEqual(1, t.items[3].row);
    try std.testing.expectEqual(2, t.items[3].col);

    // for (t.items) |s| {
    //     std.debug.print("{s}\n", .{s.slice});
    // }
}

test "lexer: unexpected characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var error_str: []const u8 = "";

    try std.testing.expectError(error.UnexpectedCharacter, lexer(gpa, "entry/func)", &error_str));
    try std.testing.expectEqualStrings("Unexpected character ')' at row 0 column 10:\nentry/func)\n__________^\n", error_str);

    for ([_][]const u8{ "SIG/ f() ! x", "entry/ f(); 123", "SIG/ f(),g()", "SIG/ f() = 1", "x/ \xc3\xa1()" }) |txt| {
        try std.testing.expectError(error.UnexpectedCharacter, lexer(gpa, txt, null));
    }

    // Still fine: ';' between calls, CR, and the characters that end a
    // token (')' of a parameter list, '+' of "/+").
    for ([_][]const u8{ "exit/ { f1(a); f2(b(c)); }\r\n", "SIG/+ f(x)", "SIG [g(a)]/ f() // a ) comment!" }) |txt| {
        _ = try lexer(gpa, txt, null);
    }
}

fn expectEqualTokens(f: TokenFormat, s: []const u8, row: u32, col: u32, t: Token) !void {
    try std.testing.expectEqual(f, t.format);
    try std.testing.expectEqualSlices(u8, s, t.slice);
    try std.testing.expectEqual(row, t.row);
    try std.testing.expectEqual(col, t.col);
}

test "lexer []" {
    var t = try lexer(std.testing.allocator, "SIGNAL [guard(param1, param_func(a[5]))]", null);
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.ID, "SIGNAL", 0, 0, t.items[0]);
    try expectEqualTokens(.LSQUARE, "[", 0, 7, t.items[1]);
    try expectEqualTokens(.ID, "guard", 0, 8, t.items[2]);
    try expectEqualTokens(.PARAM, "param1, param_func(a[5])", 0, 14, t.items[3]);
    try expectEqualTokens(.RSQUARE, "]", 0, 39, t.items[4]);
}

test "lexer [not]" {
    var t = try lexer(std.testing.allocator, "SIGNAL [not guard(param1, param_func(a[5]))]", null);
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.ID, "SIGNAL", 0, 0, t.items[0]);
    try expectEqualTokens(.LSQUARE, "[", 0, 7, t.items[1]);
    try expectEqualTokens(.NOT, "not", 0, 8, t.items[2]);
    try expectEqualTokens(.ID, "guard", 0, 12, t.items[3]);
    try expectEqualTokens(.PARAM, "param1, param_func(a[5])", 0, 18, t.items[4]);
    try expectEqualTokens(.RSQUARE, "]", 0, 43, t.items[5]);
}

test "lexer /" {
    var t = try lexer(std.testing.allocator, "SIGNAL [not guard()]/ func()", null);
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.ID, "SIGNAL", 0, 0, t.items[0]);
    try expectEqualTokens(.LSQUARE, "[", 0, 7, t.items[1]);
    try expectEqualTokens(.NOT, "not", 0, 8, t.items[2]);
    try expectEqualTokens(.ID, "guard", 0, 12, t.items[3]);
    try expectEqualTokens(.PARAM, "", 0, 18, t.items[4]);
    try expectEqualTokens(.RSQUARE, "]", 0, 19, t.items[5]);
    try expectEqualTokens(.SLASH, "/", 0, 20, t.items[6]);
    try expectEqualTokens(.ID, "func", 0, 22, t.items[7]);
    try expectEqualTokens(.PARAM, "", 0, 27, t.items[8]);
}

test "lexer comment" {
    var t = try lexer(std.testing.allocator, "// comment\nSIGNAL/ func() // comment", null);
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.COMMENT, " comment", 0, 0, t.items[0]);
    try expectEqualTokens(.EOL, "\n", 0, 10, t.items[1]);
    try expectEqualTokens(.ID, "SIGNAL", 1, 0, t.items[2]);
    try expectEqualTokens(.SLASH, "/", 1, 6, t.items[3]);
    try expectEqualTokens(.ID, "func", 1, 8, t.items[4]);
    try expectEqualTokens(.PARAM, "", 1, 13, t.items[5]);
    try expectEqualTokens(.COMMENT, " comment", 1, 15, t.items[6]);
}

test "lexer curly" {
    var t = try lexer(std.testing.allocator, "// comment\nSIGNAL/ {func1() func2()}", null);
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.COMMENT, " comment", 0, 0, t.items[0]);
    try expectEqualTokens(.EOL, "\n", 0, 10, t.items[1]);
    try expectEqualTokens(.ID, "SIGNAL", 1, 0, t.items[2]);
    try expectEqualTokens(.SLASH, "/", 1, 6, t.items[3]);
    try expectEqualTokens(.LCURLY, "{", 1, 8, t.items[4]);
    try expectEqualTokens(.ID, "func1", 1, 9, t.items[5]);
    try expectEqualTokens(.PARAM, "", 1, 15, t.items[6]);
    try expectEqualTokens(.ID, "func2", 1, 17, t.items[7]);
    try expectEqualTokens(.PARAM, "", 1, 23, t.items[8]);
    try expectEqualTokens(.RCURLY, "}", 1, 24, t.items[9]);
}

test "lexer /+" {
    var t = try lexer(std.testing.allocator, "SIGNAL/+ func1()", null);
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.ID, "SIGNAL", 0, 0, t.items[0]);
    try expectEqualTokens(.SLASH_PLUS, "/+", 0, 6, t.items[1]);
    try expectEqualTokens(.ID, "func1", 0, 9, t.items[2]);
    try expectEqualTokens(.PARAM, "", 0, 15, t.items[3]);
}

test "lexer keywords" {
    var t = try lexer(std.testing.allocator, "entry/ func1()\nexit/ func2()\ninit/ func3()\n", null);
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.ENTRY, "entry", 0, 0, t.items[0]);
    try expectEqualTokens(.EXIT, "exit", 1, 0, t.items[5]);
    try expectEqualTokens(.INIT, "init", 2, 0, t.items[10]);
}

// test "lexer param error" {
//     var error_str: []const u8 = "";
//     try std.testing.expectError(error.UnexpectedEOF, lexer(std.testing.allocator, "//comment\nguard(ananan\n//more comment", &error_str));
//     std.debug.print("{s}\n", .{error_str});
//     std.testing.allocator.free(error_str);
// }
