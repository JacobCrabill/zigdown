//! TreeSitter highlight queries, parsers, and related functionality.
//!
//! Queries and parsers may be baked into the Zigdown executable, or they may
//! be stored on disk under $TS_CONFIG_DIR.
//!
//! Queries and language parser libraries may also be fetched from the internet.
const std = @import("std");

const debug = @import("debug.zig");
const cons = @import("console.zig");
const utils = @import("utils.zig");
const treez = @import("treez");
const config = @import("config");
const wasm = @import("wasm.zig");

const ArrayList = std.array_list.Managed;
const Allocator = std.mem.Allocator;
const Self = @This();

const TsParserPair = struct {
    name: []const u8,
    language: *const treez.Language,
};

const builtin_queries = @import("assets").queries.builtin_queries;
pub var builtin_languages: std.StringHashMap(TsParserPair) = undefined;

const log = debug.scopedLogger("tree_sitter");

var initialized: bool = false;
var g_io: std.Io = undefined;
var allocator: Allocator = undefined;
var queries: std.StringHashMap([]const u8) = undefined;
var aliases: std.StringHashMap([]const u8) = undefined;
var compiled_queries: std.StringHashMap(*treez.Query) = undefined;

/// Initialize our queries and parsers maps.
/// This only has to be called once for the entire process.
pub fn init(io: std.Io, alloc: Allocator) void {
    if (initialized) {
        return;
    }

    g_io = io;
    allocator = alloc;
    queries = std.StringHashMap([]const u8).init(alloc);
    aliases = std.StringHashMap([]const u8).init(alloc);
    compiled_queries = std.StringHashMap(*treez.Query).init(alloc);
    initialized = true;

    putAlias("c++", "cpp");
    putAlias("cpp", "cpp");
    putAlias("sh", "bash");

    builtin_languages = std.StringHashMap(TsParserPair).init(alloc);

    inline for (config.builtin_ts_parsers) |key| {
        const query = builtin_queries.get(key).?;
        const k = alloc.dupe(u8, key) catch unreachable;
        const v = alloc.dupe(u8, query) catch unreachable;
        queries.put(k, v) catch @panic("Query insertion error!");

        const language = treez.Language.get(key) catch @panic("Language lookup error!");
        builtin_languages.put(key, .{ .name = key, .language = language }) catch unreachable;
    }
}

/// Free all memory from the queries and parsers maps.
/// This should only be called once for the entire process.
pub fn deinit() void {
    if (!initialized) return;

    // Free all strings in the hash map
    var iter = queries.iterator();
    while (iter.next()) |*kv| {
        allocator.free(kv.key_ptr.*);
        allocator.free(kv.value_ptr.*);
    }

    // Free the hashmap itself
    queries.deinit();

    // Free all strings in the hash map
    iter = aliases.iterator();
    while (iter.next()) |*kv| {
        allocator.free(kv.key_ptr.*);
        allocator.free(kv.value_ptr.*);
    }

    // Destroy all compiled queries
    var cq_iter = compiled_queries.iterator();
    while (cq_iter.next()) |kv| {
        kv.value_ptr.*.destroy();
    }
    compiled_queries.deinit();

    // Free the hashmaps themselves
    aliases.deinit();
    builtin_languages.deinit();

    initialized = false;
}

/// Free a string that was allocated using our allocator
pub fn free(string: []const u8) void {
    allocator.free(string);
}

/// Get (or lazily compile and cache) the compiled query for a language.
/// Handles both builtin and on-disk queries. The returned pointer is owned
/// by the cache — do not call destroy() on it.
pub fn getCompiledQuery(language: *const treez.Language, lang_name: []const u8) ?*treez.Query {
    const lang_alias = alias(lang_name) orelse lang_name;
    if (compiled_queries.get(lang_alias)) |q| return q;

    // Get the query string; for disk-based queries, get() also caches it in `queries`
    const query_str: []const u8 = blk: {
        if (queries.get(lang_alias)) |s| break :blk s;
        // Not yet loaded — use the public get() path which handles disk loading
        // We need a temporary copy just to trigger caching; then re-fetch from map
        const tmp = get(allocator, lang_alias) orelse return null;
        allocator.free(tmp);
        break :blk queries.get(lang_alias) orelse return null;
    };

    const q = treez.Query.create(language, query_str) catch return null;
    const k = allocator.dupe(u8, lang_alias) catch {
        q.destroy();
        return null;
    };
    compiled_queries.put(k, q) catch {
        q.destroy();
        allocator.free(k);
        return null;
    };
    return q;
}

/// Emplace a new language alias, copying the key and value strings
pub fn putAlias(key: []const u8, value: []const u8) void {
    const k = allocator.dupe(u8, key) catch @panic("OOM");
    const v = allocator.dupe(u8, value) catch @panic("OOM");
    aliases.put(k, v) catch @panic("OOM");
}

/// Emplace a new language alias, copying the key and value strings
pub fn putQuery(key: []const u8, value: []const u8) void {
    const k = allocator.dupe(u8, key) catch @panic("OOM");
    const v = allocator.dupe(u8, value) catch @panic("OOM");
    queries.put(k, v) catch @panic("OOM");
}

/// Return the alias for the given language
pub fn alias(in_lang: []const u8) ?[]const u8 {
    return aliases.get(in_lang);
}

/// Return the absolute path to our TreeSitter config directory
/// Caller owns the returned string
pub fn getTsConfigDir() ![]const u8 {
    // Figure out where to save the query files
    var ts_config_dir: []const u8 = undefined;
    if (std.c.getenv("TS_CONFIG_DIR")) |env_ptr| {
        ts_config_dir = try allocator.dupe(u8, std.mem.span(env_ptr));
    } else {
        if (std.c.getenv("HOME")) |home_ptr| {
            const home = std.mem.span(home_ptr);
            ts_config_dir = try std.fmt.allocPrint(allocator, "{s}/.config/tree-sitter/", .{home});
        } else {
            log.debug("ERROR: Could not get home directory. Defaulting to current directory", .{});
            ts_config_dir = try allocator.dupe(u8, "./tree-sitter/");
        }
    }
    defer allocator.free(ts_config_dir);

    std.Io.Dir.cwd().access(g_io, ts_config_dir, .{ .read = true, .write = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try std.Io.Dir.cwd().createDirPath(g_io, ts_config_dir);
        },
        else => return err,
    };

    // Ensure the path is an absolute path
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try std.Io.Dir.cwd().realPathFile(g_io, ts_config_dir, &path_buf);
    return try allocator.dupe(u8, path_buf[0..path_len]);
}

/// Figure out where to save the TreeSitter query files
/// Returns a heap-allocated string containing the absolute path to the TreeSitter query directory
/// Caller owns the returned string
pub fn getTsQueryDir() ![]const u8 {
    const ts_config_dir = try getTsConfigDir();
    defer allocator.free(ts_config_dir);

    // Ensure the path is an absolute path
    return try std.fs.path.join(allocator, &.{ ts_config_dir, "queries" });
}

/// Try to read the tree-sitter highlights query for the given language
/// The expected location of the file is:
///
///     ${TS_CONFIG_DIR}/queries/highlights-{language}.scm
///
/// If the environment variable TS_CONFIG_DIR is not defined,
/// the "standard" path of ${HOME}/.config/tree-sitter/ will be used instead.
///
/// If ${HOME} is not defined, it will fall back to the current working directory.
///
/// Caller owns the returned string, allocated using query_alloc.
pub fn get(query_alloc: Allocator, language: []const u8) ?[]const u8 {
    const lang_alias = alias(language) orelse language;

    // Check for any queries built in at compile time
    if (builtin_queries.get(lang_alias)) |query| {
        return query_alloc.dupe(u8, query) catch return null;
    }

    // Check for any cached queries from previous calls
    if (queries.get(lang_alias)) |query| {
        return query_alloc.dupe(u8, query) catch return null;
    }

    if (wasm.is_wasm) return null;

    // Last, check for a highlights file a $TS_CONFIG_DIR/queries
    const query_dir: []const u8 = getTsQueryDir() catch return null;
    defer Self.free(query_dir);

    const qd: std.Io.Dir = std.Io.Dir.openDirAbsolute(g_io, query_dir, .{}) catch {
        log.debug("Unable to open absolute directory: {s}", .{query_dir});
        return null;
    };
    defer qd.close(g_io);

    var buffer: [1024]u8 = undefined;
    const hfile = std.fmt.bufPrint(buffer[0..], "highlights-{s}.scm", .{lang_alias}) catch return null;

    const file: std.Io.File = qd.openFile(g_io, hfile, .{}) catch return null;
    defer file.close(g_io);

    var read_buf: [4096]u8 = undefined;
    var fr = file.reader(g_io, &read_buf);
    const query = fr.interface.allocRemaining(query_alloc, .limited(10_000_000)) catch return null;
    putQuery(lang_alias, query);

    return query;
}

/// Return the absolute path to the directory where parser libraries get installed
/// Caller owns the returned string
pub fn getTsLibDir() ![]const u8 {
    const ts_config_dir = try getTsConfigDir();
    defer allocator.free(ts_config_dir);

    return try std.fs.path.join(allocator, &.{ ts_config_dir, "lib" });
}

/// Git refs to try, in order, when the user doesn't specify one.
/// Repos are split fairly evenly between 'master' and 'main' these days.
const default_git_refs = [_][]const u8{ "master", "main" };

/// Directories, relative to the repo root, in which to look for the generated
/// parser. "{lang}" is replaced with the language name (for multi-grammar repos).
const parser_dir_patterns = [_][]const u8{ "src", "{lang}/src", "parser/src", "parser", "." };

/// Locations, relative to the repo root, of the highlights query.
/// "{lang}" is replaced with the language name.
const query_path_patterns = [_][]const u8{
    "queries/highlights.scm",
    "queries/{lang}/highlights.scm",
    "{lang}/queries/highlights.scm",
    "queries/nvim/highlights.scm",
    "queries/helix/highlights.scm",
    "queries/{lang}.scm",
    "highlights.scm",
};

/// Directories never worth descending into when searching a repo
const pruned_dirs = [_][]const u8{ ".git", ".github", "node_modules", "target", "bindings", "corpus", "examples", "test" };

/// Compilers to try, in order, when $CC / $CXX aren't set
const cc_candidates = [_][]const []const u8{ &.{"cc"}, &.{"gcc"}, &.{"clang"}, &.{ "zig", "cc" } };
const cxx_candidates = [_][]const []const u8{ &.{"c++"}, &.{"g++"}, &.{"clang++"}, &.{ "zig", "c++" } };

/// A git hosting provider.
///
/// All this really selects is the layout of the source archive URL, of which
/// there are only two in the wild, plus the provider's default host.
pub const Provider = enum {
    /// Try every known archive layout in turn; for self-hosted servers
    auto,
    github,
    gitlab,
    gitea,
    forgejo,
    codeberg,
    sourcehut,

    /// The provider's public host, if it has one. Gitea and Forgejo are only
    /// ever self-hosted, so they have no default.
    pub fn defaultHost(provider: Provider) ?[]const u8 {
        return switch (provider) {
            .github => "github.com",
            .gitlab => "gitlab.com",
            .codeberg => "codeberg.org",
            .sourcehut => "git.sr.ht",
            .auto, .gitea, .forgejo => null,
        };
    }

    /// The archive URL layouts to try, in order
    fn archiveLayouts(provider: Provider) []const ArchiveLayout {
        return switch (provider) {
            .github, .gitea, .forgejo, .codeberg, .sourcehut => &.{.plain},
            .gitlab => &.{.gitlab},
            .auto => &.{ .plain, .gitlab },
        };
    }
};

/// The two source archive URL layouts in use by the common git hosts
const ArchiveLayout = enum {
    /// Github, Gitea, Forgejo, Codeberg, and sourcehut
    plain,
    /// Gitlab
    gitlab,

    fn url(layout: ArchiveLayout, repo_url: []const u8, git_ref: []const u8) ![]const u8 {
        // Both layouts serve branches, tags, and commit SHAs alike
        return switch (layout) {
            .plain => std.fmt.allocPrint(allocator, "{s}/archive/{s}.tar.gz", .{ repo_url, git_ref }),
            .gitlab => std.fmt.allocPrint(allocator, "{s}/-/archive/{s}.tar.gz", .{ repo_url, git_ref }),
        };
    }
};

/// Where to get a TreeSitter parser from
pub const ParserSource = struct {
    /// The language name; determines the installed library and query file names
    language: []const u8,
    /// Base URL of the repo, e.g. "https://codeberg.org/user/tree-sitter-nim"
    repo_url: []const u8,
    /// Branch, tag, or commit to fetch; null tries `default_git_refs` in order
    git_ref: ?[]const u8 = null,
    /// Which archive URL layout(s) to try
    provider: Provider = .auto,
};

/// Guess the provider hosting a repo from its URL, for the sake of skipping
/// archive layouts that can't work. Unknown (i.e. self-hosted) hosts get `.auto`.
pub fn providerForUrl(repo_url: []const u8) Provider {
    const known_hosts = [_]struct { []const u8, Provider }{
        .{ "github.com", .github },
        .{ "gitlab.com", .gitlab },
        .{ "codeberg.org", .codeberg },
        .{ "git.sr.ht", .sourcehut },
    };

    const host = hostOfUrl(repo_url) orelse return .auto;
    for (known_hosts) |known| {
        if (std.mem.eql(u8, host, known[0])) return known[1];
    }
    return .auto;
}

/// Extract the host from a URL, whether it uses a scheme ("https://host/path")
/// or the scp-style syntax that git accepts ("git@host:path")
fn hostOfUrl(repo_url: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, repo_url, "://")) |i| {
        const rest = repo_url[i + "://".len ..];
        const end = std.mem.indexOfAny(u8, rest, "/:") orelse rest.len;
        return if (end > 0) rest[0..end] else null;
    }

    if (std.mem.indexOfScalar(u8, repo_url, '@')) |at| {
        const rest = repo_url[at + 1 ..];
        const end = std.mem.indexOfAny(u8, rest, "/:") orelse rest.len;
        return if (end > 0) rest[0..end] else null;
    }

    return null;
}

/// How the parser library was built
pub const BuildMethod = enum { make, compiler };

/// The outcome of a single parser installation
pub const InstallReport = struct {
    /// The git ref that was successfully fetched
    git_ref: []const u8,
    /// How the parser library was built
    built_by: BuildMethod,
    /// Absolute path of the installed parser library
    library: []const u8,
    /// Whether a highlights query was found in the repo and installed
    query_installed: bool,
    /// The name the grammar itself uses, if it differs from the language name
    /// requested; the parser is installed under both names in that case
    grammar_name: ?[]const u8 = null,

    pub fn deinit(self: InstallReport) void {
        allocator.free(self.library);
        if (self.grammar_name) |name| allocator.free(name);
    }
};

/// Fetch a TreeSitter parser repo, build it, and install the parser library and
/// highlights query into $TS_CONFIG_DIR.
///
/// Neither hosts nor repo layouts are consistent, so each step falls back rather
/// than assuming the most common case:
///
///   - the source archive is tried at each of the layouts in `source.provider`,
///     falling back to 'git clone' (the only option for a non-HTTP URL)
///   - `source.git_ref` may be null, in which case `default_git_refs` are tried in turn
///   - the sources are looked for at `parser_dir_patterns`, then anywhere in the repo
///   - the library is built using 'make install' if that works, else by invoking a C compiler
///   - the query is looked for at `query_path_patterns`, then anywhere in the repo
///
/// Caller owns the returned report (see `InstallReport.deinit`).
pub fn fetchParserRepo(source: ParserSource) !InstallReport {
    // Handle any language aliases
    const lang_alias = aliases.get(source.language) orelse source.language;

    log.info("Installing the {s} parser from {s}", .{ lang_alias, source.repo_url });

    // Open our config directory
    const config_dir: []const u8 = try getTsConfigDir();
    defer Self.free(config_dir);

    var configd: std.Io.Dir = try std.Io.Dir.openDirAbsolute(g_io, config_dir, .{});
    defer configd.close(g_io);

    // Setup our parser directory. It's named for the language rather than the
    // repo so that re-installing a language always replaces it.
    const parser_repo = try std.fmt.allocPrint(allocator, "tree-sitter-{s}", .{lang_alias});
    defer Self.free(parser_repo);

    const parser_dir = try std.fs.path.join(allocator, &.{ config_dir, "parsers", parser_repo });
    const parser_subdir = try std.fs.path.join(allocator, &.{ "parsers", parser_repo });
    defer Self.free(parser_dir);
    defer Self.free(parser_subdir);

    // Download and unpack the repo
    const used_ref: []const u8 = try downloadRepo(configd, parser_subdir, parser_dir, source);

    var repo_dir: std.Io.Dir = try configd.openDir(g_io, parser_subdir, .{ .iterate = true });
    defer repo_dir.close(g_io);

    // Build the parser library and install it to $TS_CONFIG_DIR/lib
    const build = try buildParser(repo_dir, configd, parser_dir, config_dir, lang_alias);
    errdefer Self.free(build.library);

    // Copy the highlights query to $TS_CONFIG_DIR/queries
    const query_installed: bool = installQuery(repo_dir, configd, lang_alias);

    // Install the parser under the grammar's own name too, if it differs
    const grammar_name: ?[]const u8 = try installGrammarAlias(configd, repo_dir, build.library, lang_alias);

    return .{
        .git_ref = used_ref,
        .built_by = build.method,
        .library = build.library,
        .query_installed = query_installed,
        .grammar_name = grammar_name,
    };
}

/// Download the repo's source archive and unpack it into $TS_CONFIG_DIR/<repo_subdir>,
/// falling back to 'git clone' if no archive can be fetched.
///
/// Every combination of the provider's archive layouts and the candidate git refs
/// (the requested one first, then the usual default branch names) is tried in turn.
/// Returns the ref that was successfully fetched.
fn downloadRepo(
    configd: std.Io.Dir,
    repo_subdir: []const u8,
    repo_dir: []const u8,
    source: ParserSource,
) ![]const u8 {
    // Assemble the list of refs to try: the requested one first, then the defaults
    var ref_buf: [default_git_refs.len + 1][]const u8 = undefined;
    var n_refs: usize = 0;
    if (source.git_ref) |ref| {
        ref_buf[n_refs] = ref;
        n_refs += 1;
    }
    for (default_git_refs) |ref| {
        if (source.git_ref != null and std.mem.eql(u8, ref, source.git_ref.?)) continue;
        ref_buf[n_refs] = ref;
        n_refs += 1;
    }
    const refs: [][]const u8 = ref_buf[0..n_refs];

    // Only HTTP(S) URLs can be turned into an archive URL; anything else
    // (ssh://, git@host:path) is git's business
    if (isHttpUrl(source.repo_url)) {
        // The layout is a property of the host, so it's the outer loop: once one
        // layout answers, the others are a waste of a request
        for (source.provider.archiveLayouts()) |layout| {
            for (refs) |ref| {
                const url_s = try layout.url(source.repo_url, ref);
                defer Self.free(url_s);

                var response_storage = std.Io.Writer.Allocating.init(allocator);
                defer response_storage.deinit();

                // Failures are expected while probing; they're reported below
                utils.fetchFile(g_io, allocator, url_s, &response_storage.writer, .{ .log_errors = false }) catch |err| {
                    log.debug("No archive at {s} ({s})", .{ url_s, @errorName(err) });
                    continue;
                };

                log.info("Fetched {s}", .{url_s});

                // The response is the *.tar.gz file stream
                try extractTarball(configd, repo_subdir, response_storage.written());
                return ref;
            }
        }

        log.warn("No source archive found for {s}; trying 'git clone'", .{source.repo_url});
    }

    return cloneRepo(configd, repo_subdir, repo_dir, source) catch |err| {
        log.err("Could not fetch {s} ({s})", .{ source.repo_url, @errorName(err) });
        return error.ParserRepoNotFound;
    };
}

fn isHttpUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://");
}

/// Clone the repo into $TS_CONFIG_DIR/<repo_subdir>.
///
/// This is the fallback for self-hosted servers that don't serve source archives,
/// for private repos (git has the user's credentials, we don't), and for URLs that
/// aren't HTTP at all. Returns the ref that was checked out.
fn cloneRepo(
    configd: std.Io.Dir,
    repo_subdir: []const u8,
    repo_dir: []const u8,
    source: ParserSource,
) ![]const u8 {
    // A shallow clone of just the requested ref is all we need to build
    if (source.git_ref) |ref| {
        try configd.deleteTree(g_io, repo_subdir);
        if (runGit(&.{ "git", "clone", "--depth", "1", "--branch", ref, source.repo_url, repo_dir }, null)) {
            log.info("Cloned {s} at '{s}'", .{ source.repo_url, ref });
            return ref;
        }

        // '--branch' only accepts a branch or tag name, so a commit SHA needs
        // the full history and a separate checkout
        log.warn("Could not clone ref '{s}' directly; retrying as a commit", .{ref});
        try configd.deleteTree(g_io, repo_subdir);
        if (runGit(&.{ "git", "clone", source.repo_url, repo_dir }, null) and
            runGit(&.{ "git", "checkout", ref }, repo_dir))
        {
            log.info("Cloned {s} and checked out '{s}'", .{ source.repo_url, ref });
            return ref;
        }

        return error.GitCloneFailed;
    }

    // Without a ref, let git pick the repo's default branch: no guessing needed
    try configd.deleteTree(g_io, repo_subdir);
    if (runGit(&.{ "git", "clone", "--depth", "1", source.repo_url, repo_dir }, null)) {
        log.info("Cloned {s} at its default branch", .{source.repo_url});
        return "HEAD";
    }

    return error.GitCloneFailed;
}

/// Run a git command, reporting any failure. Returns true if it exited cleanly.
fn runGit(argv: []const []const u8, cwd: ?[]const u8) bool {
    const res = std.process.run(allocator, g_io, .{
        .argv = argv,
        .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
    }) catch |err| {
        log.warn("Could not run '{s} {s}' ({s})", .{ argv[0], argv[1], @errorName(err) });
        return false;
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        log.warn("'{s} {s}' failed:", .{ argv[0], argv[1] });
        debug.print("{s}\n", .{lastLines(res.stderr, 10)});
        return false;
    }
    return true;
}

/// Unpack a gzipped tarball into a fresh copy of $TS_CONFIG_DIR/<repo_subdir>
fn extractTarball(configd: std.Io.Dir, repo_subdir: []const u8, body: []const u8) !void {
    // Ensure we start with an empty directory for the parser we downloaded
    try configd.deleteTree(g_io, repo_subdir);
    try configd.createDirPath(g_io, repo_subdir);

    const out_dir: std.Io.Dir = try configd.openDir(g_io, repo_subdir, .{});
    defer out_dir.close(g_io);

    // Decompress the tarball to the parser directory we created
    var stream = std.Io.Reader.fixed(body);
    var flate_buffer: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress: std.compress.flate.Decompress = .init(&stream, .gzip, &flate_buffer);

    try std.tar.pipeToFileSystem(g_io, out_dir, &decompress.reader, .{
        .strip_components = 1,
        .mode_mode = .ignore,
    });
}

/// The C sources making up a TreeSitter parser
const ParserSources = struct {
    /// Repo-relative directory containing the sources
    dir: []const u8,
    /// Repo-relative paths of every source to compile (parser.c, scanner.c, ...)
    files: [][]const u8,
    /// Repo-relative include directory containing tree_sitter/parser.h, if found
    include: ?[]const u8,
    /// Whether any source is C++ (an external scanner written as scanner.cc)
    has_cpp: bool,

    fn deinit(self: ParserSources) void {
        for (self.files) |file| allocator.free(file);
        allocator.free(self.files);
        allocator.free(self.dir);
        if (self.include) |inc| allocator.free(inc);
    }
};

/// Locate the C sources of the parser within the downloaded repo
fn findParserSources(repo_dir: std.Io.Dir, language: []const u8) !ParserSources {
    const src_dir: []const u8 = try findParserDir(repo_dir, language);
    errdefer Self.free(src_dir);

    // Compile every C/C++ file sitting alongside parser.c; this picks up the
    // external scanner (scanner.c, scanner.cc, ...) without having to guess its name
    var files = ArrayList([]const u8).init(allocator);
    errdefer {
        for (files.items) |file| allocator.free(file);
        files.deinit();
    }

    var has_cpp: bool = false;
    var src_d: std.Io.Dir = try repo_dir.openDir(g_io, src_dir, .{ .iterate = true });
    defer src_d.close(g_io);

    var iter = src_d.iterate();
    while (try iter.next(g_io)) |entry| {
        if (entry.kind != .file) continue;
        const is_c = std.mem.eql(u8, std.fs.path.extension(entry.name), ".c");
        const is_cpp = isCppSource(entry.name);
        if (!is_c and !is_cpp) continue;

        // Some repos keep their NodeJS binding next to the parser; it needs
        // node's headers to compile, and is of no use to us regardless
        if (std.mem.indexOf(u8, entry.name, "binding") != null) {
            log.debug("Skipping {s}", .{entry.name});
            continue;
        }

        has_cpp = has_cpp or is_cpp;
        try files.append(try std.fs.path.join(allocator, &.{ src_dir, entry.name }));
    }

    // Sort for a stable compiler command line
    std.mem.sort([]const u8, files.items, {}, lessThanPath);

    const include: ?[]const u8 = try findIncludeDir(repo_dir, src_dir);
    log.info("Found parser sources in {s}/ (include dir: {s})", .{ src_dir, include orelse "<none>" });

    return .{
        .dir = src_dir,
        .files = try files.toOwnedSlice(),
        .include = include,
        .has_cpp = has_cpp,
    };
}

/// Find the repo-relative directory containing the generated parser.c
fn findParserDir(repo_dir: std.Io.Dir, language: []const u8) ![]const u8 {
    // Check the common layouts first
    for (parser_dir_patterns) |pattern| {
        const dir = try expandPattern(pattern, language);
        errdefer Self.free(dir);

        const file = try std.fs.path.join(allocator, &.{ dir, "parser.c" });
        defer Self.free(file);

        if (fileExists(repo_dir, file)) return dir;
        Self.free(dir);
    }

    // Fall back to searching the repo for any parser.c
    if (findFileInTree(repo_dir, "parser.c", 4)) |file| {
        defer Self.free(file);
        log.warn("Non-standard repo layout; using {s}", .{file});
        return try allocator.dupe(u8, std.fs.path.dirname(file) orelse ".");
    }

    log.err("Could not find parser.c anywhere in the repo", .{});
    return error.ParserSourceNotFound;
}

/// Find the repo-relative include directory containing tree_sitter/parser.h.
/// Usually this is the same directory as parser.c, but not always.
fn findIncludeDir(repo_dir: std.Io.Dir, src_dir: []const u8) !?[]const u8 {
    const candidates = [_][]const u8{ src_dir, "src", "include", "." };
    for (candidates) |dir| {
        const header = try std.fs.path.join(allocator, &.{ dir, "tree_sitter", "parser.h" });
        defer Self.free(header);

        if (fileExists(repo_dir, header)) return try allocator.dupe(u8, dir);
    }

    // Search the repo for a vendored tree_sitter/parser.h
    if (findFileInTree(repo_dir, "parser.h", 5)) |file| {
        defer Self.free(file);
        if (std.fs.path.dirname(file)) |dir| {
            if (std.mem.eql(u8, std.fs.path.basename(dir), "tree_sitter")) {
                return try allocator.dupe(u8, std.fs.path.dirname(dir) orelse ".");
            }
        }
    }

    // Not fatal: the headers may be installed system-wide
    log.warn("Could not find tree_sitter/parser.h in the repo; relying on system headers", .{});
    return null;
}

/// Build the parser library and install it to $TS_CONFIG_DIR/lib.
///
/// Prefers the repo's Makefile, which knows about any grammar-specific quirks,
/// and falls back to invoking a C compiler ourselves if that doesn't pan out.
fn buildParser(
    repo_dir: std.Io.Dir,
    configd: std.Io.Dir,
    parser_dir: []const u8,
    config_dir: []const u8,
    language: []const u8,
) !struct { method: BuildMethod, library: []const u8 } {
    try configd.createDirPath(g_io, "lib");

    var lib_dir: std.Io.Dir = try configd.openDir(g_io, "lib", .{ .iterate = true });
    defer lib_dir.close(g_io);

    // The name treez will hand to dlopen() when rendering a code block
    const lib_name = try std.fmt.allocPrint(allocator, "libtree-sitter-{s}.so", .{language});
    defer Self.free(lib_name);

    const lib_path = try std.fs.path.join(allocator, &.{ config_dir, "lib", lib_name });
    errdefer Self.free(lib_path);

    // Start from a clean slate so a stale library can't be mistaken for success
    lib_dir.deleteFile(g_io, lib_name) catch {};

    if (hasMakefile(repo_dir)) {
        if (runMakeInstall(parser_dir, config_dir)) {
            if (haveInstalledLib(lib_dir, lib_name)) {
                log.info("Installed {s} using 'make install'", .{lib_path});
                return .{ .method = .make, .library = lib_path };
            }
            log.warn("'make install' did not produce {s}; compiling the parser directly", .{lib_name});
        }
    } else {
        log.info("No Makefile in the repo; compiling the parser directly", .{});
    }

    var sources = try findParserSources(repo_dir, language);
    defer sources.deinit();

    try compileParser(parser_dir, sources, lib_path);
    log.info("Installed {s}", .{lib_path});

    return .{ .method = .compiler, .library = lib_path };
}

fn hasMakefile(repo_dir: std.Io.Dir) bool {
    for ([_][]const u8{ "Makefile", "makefile", "GNUmakefile" }) |name| {
        if (fileExists(repo_dir, name)) return true;
    }
    return false;
}

/// Run 'make install' in the parser repo, with the install prefix set to
/// $TS_CONFIG_DIR. Returns true if make ran and exited successfully.
fn runMakeInstall(parser_dir: []const u8, config_dir: []const u8) bool {
    const prefix = std.fmt.allocPrint(allocator, "PREFIX={s}", .{config_dir}) catch return false;
    defer Self.free(prefix);

    const argv = [_][]const u8{ "make", "install", prefix };
    const res = std.process.run(allocator, g_io, .{
        .argv = &argv,
        .cwd = .{ .path = parser_dir },
    }) catch |err| {
        log.warn("Could not run 'make install' ({s})", .{@errorName(err)});
        return false;
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        log.warn("'make install' failed:", .{});
        debug.print("{s}\n", .{lastLines(res.stderr, 10)});
        return false;
    }
    return true;
}

/// Check that the expected library name exists in the install dir. Some Makefiles
/// only install a versioned library (or a .dylib on MacOS), in which case a copy
/// is made under the name that dlopen() will be given.
fn haveInstalledLib(lib_dir: std.Io.Dir, lib_name: []const u8) bool {
    if (fileExists(lib_dir, lib_name)) return true;

    // "libtree-sitter-foo.so" -> "libtree-sitter-foo."
    const stem = lib_name[0 .. lib_name.len - "so".len];

    var iter = lib_dir.iterate();
    while (iter.next(g_io) catch null) |entry| {
        if (entry.kind == .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, stem)) continue;
        // A static library is of no use to us; only take a shared one
        if (!isSharedLib(entry.name)) continue;

        lib_dir.copyFile(entry.name, lib_dir, lib_name, g_io, .{}) catch continue;
        log.info("Copied {s} to {s}", .{ entry.name, lib_name });
        return true;
    }
    return false;
}

/// Whether a library file name is that of a shared library, e.g. "*.so", "*.so.15",
/// or "*.dylib" on MacOS
fn isSharedLib(name: []const u8) bool {
    return std.mem.indexOf(u8, name, ".so") != null or std.mem.endsWith(u8, name, ".dylib");
}

/// Compile the parser sources into a shared library at `lib_path`
fn compileParser(parser_dir: []const u8, sources: ParserSources, lib_path: []const u8) !void {
    // A C++ external scanner needs the C++ driver, which compiles the C sources just fine
    const env_var: []const u8 = if (sources.has_cpp) "CXX" else "CC";
    const fallbacks: []const []const []const u8 = if (sources.has_cpp) &cxx_candidates else &cc_candidates;

    // The user's compiler of choice wins, then whatever we can find on the PATH
    var compilers: [@max(cc_candidates.len, cxx_candidates.len) + 1][]const []const u8 = undefined;
    var n_compilers: usize = 0;
    var env_argv: [1][]const u8 = undefined;
    if (if (sources.has_cpp) getEnv("CXX") else getEnv("CC")) |env_cc| {
        env_argv[0] = env_cc;
        compilers[n_compilers] = &env_argv;
        n_compilers += 1;
    }
    for (fallbacks) |compiler| {
        compilers[n_compilers] = compiler;
        n_compilers += 1;
    }

    const include_flag: ?[]const u8 = if (sources.include) |inc|
        try std.fmt.allocPrint(allocator, "-I{s}", .{inc})
    else
        null;
    defer if (include_flag) |flag| Self.free(flag);

    var argv = ArrayList([]const u8).init(allocator);
    defer argv.deinit();

    for (compilers[0..n_compilers]) |compiler| {
        argv.clearRetainingCapacity();
        try argv.appendSlice(compiler);
        try argv.appendSlice(&.{ "-shared", "-fPIC", "-O2" });
        if (include_flag) |flag| try argv.append(flag);
        for (sources.files) |file| {
            // The C++ driver is needed to link a C++ scanner, but the generated
            // parser.c must still be compiled as C: C++ rejects its initializers
            if (sources.has_cpp) {
                try argv.appendSlice(if (isCppSource(file)) &.{ "-x", "c++" } else &.{ "-x", "c" });
            }
            try argv.append(file);
        }
        try argv.appendSlice(&.{ "-o", lib_path });

        const res = std.process.run(allocator, g_io, .{
            .argv = argv.items,
            .cwd = .{ .path = parser_dir },
        }) catch |err| switch (err) {
            // This compiler isn't installed; try the next one
            error.FileNotFound => continue,
            else => return err,
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        if (res.term != .exited or res.term.exited != 0) {
            log.err("{s} failed to compile the parser:", .{compiler[0]});
            debug.print("{s}\n", .{lastLines(res.stderr, 20)});
            return error.ParserCompileFailed;
        }

        log.info("Compiled {d} source file(s) using {s}", .{ sources.files.len, compiler[0] });
        return;
    }

    log.err("No C compiler found (tried ${s}, cc, gcc, clang, and 'zig cc')", .{env_var});
    return error.NoCompilerFound;
}

/// Check that the built library exports the symbol that gets looked up at render
/// time, i.e. tree_sitter_<language>().
///
/// Grammars usually take their name from the repo, but not always: most often the
/// repo's dashes become underscores in the grammar name (tree-sitter-embedded-template
/// exports tree_sitter_embedded_template). When that's the case, install a second
/// copy of the library and query under the name the grammar actually uses, and
/// return that name so that the caller can report it.
///
/// Caller owns the returned string.
fn installGrammarAlias(
    configd: std.Io.Dir,
    repo_dir: std.Io.Dir,
    lib_path: []const u8,
    language: []const u8,
) !?[]const u8 {
    // If we can't read the library back, assume the best and carry on
    const bytes = std.Io.Dir.cwd().readFileAlloc(g_io, lib_path, allocator, .limited(64 * 1024 * 1024)) catch return null;
    defer allocator.free(bytes);

    if (exportsLanguage(bytes, language)) return null;

    // A dash is not valid in a C identifier, so grammars use an underscore
    if (std.mem.indexOfScalar(u8, language, '-') != null) {
        const grammar_name = try allocator.dupe(u8, language);
        errdefer Self.free(grammar_name);
        std.mem.replaceScalar(u8, grammar_name, '-', '_');

        if (exportsLanguage(bytes, grammar_name)) {
            log.warn("The grammar is named '{s}', not '{s}'; installing it under both names", .{ grammar_name, language });
            try installLibAlias(configd, language, grammar_name);
            _ = installQuery(repo_dir, configd, grammar_name);
            return grammar_name;
        }
        Self.free(grammar_name);
    }

    log.warn("{s} does not export tree_sitter_{s}(); zigdown will not be able to load it", .{ lib_path, language });
    if (findExportedLanguage(bytes)) |name| {
        log.warn("The library exports {s}; try installing the parser under that language name", .{name});
    }
    return null;
}

/// Whether the library contents export tree_sitter_<language>()
fn exportsLanguage(lib_bytes: []const u8, language: []const u8) bool {
    var buf: [256]u8 = undefined;
    const symbol = std.fmt.bufPrint(buf[0..], "tree_sitter_{s}", .{language}) catch return false;
    return std.mem.indexOf(u8, lib_bytes, symbol) != null;
}

/// Look for the name of any tree_sitter_*() symbol in the library contents,
/// to hint at the name the grammar actually uses
fn findExportedLanguage(lib_bytes: []const u8) ?[]const u8 {
    const prefix = "tree_sitter_";
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, lib_bytes, idx, prefix)) |pos| {
        var end = pos;
        while (end < lib_bytes.len and (std.ascii.isAlphanumeric(lib_bytes[end]) or lib_bytes[end] == '_')) : (end += 1) {}
        idx = end;
        if (end > pos + prefix.len) return lib_bytes[pos..end];
    }
    return null;
}

/// Copy the installed library to the name of another language
fn installLibAlias(configd: std.Io.Dir, language: []const u8, grammar_name: []const u8) !void {
    var lib_dir: std.Io.Dir = try configd.openDir(g_io, "lib", .{});
    defer lib_dir.close(g_io);

    const lib_name = try std.fmt.allocPrint(allocator, "libtree-sitter-{s}.so", .{language});
    defer Self.free(lib_name);

    const alias_name = try std.fmt.allocPrint(allocator, "libtree-sitter-{s}.so", .{grammar_name});
    defer Self.free(alias_name);

    try lib_dir.copyFile(lib_name, lib_dir, alias_name, g_io, .{});
    log.info("Installed lib/{s}", .{alias_name});
}

/// Find the highlights query in the repo and install it to $TS_CONFIG_DIR/queries.
/// Returns false (after warning) if no query could be found; the parser is still
/// worth keeping, it just won't produce any highlighting on its own.
fn installQuery(repo_dir: std.Io.Dir, configd: std.Io.Dir, language: []const u8) bool {
    const source: []const u8 = findQueryFile(repo_dir, language) orelse {
        log.warn("No highlights query found in the repo for {s}", .{language});
        return false;
    };
    defer Self.free(source);

    configd.createDirPath(g_io, "queries") catch {};

    var fname_buf: [256]u8 = undefined;
    const fname = std.fmt.bufPrint(fname_buf[0..], "queries/highlights-{s}.scm", .{language}) catch return false;

    repo_dir.copyFile(source, configd, fname, g_io, .{}) catch |err| {
        log.err("Could not install {s} ({s})", .{ source, @errorName(err) });
        return false;
    };

    log.info("Installed query {s} from {s}", .{ fname, source });
    return true;
}

/// Find the repo-relative path of the highlights query
/// Caller owns the returned string
fn findQueryFile(repo_dir: std.Io.Dir, language: []const u8) ?[]const u8 {
    for (query_path_patterns) |pattern| {
        const sub_path = expandPattern(pattern, language) catch continue;
        if (fileExists(repo_dir, sub_path)) return sub_path;
        Self.free(sub_path);
    }

    // Fall back to any highlights.scm in the repo, e.g. queries/<editor>/highlights.scm
    return findFileInTree(repo_dir, "highlights.scm", 4);
}

/// Substitute the language name for any "{lang}" placeholder in a path pattern
/// Caller owns the returned string
fn expandPattern(pattern: []const u8, language: []const u8) ![]const u8 {
    const placeholder = "{lang}";
    if (std.mem.indexOf(u8, pattern, placeholder) == null) {
        return allocator.dupe(u8, pattern);
    }

    const buf = try allocator.alloc(u8, std.mem.replacementSize(u8, pattern, placeholder, language));
    _ = std.mem.replace(u8, pattern, placeholder, language, buf);
    return buf;
}

/// Search a directory tree for a file with the given basename, preferring the
/// shallowest (then shortest, then alphabetically first) match.
/// `dir` must have been opened with `.iterate = true`.
/// Caller owns the returned path, which is relative to `dir`.
fn findFileInTree(dir: std.Io.Dir, basename: []const u8, max_depth: usize) ?[]const u8 {
    var walker = dir.walk(allocator) catch return null;
    defer walker.deinit();

    var best: ?[]const u8 = null;
    while (walker.next(g_io) catch null) |entry| {
        if (entry.kind == .directory) {
            // Don't descend into directories that can't hold what we're after
            if (entry.depth() >= max_depth or isPrunedDir(entry.basename)) walker.leave(g_io);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, entry.basename, basename)) continue;

        if (best) |prev| {
            if (!lessThanPath({}, entry.path, prev)) continue;
            Self.free(prev);
        }
        best = allocator.dupe(u8, entry.path) catch return best;
    }
    return best;
}

fn isPrunedDir(name: []const u8) bool {
    for (pruned_dirs) |pruned| {
        if (std.mem.eql(u8, name, pruned)) return true;
    }
    return false;
}

/// Order two paths by depth, then by length, then alphabetically
fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    const depth_a = std.mem.count(u8, a, std.fs.path.sep_str);
    const depth_b = std.mem.count(u8, b, std.fs.path.sep_str);
    if (depth_a != depth_b) return depth_a < depth_b;
    if (a.len != b.len) return a.len < b.len;
    return std.mem.lessThan(u8, a, b);
}

/// Whether a source file is C++ (a hand-written external scanner)
fn isCppSource(file: []const u8) bool {
    const ext = std.fs.path.extension(file);
    for ([_][]const u8{ ".cc", ".cpp", ".cxx" }) |cpp_ext| {
        if (std.mem.eql(u8, ext, cpp_ext)) return true;
    }
    return false;
}

fn fileExists(dir: std.Io.Dir, sub_path: []const u8) bool {
    _ = dir.statFile(g_io, sub_path, .{}) catch return false;
    return true;
}

/// Read an environment variable, treating an empty value as unset
fn getEnv(comptime name: [:0]const u8) ?[]const u8 {
    const value = std.mem.span(std.c.getenv(name.ptr) orelse return null);
    return if (value.len > 0) value else null;
}

/// Return the last `n` lines of `text`, for reporting a failed build command
fn lastLines(text: []const u8, n: usize) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    var start = trimmed.len;
    var lines: usize = 0;
    while (start > 0) : (start -= 1) {
        if (trimmed[start - 1] != '\n') continue;
        lines += 1;
        if (lines == n) break;
    }
    return trimmed[start..];
}

test "Fetch C parser" {
    if (!config.extra_tests) return error.SkipZigTest;
    initialized = false;

    // Send the install progress messages to stderr: other tests may have left the
    // debug stream pointing at a writer that has since gone away
    var log_buf: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(std.testing.io, &log_buf);
    debug.init(std.testing.io, &stderr_writer.interface);
    defer debug.flush();

    init(std.testing.io, std.testing.allocator);
    defer deinit();

    try std.testing.expect(initialized);
    try std.testing.expect(alias("c") == null);
    try std.testing.expectEqualStrings(alias("c++").?, "cpp");

    const report = try fetchParserRepo(.{
        .language = "c",
        .repo_url = "https://github.com/tree-sitter/tree-sitter-c",
        .provider = .github,
    });
    defer report.deinit();
    try std.testing.expect(report.query_installed);
}

test "Fetch parser lacking a Makefile" {
    if (!config.extra_tests) return error.SkipZigTest;
    initialized = false;

    var log_buf: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(std.testing.io, &log_buf);
    debug.init(std.testing.io, &stderr_writer.interface);
    defer debug.flush();

    init(std.testing.io, std.testing.allocator);
    defer deinit();

    // This repo has no Makefile, so the parser has to be compiled directly
    const report = try fetchParserRepo(.{
        .language = "clojure",
        .repo_url = "https://github.com/sogaiu/tree-sitter-clojure",
        .provider = .github,
    });
    defer report.deinit();
    try std.testing.expectEqual(BuildMethod.compiler, report.built_by);
    try std.testing.expect(report.query_installed);
}

test providerForUrl {
    try std.testing.expectEqual(Provider.github, providerForUrl("https://github.com/tree-sitter/tree-sitter-c"));
    try std.testing.expectEqual(Provider.gitlab, providerForUrl("https://gitlab.com/magus/tree-sitter-cabal"));
    try std.testing.expectEqual(Provider.codeberg, providerForUrl("https://codeberg.org/u/tree-sitter-nim"));
    try std.testing.expectEqual(Provider.sourcehut, providerForUrl("https://git.sr.ht/~u/tree-sitter-nim"));

    // A self-hosted server: probe every layout
    try std.testing.expectEqual(Provider.auto, providerForUrl("https://git.example.com/u/tree-sitter-nim"));
    try std.testing.expectEqual(Provider.auto, providerForUrl("git@git.example.com:u/tree-sitter-nim"));

    // The scp-style syntax still resolves a known host
    try std.testing.expectEqual(Provider.github, providerForUrl("git@github.com:tree-sitter/tree-sitter-c"));
}

test "archive URL layouts" {
    initialized = false;
    init(std.testing.io, std.testing.allocator);
    defer deinit();

    const plain = try ArchiveLayout.plain.url("https://codeberg.org/u/tree-sitter-nim", "main");
    defer Self.free(plain);
    try std.testing.expectEqualStrings("https://codeberg.org/u/tree-sitter-nim/archive/main.tar.gz", plain);

    const gitlab = try ArchiveLayout.gitlab.url("https://gitlab.com/u/tree-sitter-nim", "v1.0");
    defer Self.free(gitlab);
    try std.testing.expectEqualStrings("https://gitlab.com/u/tree-sitter-nim/-/archive/v1.0.tar.gz", gitlab);

    // Gitea and Forgejo serve the same layout as Github; only Gitlab differs
    try std.testing.expectEqual(1, Provider.codeberg.archiveLayouts().len);
    try std.testing.expectEqual(ArchiveLayout.plain, Provider.gitea.archiveLayouts()[0]);
    try std.testing.expectEqual(2, Provider.auto.archiveLayouts().len);
}

test lastLines {
    try std.testing.expectEqualStrings("c", lastLines("a\nb\nc\n", 1));
    try std.testing.expectEqualStrings("b\nc", lastLines("a\nb\nc\n", 2));
    try std.testing.expectEqualStrings("a\nb\nc", lastLines("a\nb\nc\n", 5));
    try std.testing.expectEqualStrings("", lastLines("", 3));
}

test lessThanPath {
    try std.testing.expect(lessThanPath({}, "src/parser.c", "a/b/parser.c"));
    try std.testing.expect(lessThanPath({}, "queries/highlights.scm", "queries/nvim/highlights.scm"));
    try std.testing.expect(!lessThanPath({}, "a/b/parser.c", "src/parser.c"));
}

test expandPattern {
    initialized = false;
    init(std.testing.io, std.testing.allocator);
    defer deinit();

    const plain = try expandPattern("queries/highlights.scm", "zig");
    defer Self.free(plain);
    try std.testing.expectEqualStrings("queries/highlights.scm", plain);

    const expanded = try expandPattern("{lang}/src", "zig");
    defer Self.free(expanded);
    try std.testing.expectEqualStrings("zig/src", expanded);
}

/// Save the TreeSitter query to a file at the standard name "highlights-{language}.scm"
///
/// @param[in] body:     The content of the file
/// @param[in] dir:      The directory in which to create the file
/// @param[in] language: The TreeSitter language name
pub fn writeQueryFile(body: []const u8, dir: std.Io.Dir, language: []const u8) !void {
    // Save the query to a file at the given path
    var fname_buf: [256]u8 = undefined;
    const fname = try std.fmt.bufPrint(fname_buf[0..], "highlights-{s}.scm", .{language});
    const of: std.Io.File = try dir.createFile(g_io, fname, .{});
    defer of.close(g_io);
    var write_buf: [4096]u8 = undefined;
    var fw = of.writer(g_io, &write_buf);
    _ = try fw.interface.write(body);
    try fw.interface.flush();
}
