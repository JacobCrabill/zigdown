const std = @import("std");

const utils = @import("utils.zig");
const yaml = @import("yaml.zig");

const Allocator = std.mem.Allocator;
const Writer = std.io.Writer;
const EmitError = Allocator.Error || Writer.Error;

pub const Frontmatter = struct {
    document: yaml.Document,

    pub fn deinit(self: *Frontmatter, alloc: Allocator) void {
        self.document.deinit(alloc);
    }
};

pub const SplitResult = struct {
    frontmatter: ?Frontmatter,
    body: []const u8,

    pub fn deinit(self: *SplitResult, alloc: Allocator) void {
        if (self.frontmatter) |*frontmatter| {
            frontmatter.deinit(alloc);
        }
        alloc.free(self.body);
    }
};

fn isFrontmatterParseError(err: anyerror) bool {
    return switch (err) {
        yaml.ParseError.EmptyDocument,
        yaml.ParseError.ExpectedArrayItem,
        yaml.ParseError.ExpectedIndentedBlock,
        yaml.ParseError.ExpectedMapField,
        yaml.ParseError.InvalidYaml,
        => true,
        else => false,
    };
}

fn parseFrontmatterDocument(alloc: Allocator, input: []const u8) !yaml.Document {
    return yaml.parseYamlDocument(alloc, input) catch |err| switch (err) {
        yaml.ParseError.EmptyDocument => yaml.parseEmptyYamlDocument(alloc, input),
        else => err,
    };
}

pub fn splitFrontmatter(alloc: Allocator, input: []const u8) !SplitResult {
    const yaml_start = findFrontmatterStart(input) orelse return splitFallback(alloc, input);
    const split = findFrontmatterEnd(input, yaml_start) orelse return splitFallback(alloc, input);

    const yaml_input = yaml.trimDocumentEndings(input[yaml_start..split.yaml_end]);
    var document = parseFrontmatterDocument(alloc, yaml_input) catch |err| {
        if (isFrontmatterParseError(err)) {
            return splitFallback(alloc, input);
        }
        return err;
    };
    errdefer document.deinit(alloc);

    return .{
        .frontmatter = .{ .document = document },
        .body = try alloc.dupe(u8, input[split.body_start..]),
    };
}

fn findFrontmatterStart(input: []const u8) ?usize {
    var cursor: usize = 0;

    while (cursor <= input.len) {
        const line_end = std.mem.indexOfScalarPos(u8, input, cursor, '\n') orelse input.len;
        const line = utils.trimLineRight(input[cursor..line_end]);

        if (utils.trimLine(line).len == 0) {
            if (line_end == input.len) return null;
            cursor = line_end + 1;
            continue;
        }

        if (yaml.countIndent(line) == 0 and std.mem.eql(u8, utils.trimLine(line), "---")) {
            return if (line_end < input.len) line_end + 1 else line_end;
        }

        return null;
    }

    return null;
}

fn findFrontmatterEnd(input: []const u8, start: usize) ?FrontmatterBounds {
    var cursor = start;

    while (cursor <= input.len) {
        const line_end = std.mem.indexOfScalarPos(u8, input, cursor, '\n') orelse input.len;
        const line = utils.trimLineRight(input[cursor..line_end]);

        if (yaml.countIndent(line) == 0 and std.mem.eql(u8, utils.trimLine(line), "---")) {
            return .{
                .yaml_end = cursor,
                .body_start = if (line_end < input.len) line_end + 1 else line_end,
            };
        }

        if (line_end == input.len) return null;
        cursor = line_end + 1;
    }

    return null;
}

const FrontmatterBounds = struct {
    yaml_end: usize,
    body_start: usize,
};

fn splitFallback(alloc: Allocator, input: []const u8) !SplitResult {
    return .{
        .frontmatter = null,
        .body = try alloc.dupe(u8, input),
    };
}

test "frontmatter splitter extracts yaml block after leading blank lines" {
    const alloc = std.testing.allocator;

    var split = try splitFrontmatter(
        alloc,
        "\n\n---\n" ++
            "title: Example\n" ++
            "tags:\n" ++
            "  - zig\n" ++
            "---\n" ++
            "# Heading\n" ++
            "Body text.",
    );
    defer split.deinit(alloc);

    try std.testing.expect(split.frontmatter != null);
    try std.testing.expectEqualStrings("# Heading\nBody text.", split.body);

    const frontmatter = split.frontmatter.?;
    try std.testing.expectEqualStrings("title: Example\ntags:\n  - zig", frontmatter.document.raw);

    const root = frontmatter.document.root.map;
    try std.testing.expectEqual(@as(usize, 2), root.fields.len);
    try std.testing.expectEqualStrings("Example", root.fields[0].value.string.value);
    try std.testing.expectEqualStrings("zig", root.fields[1].value.array.items[0].value.string.value);
}

test "frontmatter splitter falls back when closing delimiter is missing" {
    const alloc = std.testing.allocator;

    const input =
        "\n---\n" ++
        "title: Example\n" ++
        "# Heading\n" ++
        "Body text.";

    var split = try splitFrontmatter(alloc, input);
    defer split.deinit(alloc);

    try std.testing.expect(split.frontmatter == null);
    try std.testing.expectEqualStrings(input, split.body);
}

test "frontmatter splitter ignores delimiter later in document body" {
    const alloc = std.testing.allocator;

    const input =
        "# Heading\n\n" ++
        "---\n" ++
        "title: Example\n" ++
        "---\n" ++
        "Body text.";

    var split = try splitFrontmatter(alloc, input);
    defer split.deinit(alloc);

    try std.testing.expect(split.frontmatter == null);
    try std.testing.expectEqualStrings(input, split.body);
}

test "frontmatter splitter keeps empty enclosed frontmatter" {
    const alloc = std.testing.allocator;

    const input =
        "---\n" ++
        "---\n" ++
        "body";

    var split = try splitFrontmatter(alloc, input);
    defer split.deinit(alloc);

    try std.testing.expect(split.frontmatter != null);
    try std.testing.expectEqualStrings("body", split.body);
    try std.testing.expectEqualStrings("", split.frontmatter.?.document.raw);
    try std.testing.expectEqual(@as(usize, 0), split.frontmatter.?.document.leading_comments.len);
    try std.testing.expectEqual(@as(usize, 0), split.frontmatter.?.document.trailing_comments.len);
    try std.testing.expectEqual(@as(usize, 0), split.frontmatter.?.document.root.map.fields.len);
}

test "frontmatter splitter keeps comment-only enclosed frontmatter" {
    const alloc = std.testing.allocator;

    const input =
        "---\n" ++
        "# note\n" ++
        "---\n" ++
        "body";

    var split = try splitFrontmatter(alloc, input);
    defer split.deinit(alloc);

    try std.testing.expect(split.frontmatter != null);
    try std.testing.expectEqualStrings("body", split.body);
    try std.testing.expectEqualStrings("# note", split.frontmatter.?.document.raw);
    try std.testing.expectEqual(@as(usize, 1), split.frontmatter.?.document.leading_comments.len);
    try std.testing.expectEqualStrings("note", split.frontmatter.?.document.leading_comments[0].text);
    try std.testing.expectEqual(@as(usize, 0), split.frontmatter.?.document.trailing_comments.len);
    try std.testing.expectEqual(@as(usize, 0), split.frontmatter.?.document.root.map.fields.len);
}

test "frontmatter fallback classification excludes out of memory" {
    try std.testing.expect(isFrontmatterParseError(yaml.ParseError.InvalidYaml));
    try std.testing.expect(!isFrontmatterParseError(error.OutOfMemory));
}
