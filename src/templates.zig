//! Built-in templates, compiled into the binary. They are searched before
//! the templates in a project's .chsm directory, like in the old Python
//! generator.

const std = @import("std");

pub const Template = struct {
    name: []const u8,
    source: []const u8,
};

pub const builtin = [_]Template{
    .{ .name = "chsm_c_template.jinja", .source = @embedFile("templates/chsm_c_template.jinja") },
    .{ .name = "chsm_h_template.jinja", .source = @embedFile("templates/chsm_h_template.jinja") },
    .{ .name = "chsm_c_swc_template.jinja", .source = @embedFile("templates/chsm_c_swc_template.jinja") },
    .{ .name = "chsm_h_swc_template.jinja", .source = @embedFile("templates/chsm_h_swc_template.jinja") },
    .{ .name = "chsm_template_snippets.jinja", .source = @embedFile("templates/chsm_template_snippets.jinja") },
    .{ .name = "drawio.jinja", .source = @embedFile("templates/drawio.jinja") },
};

/// Source of a built-in template, or null.
pub fn get(name: []const u8) ?[]const u8 {
    for (builtin) |t| {
        if (std.mem.eql(u8, t.name, name)) return t.source;
    }
    return null;
}

test "templates: built-in lookup" {
    try std.testing.expect(get("chsm_c_template.jinja") != null);
    try std.testing.expect(get("missing.jinja") == null);
}
