const std = @import("std");
const zd = @import("zigdown");
const flags = @import("flags");

const os = std.os;

const cli = zd.cli;
const Css = zd.assets.html.Css;
const cons = zd.cons;
const TextStyle = zd.utils.TextStyle;
const Parser = zd.Parser;
const TokenList = zd.TokenList;

var g_colorscheme: flags.ColorScheme = .default;

fn printHelpAndExit(io: std.Io, command: []const u8, err: anyerror) noreturn {
    std.debug.print(
        "\nEncountered error while parsing for command '{s}': {s}\n\n",
        .{ command, @errorName(err) },
    );

    flags.printHelp(io, "zigdown", Flags, .{ .colors = &g_colorscheme });
    std.process.exit(1);
}

/// Command-line arguments definition for the Flags module
const Flags = struct {
    pub const description = "Markdown parser supporting console and HTML rendering, auto-formatting, and more.";

    command: union(enum(u8)) {
        console: cli.ConsoleRenderCmdOpts,
        range: cli.ConsoleRenderCmdOpts,
        html: cli.HtmlRenderCmdOpts,
        format: cli.FormatRenderCmdOpts,

        serve: cli.ServeCmdOpts,

        present: cli.PresentCmdOpts,

        install_parsers: cli.InstallParsersCmdOpts,

        pub const descriptions = .{
            .console = "Render a document as console output (ANSI escaped text)",
            .html = "Render a document to HTML",
            .format = "Format the document (to stdout, or to given output file)",
            .range =
            \\(For debugging purposes only) Renderer used for Neovim integration.
            \\Pretty-prints the raw document text like the formatter, and also
            \\computes the (row, col, len) ranges to apply styles to the raw text.
            ,
            .serve = "Serve up documents from a directory to a localhost HTTP server",
            .present = "Present a set of Markdown files as an in-terminal presentation",
            .install_parsers =
            \\Install one or more TreeSitter language parsers from a git host.
            \\Comma-separated list of <lang>, <user>:<lang>, <user>:<git-ref>:<lang>,
            \\or a full repo URL of the form <url>[@<git-ref>][#<lang>].
            \\Example: "cpp,maxxnino:zig,https://codeberg.org/user/tree-sitter-nim".
            \\Short entries default to github.com; use --provider/--host for others.
            \\The git ref may be a branch, tag, or commit; if omitted, the repo's
            \\'master' branch is tried first, then 'main'.
            \\Requires a C compiler; 'make' is used if the repo provides a Makefile.
            ,
        };
    },
};

pub fn main(init: std.process.Init) !void {
    if (@import("builtin").target.os.tag == .windows) {
        // Windows needs special handling for UTF-8
        // SetConsoleOutputCP was removed from Zig stdlib in 0.16.0; declare it ourselves
        const W = struct {
            extern "kernel32" fn SetConsoleOutputCP(wCodePageID: c_uint) c_int;
        };
        _ = W.SetConsoleOutputCP(65001);
    }

    // Use smp_allocator explicitly: init.gpa resolves to c_allocator when libc is linked
    // (e.g. due to tree-sitter), but smp_allocator is significantly faster for the many
    // small allocations made during parsing.
    const alloc = std.heap.smp_allocator;
    const io = init.io;

    var buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &buf);
    const stdout: *std.Io.Writer = &stdout_writer.interface;
    zd.debug.init(io, stdout);

    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);

    g_colorscheme = flags.ColorScheme{
        .error_label = &.{ .red, .bold },
        .header = &.{ .bright_green, .bold },
        .command_name = &.{.bright_blue},
        .option_name = &.{.bright_magenta},
    };

    const result: Flags = flags.parse(io, args, "zigdown", Flags, .{ .colors = &g_colorscheme });

    // Process the command-line arguments
    switch (result.command) {
        .console => |opts| {
            try handleRender(io, alloc, .{ .console = opts });
            std.process.exit(0);
        },
        .range => |opts| {
            try handleRender(io, alloc, .{ .range = opts });
            std.process.exit(0);
        },
        .format => |f_opts| {
            try handleRender(io, alloc, .{ .format = f_opts });
            std.process.exit(0);
        },
        .html => |h_opts| {
            try handleRender(io, alloc, .{ .html = h_opts });
            std.process.exit(0);
        },
        .serve => |s_opts| {
            const serve = @import("serve.zig");
            const opts = serve.ServeOpts{
                .root_file = s_opts.root_file,
                .root_directory = s_opts.root_directory,
                .port = s_opts.port,
                .css = if (s_opts.command) |cmd| cmd.css else Css{},
            };
            try serve.serve(io, alloc, opts);
            std.process.exit(0);
        },
        .present => |p_opts| {
            try handlePresent(io, alloc, p_opts);
            std.process.exit(0);
        },
        .install_parsers => |ip_opts| {
            const code = handleInstallParsers(io, alloc, ip_opts);
            zd.debug.flush();
            std.process.exit(code);
        },
    }
}

fn handleRender(
    io: std.Io,
    alloc: std.mem.Allocator,
    r_opts: cli.RenderConfig,
) !void {
    // Setup the stdin and stdout reader and writer.
    // We may not use them, but the setup is cheap.
    var write_buf: [256]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &write_buf);
    const stdout: *std.Io.Writer = &stdout_writer.interface;

    // Read the Markdown document to be rendered
    // This will either come from stdin, or from a file
    var read_buf: [4096]u8 = undefined;
    var md_text: []u8 = undefined;
    var md_dir: ?[]const u8 = null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var realpath: ?[]const u8 = null;
    if (r_opts.stdin()) {
        var fr = std.Io.File.stdin().reader(io, &read_buf);
        md_text = try fr.interface.allocRemaining(alloc, .unlimited);
    } else {
        if (r_opts.file() == null) {
            printHelpAndExit(io, @tagName(r_opts), error.NoFilenameProvided);
        }
        // Read file into memory; Set root directory
        const path_len = try std.Io.Dir.cwd().realPathFile(io, r_opts.file().?, &path_buf);
        realpath = path_buf[0..path_len];
        var md_file: std.Io.File = try std.Io.Dir.openFileAbsolute(io, realpath.?, .{});
        defer md_file.close(io);

        var fr = md_file.reader(io, &read_buf);
        md_text = try fr.interface.allocRemaining(alloc, .unlimited);

        md_dir = std.fs.path.dirname(realpath.?);
    }
    defer alloc.free(md_text);

    // Parse the document
    var parsed = try zd.parser.timedParse(io, alloc, md_text, r_opts.verbose());
    defer parsed.parser.deinit();

    // Get the output stream
    var out_buf: [256]u8 = undefined;
    var out_stream: *std.Io.Writer = undefined;
    var file_writer: std.Io.File.Writer = undefined;
    var outfile: ?std.Io.File = null;
    defer if (outfile) |f| f.close(io);

    switch (r_opts) {
        .format => |opts| {
            if (opts.inplace) {
                if (realpath == null) {
                    zd.debug.print("ERROR: In-place formatting requested but no input file given\n", .{});
                    return error.InvalidArgument;
                }
                outfile = try std.Io.Dir.cwd().createFile(io, realpath.?, .{ .truncate = true });
                file_writer = outfile.?.writer(io, &out_buf);
                out_stream = &file_writer.interface;
            } else {
                out_stream = stdout;
            }
        },
        else => {
            if (r_opts.output()) |f| {
                outfile = try std.Io.Dir.cwd().createFile(io, f, .{ .truncate = true });
                file_writer = outfile.?.writer(io, &out_buf);
                out_stream = &file_writer.interface;
            } else {
                out_stream = stdout;
            }
        },
    }

    // Configure and perform the rendering
    var rtimer = zd.utils.Timer.start(io);
    try zd.render.render(.{
        .io = io,
        .alloc = alloc,
        .document = parsed.parser.document,
        .document_dir = md_dir,
        .out_stream = out_stream,
        .width = r_opts.width(),
        .config = r_opts,
    });
    const rtime_s = rtimer.read();

    if (r_opts.timeit()) {
        cons.printColor(stdout, .Green, "  Parsed in:   {d:.3} ms\n", .{parsed.time_s * 1000});
        cons.printColor(stdout, .Green, "  Rendered in: {d:.3} ms\n", .{rtime_s * 1000});
        stdout.flush() catch {};
    }
}

pub fn handlePresent(
    io: std.Io,
    alloc: std.mem.Allocator,
    p_opts: cli.PresentCmdOpts,
) !void {
    const present = @import("present.zig");
    if (@import("builtin").target.os.tag == .windows) {
        @panic("Presentation mode not supported on Windows!");
    }
    var source: present.Source = .{};

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var root: ?[]const u8 = null;
    if (p_opts.slides) |s| {
        const path_len = std.Io.Dir.cwd().realPathFile(io, s, &path_buf) catch {
            printHelpAndExit(io, "present", error.SlidesFileNotFound);
        };
        const path = path_buf[0..path_len];
        root = std.fs.path.dirname(path) orelse return error.DirectoryNotFound;
        source.slides = std.Io.Dir.openFileAbsolute(io, path, .{}) catch {
            printHelpAndExit(io, "present", error.SlidesFileNotFound);
        };
    }

    if (p_opts.directory) |deck| {
        const len = try std.Io.Dir.cwd().realPathFile(io, deck, &path_buf);
        source.root = try alloc.dupe(u8, path_buf[0..len]);
    } else if (root) |r| {
        source.root = try alloc.dupe(u8, r);
    } else {
        const len = try std.Io.Dir.cwd().realPathFile(io, ".", &path_buf);
        source.root = try alloc.dupe(u8, path_buf[0..len]);
    }
    defer alloc.free(source.root);

    source.dir = std.Io.Dir.openDirAbsolute(io, source.root, .{ .iterate = true }) catch {
        printHelpAndExit(io, "present", error.DirectoryNotFound);
    };

    const recurse: bool = p_opts.recurse;
    var buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &buf);
    const stdout: *std.Io.Writer = &stdout_writer.interface;
    present.present(io, alloc, stdout, source, recurse) catch |err| {
        _ = stdout.write(zd.cons.clear_screen) catch unreachable;
        zd.debug.print("\nError encountered during presentation: {any}\n", .{err});
        return;
    };

    // Clear the screen one last time _after_ the RawTTY deinits
    _ = try stdout.write(zd.cons.clear_screen);
}

/// Download, build, and install one or more TreeSitter parsers.
/// Returns the process exit code; failing one parser doesn't stop the rest.
fn handleInstallParsers(io: std.Io, alloc: std.mem.Allocator, opts: cli.InstallParsersCmdOpts) u8 {
    // Share the debug stream so that our summary lines stay in order with the
    // progress messages logged from ts_queries
    const stdout: *std.Io.Writer = zd.debug.getStream();
    defer stdout.flush() catch {};

    zd.ts_queries.init(io, alloc);
    defer zd.ts_queries.deinit();

    const lib_dir: ?[]const u8 = zd.ts_queries.getTsLibDir() catch null;
    defer if (lib_dir) |dir| zd.ts_queries.free(dir);

    var n_failed: usize = 0;
    var n_installed: usize = 0;

    var specs = std.mem.tokenizeScalar(u8, opts.positional.parser_list, ',');
    while (specs.next()) |entry| {
        const source = cli.parseParserSpec(alloc, entry, opts) catch |err| {
            cons.printColor(stdout, .Red, "✘ '{s}': {s}\n", .{ entry, cli.parserSpecError(err) });
            n_failed += 1;
            continue;
        };
        defer alloc.free(source.repo_url);

        const report = zd.ts_queries.fetchParserRepo(source) catch |err| {
            cons.printColor(stdout, .Red, "✘ {s}: {s}\n", .{ source.language, @errorName(err) });
            n_failed += 1;
            continue;
        };
        defer report.deinit();

        n_installed += 1;
        cons.printColor(stdout, .Green, "✔ {s}: ", .{source.language});
        stdout.print("{s} (ref '{s}', built by {s})\n", .{
            report.library,
            report.git_ref,
            switch (report.built_by) {
                .make => "make",
                .compiler => "compiler",
            },
        }) catch {};

        if (report.grammar_name) |name| {
            cons.printColor(stdout, .Yellow, "  Tag code blocks with '{s}' to use this parser\n", .{name});
        }

        if (!report.query_installed) {
            cons.printColor(stdout, .Yellow, "  No highlights query found; {s} code blocks will not be highlighted\n", .{source.language});
        }
    }

    // The parsers are loaded with dlopen() at render time, so they're only of
    // use if the dynamic loader can actually find them
    if (n_installed > 0) {
        if (lib_dir) |dir| {
            if (!inLibraryPath(dir)) {
                cons.printColor(stdout, .Yellow, "\nWARNING: {s} is not in $LD_LIBRARY_PATH; add it to load the parsers:\n", .{dir});
                stdout.print("  export LD_LIBRARY_PATH=${{LD_LIBRARY_PATH}}:{s}\n", .{dir}) catch {};
            }
        }
    }

    return if (n_failed > 0) 1 else 0;
}

/// Check whether the given directory is in $LD_LIBRARY_PATH
fn inLibraryPath(dir: []const u8) bool {
    const value = std.mem.span(std.c.getenv("LD_LIBRARY_PATH") orelse return false);
    var paths = std.mem.tokenizeScalar(u8, value, ':');
    while (paths.next()) |path| {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        if (std.mem.eql(u8, trimmed, std.mem.trimEnd(u8, dir, "/"))) return true;
    }
    return false;
}
