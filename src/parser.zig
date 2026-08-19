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

const TokenFormat = enum { ID, PARAM, START, LSQUARE, RSQUARE, NOT };

const Token = struct {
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

pub fn lexer(gpa: Allocator, txt: []const u8) !std.ArrayList(Token) {
    var tokens = try std.ArrayList(Token).initCapacity(gpa, txt.len / 2);

    var row: u32 = 0;
    var col: u32 = 0;
    var token_start: u32 = 0;
    var paren_cnt: u32 = 0;

    var token: Token = .{};

    var i: u32 = 0;
    loop: for (txt) |c| {
        sw: switch (token.format) {
            .START => switch (c) {
                ' ', '\t' => {},
                '\n' => {
                    row += 1;
                    col = 0;
                    // Continue from here to prevent increasing col at the end of the loop
                    i += 1;
                    continue :loop;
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
                else => {},
            },
            .ID => switch (c) {
                'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
                else => {
                    token.slice = txt[token_start..i];
                    if (std.mem.eql(u8, "not", token.slice)) token.format = .NOT;
                    try tokens.append(gpa, token);
                    token.start(.START, row, col);
                    continue :sw .START;
                },
            },
            .PARAM => switch (c) {
                '(' => paren_cnt += 1,
                ')' => {
                    paren_cnt -= 1;
                    if (paren_cnt == 0) {
                        token.slice = txt[token_start..i];
                        try tokens.append(gpa, token);
                        token.start(.START, row, col);
                        continue :sw .START;
                    }
                },
                else => {},
            },
            else => {},
        }
        i += 1;
        col += 1;
    }

    return tokens;
}

test "lexer" {
    var t = try lexer(std.testing.allocator, " func(a(b)) \n  foo(45+56)   ");
    defer t.deinit(std.testing.allocator);

    try std.testing.expectEqual(TokenFormat.ID, t.items[0].format);
    try std.testing.expectEqualSlices(u8, "func", t.items[0].slice);
    try std.testing.expectEqual(0, t.items[0].row);
    try std.testing.expectEqual(1, t.items[0].col);
    try std.testing.expectEqual(TokenFormat.PARAM, t.items[1].format);
    try std.testing.expectEqualSlices(u8, "a(b)", t.items[1].slice);
    try std.testing.expectEqual(0, t.items[1].row);
    try std.testing.expectEqual(6, t.items[1].col);
    try std.testing.expectEqual(TokenFormat.ID, t.items[2].format);
    try std.testing.expectEqualSlices(u8, "foo", t.items[2].slice);
    try std.testing.expectEqual(1, t.items[2].row);
    try std.testing.expectEqual(2, t.items[2].col);

    // for (t.items) |s| {
    //     std.debug.print("{s}\n", .{s.slice});
    // }
}

fn expectEqualTokens(f: TokenFormat, s: []const u8, row: u32, col: u32, t: Token) !void {
    try std.testing.expectEqual(f, t.format);
    try std.testing.expectEqualSlices(u8, s, t.slice);
    try std.testing.expectEqual(row, t.row);
    try std.testing.expectEqual(col, t.col);
}

test "lexer []" {
    var t = try lexer(std.testing.allocator, "SIGNAL [guard(param1, param_func(a[5]))]");
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.ID, "SIGNAL", 0, 0, t.items[0]);
    try expectEqualTokens(.LSQUARE, "[", 0, 7, t.items[1]);
    try expectEqualTokens(.ID, "guard", 0, 8, t.items[2]);
    try expectEqualTokens(.PARAM, "param1, param_func(a[5])", 0, 14, t.items[3]);
    try expectEqualTokens(.RSQUARE, "]", 0, 39, t.items[4]);
}

test "lexer [not]" {
    var t = try lexer(std.testing.allocator, "SIGNAL [not guard(param1, param_func(a[5]))]");
    defer t.deinit(std.testing.allocator);

    try expectEqualTokens(.ID, "SIGNAL", 0, 0, t.items[0]);
    try expectEqualTokens(.LSQUARE, "[", 0, 7, t.items[1]);
    try expectEqualTokens(.NOT, "not", 0, 8, t.items[2]);
    try expectEqualTokens(.ID, "guard", 0, 12, t.items[3]);
    try expectEqualTokens(.PARAM, "param1, param_func(a[5])", 0, 18, t.items[4]);
    try expectEqualTokens(.RSQUARE, "]", 0, 43, t.items[5]);
}
