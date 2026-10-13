//! Types used for command-line argument parsing, along with configuration of all subcommands.
//!
//! Enables reuse of the config structs between the core library and `main.zig` (or your own
//! custom frontend to Zigdown, if you have the need to do that).
const std = @import("std");

const Css = @import("assets").html.Css;
const RenderMethod = @import("render.zig").RenderMethod;
const ts_queries = @import("ts_queries.zig");
const Provider = ts_queries.Provider;
const ParserSource = ts_queries.ParserSource;
const Allocator = std.mem.Allocator;

/// This is a bit ugly, but allows us to unify all of the render options
/// into one struct while keeping the Flags CLI parsing clean and simple.
pub const RenderConfig = union(RenderMethod) {
    const Self = @This();
    console: ConsoleRenderCmdOpts,
    html: HtmlRenderCmdOpts,
    format: FormatRenderCmdOpts,
    range: ConsoleRenderCmdOpts,

    pub fn file(self: *const Self) ?[]const u8 {
        return switch (self.*) {
            inline else => |opts| opts.positional.file,
        };
    }

    pub fn stdin(self: *const Self) bool {
        return switch (self.*) {
            inline else => |opts| opts.stdin,
        };
    }

    pub fn verbose(self: *const Self) bool {
        return switch (self.*) {
            inline else => |opts| opts.verbose,
        };
    }

    pub fn timeit(self: *const Self) bool {
        return switch (self.*) {
            inline else => |opts| opts.timeit,
        };
    }

    pub fn output(self: *const Self) ?[]const u8 {
        return switch (self.*) {
            inline else => |opts| opts.output,
        };
    }

    pub fn width(self: *const Self) ?usize {
        return switch (self.*) {
            .html => null,
            inline else => |opts| opts.width,
        };
    }
};

/// Command-line flags and configuration for the HTML renderer
pub const HtmlRenderCmdOpts = struct {
    stdin: bool = false,
    output: ?[]const u8 = null,
    verbose: bool = false,
    timeit: bool = false,
    body_only: bool = false,

    positional: struct {
        file: ?[]const u8,
        pub const descriptions = .{
            .file = "Markdown file to render",
        };
    },

    command: ?union(enum(u8)) {
        css: Css,
        pub const descriptions = .{
            .css = "CSS style entries",
        };
    },

    pub const descriptions = .{
        .stdin = "Read document from stdin (instead of from a file)",
        .output = "Output to a file, instead of to stdout",
        .timeit = "Time the parsing & rendering and display the results",
        .verbose = "Enable verbose output from the parser",
        .body_only = "Output only the body of the HTML document (Useful for templating)",
    };
    pub const switches = .{
        .stdin = 'i',
        .output = 'o',
        .verbose = 'v',
        .timeit = 't',
        .body_only = 'b',
    };
};

/// Command-line flags and configuration for the Console renderer
pub const ConsoleRenderCmdOpts = struct {
    stdin: bool = false,
    width: ?usize = null,
    output: ?[]const u8 = null,
    verbose: bool = false,
    timeit: bool = false,
    nofetch: bool = false,
    pager: bool = false,
    positional: struct {
        file: ?[]const u8,
        pub const descriptions = .{
            .file = "Markdown file to render",
        };
    },
    pub const descriptions = .{
        .stdin = "Read document from stdin (instead of from a file)",
        .width = "Console width to render within (default: 90 chars)",
        .output = "Output to a file, instead of to stdout",
        .timeit = "Time the parsing & rendering and display the results",
        .verbose = "Enable verbose output from the parser",
        .nofetch = "Don't fetch images from the internet (just display the image link)",
        .pager = "Page the output in the terminal (e.g. like 'less')",
    };
    pub const switches = .{
        .stdin = 'i',
        .width = 'w',
        .output = 'o',
        .verbose = 'v',
        .timeit = 't',
        .nofetch = 'n',
        .pager = 'p',
    };
};

/// Command-line flags common to all render-type commands
pub const FormatRenderCmdOpts = struct {
    stdin: bool = false,
    width: ?usize = null,
    output: ?[]const u8 = null,
    inplace: bool = false,
    verbose: bool = false,
    timeit: bool = false,
    positional: struct {
        file: ?[]const u8,
        pub const descriptions = .{
            .file = "Markdown file to render",
        };
    },
    pub const descriptions = .{
        .stdin = "Read document from stdin (instead of from a file)",
        .width = "Console width to render within (default: 90 chars)",
        .output = "Output to a file, instead of to stdout",
        .inplace = "Overwrite the input file, instead of writing to stdout (Formatter only)",
        .timeit = "Time the parsing & rendering and display the results",
        .verbose = "Enable verbose output from the parser",
    };
    pub const switches = .{
        .stdin = 'i',
        .width = 'w',
        .output = 'o',
        .inplace = 'I',
        .verbose = 'v',
        .timeit = 't',
    };
};

/// Command-line flags common to all render-type commands
pub const RenderCmdOpts = struct {
    stdin: bool = false,
    width: ?usize = null,
    output: ?[]const u8 = null,
    inplace: bool = false,
    verbose: bool = false,
    timeit: bool = false,
    positional: struct {
        file: ?[]const u8,
        pub const descriptions = .{
            .file = "Markdown file to render",
        };
    },
    pub const descriptions = .{
        .stdin = "Read document from stdin (instead of from a file)",
        .width = "Console width to render within (default: 90 chars)",
        .output = "Output to a file, instead of to stdout",
        .inplace = "Overwrite the input file, instead of writing to stdout (Formatter only)",
        .timeit = "Time the parsing & rendering and display the results",
        .verbose = "Enable verbose output from the parser",
    };
    pub const switches = .{
        .stdin = 'i',
        .width = 'w',
        .output = 'o',
        .inplace = 'I',
        .verbose = 'v',
        .timeit = 't',
    };
};

/// Command-line options for the 'serve' command
pub const ServeCmdOpts = struct {
    root_file: ?[]const u8 = null,
    root_directory: ?[]const u8 = null,
    port: u16 = 8000,

    command: ?union(enum(u8)) {
        css: Css,

        pub const descriptions = .{
            .css = "CSS style entries",
        };
    },

    pub const descriptions = .{
        .root_file =
        \\The root file of the documentation.
        \\If no root file is given, a table of contents of all Markdown files
        \\found in the root directory will be displayed instead.
        ,
        .root_directory =
        \\The root directory of the documentation.
        \\All paths will either be relative to this directory, or relative to the
        \\directory of the current file.
        ,
        .port = "Localhost port to serve on",
    };

    pub const switches = .{
        .root_file = 'f',
        .root_directory = 'd',
        .port = 'p',
    };
};

/// Command-line options for the 'present' command
pub const PresentCmdOpts = struct {
    slides: ?[]const u8 = null,
    directory: ?[]const u8 = null,
    recurse: bool = false,
    verbose: bool = false,

    pub const descriptions = .{
        .directory =
        \\Directory for the slide deck (Present all .md files in the directory).
        \\Slides will be presented in alphabetical order.
        ,
        .slides =
        \\Path to a text file containing a list of slides for the presentation.
        \\(Specify the exact files and their ordering, rather than iterating
        \\all files in the directory in alphabetical order).
        ,
        .recurse = "Recursively iterate the directory to find .md files.",
        .verbose = "Enable verbose output from the Markdown parser.",
    };

    pub const switches = .{
        .directory = 'd',
        .slides = 's',
        .recurse = 'r',
        .verbose = 'v',
    };
};

/// Command-line flags and configuration for installing TreeSitter parsers
pub const InstallParsersCmdOpts = struct {
    provider: ?Provider = null,
    host: ?[]const u8 = null,

    positional: struct {
        parser_list: []const u8,
        pub const descriptions = .{
            .parser_list =
            \\Comma-separated list of parsers to install. Each entry is either
            \\<lang>, <user>:<lang>, <user>:<git-ref>:<lang>, or a repo URL of
            \\the form <url>[@<git-ref>][#<lang>].
            ,
        };
    },

    pub const descriptions = .{
        .provider =
        \\Git host serving the repos. Sets the default host and the source
        \\archive URL layout. For a full repo URL, the host implies the
        \\provider, and this flag overrides that guess.
        ,
        .host =
        \\Host name to use in place of the provider's default, for a
        \\self-hosted git server (e.g. git.example.com).
        ,
    };

    pub const switches = .{
        .provider = 'p',
        .host = 'H',
    };
};

/// Resolve one comma-separated entry of the 'install-parsers' list into a parser
/// source. An entry is either a full repo URL or "[<user>:[<git-ref>:]]<language>".
/// The caller owns `source.repo_url`.
pub fn parseParserSpec(
    alloc: Allocator,
    entry: []const u8,
    opts: InstallParsersCmdOpts,
) !ParserSource {
    if (isRepoUrl(entry)) return parseRepoUrl(alloc, entry, opts);

    var iter = std.mem.splitScalar(u8, entry, ':');
    const first = iter.next().?;
    const second = iter.next();
    const third = iter.next();
    if (iter.next() != null) return error.TooManyFields;

    var user: []const u8 = "tree-sitter";
    var language: []const u8 = first;
    var git_ref: ?[]const u8 = null;

    if (second) |user_or_lang| {
        // "<user>:<language>" or "<user>:<git-ref>:<language>"
        user = first;
        language = user_or_lang;
        if (third) |lang| {
            // An empty git ref means "use the default branch", e.g. "maxxnino::zig"
            git_ref = if (user_or_lang.len > 0) user_or_lang else null;
            language = lang;
        }
    }

    if (language.len == 0 or user.len == 0) return error.EmptyField;

    const provider = opts.provider orelse .github;
    const host = opts.host orelse provider.defaultHost() orelse return error.HostRequired;

    return .{
        .language = language,
        .repo_url = try std.fmt.allocPrint(alloc, "https://{s}/{s}/tree-sitter-{s}", .{ host, user, language }),
        .git_ref = git_ref,
        .provider = provider,
    };
}

/// Whether a list entry is a repo URL rather than a "<user>:<language>" spec
fn isRepoUrl(entry: []const u8) bool {
    for ([_][]const u8{ "https://", "http://", "ssh://", "git://", "git@" }) |prefix| {
        if (std.mem.startsWith(u8, entry, prefix)) return true;
    }
    return false;
}

/// Parse a repo URL entry of the form "<url>[@<git-ref>][#<language>]"
fn parseRepoUrl(
    alloc: Allocator,
    entry: []const u8,
    opts: InstallParsersCmdOpts,
) !ParserSource {
    var url = entry;
    var language: ?[]const u8 = null;
    var git_ref: ?[]const u8 = null;

    // "#<language>" overrides the language inferred from the repo name
    if (std.mem.lastIndexOfScalar(u8, url, '#')) |i| {
        language = url[i + 1 ..];
        url = url[0..i];
    }

    // "@<git-ref>", but only when the '@' follows the last path separator, so that
    // an scp-style URL like "git@host:user/repo" isn't mistaken for a ref
    const path_start = if (std.mem.lastIndexOfScalar(u8, url, '/')) |i| i + 1 else 0;
    if (std.mem.lastIndexOfScalar(u8, url[path_start..], '@')) |i| {
        git_ref = url[path_start + i + 1 ..];
        url = url[0 .. path_start + i];
    }

    // A trailing "/" or ".git" is fine to clone, but not to build an archive URL from
    url = std.mem.trimEnd(u8, url, "/");
    if (std.mem.endsWith(u8, url, ".git")) url = url[0 .. url.len - ".git".len];
    url = std.mem.trimEnd(u8, url, "/");

    if (url.len == 0) return error.EmptyField;
    const lang = language orelse inferLanguage(url) orelse return error.LanguageNotInferable;
    if (lang.len == 0) return error.EmptyField;

    return .{
        .language = lang,
        .repo_url = try alloc.dupe(u8, url),
        .git_ref = if (git_ref) |ref| (if (ref.len > 0) ref else null) else null,
        // An explicit --provider wins; otherwise the host tells us what to try
        .provider = opts.provider orelse ts_queries.providerForUrl(url),
    };
}

/// Infer the language from a repo named like "tree-sitter-<language>"
fn inferLanguage(url: []const u8) ?[]const u8 {
    const repo: []const u8 = if (std.mem.lastIndexOfAny(u8, url, "/:")) |i| url[i + 1 ..] else url;
    for ([_][]const u8{ "tree-sitter-", "tree_sitter_", "ts-" }) |prefix| {
        if (std.mem.startsWith(u8, repo, prefix) and repo.len > prefix.len) {
            return repo[prefix.len..];
        }
    }
    return null;
}

/// Explain what was wrong with a parser list entry
pub fn parserSpecError(err: anyerror) []const u8 {
    return switch (err) {
        error.TooManyFields, error.EmptyField => "expected <lang>, <user>:<lang>, <user>:<git-ref>:<lang>, or a repo URL",
        error.LanguageNotInferable => "cannot tell the language from the repo name; append '#<lang>' to the URL",
        error.HostRequired => "this provider has no default host; pass --host",
        else => @errorName(err),
    };
}

test parseParserSpec {
    const alloc = std.testing.allocator;

    // Bare language: the tree-sitter org on Github
    {
        const source = try parseParserSpec(alloc, "zig", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("zig", source.language);
        try std.testing.expectEqualStrings("https://github.com/tree-sitter/tree-sitter-zig", source.repo_url);
        try std.testing.expect(source.git_ref == null);
        try std.testing.expectEqual(Provider.github, source.provider);
    }

    // <user>:<lang> and <user>:<git-ref>:<lang>
    {
        const source = try parseParserSpec(alloc, "maxxnino:zig", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("https://github.com/maxxnino/tree-sitter-zig", source.repo_url);
        try std.testing.expect(source.git_ref == null);
    }
    {
        const source = try parseParserSpec(alloc, "maxxnino:dev:zig", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("zig", source.language);
        try std.testing.expectEqualStrings("dev", source.git_ref.?);
    }

    // The provider sets the host and, for an unhosted provider, requires one
    {
        const source = try parseParserSpec(alloc, "user:nim", .{
            .provider = .codeberg,
            .positional = .{ .parser_list = "" },
        });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("https://codeberg.org/user/tree-sitter-nim", source.repo_url);
        try std.testing.expectEqual(Provider.codeberg, source.provider);
    }
    {
        const source = try parseParserSpec(alloc, "team:foo", .{
            .provider = .forgejo,
            .host = "git.example.com",
            .positional = .{ .parser_list = "" },
        });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("https://git.example.com/team/tree-sitter-foo", source.repo_url);
    }
    try std.testing.expectError(error.HostRequired, parseParserSpec(alloc, "team:foo", .{
        .provider = .gitea,
        .positional = .{ .parser_list = "" },
    }));

    // Full URLs: the language comes from the repo name, the provider from the host
    {
        const source = try parseParserSpec(alloc, "https://gitlab.com/magus/tree-sitter-cabal", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("cabal", source.language);
        try std.testing.expectEqualStrings("https://gitlab.com/magus/tree-sitter-cabal", source.repo_url);
        try std.testing.expectEqual(Provider.gitlab, source.provider);
    }
    {
        // Unknown host: probe every archive layout
        const source = try parseParserSpec(alloc, "https://git.example.com/x/ts-foo.git/", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("foo", source.language);
        try std.testing.expectEqualStrings("https://git.example.com/x/ts-foo", source.repo_url);
        try std.testing.expectEqual(Provider.auto, source.provider);
    }

    // "@<git-ref>" and "#<lang>" suffixes
    {
        const source = try parseParserSpec(alloc, "https://codeberg.org/u/tree-sitter-x@v1.2.0#xlang", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("xlang", source.language);
        try std.testing.expectEqualStrings("v1.2.0", source.git_ref.?);
        try std.testing.expectEqualStrings("https://codeberg.org/u/tree-sitter-x", source.repo_url);
    }

    // The '@' of an scp-style URL is not a git ref
    {
        const source = try parseParserSpec(alloc, "git@git.example.com:team/tree-sitter-foo", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("foo", source.language);
        try std.testing.expectEqualStrings("git@git.example.com:team/tree-sitter-foo", source.repo_url);
        try std.testing.expect(source.git_ref == null);
    }
    {
        const source = try parseParserSpec(alloc, "git@git.example.com:team/tree-sitter-foo@main", .{ .positional = .{ .parser_list = "" } });
        defer alloc.free(source.repo_url);
        try std.testing.expectEqualStrings("main", source.git_ref.?);
        try std.testing.expectEqualStrings("git@git.example.com:team/tree-sitter-foo", source.repo_url);
    }

    // A repo that isn't named for its language needs an explicit one
    try std.testing.expectError(error.LanguageNotInferable, parseParserSpec(
        alloc,
        "https://git.example.com/team/my-grammar",
        .{ .positional = .{ .parser_list = "" } },
    ));
    try std.testing.expectError(error.TooManyFields, parseParserSpec(
        alloc,
        "a:b:c:d",
        .{ .positional = .{ .parser_list = "" } },
    ));
}
