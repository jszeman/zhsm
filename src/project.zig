const std = @import("std");
const Io = std.Io;
const json = std.json;

const codegen = @import("codegen.zig");
const IR = codegen.IR;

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

/// prj format: {
///      "path": "\\path\\to\\source.html",
///      "data" {...}
/// }
/// Dumps prj.data into the "\\path\\to\\source.json" file (same directory
/// and filename as "path", just with the extension swapped to ".json").
/// Returns the path that was written to.
pub fn generate_code(io: std.Io, allocator: std.mem.Allocator, prj: std.json.Value) ![]const u8 {
    if (prj != .object) return error.InvalidProjectFormat;

    const path_val = prj.object.get("path") orelse return error.MissingPath;
    if (path_val != .string) return error.InvalidPathFormat;
    const source_path = path_val.string;

    const data = prj.object.get("data") orelse return error.MissingData;

    const dir_path = std.fs.path.dirname(source_path) orelse "";
    const stem = std.fs.path.stem(source_path);
    const json_fname = try std.fmt.allocPrint(allocator, "{s}.json", .{stem});
    const json_path = try std.fs.path.join(allocator, &.{ dir_path, json_fname });

    const file = try std.Io.Dir.cwd().createFile(io, json_path, .{});
    defer file.close(io);

    var write_buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &write_buf);

    var write_stream: std.json.Stringify = .{
        .writer = &file_writer.interface,
        .options = .{ .whitespace = .indent_2 },
    };
    try write_stream.write(data);
    try file_writer.interface.flush();

    return json_path;
}

const json_start = "<pre id='chsm-json-data'>";
const json_end = "        </pre>";

pub fn read_drawing(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
) ![]const u8 {
    const cwd = Io.Dir.cwd();

    const html = try cwd.readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(html);

    const html_json =
        std.mem.cut(u8, html, json_start) orelse
        return project_error.DataNotFound;

    const json_html =
        std.mem.cut(u8, html_json.@"1", json_end) orelse
        return project_error.DataNotFound;

    const drawing = json_html.@"0";

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    try out.writer.writeAll("{\"path\":");
    // Write path as a properly escaped JSON string.
    try std.json.Stringify.value(
        path,
        .{},
        &out.writer,
    );

    try out.writer.writeAll(",\"fname\":");
    try std.json.Stringify.value(
        std.fs.path.basename(path),
        .{},
        &out.writer,
    );

    try out.writer.writeAll(",\"drawing\":");
    try out.writer.writeAll(drawing);
    try out.writer.writeByte('}');

    return out.toOwnedSlice();
}

// test "read .chsm" {
//     const a = std.testing.allocator;
//     const io = std.testing.io;
//     const fc = try read_project_file(io, a, "D:\\test\\cgen\\doc\\ch2_minimal_python_codegen\\project\\doc\\tutorial.html");
//     std.debug.print("{s}\n", .{fc});
//     a.free(fc);
// }

// test "read json from html" {
//     const a = std.testing.allocator;
//     const io = std.testing.io;
//     const fc = try read_drawing(io, a, "D:\\test\\cgen\\doc\\ch2_minimal_python_codegen\\project\\doc\\tutorial.html");
//     std.debug.print("{s}\n", .{fc});
//     a.free(fc);
// }
