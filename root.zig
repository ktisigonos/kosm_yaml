//! YAML: set values by path in YAML files you write by hand (the `yaml` adapter).

const std = @import("std");
const kosm = @import("kosm");

extern fn tree_sitter_yaml() callconv(.c) *const kosm.treesitter.Language;

/// Edits `.yaml` and `.yml` files through `output.edit`, holding one document. Block mappings
/// (`key: value` on lines of their own) nest; block and flow sequences (`- item`, `[a, b]`) are
/// lists. A flow mapping (`{a: 1}`) is one value: paths do not see into it. Quoted keys match
/// without their quotes. A tag or anchor before a value is kept when the value is set.
pub const adapter: kosm.Adapter = .{
    .name = "yaml",
    .extensions = &.{ ".yaml", ".yml" },
    .default_format = .{ .boolean = .true_false },
    .format = format,
    .parser = kosm.treesitter.parser(tree_sitter_yaml, .{
        .pair = "block_mapping_pair",
        .key = "key",
        .value = "value",
        .nest = &.{"block_mapping"},
        .list = &.{ "block_sequence", "flow_sequence" },
        .quoted_key = &.{ "double_quote_scalar", "single_quote_scalar" },
        .wrapper = &.{ "document", "block_node", "flow_node", "plain_scalar", "block_sequence_item" },
    }),
};

/// One value as YAML: strings, colors and joined values double-quoted and escaped (a bare `#`
/// would start a comment), lists and tables in flow style on one line.
fn format(writer: *std.Io.Writer, value: kosm.Value, context: *kosm.Adapter.Context) kosm.Adapter.Error!void {
    switch (value) {
        .string => |text| try writeString(writer, text),
        .raw => |text| try writer.writeAll(text),
        .joined => {
            var buffer: [max_joined_length]u8 = undefined;
            var rendered: std.Io.Writer = .fixed(&buffer);
            writePlain(&rendered, value, context) catch |err| switch (err) {
                error.WriteFailed => return context.unsupported("a joined value is longer than {d} bytes", .{max_joined_length}),
                error.UnsupportedValue => return error.UnsupportedValue,
            };
            try writeString(writer, rendered.buffered());
        },
        .integer => |integer| try writer.print("{d}", .{integer}),
        .float => |float| {
            if (std.math.isNan(float)) return writer.writeAll(".nan");
            if (std.math.isInf(float)) return writer.writeAll(if (float > 0) ".inf" else "-.inf");
            try context.writeFloat(writer, float);
        },
        .boolean => |boolean| {
            if (context.format.boolean != .true_false)
                return context.unsupported("YAML reads only true and false as booleans; leave format.boolean at .true_false", .{});
            try context.writeBoolean(writer, boolean);
        },
        .color => |color| {
            var buffer: [128]u8 = undefined;
            var color_writer: std.Io.Writer = .fixed(&buffer);
            context.writeColor(&color_writer, color) catch return context.unsupported("the color format prints more than {d} bytes", .{buffer.len});
            try writeString(writer, color_writer.buffered());
        },
        .list => |items| {
            try writer.writeByte('[');
            for (items, 0..) |item, index| {
                if (index != 0) try writer.writeAll(", ");
                try format(writer, item, context);
            }
            try writer.writeByte(']');
        },
        .table => |entries| {
            try writer.writeByte('{');
            for (entries, 0..) |entry, index| {
                if (index != 0) try writer.writeAll(", ");
                try writeString(writer, entry.key);
                try writer.writeAll(": ");
                try format(writer, entry.value, context);
            }
            try writer.writeByte('}');
        },
    }
}

/// Longest joined value written as one string.
const max_joined_length = 1024;

/// A value's text inside a string: parts of a joined value are written back to back.
fn writePlain(writer: *std.Io.Writer, value: kosm.Value, context: *kosm.Adapter.Context) kosm.Adapter.Error!void {
    switch (value) {
        .string, .raw => |text| try writer.writeAll(text),
        .integer => |integer| try writer.print("{d}", .{integer}),
        .float => |float| try context.writeFloat(writer, float),
        .boolean => |boolean| try context.writeBoolean(writer, boolean),
        .color => |color| try context.writeColor(writer, color),
        .joined => |parts| for (parts) |part| try writePlain(writer, part, context),
        .list, .table => return context.unsupported("a joined value holds plain parts, not a {s}", .{@tagName(value)}),
    }
}

/// A double-quoted scalar; YAML's escapes include JSON's.
fn writeString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (text) |character| switch (character) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11, 12, 14...0x1f, 0x7f => try writer.print("\\x{x:0>2}", .{character}),
        else => try writer.writeByte(character),
    };
    try writer.writeByte('"');
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    plan: kosm.Plan,
    diagnostics: kosm.Diagnostics = .{},
    warnings: kosm.Warnings = undefined,
    home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    output: kosm.Output = undefined,

    fn init(fixture: *Fixture, files: []const [2][]const u8) !void {
        fixture.* = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .plan = .init(testing.allocator, testing.io) };
        for (files) |file| {
            if (std.Io.Dir.path.dirname(file[0])) |parent| try fixture.tmp.dir.createDirPath(testing.io, parent);
            try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
        }
        fixture.warnings = .init(fixture.arena.allocator());
        const length = try fixture.tmp.dir.realPath(testing.io, &fixture.home_buffer);
        fixture.output = .{
            .allocator = fixture.arena.allocator(),
            .home = fixture.home_buffer[0..length],
            .adapters = &.{adapter},
            .plan = &fixture.plan,
            .diagnostics = &fixture.diagnostics,
            .warnings = &fixture.warnings,
            .app = "menu",
        };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.plan.deinit();
        fixture.arena.deinit();
        fixture.tmp.cleanup();
    }

    fn planned(fixture: *Fixture, display_path: []const u8) []const u8 {
        for (fixture.plan.files.items) |file| {
            if (std.mem.eql(u8, file.display_path, display_path)) return file.new;
        }
        return "(not planned)";
    }
};

const which_key_config =
    \\# Style
    \\font: Maple Mono Normal NFP 16
    \\background: "#081D2680"   # translucent
    \\color: '#A3C5CC'
    \\border: "#267180"
    \\separator: "  ⩧  "
    \\border_width: 2
    \\corner_r: 10
    \\
    \\anchor: center
    \\
    \\menu:
    \\    - key: "r"
    \\      desc: Runners
    \\      submenu:
    \\          - key: "r"
    \\            desc: Run
    \\            cmd: vicinae toggle
    \\    - key: "a"
    \\      desc: Apps
    \\      cmd: kitty
    \\
;

test "set changes only the values' bytes, keeping comments, quotes elsewhere and the menu" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ ".config/wlr-which-key/config.yaml", which_key_config }});
    defer fixture.deinit();
    var config = try fixture.output.edit(.{ .files = "~/.config/wlr-which-key/config.yaml" });
    try config.set("font", "Iosevka 14");
    try config.set("background", kosm.hex("#001122"));
    try config.set("color", kosm.hex("#ffffff"));
    try config.set("corner_r", 12);
    try testing.expectEqualStrings(
        \\# Style
        \\font: "Iosevka 14"
        \\background: "#001122"   # translucent
        \\color: "#ffffff"
        \\border: "#267180"
        \\separator: "  ⩧  "
        \\border_width: 2
        \\corner_r: 12
        \\
        \\anchor: center
        \\
        \\menu:
        \\    - key: "r"
        \\      desc: Runners
        \\      submenu:
        \\          - key: "r"
        \\            desc: Run
        \\            cmd: vicinae toggle
        \\    - key: "a"
        \\      desc: Apps
        \\      cmd: kitty
        \\
    , fixture.planned("~/.config/wlr-which-key/config.yaml"));
}

test "block sequences of mappings are lists whose elements hold paths" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "config.yaml", which_key_config ++ "after: 1\n" }});
    defer fixture.deinit();
    var config = try fixture.output.edit(.{ .files = "~/config.yaml" });
    const menu = try config.nodes("menu");
    try testing.expectEqual(.list, menu[0].kind);
    const entries = try config.elements(menu[0]);
    try testing.expectEqual(2, entries.len);
    try testing.expectEqual(.table, entries[1].kind);
    try testing.expectEqual(19, entries[1].line);
    try config.set("menu", .{ 1, 2 });
    // The sequence starts on the line after its key, so its replacement does too: still valid.
    try testing.expect(std.mem.endsWith(u8, fixture.planned("~/config.yaml"), "menu:\n    [1, 2]\nafter: 1\n"));
}

test "an unchanged value leaves the file unchanged" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "config.yaml", which_key_config }});
    defer fixture.deinit();
    var config = try fixture.output.edit(.{ .files = "~/config.yaml" });
    try config.set("border_width", 2);
    try testing.expect(!fixture.plan.hasChanges());
}

test "quoted keys, flow sequences, tags and anchors" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        "config.yaml",
        \\"a.b": 1
        \\'single': 2
        \\list: [1, 2, 3]
        \\tagged: !!str 5
        \\anchored: &size 7
        \\
    }});
    defer fixture.deinit();
    var config = try fixture.output.edit(.{ .files = "~/config.yaml" });
    try config.set("\"a.b\"", 10);
    try config.set("single", 20);
    const list = try config.nodes("list");
    try config.replace((try config.elements(list[0]))[2], 30);
    try config.set("tagged", "6");
    try config.set("anchored", 8);
    try testing.expectEqualStrings(
        \\"a.b": 10
        \\'single': 20
        \\list: [1, 2, 30]
        \\tagged: !!str "6"
        \\anchored: &size 8
        \\
    , fixture.planned("~/config.yaml"));
}

test "a missing key, a key set twice and a syntax error are refused" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ "config.yaml", which_key_config },
        .{ "twice.yaml", "a: 1\nnested:\n  a: 2\na: 3\n" },
        .{ "broken.yaml", "a: [1, 2\nb: 3\n" },
    });
    defer fixture.deinit();
    var config = try fixture.output.edit(.{ .files = "~/config.yaml" });
    try testing.expectError(error.NoMatch, config.set("padding", 4));
    var twice = try fixture.output.edit(.{ .files = "~/twice.yaml" });
    try testing.expectError(error.TooManyMatches, twice.set("a", 4));
    try testing.expectError(error.InvalidSyntax, fixture.output.edit(.{ .files = "~/broken.yaml" }));
}

test "strings are escaped and floats spell YAML's infinities" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ "config.yaml", "text: x\nbig: 1.0\n" }});
    defer fixture.deinit();
    var config = try fixture.output.edit(.{ .files = "~/config.yaml" });
    try config.set("text", "say \"hi\" # not a comment\n");
    try config.set("big", std.math.inf(f64));
    try testing.expectEqualStrings("text: \"say \\\"hi\\\" # not a comment\\n\"\nbig: .inf\n", fixture.planned("~/config.yaml"));
}
