const std = @import("std");
const Io = std.Io;
const json = std.json;

pub const project_error = error{ FileNotFound, DataNotFound };

// Find and read the content of the settings.json file in a .chsm directory
// above the .html project path.
fn read_project_file(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const temp_allocator = arena.allocator();

    var d = path;
    const cwd = Io.Dir.cwd();
    while (std.fs.path.dirname(d)) |parent| {
        d = parent;
        const settings_path_elems: [3][]const u8 = .{ parent, ".chsm", "settings.json" };
        const settings_path = try std.fs.path.join(temp_allocator, &settings_path_elems);
        std.debug.print("{s}\n", .{settings_path});
        return cwd.readFileAlloc(io, settings_path, allocator, .unlimited) catch {
            continue;
        };
    }

    return project_error.FileNotFound;
}

const json_start = "<pre id='chsm-json-data'>";
const json_end = "        </pre>";

pub fn read_drawing(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();

    const html = try cwd.readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(html);

    const html_json = std.mem.cut(u8, html, json_start) orelse return project_error.DataNotFound;

    const json_html = std.mem.cut(u8, html_json.@"1", json_end) orelse return project_error.DataNotFound;

    const res = try allocator.dupe(u8, json_html.@"0");

    return res;
}

test "read .chsm" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const fc = try read_project_file(io, a, "D:\\test\\cgen\\doc\\ch2_minimal_python_codegen\\project\\doc\\tutorial.html");
    std.debug.print("{s}\n", .{fc});
    a.free(fc);
}

test "read json from html" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const fc = try read_drawing(io, a, "D:\\test\\cgen\\doc\\ch2_minimal_python_codegen\\project\\doc\\tutorial.html");
    std.debug.print("{s}\n", .{fc});
    a.free(fc);
}
