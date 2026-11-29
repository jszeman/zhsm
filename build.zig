const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("zhsm", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
    });

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "zhsm",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "zhsm" is the name you will use in your source code to
                // import this module (e.g. `@import("zhsm")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "zhsm", .module = mod },
            },
        }),
    });

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    // const test_step = b.step("test", "Run tests");
    // test_step.dependOn(&run_mod_tests.step);
    // test_step.dependOn(&run_exe_tests.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.

    const vibe_jinja = b.dependency("vibe_jinja", .{
        .target = target,
        .optimize = optimize,
    });

    // const run_codegen_tests = b.addRunArtifact(codegen_tests);
    // test_step.dependOn(&run_codegen_tests.step);

    const codegen_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/codegen.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{
                    .name = "vibe_jinja",
                    .module = vibe_jinja.module("vibe_jinja"),
                },
            },
        }),
    });

    const run_codegen_tests = b.addRunArtifact(codegen_tests);

    var test_mod_step = b.step("test-mod", "Test the zhsm module");
    test_mod_step.dependOn(&run_mod_tests.step);

    var test_exe_step = b.step("test-exe", "Test the executable");
    test_exe_step.dependOn(&run_exe_tests.step);

    var test_codegen_step = b.step("test-codegen", "Test codegen.zig");
    test_codegen_step.dependOn(&run_codegen_tests.step);

    var test_step = b.step("test", "Run all tests");
    test_step.dependOn(test_mod_step);
    test_step.dependOn(test_exe_step);
    test_step.dependOn(test_codegen_step);
    // Test builds do not compile main(), so also build the executable.
    test_step.dependOn(&exe.step);

    // Golden IR tests: compare the Zig IR with the IR produced by the old
    // Python code generator (fixtures from tools/gen_golden.py). Each case
    // runs in its own process so a panic only fails that case.
    const golden_exe = b.addExecutable(.{
        .name = "golden",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/golden.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vibe_jinja", .module = vibe_jinja.module("vibe_jinja") },
            },
        }),
    });
    const test_golden_step = b.step("test-golden", "Compare the IR with the Python reference IR");
    addGoldenCases(b, golden_exe, test_golden_step) catch |err| {
        std.debug.panic("failed to list golden test cases: {t}", .{err});
    };
    test_step.dependOn(test_golden_step);

    // Golden render tests: render the real templates with the Zig IR and
    // compare with the output of the old Python generator.
    const render_exe = b.addExecutable(.{
        .name = "render_golden",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/render_golden.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vibe_jinja", .module = vibe_jinja.module("vibe_jinja") },
            },
        }),
    });
    const test_render_step = b.step("test-render", "Render templates and compare with the Python output");
    addRenderCases(b, render_exe, test_render_step) catch |err| {
        std.debug.panic("failed to list render test cases: {t}", .{err});
    };
    test_step.dependOn(test_render_step);

    // End-to-end project tests: copy a project fixture, run its jobs and
    // compare the generated files with the old Python generator's output.
    const project_exe = b.addExecutable(.{
        .name = "project_golden",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/project_golden.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vibe_jinja", .module = vibe_jinja.module("vibe_jinja") },
            },
        }),
    });
    const test_project_step = b.step("test-project", "Run project fixtures end to end");
    addProjectCases(b, project_exe, test_project_step) catch |err| {
        std.debug.panic("failed to list project test cases: {t}", .{err});
    };
    test_step.dependOn(test_project_step);

    exe.root_module.addImport("vibe_jinja", vibe_jinja.module("vibe_jinja"));
    exe.root_module.addImport("public_files", publicFilesModule(b) catch |err| {
        std.debug.panic("failed to embed {s}: {t}", .{ public_dir, err });
    });
    // The package version from build.zig.zon, shown in the editor.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    exe.root_module.addOptions("build_options", build_options);
    mod_tests.root_module.addImport("vibe_jinja", vibe_jinja.module("vibe_jinja"));
    exe_tests.root_module.addImport("vibe_jinja", vibe_jinja.module("vibe_jinja"));
}

const golden_dir = "src/test_data/golden";
const drawing_suffix = ".drawing.json";

const render_dir = "src/test_data/golden/render";
const job_suffix = ".job.json";

/// Sorted names of the files in `dir` ending with `suffix`, without it.
fn listFixtures(b: *std.Build, dir_path: []const u8, suffix: []const u8) ![]const []const u8 {
    const io = b.graph.io;
    var dir = try b.build_root.handle.openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, suffix)) continue;
        try names.append(b.allocator, b.dupe(entry.name[0 .. entry.name.len - suffix.len]));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);
    return names.items;
}

/// Add one run of the golden checker per `<name>.drawing.json` fixture.
fn addGoldenCases(b: *std.Build, golden_exe: *std.Build.Step.Compile, step: *std.Build.Step) !void {
    for (try listFixtures(b, golden_dir, drawing_suffix)) |name| {
        const run = b.addRunArtifact(golden_exe);
        run.setName(b.fmt("golden {s}", .{name}));
        run.addFileArg(b.path(b.fmt("{s}/{s}.drawing.json", .{ golden_dir, name })));
        run.addFileArg(b.path(b.fmt("{s}/{s}.ir.json", .{ golden_dir, name })));
        if (b.args) |args| run.addArgs(args);
        run.expectExitCode(0);
        step.dependOn(&run.step);
    }
}

/// Add one render check per `<name>.job.json` fixture.
fn addRenderCases(b: *std.Build, render_exe: *std.Build.Step.Compile, step: *std.Build.Step) !void {
    for (try listFixtures(b, render_dir, job_suffix)) |name| {
        const run = b.addRunArtifact(render_exe);
        run.setName(b.fmt("render {s}", .{name}));
        run.addDirectoryArg(b.path("src/test_data"));
        run.addFileArg(b.path(b.fmt("{s}/{s}.job.json", .{ render_dir, name })));
        run.addFileArg(b.path(b.fmt("{s}/{s}.out", .{ render_dir, name })));
        if (b.args) |args| run.addArgs(args);
        // Templates and drawings are read through the directory argument,
        // which the cache does not track, so always run.
        run.has_side_effects = true;
        run.expectExitCode(0);
        step.dependOn(&run.step);
    }
}

const projects_dir = "src/test_data/projects";

/// Add one end-to-end run per project fixture directory.
fn addProjectCases(b: *std.Build, project_exe: *std.Build.Step.Compile, step: *std.Build.Step) !void {
    const io = b.graph.io;
    var dir = try b.build_root.handle.openDir(io, projects_dir, .{ .iterate = true });
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const run = b.addRunArtifact(project_exe);
        run.setName(b.fmt("project {s}", .{entry.name}));
        run.addDirectoryArg(b.path(b.fmt("{s}/{s}", .{ projects_dir, entry.name })));
        _ = run.addOutputDirectoryArg("work");
        // The fixture is read through a directory argument, which the cache
        // does not track, so always run.
        run.has_side_effects = true;
        run.expectExitCode(0);
        step.dependOn(&run.step);
    }
}

const public_dir = "public";

/// A module embedding every file of public/ (the editor's web frontend),
/// so the executable has no runtime file dependencies:
///
///     pub const files = [_]File{ .{ .path = "index.html", .data = @embedFile(...) }, ... };
///
/// The files are copied next to the generated source because @embedFile
/// only reaches files inside the module's directory.
fn publicFilesModule(b: *std.Build) !*std.Build.Module {
    const io = b.graph.io;
    var dir = try b.build_root.handle.openDir(io, public_dir, .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const path = b.dupe(entry.path);
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        try paths.append(b.allocator, path);
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);

    var source: std.Io.Writer.Allocating = .init(b.allocator);
    const w = &source.writer;
    try w.writeAll(
        \\//! Generated by build.zig: the files of public/.
        \\pub const File = struct { path: []const u8, data: []const u8 };
        \\pub const files = [_]File{
        \\
    );
    for (paths.items) |path| {
        try w.print("    .{{ .path = \"{f}\", .data = @embedFile(\"public/{f}\") }},\n", .{ std.zig.fmtString(path), std.zig.fmtString(path) });
    }
    try w.writeAll("};\n");

    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(b.path(public_dir), "public", .{});
    const root = files.add("public_files.zig", source.written());
    return b.createModule(.{ .root_source_file = root });
}
