//! Projects and code generation jobs, compatible with the old Python
//! generator (cgen/chsm_backend.py).
//!
//! A project starts from an entry file the user opens (a .h/.c file or the
//! .html drawing). Its configuration is looked up in a `.chsm` directory in
//! the entry file's directory or any parent:
//!   1. `.chsm/<entry stem>.json`, searching all parents first, then
//!   2. `.chsm/settings.json`.
//! The configuration maps entry file names to a drawing and a list of jobs:
//!
//!     { "main.c": {
//!         "drawing": "doc/main.html",
//!         "jobs": [ { "title": "...", "output": "main.c",
//!                     "template": "main_sm.jinja",
//!                     "template_params": {...},
//!                     "insert": {"start_mark": "...", "end_mark": "..."},
//!                     "raw_data": false, "dump_ir": false } ] } }
//!
//! Paths are relative to the entry file's directory. Templates are searched
//! in the built-in templates first, then in the `.chsm` directory.

const std = @import("std");
const Io = std.Io;

const codegen = @import("codegen.zig");
const render = @import("render.zig");
const templates = @import("templates.zig");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Insert = struct {
    start_mark: []const u8,
    end_mark: []const u8,
};

pub const Job = struct {
    title: []const u8,
    output: []const u8,
    template: []const u8,
    template_params: Value,
    raw_data: bool = false,
    dump_ir: bool = false,
    insert: ?Insert = null,
};

pub const ErrorLocation = codegen.ErrorLocation;

pub const JobResult = struct {
    title: []const u8,
    /// Absolute path of the generated (or updated) file.
    output_path: []const u8,
    /// Null on success, otherwise what went wrong.
    err: ?[]const u8 = null,
};

/// Errors of loading a project. `Project.load` puts a description into its
/// `msg` argument.
pub const LoadError = error{ProjectError} || Allocator.Error || Io.Cancelable;

pub const Project = struct {
    /// Absolute path of the file the project was opened with.
    entry_path: []const u8,
    /// The configuration file, null if none was found.
    config_path: ?[]const u8,
    /// The .html file with the drawing.
    drawing_path: []const u8,
    jobs: []const Job,
    /// Dump the IR for every job, not only the ones with "dump_ir".
    dump_ir: bool = false,

    /// Load the project of `entry_path`. Allocations go to `gpa`, use an
    /// arena. On error `msg` describes the problem.
    pub fn load(io: Io, gpa: Allocator, entry_path: []const u8, msg: *[]const u8) LoadError!Project {
        const cwd = Io.Dir.cwd();
        const entry = cwd.realPathFileAlloc(io, entry_path, gpa) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail(gpa, msg, "cannot open {s}: {t}", .{ entry_path, err }),
        };
        const entry_dir = std.fs.path.dirname(entry) orelse ".";

        var project: Project = .{
            .entry_path = entry,
            .config_path = try findConfig(io, gpa, entry),
            .drawing_path = entry,
            .jobs = &.{},
        };
        const config_path = project.config_path orelse return project;

        const config_src = cwd.readFileAlloc(io, config_path, gpa, .unlimited) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail(gpa, msg, "cannot read {s}: {t}", .{ config_path, err }),
        };
        const config = std.json.parseFromSliceLeaky(Value, gpa, config_src, .{}) catch |err|
            return fail(gpa, msg, "invalid JSON in {s}: {t}", .{ config_path, err });
        if (config != .object) return fail(gpa, msg, "{s}: expected an object", .{config_path});

        const file_cfg = config.object.get(std.fs.path.basename(entry)) orelse return project;
        if (file_cfg != .object) return fail(gpa, msg, "{s}: entry for {s} is not an object", .{ config_path, std.fs.path.basename(entry) });

        if (file_cfg.object.get("drawing")) |drawing| {
            if (drawing != .string) return fail(gpa, msg, "{s}: \"drawing\" must be a string", .{config_path});
            project.drawing_path = try std.fs.path.resolve(gpa, &.{ entry_dir, drawing.string });
        }

        const jobs = file_cfg.object.get("jobs") orelse return project;
        if (jobs != .array) return fail(gpa, msg, "{s}: \"jobs\" must be an array", .{config_path});

        var list: std.ArrayList(Job) = .empty;
        for (jobs.array.items, 0..) |job, i| {
            try list.append(gpa, parseJob(gpa, job, msg) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidJob => return fail(gpa, msg, "{s}: job {d} of {s}: {s}", .{ config_path, i + 1, std.fs.path.basename(entry), msg.* }),
            });
        }
        project.jobs = list.items;
        return project;
    }

    /// Run all jobs with the drawing from the project's .html file.
    pub fn generate(self: Project, io: Io, gpa: Allocator, msg: *[]const u8) ![]JobResult {
        const drawing = readDrawing(io, gpa, self.drawing_path, msg) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return error.ProjectError,
        };
        return self.generateFrom(io, gpa, drawing, msg, null);
    }

    /// Run all jobs with `drawing` (the drawing's JSON object), e.g. the
    /// unsaved state from the GUI. A failing job does not stop the others.
    /// If the drawing cannot be processed, `location` (if given) is set to
    /// the object the error is about, when known.
    pub fn generateFrom(
        self: Project,
        io: Io,
        gpa: Allocator,
        drawing: Value,
        msg: *[]const u8,
        location: ?*?codegen.ErrorLocation,
    ) ![]JobResult {
        if (self.jobs.len == 0) {
            return fail(gpa, msg, "no code generation jobs defined for {s}", .{std.fs.path.basename(self.entry_path)});
        }

        var input: Value = .{ .object = .empty };
        try input.object.put(gpa, "data", drawing);

        var ir = try codegen.IR.init(gpa);
        ir.process(gpa, input) catch |err| {
            if (location) |loc| loc.* = ir.error_location;
            return switch (err) {
                error.MissingField => fail(gpa, msg, "cannot process the drawing {s}: missing field \"{s}\"", .{ self.drawing_path, codegen.error_field }),
                error.ExpectedObject => fail(gpa, msg, "cannot process the drawing {s}: \"{s}\" is looked up in something that is not an object", .{ self.drawing_path, codegen.error_field }),
                else => if (ir.error_msg.len > 0)
                    fail(gpa, msg, "cannot process the drawing {s}\n{s}", .{ self.drawing_path, ir.error_msg })
                else
                    fail(gpa, msg, "cannot process the drawing {s}: {t}", .{ self.drawing_path, err }),
            };
        };

        const results = try gpa.alloc(JobResult, self.jobs.len);
        for (self.jobs, results) |job, *result| {
            result.* = .{ .title = job.title, .output_path = try self.outputPath(gpa, job) };
            var job_msg: []const u8 = "";
            self.runJob(io, gpa, &ir, drawing, job, result.output_path, &job_msg) catch |err| {
                result.err = if (job_msg.len > 0) job_msg else try std.fmt.allocPrint(gpa, "{t}", .{err});
            };
        }
        return results;
    }

    fn outputPath(self: Project, gpa: Allocator, job: Job) ![]const u8 {
        const entry_dir = std.fs.path.dirname(self.entry_path) orelse ".";
        return std.fs.path.resolve(gpa, &.{ entry_dir, job.output });
    }

    fn runJob(
        self: Project,
        io: Io,
        gpa: Allocator,
        ir: *codegen.IR,
        drawing: Value,
        job: Job,
        output_path: []const u8,
        msg: *[]const u8,
    ) !void {
        const cwd = Io.Dir.cwd();

        const output_dir = std.fs.path.dirname(output_path) orelse ".";
        cwd.access(io, output_dir, .{}) catch
            return fail(gpa, msg, "output directory does not exist: {s}", .{output_dir});

        const source = try self.findTemplate(io, gpa, job.template, msg);

        try ir.data.object.put(gpa, "template_params", job.template_params);
        if (job.raw_data) {
            try ir.data.object.put(gpa, "raw_data", drawing);
        } else {
            _ = ir.data.object.orderedRemove("raw_data");
        }

        if (job.dump_ir or self.dump_ir) {
            const ir_path = try replaceExtension(gpa, self.drawing_path, ".json");
            const ir_json = try std.json.Stringify.valueAlloc(gpa, ir.data, .{ .whitespace = .indent_2 });
            cwd.writeFile(io, .{ .sub_path = ir_path, .data = ir_json }) catch |err|
                return fail(gpa, msg, "cannot write {s}: {t}", .{ ir_path, err });
        }

        var diag: render.Diagnostic = .{};
        const text = render.render(gpa, source, job.template, ir.data, &diag) catch |err| {
            if (diag.message.len == 0) return fail(gpa, msg, "rendering {s} failed: {t}", .{ job.template, err });
            if (diag.line == 0) return fail(gpa, msg, "rendering {s} failed: {s}", .{ job.template, diag.message });
            return fail(gpa, msg, "rendering {s} failed: line {d}: {s}", .{ job.template, diag.line, diag.message });
        };

        const existing: ?[]const u8 = cwd.readFileAlloc(io, output_path, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return fail(gpa, msg, "cannot read {s}: {t}", .{ output_path, err }),
        };

        const content = if (job.insert) |insert| blk: {
            const old = existing orelse return fail(gpa, msg, "{s} does not exist, nothing to insert into", .{output_path});
            break :blk try insertBetweenMarkers(gpa, old, insert, text) orelse
                return fail(gpa, msg, "markers \"{s}\" / \"{s}\" not found in {s}", .{ insert.start_mark, insert.end_mark, output_path });
        } else try withLineEndings(gpa, text, if (existing) |old| detectEol(old) else "\n");

        cwd.writeFile(io, .{ .sub_path = output_path, .data = content }) catch |err|
            return fail(gpa, msg, "cannot write {s}: {t}", .{ output_path, err });
    }

    /// Template source: built-in templates first, then the .chsm directory.
    fn findTemplate(self: Project, io: Io, gpa: Allocator, name: []const u8, msg: *[]const u8) ![]const u8 {
        if (templates.get(name)) |source| return source;

        if (self.config_path) |config_path| {
            const path = try std.fs.path.join(gpa, &.{ std.fs.path.dirname(config_path).?, name });
            if (Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited)) |source| {
                return source;
            } else |err| switch (err) {
                error.FileNotFound => {},
                error.Canceled, error.OutOfMemory => |e| return e,
                else => return fail(gpa, msg, "cannot read template {s}: {t}", .{ path, err }),
            }
        }
        return fail(gpa, msg, "template not found: {s}", .{name});
    }
};

/// Set `msg` and return error.ProjectError.
fn fail(gpa: Allocator, msg: *[]const u8, comptime fmt: []const u8, args: anytype) error{ ProjectError, OutOfMemory } {
    msg.* = try std.fmt.allocPrint(gpa, fmt, args);
    return error.ProjectError;
}

fn parseJob(gpa: Allocator, job: Value, msg: *[]const u8) error{ InvalidJob, OutOfMemory }!Job {
    if (job != .object) return invalid(gpa, msg, "expected an object", .{});
    const obj = job.object;

    const output = try requiredString(gpa, obj, "output", msg);
    if (std.fs.path.basename(output).len == 0) return invalid(gpa, msg, "\"output\" must name a file", .{});
    const template = try requiredString(gpa, obj, "template", msg);

    var result: Job = .{
        .title = template,
        .output = output,
        .template = template,
        .template_params = .{ .object = .empty },
    };

    if (obj.get("title")) |v| {
        if (v != .string) return invalid(gpa, msg, "\"title\" must be a string", .{});
        result.title = v.string;
    }
    if (obj.get("template_params")) |v| {
        if (v != .object) return invalid(gpa, msg, "\"template_params\" must be an object", .{});
        result.template_params = v;
    }
    if (obj.get("raw_data")) |v| result.raw_data = try boolField(gpa, v, "raw_data", msg);
    if (obj.get("dump_ir")) |v| result.dump_ir = try boolField(gpa, v, "dump_ir", msg);
    if (obj.get("insert")) |v| {
        if (v != .object) return invalid(gpa, msg, "\"insert\" must be an object", .{});
        result.insert = .{
            .start_mark = try requiredString(gpa, v.object, "start_mark", msg),
            .end_mark = try requiredString(gpa, v.object, "end_mark", msg),
        };
        if (result.insert.?.start_mark.len == 0 or result.insert.?.end_mark.len == 0) {
            return invalid(gpa, msg, "insert markers must not be empty", .{});
        }
    }
    return result;
}

fn invalid(gpa: Allocator, msg: *[]const u8, comptime fmt: []const u8, args: anytype) error{ InvalidJob, OutOfMemory } {
    msg.* = try std.fmt.allocPrint(gpa, fmt, args);
    return error.InvalidJob;
}

fn requiredString(gpa: Allocator, obj: std.json.ObjectMap, key: []const u8, msg: *[]const u8) ![]const u8 {
    const v = obj.get(key) orelse return invalid(gpa, msg, "missing \"{s}\"", .{key});
    if (v != .string) return invalid(gpa, msg, "\"{s}\" must be a string", .{key});
    return v.string;
}

fn boolField(gpa: Allocator, v: Value, key: []const u8, msg: *[]const u8) !bool {
    if (v != .bool) return invalid(gpa, msg, "\"{s}\" must be true or false", .{key});
    return v.bool;
}

/// Find the configuration file of an entry file (absolute path).
pub fn findConfig(io: Io, gpa: Allocator, entry: []const u8) !?[]const u8 {
    const stem_json = try std.fmt.allocPrint(gpa, "{s}.json", .{std.fs.path.stem(entry)});
    for ([_][]const u8{ stem_json, "settings.json" }) |name| {
        var dir: ?[]const u8 = std.fs.path.dirname(entry);
        while (dir) |d| : (dir = std.fs.path.dirname(d)) {
            const path = try std.fs.path.join(gpa, &.{ d, ".chsm", name });
            if (Io.Dir.cwd().access(io, path, .{})) |_| {
                return path;
            } else |_| {}
        }
    }
    return null;
}

fn replaceExtension(gpa: Allocator, path: []const u8, ext: []const u8) ![]const u8 {
    const old_ext = std.fs.path.extension(path);
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ path[0 .. path.len - old_ext.len], ext });
}

/// Line ending used by a text: "\r\n" if it contains any, else "\n".
fn detectEol(text: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, text, "\r\n") != null) "\r\n" else "\n";
}

/// Convert "\n" line endings of `text` to `eol`.
fn withLineEndings(gpa: Allocator, text: []const u8, eol: []const u8) ![]const u8 {
    if (std.mem.eql(u8, eol, "\n")) return text;
    return std.mem.replaceOwned(u8, gpa, text, "\n", eol);
}

/// Replace the lines between the first line containing `start_mark` and
/// the next line containing `end_mark` with `text` followed by a newline.
/// The marker lines are kept. Returns null if a marker is missing. The
/// file's line endings are kept.
pub fn insertBetweenMarkers(gpa: Allocator, file: []const u8, insert: Insert, text: []const u8) !?[]const u8 {
    const eol = detectEol(file);

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, file, '\n');
    while (it.next()) |line| try lines.append(gpa, std.mem.trimEnd(u8, line, "\r"));

    const start = for (lines.items, 0..) |line, i| {
        if (std.mem.indexOf(u8, line, insert.start_mark) != null) break i;
    } else return null;
    const end = for (lines.items[start + 1 ..], start + 1..) |line, i| {
        if (std.mem.indexOf(u8, line, insert.end_mark) != null) break i;
    } else return null;

    var out: std.ArrayList(u8) = .empty;
    for (lines.items[0 .. start + 1]) |line| {
        try out.appendSlice(gpa, line);
        try out.appendSlice(gpa, eol);
    }
    try out.appendSlice(gpa, try withLineEndings(gpa, text, eol));
    try out.appendSlice(gpa, eol);
    for (lines.items[end..], end..) |line, i| {
        try out.appendSlice(gpa, line);
        if (i + 1 < lines.items.len) try out.appendSlice(gpa, eol);
    }
    return out.items;
}

const json_start = "<pre id='chsm-json-data'>";
const json_end = "</pre>";

/// The JSON text embedded in a drawing .html file, between
/// `<pre id='chsm-json-data'>` and the last `</pre>`.
pub fn extractDrawingJson(html: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, html, json_start) orelse return null) + json_start.len;
    const end = std.mem.lastIndexOf(u8, html, json_end) orelse return null;
    if (end < start) return null;
    return html[start..end];
}

/// Read the drawing object from a drawing .html file.
pub fn readDrawing(io: Io, gpa: Allocator, path: []const u8, msg: *[]const u8) !Value {
    const html = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => return fail(gpa, msg, "cannot read drawing {s}: {t}", .{ path, err }),
    };
    const text = extractDrawingJson(html) orelse
        return fail(gpa, msg, "no drawing data found in {s}", .{path});
    return std.json.parseFromSliceLeaky(Value, gpa, text, .{}) catch |err|
        fail(gpa, msg, "invalid drawing JSON in {s}: {t}", .{ path, err });
}

/// Open a file in the GUI, like the old generator did: the drawing is the
/// one the project settings name for the file (e.g. main.c ->
/// doc/main.html), or the file itself if it is the drawing. Returns
///
///     {"path": <opened file>, "fname": <its name>,
///      "drawing_path": <the .html>, "drawing": {...}}
///
/// `path` stays the opened file, because code generation looks up the
/// project by it. Allocations go to `gpa`, use an arena. On
/// error.ProjectError `msg` describes the problem.
pub fn openDrawing(io: Io, gpa: Allocator, path: []const u8, msg: *[]const u8) ![]const u8 {
    const prj = try Project.load(io, gpa, path, msg);
    const name = std.fs.path.basename(prj.entry_path);

    const drawing = readDrawing(io, gpa, prj.drawing_path, msg) catch |err| switch (err) {
        error.ProjectError => {
            // The opened file is not a drawing and the settings name none.
            if (std.mem.eql(u8, prj.drawing_path, prj.entry_path)) {
                if (prj.config_path) |config| {
                    return fail(gpa, msg, "{s} is not a drawing, and {s} has no \"drawing\" for it", .{ name, config });
                }
                return fail(gpa, msg, "{s} is not a drawing, and no .chsm/{s}.json or .chsm/settings.json was found for it", .{ name, std.fs.path.stem(name) });
            }
            return err;
        },
        else => return err,
    };

    var out: std.Io.Writer.Allocating = .init(gpa);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    try s.objectField("path");
    try s.write(prj.entry_path);
    try s.objectField("fname");
    try s.write(name);
    try s.objectField("drawing_path");
    try s.write(prj.drawing_path);
    try s.objectField("drawing");
    try s.write(drawing);
    try s.endObject();
    return out.written();
}

/// The old generator's page template and the script that lets the saved
/// page be zoomed and panned in a browser.
const page_template = @embedFile("html/template.html");
const page_script = @embedFile("html/wheel.js");

/// The drawing .html to save the GUI's drawing to when `path` is open:
/// the one the project settings name for it, or `path` itself if it is a
/// .html file. Allocations go to `gpa`, use an arena. On
/// error.ProjectError `msg` describes the problem.
pub fn drawingPathFor(io: Io, gpa: Allocator, path: []const u8, msg: *[]const u8) ![]const u8 {
    const prj = try Project.load(io, gpa, path, msg);
    if (!isHtml(prj.drawing_path)) {
        // Never overwrite a source file with the page.
        const name = std.fs.path.basename(prj.entry_path);
        if (prj.config_path) |config| {
            return fail(gpa, msg, "cannot save the drawing: {s} names no .html \"drawing\" for {s}", .{ config, name });
        }
        return fail(gpa, msg, "cannot save the drawing: no .chsm/{s}.json or .chsm/settings.json names a drawing for {s}", .{ std.fs.path.stem(name), name });
    }
    return prj.drawing_path;
}

fn isHtml(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm");
}

/// Build a drawing page like the old generator: `svg` is the editor's
/// drawing (the inner HTML of its <main>), `json_text` the drawing data,
/// and `css` the editor's drawing.css. Line endings are "\n".
pub fn drawingPage(gpa: Allocator, svg: []const u8, json_text: []const u8, css: []const u8) ![]const u8 {
    const lf = struct {
        fn f(a: Allocator, s: []const u8) ![]const u8 {
            return std.mem.replaceOwned(u8, a, s, "\r\n", "\n");
        }
    }.f;
    return pyFormat(gpa, try lf(gpa, page_template), &.{
        .{ "style", try lf(gpa, css) },
        .{ "drawing", try lf(gpa, svg) },
        .{ "json_data", try lf(gpa, json_text) },
        .{ "script", try lf(gpa, page_script) },
    });
}

/// Python's str.format, limited to named fields: "{name}" is replaced by
/// its value, "{{" and "}}" become "{" and "}".
fn pyFormat(gpa: Allocator, template: []const u8, fields: []const struct { []const u8, []const u8 }) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < template.len) {
        const c = template[i];
        if ((c == '{' or c == '}') and i + 1 < template.len and template[i + 1] == c) {
            try out.append(gpa, c);
            i += 2;
            continue;
        }
        if (c == '{') {
            for (fields) |field| {
                const name, const value = field;
                if (std.mem.startsWith(u8, template[i + 1 ..], name) and
                    i + 1 + name.len < template.len and template[i + 1 + name.len] == '}')
                {
                    try out.appendSlice(gpa, value);
                    i += name.len + 2;
                    continue :outer;
                }
            }
        }
        try out.append(gpa, c);
        i += 1;
    }
    return out.items;
}

/// Save the GUI's drawing to `html_path` (see drawingPage). An existing
/// file keeps its line endings; missing folders are created. On
/// error.ProjectError `msg` describes the problem.
pub fn saveDrawing(
    io: Io,
    gpa: Allocator,
    html_path: []const u8,
    svg: []const u8,
    json_text: []const u8,
    css: []const u8,
    msg: *[]const u8,
) !void {
    // Don't write a page the generator could not read back.
    _ = std.json.parseFromSliceLeaky(Value, gpa, json_text, .{}) catch |err|
        return fail(gpa, msg, "cannot save {s}: invalid drawing JSON: {t}", .{ html_path, err });

    const cwd = Io.Dir.cwd();
    var eol: []const u8 = "\n";
    if (cwd.readFileAlloc(io, html_path, gpa, .unlimited)) |old| {
        eol = detectEol(old);
    } else |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => {},
    }

    const page = try withLineEndings(gpa, try drawingPage(gpa, svg, json_text, css), eol);

    if (std.fs.path.dirname(html_path)) |dir| {
        cwd.createDirPath(io, dir) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return fail(gpa, msg, "cannot create {s}: {t}", .{ dir, err }),
        };
    }
    cwd.writeFile(io, .{ .sub_path = html_path, .data = page }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return fail(gpa, msg, "cannot write {s}: {t}", .{ html_path, err }),
    };
}

// -------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "insertBetweenMarkers: LF" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const marks: Insert = .{ .start_mark = "BEGIN", .end_mark = "END" };

    const out = try insertBetweenMarkers(arena.allocator(), "a\n// BEGIN\nold\nold\n// END\nb\n", marks, "x\ny");
    try testing.expectEqualStrings("a\n// BEGIN\nx\ny\n// END\nb\n", out.?);
}

test "insertBetweenMarkers: CRLF and a shared end marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const file = "/* T */\r\nold\r\n/* END */\r\nmid\r\n/* S */\r\nold\r\n/* END */\r\n";

    const first = try insertBetweenMarkers(gpa, file, .{ .start_mark = "S", .end_mark = "END" }, "new\nsm");
    try testing.expectEqualStrings("/* T */\r\nold\r\n/* END */\r\nmid\r\n/* S */\r\nnew\r\nsm\r\n/* END */\r\n", first.?);

    const second = try insertBetweenMarkers(gpa, first.?, .{ .start_mark = "T", .end_mark = "END" }, "types");
    try testing.expectEqualStrings("/* T */\r\ntypes\r\n/* END */\r\nmid\r\n/* S */\r\nnew\r\nsm\r\n/* END */\r\n", second.?);
}

test "insertBetweenMarkers: missing markers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    try testing.expect(try insertBetweenMarkers(gpa, "a\nb\n", .{ .start_mark = "S", .end_mark = "E" }, "x") == null);
    // The end marker must come after the start marker.
    try testing.expect(try insertBetweenMarkers(gpa, "E\nS\n", .{ .start_mark = "S", .end_mark = "E" }, "x") == null);
}

test "extractDrawingJson" {
    try testing.expectEqualStrings(
        "\r\n{\"a\": 1}\r\n        ",
        extractDrawingJson("<html><pre id='chsm-json-data'>\r\n{\"a\": 1}\r\n        </pre></body></html>").?,
    );
    try testing.expect(extractDrawingJson("<html></html>") == null);
}

const TestProject = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init() !TestProject {
        var self: TestProject = .{
            .tmp = testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(testing.allocator),
            .root = "",
        };
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena.allocator());
        return self;
    }

    fn deinit(self: *TestProject) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *TestProject, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = data });
    }

    fn read(self: *TestProject, rel: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(testing.io, rel, self.arena.allocator(), .unlimited);
    }

    fn path(self: *TestProject, rel: []const u8) ![]const u8 {
        return std.fs.path.resolve(self.arena.allocator(), &.{ self.root, rel });
    }
};

test "findConfig: <stem>.json anywhere wins over settings.json" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    try t.write("p/sub/x.h", "");
    try t.write("p/sub/.chsm/settings.json", "{}");
    try t.write(".chsm/x.json", "{}");

    try testing.expectEqualStrings(try t.path(".chsm/x.json"), (try findConfig(testing.io, gpa, try t.path("p/sub/x.h"))).?);
    try testing.expectEqualStrings(try t.path("p/sub/.chsm/settings.json"), (try findConfig(testing.io, gpa, try t.path("p/sub/y.h"))).?);
}

const TUTORIAL_JSON = @embedFile("test_data/tutorial.json");

test "Project: load and generate" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    // A drawing .html with the tutorial state machine.
    const tutorial = try std.json.parseFromSliceLeaky(Value, gpa, TUTORIAL_JSON, .{});
    const drawing_json = try std.json.Stringify.valueAlloc(gpa, tutorial.object.get("data").?, .{});
    try t.write("doc/sm.html", try std.mem.concat(gpa, u8, &.{ "<html><pre id='chsm-json-data'>\n", drawing_json, "\n</pre></html>" }));

    try t.write("src/sm.h", "// head\r\n// BEGIN\r\nold\r\n// END\r\n");
    try t.write(".chsm/t.jinja", "{{ data.template_params.name }}:{% for s in data.user_signals %} {{ s }}{% endfor %}\n");
    try t.write(".chsm/settings.json",
        \\{"sm.h": {"drawing": "../doc/sm.html", "jobs": [
        \\  {"title": "full", "output": "../out/sm.txt", "template": "t.jinja", "template_params": {"name": "N"}},
        \\  {"title": "insert", "output": "sm.h", "template": "t.jinja", "template_params": {"name": "I"},
        \\   "insert": {"start_mark": "BEGIN", "end_mark": "END"}, "dump_ir": true},
        \\  {"title": "missing", "output": "x.txt", "template": "nope.jinja"},
        \\  {"title": "no dir", "output": "../nodir/x.txt", "template": "t.jinja"}
        \\]}}
    );
    try t.write("out/.keep", "");

    var msg: []const u8 = "";
    const prj = Project.load(testing.io, gpa, try t.path("src/sm.h"), &msg) catch |err| {
        std.debug.print("{s}\n", .{msg});
        return err;
    };
    try testing.expectEqualStrings(try t.path("doc/sm.html"), prj.drawing_path);
    try testing.expectEqual(4, prj.jobs.len);

    const results = try prj.generate(testing.io, gpa, &msg);
    try testing.expect(results[0].err == null);
    try testing.expect(results[1].err == null);
    try testing.expectStringStartsWith(results[2].err.?, "template not found");
    try testing.expectStringStartsWith(results[3].err.?, "output directory does not exist");

    // Like Jinja2, the template's trailing newline is not part of the output.
    try testing.expectEqualStrings("N: ENTER SPACE", try t.read("out/sm.txt"));
    try testing.expectEqualStrings("// head\r\n// BEGIN\r\nI: ENTER SPACE\r\n// END\r\n", try t.read("src/sm.h"));
    // dump_ir writes the IR next to the drawing.
    _ = try std.json.parseFromSliceLeaky(Value, gpa, try t.read("doc/sm.json"), .{});
}

test "Project: invalid job" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    try t.write("x.h", "");
    try t.write(".chsm/settings.json",
        \\{"x.h": {"drawing": "x.html", "jobs": [{"template": "t.jinja"}]}}
    );

    var msg: []const u8 = "";
    try testing.expectError(error.ProjectError, Project.load(testing.io, gpa, try t.path("x.h"), &msg));
    try testing.expect(std.mem.indexOf(u8, msg, "job 1 of x.h: missing \"output\"") != null);
}

test "openDrawing: source file, drawing itself, and neither" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    try t.write("doc/sm.html", "<html><pre id='chsm-json-data'>\r\n{\"states\": {}}\r\n</pre></html>");
    try t.write("main.c", "int main(void) {}\n");
    try t.write("other.c", "");
    try t.write(".chsm/settings.json",
        \\{"main.c": {"drawing": "doc/sm.html", "jobs": []}}
    );
    var msg: []const u8 = "";

    // A source file: the drawing named in the settings, the path stays.
    const from_source = try std.json.parseFromSliceLeaky(Value, gpa, try openDrawing(testing.io, gpa, try t.path("main.c"), &msg), .{});
    try testing.expectEqualStrings(try t.path("main.c"), from_source.object.get("path").?.string);
    try testing.expectEqualStrings("main.c", from_source.object.get("fname").?.string);
    try testing.expectEqualStrings(try t.path("doc/sm.html"), from_source.object.get("drawing_path").?.string);
    try testing.expect(from_source.object.get("drawing").?.object.contains("states"));

    // The drawing itself.
    const direct = try std.json.parseFromSliceLeaky(Value, gpa, try openDrawing(testing.io, gpa, try t.path("doc/sm.html"), &msg), .{});
    try testing.expectEqualStrings(try t.path("doc/sm.html"), direct.object.get("drawing_path").?.string);

    // A file the settings don't mention.
    try testing.expectError(error.ProjectError, openDrawing(testing.io, gpa, try t.path("other.c"), &msg));
    try testing.expectStringStartsWith(msg, "other.c is not a drawing, and ");
    try testing.expect(std.mem.indexOf(u8, msg, "has no \"drawing\" for it") != null);
}

test "Project: invalid drawing names the missing field" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    try t.write("x.h", "");
    try t.write(".chsm/settings.json",
        \\{"x.h": {"drawing": "x.html", "jobs": [{"output": "out.c", "template": "chsm_c_template.jinja"}]}}
    );
    var msg: []const u8 = "";
    const prj = try Project.load(testing.io, gpa, try t.path("x.h"), &msg);

    // What the GUI sent by mistake: the Model object, with the drawing
    // one level down in "data".
    const model = try std.json.parseFromSliceLeaky(Value, gpa,
        \\{"data": {"states": {}}, "changes": {}, "options": {}}
    , .{});
    try testing.expectError(error.ProjectError, prj.generateFrom(testing.io, gpa, model, &msg, null));
    try testing.expect(std.mem.endsWith(u8, msg, "missing field \"states\""));
}

test "Project: syntax errors in the drawing say where" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    try t.write("x.h", "");
    try t.write(".chsm/settings.json",
        \\{"x.h": {"drawing": "x.html", "jobs": [{"output": "out.c", "template": "chsm_c_template.jinja"}]}}
    );
    var msg: []const u8 = "";
    const prj = try Project.load(testing.io, gpa, try t.path("x.h"), &msg);

    const states =
        \\"__top__": {"title": "__top__", "text": [], "connectors": [], "parent": null, "children": ["a", "b"], "type": "top"},
        \\"a": {"title": "A", "text": [ARROW], "connectors": ["ca"], "parent": "__top__", "children": [], "type": "normal"},
        \\"b": {"title": "B", "text": [], "connectors": ["cb"], "parent": "__top__", "children": [], "type": "normal"}
    ;
    const rest =
        \\"connectors": {"ca": {"parent": "a", "dir": "out", "transition": "t"},
        \\               "cb": {"parent": "b", "dir": "in", "transition": "t"}},
        \\"transitions": {"t": {"start": "ca", "end": "cb", "label": LABEL}}, "notes": {}
    ;

    // In a state's text: the state, the parser's message, the text and a
    // marker under the error. The location is the state and the line.
    const bad_text = try std.fmt.allocPrint(gpa, "{{\"states\": {{{s}}}, {s}}}", .{
        try std.mem.replaceOwned(u8, gpa, states, "[ARROW]", "[\"entry/\", \"X/ f(x\"]"),
        try std.mem.replaceOwned(u8, gpa, rest, "LABEL", "\"SIG\""),
    });
    var location: ?codegen.ErrorLocation = null;
    try testing.expectError(error.ProjectError, prj.generateFrom(testing.io, gpa, try std.json.parseFromSliceLeaky(Value, gpa, bad_text, .{}), &msg, &location));
    try testing.expectStringEndsWith(msg, "\nin the text of state A: Expected a ) at row 1 column 6:\nentry/\nX/ f(x\n______^");
    try testing.expectEqualDeep(codegen.ErrorLocation{ .kind = "state", .id = "a", .row = 1, .col = 6 }, location.?);

    // In a transition label.
    const bad_label = try std.fmt.allocPrint(gpa, "{{\"states\": {{{s}}}, {s}}}", .{
        try std.mem.replaceOwned(u8, gpa, states, "[ARROW]", "[]"),
        try std.mem.replaceOwned(u8, gpa, rest, "LABEL", "\"SIG [g( / f()\""),
    });
    location = null;
    try testing.expectError(error.ProjectError, prj.generateFrom(testing.io, gpa, try std.json.parseFromSliceLeaky(Value, gpa, bad_label, .{}), &msg, &location));
    try testing.expect(std.mem.indexOf(u8, msg, "in the label of the transition A -> B: ") != null);
    try testing.expectEqualStrings("transition", location.?.kind);
    try testing.expectEqualStrings("t", location.?.id);
    try testing.expect(location.?.row != null);
}

test "Project: built-in C templates negate [not g()] guards" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    try t.write("x.h", "");
    try t.write(".chsm/settings.json",
        \\{"x.h": {"drawing": "x.html", "jobs": [
        \\  {"output": "c.c", "template": "chsm_c_template.jinja", "template_params": {"func_args": "self, e"}},
        \\  {"output": "swc.c", "template": "chsm_c_swc_template.jinja", "template_params": {"func_args": "self, e"}},
        \\  {"output": "h.h", "template": "chsm_h_template.jinja", "template_params": {"guard_return_type": "bool"}},
        \\  {"output": "swc.h", "template": "chsm_h_swc_template.jinja", "template_params": {"guard_return_type": "bool"}}
        \\]}}
    );
    var msg: []const u8 = "";
    const prj = try Project.load(testing.io, gpa, try t.path("x.h"), &msg);

    const drawing =
        \\{"states": {
        \\  "__top__": {"title": "__top__", "text": [], "connectors": [], "parent": null, "children": ["i", "a"], "type": "top"},
        \\  "i": {"title": "i", "text": [], "connectors": ["ci"], "parent": "__top__", "children": [], "type": "initial"},
        \\  "a": {"title": "A", "connectors": ["ca"], "parent": "__top__", "children": [], "type": "normal",
        \\        "text": ["SIG [not g()]/ f()", "SIG [g()]/ f2()", "[not h()]/ k()"]}
        \\}, "connectors": {
        \\  "ci": {"parent": "i", "dir": "out", "transition": "t"},
        \\  "ca": {"parent": "a", "dir": "in", "transition": "t"}
        \\}, "transitions": {"t": {"start": "ci", "end": "ca", "label": ""}}, "notes": {}}
    ;
    const results = prj.generateFrom(testing.io, gpa, try std.json.parseFromSliceLeaky(Value, gpa, drawing, .{}), &msg, null) catch |err| {
        std.debug.print("{s}\n", .{msg});
        return err;
    };
    for (results) |r| {
        if (r.err) |e| std.debug.print("{s}: {s}\n", .{ r.output_path, e });
        try testing.expect(r.err == null);
    }

    for ([_][]const u8{ "c.c", "swc.c" }) |name| {
        const c = try t.read(name);
        try testing.expect(std.mem.indexOf(u8, c, "if (!g(self, e))") != null);
        try testing.expect(std.mem.indexOf(u8, c, "if (g(self, e))") != null);
        try testing.expect(std.mem.indexOf(u8, c, "if (!h(self, e))") != null);
    }
    // Both guards share one declaration.
    for ([_][]const u8{ "h.h", "swc.h" }) |name| {
        const h = try t.read(name);
        try testing.expectEqual(1, std.mem.count(u8, h, "bool g"));
        try testing.expectEqual(1, std.mem.count(u8, h, "bool h"));
    }
}

test "Project: no configuration" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();

    try t.write("x.h", "");
    var msg: []const u8 = "";
    const prj = try Project.load(testing.io, gpa, try t.path("x.h"), &msg);
    try testing.expect(prj.config_path == null);
    try testing.expectError(error.ProjectError, prj.generateFrom(testing.io, gpa, .null, &msg, null));
    try testing.expectStringStartsWith(msg, "no code generation jobs");
}

test "pyFormat" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try pyFormat(arena.allocator(), "a {{ {x} }} {y}{x} {z} {", &.{ .{ "x", "1" }, .{ "y", "22" } });
    try testing.expectEqualStrings("a { 1 } 221 {z} {", out);
}

test "drawingPage: the old generator's page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const page = try drawingPage(arena.allocator(), "<svg>S</svg>", "{\"states\": {}}", ".x { a: b; }\r\n");

    try testing.expect(std.mem.indexOf(u8, page, "<main>\n        <svg>S</svg>\n    </main>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "        html, body {\n") != null);
    try testing.expect(std.mem.indexOf(u8, page, "        .x { a: b; }\n") != null);
    try testing.expect(std.mem.indexOf(u8, page, "const zoom_speed") != null);
    try testing.expect(std.mem.indexOf(u8, page, "\r") == null);
    try testing.expectEqualStrings("{\"states\": {}}", std.mem.trim(u8, extractDrawingJson(page).?, " \n"));
}

test "saveDrawing: round trip, new folder, kept line endings" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();
    var msg: []const u8 = "";

    const json_text = "{\n    \"states\": {\n        \"s\": {\"title\": \"A < B\"}\n    }\n}";

    // A new file in a new folder: "\n".
    const new_path = try t.path("doc/new.html");
    try saveDrawing(testing.io, gpa, new_path, "<svg/>", json_text, "", &msg);
    const drawing = try readDrawing(testing.io, gpa, new_path, &msg);
    try testing.expectEqualStrings("A < B", drawing.object.get("states").?.object.get("s").?.object.get("title").?.string);
    try testing.expect(std.mem.indexOf(u8, try t.read("doc/new.html"), "\r") == null);

    // An existing CRLF file stays CRLF.
    try t.write("doc/old.html", "<html>\r\n</html>\r\n");
    try saveDrawing(testing.io, gpa, try t.path("doc/old.html"), "<svg/>", json_text, "", &msg);
    const saved = try t.read("doc/old.html");
    try testing.expectEqual(std.mem.count(u8, saved, "\n"), std.mem.count(u8, saved, "\r\n"));
    _ = try readDrawing(testing.io, gpa, try t.path("doc/old.html"), &msg);

    // Invalid JSON is not written.
    try testing.expectError(error.ProjectError, saveDrawing(testing.io, gpa, try t.path("doc/bad.html"), "", "{", "", &msg));
    try testing.expectError(error.FileNotFound, t.tmp.dir.access(testing.io, "doc/bad.html", .{}));
}

test "drawingPathFor: never a source file" {
    var t = try TestProject.init();
    defer t.deinit();
    const gpa = t.arena.allocator();
    var msg: []const u8 = "";

    try t.write("main.c", "");
    try t.write("other.c", "");
    try t.write("doc/main.html", "");
    try t.write(".chsm/settings.json", "{\"main.c\": {\"drawing\": \"doc/main.html\"}}");

    try testing.expectEqualStrings(try t.path("doc/main.html"), try drawingPathFor(testing.io, gpa, try t.path("main.c"), &msg));
    try testing.expectEqualStrings(try t.path("doc/main.html"), try drawingPathFor(testing.io, gpa, try t.path("doc/main.html"), &msg));
    try testing.expectError(error.ProjectError, drawingPathFor(testing.io, gpa, try t.path("other.c"), &msg));
    try testing.expectStringStartsWith(msg, "cannot save the drawing: ");
}
