//! By convention, root.zig is the root source file when making a library.
const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");

const C = @import("mysql_c");
const Mysql = @import("mysql.zig");
const Batch = @import("batch.zig");
const ClientCommand = @import("client_command.zig");
const Client = @import("client.zig");
const KeychainCommand = @import("keychain_command.zig");
const Completion = @import("completion.zig");
const CompletionScript = @import("completion_script.zig");
const Connections = @import("connections.zig");
const Options = @import("options.zig");
const OptionFile = @import("option_file.zig");
const Password = @import("password.zig");
const Prompt = @import("prompt.zig");
const Readline = @import("readline.zig");
const Replicas = @import("replicas.zig");
const replete = @import("replete");
const SqlCompletion = @import("sql_completion.zig");
const SqlFormat = @import("sql/format.zig");
const SqlLexer = @import("sql/lexer.zig");
const Syntax = @import("syntax.zig").Syntax;
const SyntaxDisplay = @import("syntax.zig").Display;
const SqlHighlight = @import("sql_highlight.zig");
const Theme = @import("theme.zig");
const ChildEnvironment = @import("child_environment.zig");
const ProgramResume = @import("program_resume.zig");
const ConfigFile = @import("config_file.zig");
const Watch = @import("watch.zig");
const UuidDisplay = @import("uuid_display.zig");
pub const Unicode = @import("unicode.zig");

/// Settings and state that only the interactive client has. Batch input runs without
/// them, so the client commands take them as null. Reconnecting is interactive-only, as
/// in mysql.cc, which turns it off for batch input.
const Repl = struct {
    names: *SqlCompletion.Names,
    prompt: *Prompt.State,
    history_ignore: *const Readline.Ignore,
    auto_rehash: bool,
    reconnect: bool,
    /// --silent: the notice about loading names is not printed.
    silent: bool,
    /// The parser and the sql_mode of the server, kept up to date after each connect.
    syntax: *Syntax,
    /// The name of the connection in use, from -C or `\C`, for the prompt escape. Empty when there is none.
    connection: []const u8 = "",
    /// The colour of the connection tag in the built-in prompt, from `prompt-color`. Null for none.
    connection_color: ?Prompt.Color = null,
    /// Whether the built-in prompt may use colour: stdout is a terminal and NO_COLOR is unset or empty.
    use_color: bool = false,
    /// The colours of the line editor and of SQL output, from --theme, the connection or the config file.
    theme: replete.Theme = Theme.default,
    /// The line editor that draws with `theme`, once it is set up. `applyTheme` keeps the two in step.
    readline: ?*Readline.Session = null,
    /// How table and vertical results show UUID columns, from `uuid-display`. Full when stdout is
    /// not a terminal, so redirected output keeps whole values.
    uuid_display: UuidDisplay.Mode = .full,
    /// Stdout is a terminal, so a result that goes straight to it may carry OSC 8 hyperlinks.
    stdout_is_tty: bool = false,
};

/// What `\C` needs to open another saved connection. runREPL makes one for the session. The
/// connection in use is kept here, because its settings and password source point into it.
const ConnectionSwitch = struct {
    allocator: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    stderr: *std.Io.Writer,
    stdin_is_tty: bool,
    /// The startup command line, and the index where its options start.
    args: []const []const u8,
    first: usize,
    /// The option-file settings, before any connection's settings.
    base: []const OptionFile.Setting,
    /// The connection in use, which is -C or nothing at startup.
    selection: Connections.Selection,
    /// The password source of the connection in use. The DB keeps a pointer to it, so it is on the heap.
    supplier: ?*Password.Supplier = null,
    /// Where a background query is written: the real stdout, not the tee mirror. Colour is off when
    /// `use_color` is false, and then no query is sent.
    stdout: *std.Io.Writer,
    use_color: bool,
    /// The config file's theme. A connection's theme and `--theme` come before it.
    file_theme: ?Theme.Choice = null,
    /// Whether the background is dark. It is asked of the terminal the first time a pair theme needs
    /// it, and kept for the rest of the process. Null until then.
    dark_background: ?bool = null,
    /// The choice in effect, as `applyTheme` last set it. A change of appearance picks its side again.
    choice: Theme.Choice = .{ .fixed = "default" },
    /// The REPL that `applyTheme` updates, once the session is set up. Null before that.
    repl: ?*Repl = null,

    fn deinit(self: *ConnectionSwitch) void {
        if (self.supplier) |supplier| {
            supplier.deinit();
            self.allocator.destroy(supplier);
        }
        self.selection.deinit();
    }
};

var sigint_requested = std.atomic.Value(bool).init(false);
var query_executing = std.atomic.Value(bool).init(false);
/// Where Ctrl-C goes while `\replicas` samples: its own connections, not the main one.
var replica_interrupt: Replicas.Interrupt = .{};

fn resumeArguments(allocator: Allocator, executable: []const u8, db: *const Mysql.DB, supplier: *const Password.Supplier, delimiter: []const u8) ![][]const u8 {
    const socket = if (db.conn.unix_socket == null) "" else std.mem.sliceTo(db.conn.unix_socket, 0);
    const protocol: []const u8 = if (socket.len > 0) "socket" else "tcp";
    const auth: ProgramResume.AuthSnapshot = switch (supplier.source) {
        .command => |command| .{ .command = command },
        .keychain => |account| .{ .keychain = if (account.len == 0) supplier.connection else account },
        .prompt => .prompt,
        .literal => |password| if (password.len == 0) .passwordless else .prompt,
    };
    const target = ProgramResume.TargetSnapshot{
        .host = if (db.conn.host == null) db.host else std.mem.sliceTo(db.conn.host, 0),
        .user = if (db.conn.user == null) db.user else std.mem.sliceTo(db.conn.user, 0),
        .database = if (db.conn.db == null) "" else std.mem.sliceTo(db.conn.db, 0),
        .port = db.conn.port,
        .socket = socket,
        .protocol = protocol,
        .connect_timeout = db.connect_timeout,
        .tls_enabled = db.tls.enabled,
        .tls_verify = db.tls.verify_server_cert,
        .tls_values = .{ db.tls.ca, db.tls.capath, db.tls.cert, db.tls.key, db.tls.cipher, db.tls.crl, db.tls.crlpath, db.tls.tls_version },
        .auth = auth,
        .delimiter = delimiter,
        .connection = supplier.connection,
    };
    return ProgramResume.buildArguments(allocator, executable, target);
}

fn unixTime(io: std.Io) u64 {
    const timestamp = std.Io.Clock.real.now(io).toSeconds();
    return if (timestamp > 0) @intCast(timestamp) else 1;
}

/// The password source for `options`, on the heap, since the DB keeps a pointer to it. The caller
/// primes it, and `ConnectionSwitch.deinit` frees it.
fn newSupplier(switcher: *const ConnectionSwitch, options: *const Options.Options) !*Password.Supplier {
    const supplier = try switcher.allocator.create(Password.Supplier);
    supplier.* = .{
        .allocator = switcher.allocator,
        .io = switcher.io,
        .source = options.password_source,
        .context = .{ .interactive = switcher.stdin_is_tty, .stderr = switcher.stderr, .env = switcher.env },
        .connection = options.connection orelse "",
    };
    return supplier;
}

fn passwordProvider(supplier: *Password.Supplier) Mysql.PasswordProvider {
    return .{ .ctx = supplier, .fetchFn = Password.Supplier.fetchOpaque };
}

/// The connect parameters for `options`, with the password from `provider`.
fn connectInfo(options: *const Options.Options, provider: Mysql.PasswordProvider) Mysql.DBInfo {
    return .{
        .host = options.host,
        .user = options.user,
        .password_provider = provider,
        .database = options.database,
        .port = options.port,
        .socket = options.socket,
        .protocol = options.protocol,
        .tls = options.tls,
        .connect_timeout = options.connect_timeout,
        .locked = options.lockedFields(),
        .auth_command = options.password_source == .command,
    };
}

/// `path` with the home directory written as `~`, for messages.
fn homeRelative(allocator: Allocator, env: *const std.process.Environ.Map, path: []const u8) ![]const u8 {
    const home = env.get("HOME") orelse return path;
    if (home.len == 0 or path.len <= home.len or !std.mem.startsWith(u8, path, home) or path[home.len] != '/') {
        return path;
    }
    return try std.fmt.allocPrint(allocator, "~{s}", .{path[home.len..]});
}

/// Runs `\C` with no name: one saved connection per line, directories as `dir/` and the one in use
/// with `* `. When there are none, says where they would go.
fn listConnections(switcher: *const ConnectionSwitch, out: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(switcher.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const entries = try Connections.listAll(allocator, switcher.io, switcher.env);
    if (entries.len == 0) {
        const root = (try Connections.rootDir(allocator, switcher.env)) orelse {
            try out.print("No connections.\n", .{});
            return;
        };
        try out.print("No connections in {s}.\n", .{try homeRelative(allocator, switcher.env, root)});
        return;
    }
    const current = switcher.selection.name() orelse "";
    for (entries) |entry| {
        switch (entry.kind) {
            .directory => try out.print("  {s}/\n", .{entry.name}),
            .connection => try out.print("{s} {s}\n", .{ if (std.mem.eql(u8, entry.name, current)) "*" else " ", entry.name }),
        }
    }
}

/// Runs `\C name`. The new connection is opened with the startup settings that still apply, and then
/// it replaces the one in use. On any failure the message is printed and nothing changes. In the
/// interactive client the prompt, the names, and the parser follow the new connection. Returns false
/// after printing a failure.
fn switchConnection(
    switcher: *ConnectionSwitch,
    db: *Mysql.DB,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
    line: ?usize,
    repl: ?*Repl,
    name: []const u8,
) !bool {
    const allocator = switcher.allocator;
    var selection = Connections.selectName(allocator, switcher.io, switcher.env, err_out, name, switcher.base) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ConnectionFailed => return false,
    };
    var selection_taken = false;
    defer if (!selection_taken) selection.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const session_args = try Options.withoutConnectionArgs(arena.allocator(), switcher.args, switcher.first);
    var next_options = Options.parseWithSettings(allocator, session_args, 1, switcher.env, selection.settings) catch |err| {
        try Options.renderError(err_out, err);
        return false;
    };
    defer next_options.deinit(allocator);
    next_options.connection = selection.name();

    const supplier = try newSupplier(switcher, &next_options);
    var supplier_taken = false;
    defer if (!supplier_taken) {
        supplier.deinit();
        allocator.destroy(supplier);
    };
    supplier.prime() catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.NeedsPrompt => {
            try err_out.print("Cannot prompt for a password while reading SQL from stdin; use MYSQL_PWD.\n", .{});
            return false;
        },
        else => {
            try err_out.print("ERROR: Can't connect to the server\n", .{});
            return false;
        },
    };

    var failure: Mysql.ConnectFailure = .{};
    const next_db = Mysql.DB.open(allocator, connectInfo(&next_options, passwordProvider(supplier)), &failure) catch |err| switch (err) {
        error.ConnectError => {
            try failure.render(err_out, line);
            return false;
        },
        // The password source has printed its error to stderr.
        error.PasswordFailed => {
            try err_out.print("ERROR: Can't connect to the server\n", .{});
            return false;
        },
        else => return err,
    };

    // The new connection is open. The old one goes, and the new one takes its place, so that
    // reconnects use the new password source.
    db.close();
    db.* = next_db;
    const old_supplier = switcher.supplier;
    switcher.supplier = supplier;
    supplier_taken = true;
    if (old_supplier) |old| {
        old.deinit();
        allocator.destroy(old);
    }
    var old_selection = switcher.selection;
    switcher.selection = selection;
    selection_taken = true;
    old_selection.deinit();

    const connection_name = switcher.selection.name() orelse "";
    if (repl) |session| {
        session.connection = connection_name;
        session.connection_color = switcher.selection.promptColor();
        applyTheme(switcher, session, Theme.effective(next_options.theme, switcher.selection.theme(), switcher.file_theme));
        try session.syntax.refresh(db);
        try out.print("Connected to \"{s}\".\n", .{connection_name});
        try renderConnectionInfo(out, db);
        try loadNames(session, db, out, true);
    }
    return true;
}

fn envValue(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    return env.get(name);
}

/// The theme for `choice` on this session's background. A pair picks its side from the background,
/// which is asked of the terminal only the first time it is needed.
fn themeFor(switcher: *ConnectionSwitch, choice: Theme.Choice) replete.Theme {
    if (choice == .pair and switcher.dark_background == null) {
        switcher.dark_background = if (switcher.use_color and switcher.stdin_is_tty)
            Theme.detectDark(switcher.io, std.Io.File.stdin().handle, switcher.stdout, envValue(switcher.env, "COLORFGBG"))
        else
            true;
    }
    return Theme.forChoice(choice, switcher.dark_background orelse true);
}

/// Makes `choice` the theme in effect: the theme of the line editor and of SQL highlighting, from
/// the next draw on. A pair also listens for changes of appearance (mode 2031), when colour is on.
/// Startup and `\C` both call it.
fn applyTheme(switcher: *ConnectionSwitch, repl: *Repl, choice: Theme.Choice) void {
    switcher.choice = choice;
    repl.theme = themeFor(switcher, choice);
    if (repl.readline) |readline| {
        readline.setTheme(repl.theme);
        const listen = choice == .pair and switcher.use_color;
        readline.setColorScheme(if (listen) .{ .context = switcher, .changed = appearanceChanged } else null);
    }
}

/// Runs when the terminal reports a change of appearance. The background is now `dark`, and the
/// theme in effect is picked again, so a pair follows it. The context is the ConnectionSwitch.
fn appearanceChanged(context: *anyopaque, dark: bool) void {
    const switcher: *ConnectionSwitch = @ptrCast(@alignCast(context));
    switcher.dark_background = dark;
    if (switcher.repl) |repl| applyTheme(switcher, repl, switcher.choice);
}

/// Writes the --version output for this build.
fn renderVersion(out: *std.Io.Writer) !void {
    try writeVersion(out, build_options.version, build_options.commit, Mysql.clientInfo());
    try out.flush();
}

/// Writes `thysql <version> (<commit>), client library <client>`. The commit part is
/// left out when it is empty.
fn writeVersion(out: *std.Io.Writer, version: []const u8, commit: []const u8, client: []const u8) !void {
    try out.print("thysql {s}", .{version});
    if (commit.len > 0) try out.print(" ({s})", .{commit});
    try out.print(", client library {s}\n", .{client});
}

fn handleSigint(_: std.posix.SIG) callconv(.c) void {
    Watch.noteSigint();
    if (query_executing.load(.monotonic)) {
        sigint_requested.store(true, .release);
    }
}

const QueryInterruptWorker = struct {
    db: *Mysql.DB,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    old_sigint: std.posix.Sigaction = undefined,

    fn start(self: *QueryInterruptWorker) !void {
        self.running.store(true, .release);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = handleSigint },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &action, &self.old_sigint);
        errdefer {
            self.running.store(false, .release);
            std.posix.sigaction(.INT, &self.old_sigint, null);
        }
        self.thread = try std.Thread.spawn(.{}, QueryInterruptWorker.run, .{self});
    }

    fn stop(self: *QueryInterruptWorker) void {
        self.running.store(false, .release);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        std.posix.sigaction(.INT, &self.old_sigint, null);
    }

    fn run(self: *QueryInterruptWorker) void {
        while (self.running.load(.acquire)) {
            if (sigint_requested.swap(false, .acq_rel) and query_executing.load(.acquire)) {
                if (replica_interrupt.isActive()) {
                    replica_interrupt.request();
                } else {
                    self.db.killRunningQuery() catch {};
                }
            }
            pollSleep();
        }
    }

    fn pollSleep() void {
        const request: std.c.timespec = .{
            .sec = 0,
            .nsec = 10_000_000,
        };
        _ = std.c.nanosleep(&request, null);
    }
};

fn beginInterruptibleQuery() void {
    sigint_requested.store(false, .release);
    query_executing.store(true, .release);
}

fn endInterruptibleQuery() void {
    query_executing.store(false, .release);
    sigint_requested.store(false, .release);
}

/// Removes the backticks around a database name given to `use`.
fn unquoteName(name: []const u8) []const u8 {
    if (name.len >= 2 and name[0] == '`' and name[name.len - 1] == '`') {
        return name[1 .. name.len - 1];
    }
    return name;
}

/// Prints the connection id and database, as mysql.cc's com_connect does.
fn renderConnectionInfo(out: *std.Io.Writer, db: *Mysql.DB) !void {
    const database = if (db.database.len == 0) "*** NONE ***" else db.database;
    try out.print("Connection id:    {d}\nCurrent database: {s}\n\n", .{ db.connectionId(), database });
}

/// Loads the names for completion when auto-rehash is on. The notice is printed on connect
/// and on `use`, as mysql.cc does, unless --silent is given.
fn loadNames(repl: *const Repl, db: *Mysql.DB, out: *std.Io.Writer, notice: bool) !void {
    if (!repl.auto_rehash) {
        return;
    }
    const tables = try repl.names.load(db);
    if (notice and tables > 0 and !repl.silent) {
        try out.print("Reading table information for completion of table and column names\n" ++
            "You can turn off this feature to get a quicker startup with -A\n\n", .{});
    }
}

/// Reconnects after the server has gone away, with mysql.cc's messages: the notice, then the
/// connection id and database, then the names when auto-rehash is on. Returns false after
/// printing the failure when the connection cannot be made.
fn reconnectSession(db: *Mysql.DB, out: *std.Io.Writer, repl: *Repl) !bool {
    try out.print("No connection. Trying to reconnect...\n", .{});
    try out.flush();

    db.reconnect() catch |err| switch (err) {
        Mysql.DBError.ConnectError => {
            try db.renderConnectFailure(out, null);
            try out.print("ERROR: Can't connect to the server\n", .{});
            return false;
        },
        // The password source (the auth command) has printed its error to stderr.
        Mysql.DBError.PasswordFailed => {
            try out.print("ERROR: Can't connect to the server\n", .{});
            return false;
        },
        else => return err,
    };
    try repl.syntax.refresh(db);
    try renderConnectionInfo(out, db);
    try loadNames(repl, db, out, false);
    return true;
}

/// Whether a failed statement should trigger a reconnect: only in the interactive client,
/// with reconnect on, and only when the connection was lost.
fn canReconnect(db: *Mysql.DB, repl: ?*const Repl) bool {
    const session = repl orelse return false;
    return session.reconnect and Mysql.isLostConnection(db.lastErrno());
}

fn canRefreshAuth(db: *Mysql.DB, repl: ?*const Repl) bool {
    const session = repl orelse return false;
    return db.hasAuthCommand() and session.reconnect and Mysql.isInvalidAuthCredentials(db.lastErrno(), db.lastErrorMessage());
}

/// Callers unwind the submitted input after this attempt, whether it succeeds or fails.
fn refreshAuthSession(db: *Mysql.DB, out: *std.Io.Writer, repl: *Repl) !bool {
    try out.print("Refreshing authentication and reconnecting...\n", .{});
    try out.flush();

    db.refreshAuth() catch |err| switch (err) {
        Mysql.DBError.ConnectError => {
            try db.renderConnectFailure(out, null);
            try out.print("ERROR: Can't reconnect with refreshed authentication\n", .{});
            return false;
        },
        Mysql.DBError.PasswordFailed => {
            try out.print("ERROR: Can't reconnect with refreshed authentication\n", .{});
            return false;
        },
        else => return err,
    };
    try out.print("A new session was opened. The previous session and transaction state were lost. The failed query was not retried.\n", .{});
    try repl.syntax.refresh(db);
    try renderConnectionInfo(out, db);
    try loadNames(repl, db, out, false);
    return true;
}

/// Selects `database`. A lost connection is reconnected once, and the select is tried again.
/// Errors are printed with the batch line number when `line` is set. Returns false after printing.
fn selectDatabase(db: *Mysql.DB, out: *std.Io.Writer, err_out: *std.Io.Writer, line: ?usize, repl: ?*Repl, database: [:0]const u8) !bool {
    var retried = false;
    while (true) {
        if (db.selectDatabase(database)) |_| {
            return true;
        } else |err| {
            if (err != Mysql.DBError.ExecError) {
                return err;
            }
        }
        if (!retried and canReconnect(db, repl)) {
            retried = true;
            // mysql.cc prints nothing for the lost connection itself, only the reconnect.
            if (!try reconnectSession(db, out, repl.?)) {
                return false;
            }
            continue;
        }
        if (line) |number| {
            try db.renderLastErrorAt(err_out, number);
        } else {
            try db.renderLastError(err_out);
        }
        if (canRefreshAuth(db, repl)) {
            _ = try refreshAuthSession(db, out, repl.?);
            return error.AuthRefreshStopsInput;
        }
        return false;
    }
}

/// Runs `use <name>`. Errors go to `err_out`, with the line number when `line` is set (batch input).
fn useDatabase(
    db: *Mysql.DB,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
    line: ?usize,
    repl: ?*Repl,
    arg: []const u8,
) !bool {
    if (arg.len == 0) {
        try err_out.print("ERROR: USE must be followed by a database name\n", .{});
        return false;
    }

    const name = unquoteName(arg);
    const database_z = try db.allocator.dupeSentinel(u8, name, 0);
    defer db.allocator.free(database_z);

    // As in mysql.cc, names are loaded only when the database changes.
    const changed = !std.mem.eql(u8, db.database, name);
    if (!try selectDatabase(db, out, err_out, line, repl, database_z)) {
        return false;
    }

    if (repl) |session| {
        if (changed) {
            try loadNames(session, db, out, true);
        }
        try out.print("Database changed\n", .{});
    }
    return true;
}

/// Runs `connect [db [host]]`. With no arguments it reconnects to the current database and
/// host, and the names are not reloaded. As in mysql.cc, a failed connect leaves the old one open.
fn connectCommand(db: *Mysql.DB, out: *std.Io.Writer, err_out: *std.Io.Writer, line: ?usize, repl: ?*Repl, arg: []const u8) !bool {
    var words = std.mem.tokenizeAny(u8, arg, " \t");
    const database = words.next();
    const host = words.next();

    db.connectTo(database, host) catch |err| switch (err) {
        Mysql.DBError.ConnectError => {
            try db.renderConnectFailure(err_out, line);
            return false;
        },
        // The password source (the auth command) has printed its error to stderr.
        Mysql.DBError.PasswordFailed => {
            try err_out.print("ERROR: Can't connect to the server\n", .{});
            return false;
        },
        else => return err,
    };
    if (repl) |session| {
        try session.syntax.refresh(db);
        try renderConnectionInfo(out, db);
        if (database != null) {
            try loadNames(session, db, out, true);
        }
    }
    return true;
}

/// Runs `prompt [format]`. With no format, the prompt goes back to the default. The
/// prompt only shows in the interactive client, so batch input ignores it.
fn promptCommand(out: *std.Io.Writer, repl: ?*Repl, text: []const u8) !void {
    const session = repl orelse return;
    if (text.len == 0) {
        session.prompt.reset();
        try out.print("Returning to default PROMPT of {s}\n", .{session.prompt.defaultText()});
    } else {
        try session.prompt.set(text);
        try out.print("PROMPT set to '{s}'\n", .{text});
    }
}

/// Runs a client command from the REPL or batch input. `repl` is null for batch input.
/// `error.ClientQuit` ends the session.
fn runClientCommand(
    client: *Client,
    db: *Mysql.DB,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
    line: ?usize,
    repl: ?*Repl,
    delimiter: []const u8,
    switcher: *ConnectionSwitch,
    command: ClientCommand.Command,
) !bool {
    switch (command.kind) {
        .quit => return error.ClientQuit,
        .help => {
            if (command.arg.len == 0) {
                try ClientCommand.renderHelp(out);
            } else {
                try out.print("Server-side help is not supported. Type help for the client commands.\n", .{});
            }
        },
        .status => try client.renderStatus(db, out, delimiter),
        .use => return try useDatabase(db, out, err_out, line, repl, command.arg),
        .connect => return try connectCommand(db, out, err_out, line, repl, command.arg),
        .connection => {
            if (command.arg.len == 0) {
                try listConnections(switcher, out);
                return true;
            }
            return try switchConnection(switcher, db, out, err_out, line, repl, command.arg);
        },
        .prompt => try promptCommand(out, repl, command.rest),
        // `rehash` loads the names whatever auto-rehash says, and prints nothing, as in mysql.cc.
        .rehash => if (repl) |session| {
            _ = try session.names.load(db);
        },
        .print => try Client.renderPrint(out, ""),
        .pager => try client.cmdPager(out, command.arg),
        .nopager => try client.cmdNopager(out),
        .tee => try client.cmdTee(out, command.arg),
        .notee => try client.cmdNotee(out),
        .warnings => try client.cmdWarnings(out, true),
        .nowarnings => try client.cmdWarnings(out, false),
        .yank => try client.cmdYank(out, command.arg),
    }
    return true;
}

/// The format for one statement typed at the prompt: its `\G` or `\J` terminator, else a format
/// flag, else table. As before, `-s` does not change the REPL from table output.
fn replFormat(options: *const Options.Options, query: Batch.Query) Options.ResultFormat {
    return query.terminator.format() orelse options.result_format orelse .table;
}

/// Renders one result set in the REPL, through the pager. A pager that exits early makes the writes
/// fail, which is not an error for the session. Table, tab and vertical keep their footer in the
/// pager. JSON and CSV write the footer to stderr after the rows, so the rows stay clean.
fn renderResult(
    client: *Client,
    repl: *const Repl,
    show_create: bool,
    result: [*c]C.struct_st_mysql_res,
    format: Options.ResultFormat,
    render_options: Mysql.RenderOptions,
    stderr: *std.Io.Writer,
    elapsed_ns: i96,
    warnings: u32,
) !void {
    {
        var sink: Client.ResultSink = undefined;
        try sink.open(client);
        defer sink.close();

        const out = sink.writer();
        // The DDL of a SHOW CREATE statement is coloured only when it goes straight to a colour
        // terminal: a pager may not pass escape sequences through, and the tee copy has them stripped.
        const highlighter: SqlHighlight.Highlighter = .{ .lexer = repl.syntax.lexer, .theme = repl.theme };
        const colour = repl.use_color and !sink.isPiped() and show_create;
        const highlight: ?*const SqlHighlight.Highlighter = if (colour) &highlighter else null;
        // A pager may not pass the OSC 8 links through, so they go only straight to a terminal.
        const display: Mysql.Display = .{
            .allocator = client.allocator,
            .uuid = repl.uuid_display,
            .links = repl.stdout_is_tty and !sink.isPiped(),
        };
        const rendered = switch (format) {
            .table => Mysql.render_result_timed_display(out, result, elapsed_ns, warnings, display),
            .vertical => Mysql.render_result_vertical_timed_highlighted(out, result, elapsed_ns, warnings, highlight, display),
            .tab => renderTabResult(out, result, render_options, elapsed_ns, warnings),
            .json, .ndjson, .csv => Mysql.renderResultAs(out, result, format, render_options),
        };
        rendered catch |err| {
            if (err == error.WriteFailed and sink.isPiped()) {
                return;
            }
            return err;
        };
    }

    switch (format) {
        .json, .ndjson, .csv => try Mysql.render_result_footer(stderr, result, elapsed_ns, warnings),
        .table, .tab, .vertical => {},
    }
}

/// True when `sql` is a SHOW CREATE statement, whose DDL `renderResult` colours.
fn isShowCreate(repl: *const Repl, sql: []const u8) bool {
    return SqlHighlight.Highlighter.isShowCreate(sql, repl.syntax.lexer);
}

/// Tab output with its footer, both through the pager, as table output has.
fn renderTabResult(out: *std.Io.Writer, result: [*c]C.struct_st_mysql_res, render_options: Mysql.RenderOptions, elapsed_ns: i96, warnings: u32) !void {
    try Mysql.renderResultAs(out, result, .tab, render_options);
    try Mysql.render_result_footer(out, result, elapsed_ns, warnings);
}

/// How the REPL draws diagnostics: in colour when it may, and as wide as the terminal.
fn diagnosticDisplay(repl: *const Repl) SyntaxDisplay {
    return .{ .color = repl.use_color, .width = replete.terminal.columns() };
}

/// After the result of an EXPLAIN, draws its plan on the statement (see plan_labels.zig).
fn annotateExplain(context: *ReplContext, stdout: *std.Io.Writer, sql: []const u8, result: Mysql.Result) !void {
    if (!context.repl.syntax.enabled or !Syntax.mayBeExplain(sql)) return;
    var arena: std.heap.ArenaAllocator = .init(context.db.allocator);
    defer arena.deinit();
    const copy = try Mysql.copyResult(arena.allocator(), result);
    try context.repl.syntax.annotatePlan(stdout, sql, copy.columns, copy.rows, diagnosticDisplay(&context.repl));
    try stdout.flush();
}

/// Runs one statement for the REPL. As in mysql.cc, a lost connection prints the error,
/// reconnects, and runs the statement once more. Returns null after the error is printed.
fn execReplStatement(context: *ReplContext, stdout: *std.Io.Writer, sql: []const u8) !?Mysql.ExecResult {
    const db = context.db;
    var retried = false;
    while (true) {
        if (db.exec(sql)) |result| {
            return result;
        } else |err| switch (err) {
            Mysql.DBError.ExecError, Mysql.DBError.StoreResultError => {},
            else => return err,
        }

        try db.renderLastError(stdout);
        // The server has the last word, but the statement's parse tree can say where the error is,
        // and what else in the statement it relates to.
        try context.repl.syntax.explainError(stdout, sql, db.lastErrno(), db.lastErrorMessage(), context.repl.names, diagnosticDisplay(&context.repl));
        if (canRefreshAuth(db, &context.repl)) {
            _ = try refreshAuthSession(db, stdout, &context.repl);
            return error.AuthRefreshStopsInput;
        }
        if (retried or !canReconnect(db, &context.repl)) {
            return null;
        }
        retried = true;
        if (!try reconnectSession(db, stdout, &context.repl)) {
            return null;
        }
    }
}

/// Runs one SQL statement from the REPL and renders its result sets. Errors and warnings go to `stdout`.
fn executeQuery(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, query: Batch.Query) !bool {
    if (query.sql.len == 0) {
        return true;
    }
    const client = context.client;
    const db = context.db;

    const start = std.Io.Clock.Timestamp.now(context.io, .awake);
    beginInterruptibleQuery();
    defer endInterruptibleQuery();

    var exec_result = (try execReplStatement(context, stdout, query.sql)) orelse {
        try client.afterStatement(db, stdout, 0, db.lastErrno());
        return false;
    };
    // The statement ran, so a new or dropped table is in the names at the next Tab press.
    if (SqlCompletion.changesNames(query.sql, context.repl.syntax.lexer)) context.repl.names.markStale();

    const format = replFormat(context.options, query);
    const render_options: Mysql.RenderOptions = .{
        .allocator = db.allocator,
        .column_names = context.options.showColumnNames(format),
        .raw = context.options.raw,
        .stderr = stderr,
        .pretty = format == .json,
    };
    var warnings: u32 = 0;
    while (true) {
        const elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(context.io, .awake)).raw.nanoseconds;
        switch (exec_result) {
            .result => |result| {
                warnings = db.warningCount();
                const show_create = isShowCreate(&context.repl, query.sql);
                // `yank` and `\ids` keep the last result set, so only the others are freed here.
                const kept = client.keepResult(result, .{ .format = format, .show_create = show_create, .elapsed_ns = elapsed_ns, .warnings = warnings });
                defer if (!kept) Mysql.freeResult(result);
                try renderResult(client, &context.repl, show_create, result, format, render_options, stderr, elapsed_ns, warnings);
                try annotateExplain(context, stdout, query.sql, result);
            },
            .ok => |ok| {
                warnings = ok.warnings;
                try Mysql.render_ok_timed(stdout, ok, elapsed_ns);
            },
        }

        exec_result = (db.nextResult() catch |err| {
            switch (err) {
                Mysql.DBError.ExecError, Mysql.DBError.StoreResultError => {
                    const error_code = db.lastErrno();
                    try db.renderLastError(stdout);
                    if (canRefreshAuth(db, &context.repl)) {
                        _ = try refreshAuthSession(db, stdout, &context.repl);
                        return error.AuthRefreshStopsInput;
                    }
                    try client.afterStatement(db, stdout, warnings, error_code);
                    return false;
                },
                else => return err,
            }
        }) orelse break;
    }

    try client.afterStatement(db, stdout, warnings, 0);
    return true;
}

/// The main prompt. With a format from --prompt, MYSQL_PS1, or `prompt`, it is rendered with
/// mysql.cc's escapes. Otherwise it is the built-in connection prompt.
fn mainPrompt(context: *ReplContext, delimiter: []const u8) ![:0]u8 {
    const db = context.db;
    const allocator = db.allocator;
    const format = context.repl.prompt.activeFormat() orelse {
        return Prompt.builtinPrompt(allocator, .{
            .connection = context.repl.connection,
            .user = db.user,
            .host = db.host,
            .port = db.port,
            .database = db.database,
        }, context.repl.connection_color, context.repl.use_color);
    };

    // USER() is a query, so it runs only when the format asks for a user.
    const needs_user = std.mem.indexOf(u8, format, "\\u") != null or std.mem.indexOf(u8, format, "\\U") != null;
    const user_row = if (needs_user) try db.firstRowCopy(allocator, "select USER()") else null;
    defer if (user_row) |row| Mysql.freeRowCopy(allocator, row);
    const full_user: []const u8 = if (user_row) |row| (row[0] orelse "") else "";

    var hostname_buffer: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname: []const u8 = std.posix.gethostname(&hostname_buffer) catch "";

    return Prompt.render(allocator, format, .{
        .connection = context.repl.connection,
        .full_user = full_user,
        .host_info = db.hostInfo(),
        .hostname = hostname,
        .port = db.port,
        .socket = db.socket,
        .database = db.database,
        .server_name = db.serverName(),
        .server_version = db.serverVersion(),
        .delimiter = delimiter,
    }, &context.repl.prompt.counter, Prompt.clockNow());
}

fn interactivePrompt(context: *ReplContext, scanner: *const Batch.Scanner) ![:0]u8 {
    const allocator = context.db.allocator;
    return switch (scanner.promptKind()) {
        .main => try mainPrompt(context, scanner.delimiterText()),
        .continuation => try allocator.dupeSentinel(u8, "    -> ", 0),
        .single_quote => try allocator.dupeSentinel(u8, "    '> ", 0),
        .double_quote => try allocator.dupeSentinel(u8, "    \"> ", 0),
        .backtick => try allocator.dupeSentinel(u8, "    `> ", 0),
        .block_comment => try allocator.dupeSentinel(u8, "   /*> ", 0),
    };
}

fn renderConnectionBanner(
    stdout: *std.Io.Writer,
    server_name: []const u8,
    connection_id: u64,
    server_version: []const u8,
    client_info: []const u8,
) !void {
    const display_server_name = if (server_name.len == 0) "MySQL" else server_name;
    try stdout.print(
        \\Welcome to thysql.  Commands end with ; or \g.
        \\Your {s} connection id is {}
        \\Server version: {s}
        \\Client library version: {s}
        \\
        \\
    , .{ display_server_name, connection_id, server_version, client_info });
    try stdout.flush();
}

fn appendHistoryChar(entry: *std.ArrayList(u8), allocator: Allocator, byte: u8, in_string: *u8, escaped: *bool) !void {
    switch (byte) {
        '\n' => try entry.append(allocator, if (in_string.* == 0) ' ' else '\n'),
        '\\' => {
            try entry.append(allocator, byte);
            if (in_string.* != 0) {
                escaped.* = !escaped.*;
            }
        },
        '\'', '"', '`' => {
            if (escaped.*) {
                escaped.* = false;
            } else if (in_string.* == 0) {
                in_string.* = byte;
            } else if (in_string.* == byte) {
                in_string.* = 0;
            }
            try entry.append(allocator, byte);
        },
        else => {
            escaped.* = false;
            try entry.append(allocator, byte);
        },
    }
}

/// Formats a statement for the history. It ends with the delimiter in effect, so recalling it still runs.
fn formatHistoryEntry(allocator: Allocator, query: Batch.Query, delimiter: []const u8) ![:0]u8 {
    var entry: std.ArrayList(u8) = .empty;
    errdefer entry.deinit(allocator);

    var in_string: u8 = 0;
    var escaped = false;
    for (query.sql) |byte| {
        try appendHistoryChar(&entry, allocator, byte, &in_string, &escaped);
    }
    if (!try query.appendTerminator(allocator, &entry)) {
        try entry.appendSlice(allocator, delimiter);
    }

    return try entry.toOwnedSliceSentinel(allocator, 0);
}

fn addQueryToHistory(allocator: Allocator, query: Batch.Query, delimiter: []const u8, readline: *Readline.Session, ignore: *const Readline.Ignore) !void {
    if (query.sql.len == 0) {
        return;
    }

    const entry = try formatHistoryEntry(allocator, query, delimiter);
    defer allocator.free(entry);
    readline.addHistory(ignore, entry);
}

fn rememberLastQuery(allocator: Allocator, last_query: *std.ArrayList(u8), query: Batch.Query) !void {
    if (query.sql.len == 0) {
        return;
    }

    last_query.clearRetainingCapacity();
    try last_query.appendSlice(allocator, query.sql);
    _ = try query.appendTerminator(allocator, last_query);
}

fn editorInitialQuery(scanner: *const Batch.Scanner, last_query: *const std.ArrayList(u8)) []const u8 {
    return if (scanner.buffer.items.len == 0 and last_query.items.len != 0)
        last_query.items
    else
        scanner.buffer.items;
}

fn isEditCommand(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    return std.mem.eql(u8, trimmed, "\\e") or
        std.ascii.eqlIgnoreCase(trimmed, "edit") or
        std.ascii.eqlIgnoreCase(trimmed, "edit;");
}

fn isClearCommand(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    return std.mem.eql(u8, trimmed, "\\c") or
        std.ascii.eqlIgnoreCase(trimmed, "clear") or
        std.ascii.eqlIgnoreCase(trimmed, "clear;");
}

fn tempSqlPath(allocator: Allocator, io: std.Io, env: *const std.process.Environ.Map) ![]u8 {
    const tmp_dir = envValue(env, "TMPDIR") orelse "/tmp";
    const timestamp = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    const filename = try std.fmt.allocPrint(allocator, "thysql-{}-{}.sql", .{ std.c.getpid(), timestamp });
    defer allocator.free(filename);
    return try std.fs.path.join(allocator, &.{ tmp_dir, filename });
}

fn appendEditorArgv(allocator: Allocator, argv: *std.ArrayList([]const u8), editor: []const u8, path: []const u8) !void {
    var parts = std.mem.tokenizeAny(u8, editor, " \t\r\n");
    while (parts.next()) |part| {
        try argv.append(allocator, part);
    }
    try argv.append(allocator, path);
}

fn editorCommand(env: *const std.process.Environ.Map) []const u8 {
    if (envValue(env, "EDITOR")) |editor| {
        if (std.mem.trim(u8, editor, " \t\r\n").len != 0) {
            return editor;
        }
    }
    if (envValue(env, "VISUAL")) |visual| {
        if (std.mem.trim(u8, visual, " \t\r\n").len != 0) {
            return visual;
        }
    }
    return "vi";
}

fn trimRightBytes(input: []const u8, values: []const u8) []const u8 {
    var end = input.len;
    while (end > 0 and std.mem.indexOfScalar(u8, values, input[end - 1]) != null) {
        end -= 1;
    }
    return input[0..end];
}

fn openEditorForQuery(
    allocator: Allocator,
    io: std.Io,
    stderr: *std.Io.Writer,
    env: *const std.process.Environ.Map,
    query: []const u8,
) !?[]u8 {
    const editor = editorCommand(env);
    const path = try tempSqlPath(allocator, io, env);
    defer allocator.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = path,
        .data = query,
        .flags = .{ .exclusive = true },
    });

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try appendEditorArgv(allocator, &argv, editor, path);

    var child_env = try ChildEnvironment.filteredCopy(allocator, env);
    defer child_env.deinit();
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .environ_map = &child_env,
    }) catch |err| {
        try stderr.print("Editor command failed: {s}: {}\n", .{ editor, err });
        return null;
    };

    const term = child.wait(io) catch |err| {
        try stderr.print("Editor command failed: {s}: {}\n", .{ editor, err });
        return null;
    };
    switch (term) {
        .exited => |code| if (code != 0) {
            try stderr.print("Editor command exited with status {}: {s}\n", .{ code, editor });
            return null;
        },
        .signal => |signal| {
            try stderr.print("Editor command terminated by signal {}: {s}\n", .{ signal, editor });
            return null;
        },
        .stopped => |signal| {
            try stderr.print("Editor command stopped by signal {}: {s}\n", .{ signal, editor });
            return null;
        },
        .unknown => |status| {
            try stderr.print("Editor command failed with status {}: {s}\n", .{ status, editor });
            return null;
        },
    }

    return try std.Io.Dir.readFileAlloc(.cwd(), io, path, allocator, .limited(16 * 1024 * 1024));
}

/// What the REPL needs to run a statement typed at the prompt.
const ReplContext = struct {
    db: *Mysql.DB,
    io: std.Io,
    options: *const Options.Options,
    switcher: *ConnectionSwitch,
    scanner: *Batch.Scanner,
    last_query: *std.ArrayList(u8),
    /// Batch state for statements typed at the prompt. It carries the force flag and `source` depth.
    session: Batch.Session,
    client: *Client,
    repl: Repl,
    readline: *Readline.Session,
    /// Reports use the real terminal writer, so redirected output never contains OSC 7577.
    resume_enabled: bool = false,
    /// What the next line read starts with, as `\f` leaves it. Owned; the read takes it.
    next_line: ?[]u8 = null,
};

fn reportResume(context: *ReplContext) void {
    const env = context.switcher.env;
    if (!context.resume_enabled) return;

    var arena = std.heap.ArenaAllocator.init(context.db.allocator);
    defer arena.deinit();
    const executable = std.process.executablePathAlloc(context.io, arena.allocator()) catch null;
    const cwd = std.process.currentPathAlloc(context.io, arena.allocator()) catch {
        clearResume(context);
        return;
    };
    if (executable) |path| {
        const argv = resumeArguments(arena.allocator(), path, context.db, context.switcher.supplier.?, context.scanner.delimiterText()) catch null;
        if (argv) |resume_argv| {
            ProgramResume.report(context.db.allocator, env, context.readline.stdout, @intCast(std.c.getpid()), unixTime(context.io), resume_argv, cwd);
            return;
        }
    }
    clearResume(context);
}

fn clearResume(context: *ReplContext) void {
    if (!context.resume_enabled) return;
    ProgramResume.clear(context.db.allocator, context.switcher.env, context.readline.stdout, @intCast(std.c.getpid()), unixTime(context.io));
}

fn reportResumeCallback(opaque_context: ?*anyopaque) void {
    const context: *ReplContext = @ptrCast(@alignCast(opaque_context.?));
    reportResume(context);
}

/// Runs one statement typed at the prompt. Errors are printed, and the REPL keeps going.
/// Statements from a sourced file are run, but they are not added to history.
fn executeReplQuery(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, query: Batch.Query) !bool {
    const allocator = context.db.allocator;
    const command = ClientCommand.parse(query.sql);
    // Sourced input can switch targets before running a long subsequent statement.
    // Publish each completed statement, while quit leaves clearing to readOneLine.
    defer if (command == null or command.?.kind != .quit) reportResume(context);
    if (context.session.depth == 0) {
        if (command == null) {
            try rememberLastQuery(allocator, context.last_query, query);
        }
        try addQueryToHistory(allocator, query, context.scanner.delimiterText(), context.readline, context.repl.history_ignore);
    }
    if (command) |client_command| {
        return try runClientCommand(context.client, context.db, stdout, stdout, null, &context.repl, context.scanner.delimiterText(), context.switcher, client_command);
    }
    if (query.terminator == .watch) {
        return try watchStatement(context, stdout, stderr, query);
    }
    return try executeQuery(context, stdout, stderr, query);
}

/// A statement ended with `\L [s]`: watches it as `\watch [s]` does. Only a statement typed at the
/// prompt is watched, since a sourced file would stop there until Ctrl-C.
fn watchStatement(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, query: Batch.Query) !bool {
    if (context.session.depth != 0) {
        try stdout.writeAll("ERROR: \\L works only on a statement typed at the prompt.\n");
        return false;
    }
    const interval_ns = ClientCommand.watchInterval(query.watch_arg) orelse {
        try stdout.writeAll(ClientCommand.watch_terminator_usage);
        return false;
    };
    try watchTool(context, stdout, stderr, query, interval_ns);
    return true;
}

fn feedInteractiveInput(
    context: *ReplContext,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    input: []const u8,
    append_newline_if_pending: bool,
) !void {
    const scanner = context.scanner;
    const session = &context.session;
    var completed_statement = false;
    for (input) |byte| {
        if (try scanner.feed(context.db.allocator, byte)) {
            completed_statement = true;
            _ = try Batch.runStatement(session, scanner, 0, stdout, stderr, context, executeReplQuery);
        }
    }

    if (append_newline_if_pending and (!completed_statement or scanner.pendingQuery().sql.len != 0)) {
        // The newline ends a client command line such as `delimiter $$`.
        if (try scanner.feed(context.db.allocator, '\n')) {
            _ = try Batch.runStatement(session, scanner, 0, stdout, stderr, context, executeReplQuery);
        }
    }
    if (scanner.pendingQuery().sql.len == 0) {
        scanner.reset();
    }
}

fn readOneLine(
    context: *ReplContext,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    env: *const std.process.Environ.Map,
) !bool {
    const db = context.db;
    const io = context.io;
    const scanner = context.scanner;
    const last_query = context.last_query;
    const prompt = try interactivePrompt(context, scanner);
    defer db.allocator.free(prompt);

    const initial = context.next_line;
    context.next_line = null;
    defer if (initial) |text| db.allocator.free(text);
    const line = switch (try context.readline.one(prompt, context.scanner, initial orelse "")) {
        .line => |text| text,
        .cancelled => {
            // Ctrl-C drops the whole pending statement, as \c does, so the next prompt is the primary one.
            scanner.reset();
            return false;
        },
        .eof => {
            if (std.Io.File.stdin().isTty(io) catch false) {
                clearResume(context);
            }
            return true;
        },
    };
    defer db.allocator.free(line);
    context.client.echoInput(prompt, line);
    if (isClearCommand(line)) {
        scanner.reset();
        return false;
    }
    if (isEditCommand(line)) {
        const edited = try openEditorForQuery(db.allocator, io, stderr, env, editorInitialQuery(scanner, last_query));
        if (edited) |contents| {
            defer db.allocator.free(contents);
            try scanner.replacePending(db.allocator, trimRightBytes(contents, "\r\n"));
        }
        return false;
    }
    if (line.len == 0 and scanner.pendingQuery().sql.len == 0) {
        return false;
    }

    // A statement tool on its own line acts on the pending statement, else the last one. Inside a
    // quoted literal or a block comment the line belongs to the SQL.
    switch (scanner.promptKind()) {
        .main, .continuation => if (ClientCommand.parseTool(line)) |parsed| {
            switch (parsed) {
                .invalid => |message| try stdout.writeAll(message),
                .tool => |tool| try runTool(context, stdout, stderr, tool),
            }
            try stdout.flush();
            return false;
        },
        else => {},
    }

    // A client command at the start of a line runs at once, without a delimiter, as in mysql.cc.
    if (scanner.atStatementStart() and std.mem.indexOf(u8, line, scanner.delimiterText()) == null) {
        if (ClientCommand.parse(line)) |command| {
            _ = runClientCommand(context.client, db, stdout, stdout, null, &context.repl, scanner.delimiterText(), context.switcher, command) catch |err| switch (err) {
                error.ClientQuit => {
                    clearResume(context);
                    return true;
                },
                error.AuthRefreshStopsInput => {
                    scanner.reset();
                    try stdout.flush();
                    return false;
                },
                else => return err,
            };
            try stdout.flush();
            return false;
        }
    }

    feedInteractiveInput(context, stdout, stderr, line, true) catch |err| switch (err) {
        error.ClientQuit => {
            clearResume(context);
            return true;
        },
        // Unwind sourced files (even with --force) and discard the rest of this input.
        error.AuthRefreshStopsInput => scanner.reset(),
        else => return err,
    };
    try stdout.flush();
    return false;
}

/// The statement a tool acts on: the pending one, else the last one submitted. `text` is owned,
/// and holds the statement with its `\G`, `\J` or `\L [s]`, if it has one.
const ToolTarget = struct {
    text: []u8,
    /// True when the statement was pending. It has been taken out of the scanner.
    pending: bool,

    fn query(self: *const ToolTarget) Batch.Query {
        return Batch.parseQueryInput(self.text);
    }

    fn deinit(self: *ToolTarget, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

/// Takes the pending statement out of the scanner, so it is used exactly once, or copies the last
/// statement submitted, which keeps its `\G` or `\J`. Null when there is neither.
fn takeToolTarget(context: *ReplContext) !?ToolTarget {
    const allocator = context.db.allocator;
    const pending = context.scanner.pendingQuery();
    if (pending.sql.len != 0) {
        const text = try allocator.dupe(u8, pending.sql);
        context.scanner.reset();
        return .{ .text = text, .pending = true };
    }
    return recallLastQuery(allocator, context.last_query);
}

/// A copy of the last statement submitted, with its `\G`, `\J` or `\L [s]`. Null when there is none.
fn recallLastQuery(allocator: Allocator, last_query: *const std.ArrayList(u8)) !?ToolTarget {
    if (last_query.items.len == 0) return null;
    return .{ .text = try allocator.dupe(u8, last_query.items), .pending = false };
}

/// Runs a statement tool typed at the prompt. A pending statement that the tool runs becomes the
/// last statement and goes into the history, as one ended with the delimiter does.
fn runTool(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, tool: ClientCommand.Tool) !void {
    const allocator = context.db.allocator;
    // `\ids` with nothing pending prints the last result set again instead of running anything.
    if (tool == .ids and context.scanner.pendingQuery().sql.len == 0) {
        return idsReshow(context, stdout, stderr, tool.ids);
    }
    var target = (try takeToolTarget(context)) orelse {
        try stdout.writeAll(switch (tool) {
            .format => "No statement to format. Type one first.\n",
            .replicas, .watch, .ids => "No statement to run. Type one first.\n",
        });
        return;
    };
    defer target.deinit(allocator);
    if (target.pending and tool != .format) {
        try rememberLastQuery(allocator, context.last_query, target.query());
        try addQueryToHistory(allocator, target.query(), context.scanner.delimiterText(), context.readline, context.repl.history_ignore);
    }
    switch (tool) {
        .format => try formatTool(context, stdout, &target),
        .replicas => |attempts| try replicasTool(context, stdout, stderr, target.query(), attempts),
        .watch => |interval_ns| try watchTool(context, stdout, stderr, target.query(), interval_ns),
        .ids => |mode| try idsRun(context, stdout, stderr, target.query(), mode),
    }
}

/// `\ids` on a pending statement: runs it as if it were ended there, with UUIDs in `mode`.
fn idsRun(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, query: Batch.Query, mode: UuidDisplay.Mode) !void {
    const saved = context.repl.uuid_display;
    context.repl.uuid_display = mode;
    defer context.repl.uuid_display = saved;
    if (query.terminator == .watch) {
        _ = try watchStatement(context, stdout, stderr, query);
    } else {
        _ = try executeQuery(context, stdout, stderr, query);
    }
}

/// `\ids` with nothing pending: prints the last result set again, as it was shown but with UUIDs in
/// `mode`. Nothing runs, so the rows are the same and a write is not repeated.
fn idsReshow(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, mode: UuidDisplay.Mode) !void {
    const client = context.client;
    const kept = client.last_result orelse {
        try stdout.writeAll(if (client.last_too_large)
            "The last result set is over clipboard-max-bytes, so it was not kept to print again.\n"
        else
            "No result set to print again.\n");
        return;
    };
    const saved = context.repl.uuid_display;
    context.repl.uuid_display = mode;
    defer context.repl.uuid_display = saved;
    const shown = kept.shown;
    const render_options: Mysql.RenderOptions = .{
        .allocator = context.db.allocator,
        .column_names = context.options.showColumnNames(shown.format),
        .raw = context.options.raw,
        .stderr = stderr,
        .pretty = shown.format == .json,
    };
    Mysql.rewindResult(kept.result);
    try renderResult(client, &context.repl, shown.show_create, kept.result, shown.format, render_options, stderr, shown.elapsed_ns, shown.warnings);
}

/// `\f`: puts the statement, formatted, in the line editor for the next read. Nothing runs until
/// the user submits it, and Ctrl-C drops it.
fn formatTool(context: *ReplContext, stdout: *std.Io.Writer, target: *ToolTarget) !void {
    _ = stdout;
    const allocator = context.db.allocator;
    const text = try formatToolText(allocator, target, context.scanner.delimiterText(), context.repl.syntax.lexer);
    if (context.next_line) |old| allocator.free(old);
    context.next_line = text;
}

/// The text `\f` puts in the line editor. A recalled statement ends with its `\G`, `\J` or
/// `\L [s]`, else with `delimiter`, so Enter alone runs it again. A pending one gets no terminator:
/// the user ends it as usual, once it is edited.
fn formatToolText(allocator: Allocator, target: *const ToolTarget, delimiter: []const u8, lexer: SqlLexer.Options) ![]u8 {
    const query = target.query();
    if (target.pending) return SqlFormat.editableText(allocator, query.sql, lexer, null);
    var terminator: std.ArrayList(u8) = .empty;
    defer terminator.deinit(allocator);
    if (!try query.appendTerminator(allocator, &terminator)) {
        try terminator.appendSlice(allocator, delimiter);
    }
    return SqlFormat.editableText(allocator, query.sql, lexer, terminator.items);
}

/// `\replicas N`: runs the statement once per backend that `attempts` fresh connections reach.
/// Each attempt has its own connection, so the main session is untouched. Ctrl-C goes to the
/// sample for the whole run, including while a connection opens.
fn replicasTool(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, query: Batch.Query, attempts: u32) !void {
    const allocator = context.db.allocator;
    var sample_query: SampleQuery = .{ .context = context, .stderr = stderr, .query = query };
    var runner: Replicas.Live = .{
        .main = context.db,
        .query = .{ .ctx = &sample_query, .runFn = SampleQuery.run },
        .interrupt = &replica_interrupt,
    };
    // Ctrl-C is left to the interrupt worker's thread. On this one it would break a TLS read at
    // once, before the worker could stop the statement on its backend. This is pthread_sigmask,
    // because sigprocmask blocks the signal in every thread on macOS.
    var sigint_set = std.posix.sigemptyset();
    std.posix.sigaddset(&sigint_set, .INT);
    var old_mask: std.posix.sigset_t = undefined;
    _ = std.c.pthread_sigmask(std.posix.SIG.BLOCK, &sigint_set, &old_mask);
    defer {
        var unused: std.posix.sigset_t = undefined;
        _ = std.c.pthread_sigmask(std.posix.SIG.SETMASK, &old_mask, &unused);
    }
    replica_interrupt.begin(context.io, allocator, context.db);
    defer replica_interrupt.end();
    beginInterruptibleQuery();
    defer endInterruptibleQuery();
    _ = try Replicas.sample(allocator, &runner, stdout, attempts);
}

/// Runs a statement once on a `\replicas` connection and renders it as `executeQuery` does. It does
/// not reconnect, which could reach another backend, and `\y` does not keep the result, because its
/// connection closes next.
const SampleQuery = struct {
    context: *ReplContext,
    stderr: *std.Io.Writer,
    query: Batch.Query,

    fn run(ctx: *anyopaque, db: *Mysql.DB, stdout: *std.Io.Writer) anyerror!bool {
        const self: *SampleQuery = @ptrCast(@alignCast(ctx));
        const context = self.context;
        const sql = self.query.sql;
        const start = std.Io.Clock.Timestamp.now(context.io, .awake);
        var exec_result = db.exec(sql) catch |err| switch (err) {
            Mysql.DBError.ExecError, Mysql.DBError.StoreResultError => {
                try db.renderLastError(stdout);
                try context.repl.syntax.explainError(stdout, sql, db.lastErrno(), db.lastErrorMessage(), context.repl.names, diagnosticDisplay(&context.repl));
                try context.client.afterStatement(db, stdout, 0, db.lastErrno());
                return false;
            },
            else => return err,
        };

        const format = replFormat(context.options, self.query);
        const render_options: Mysql.RenderOptions = .{
            .allocator = db.allocator,
            .column_names = context.options.showColumnNames(format),
            .raw = context.options.raw,
            .stderr = self.stderr,
            .pretty = format == .json,
        };
        var warnings: u32 = 0;
        while (true) {
            const elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(context.io, .awake)).raw.nanoseconds;
            switch (exec_result) {
                .result => |result| {
                    defer Mysql.freeResult(result);
                    warnings = db.warningCount();
                    try renderResult(context.client, &context.repl, isShowCreate(&context.repl, sql), result, format, render_options, self.stderr, elapsed_ns, warnings);
                },
                .ok => |ok| {
                    warnings = ok.warnings;
                    try Mysql.render_ok_timed(stdout, ok, elapsed_ns);
                },
            }
            exec_result = (db.nextResult() catch |err| switch (err) {
                Mysql.DBError.ExecError, Mysql.DBError.StoreResultError => {
                    const error_code = db.lastErrno();
                    try db.renderLastError(stdout);
                    try context.client.afterStatement(db, stdout, warnings, error_code);
                    return false;
                },
                else => return err,
            }) orelse break;
        }
        try context.client.afterStatement(db, stdout, warnings, 0);
        return true;
    }
};

/// `\watch [seconds]`: runs the statement now and again `interval_ns` after each run ends, and
/// prints the result whenever it changes.
fn watchTool(context: *ReplContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, query: Batch.Query, interval_ns: u64) !void {
    var runner: WatchRunner = .{ .context = context, .stdout = stdout, .stderr = stderr, .query = query };
    defer runner.discard();
    Watch.begin();
    defer Watch.end();
    try Watch.run(&runner, interval_ns);
}

/// Runs `\watch` polls on the session, for `Watch.run`. A poll that fails prints its error as a
/// statement does, and a lost connection is reconnected, without running the statement again, so
/// the prompt that follows works.
const WatchRunner = struct {
    context: *ReplContext,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    query: Batch.Query,
    poll_results: Watch.Poll = .{},
    elapsed_ns: i96 = 0,

    pub fn poll(self: *WatchRunner) !?u64 {
        const db = self.context.db;
        const start = std.Io.Clock.Timestamp.now(self.context.io, .awake);
        beginInterruptibleQuery();
        defer endInterruptibleQuery();
        self.poll_results.collect(db.allocator, db, self.query.sql) catch |err| switch (err) {
            Mysql.DBError.ExecError, Mysql.DBError.StoreResultError => {
                try self.fail();
                return null;
            },
            else => return err,
        };
        self.elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(self.context.io, .awake)).raw.nanoseconds;
        return self.poll_results.fingerprint();
    }

    fn fail(self: *WatchRunner) !void {
        const db = self.context.db;
        const error_code = db.lastErrno();
        try db.renderLastError(self.stdout);
        try self.context.repl.syntax.explainError(self.stdout, self.query.sql, error_code, db.lastErrorMessage(), self.context.repl.names, diagnosticDisplay(&self.context.repl));
        try self.context.client.afterStatement(db, self.stdout, 0, error_code);
        // As after a typed statement, but the statement does not run again: the watch has ended.
        if (canRefreshAuth(db, &self.context.repl)) {
            _ = try refreshAuthSession(db, self.stdout, &self.context.repl);
        } else if (canReconnect(db, &self.context.repl)) {
            _ = try reconnectSession(db, self.stdout, &self.context.repl);
        }
    }

    pub fn now(self: *WatchRunner) i96 {
        return std.Io.Clock.Timestamp.now(self.context.io, .awake).raw.nanoseconds;
    }

    /// Renders the poll as `executeQuery` renders a statement, in the statement's format, after a
    /// line with the time and the time since the last change.
    pub fn show(self: *WatchRunner, since_ns: ?u64) !void {
        try Watch.writeStamp(self.stdout, Prompt.clockNow(), since_ns);
        const client = self.context.client;
        const db = self.context.db;
        const format = replFormat(self.context.options, self.query);
        const render_options: Mysql.RenderOptions = .{
            .allocator = db.allocator,
            .column_names = self.context.options.showColumnNames(format),
            .raw = self.context.options.raw,
            .stderr = self.stderr,
            .pretty = format == .json,
        };
        for (self.poll_results.items.items) |*item| switch (item.*) {
            .result => |*stored| {
                const result = stored.result.?;
                // `yank` keeps the last result set shown, which then belongs to the client.
                const show_create = isShowCreate(&self.context.repl, self.query.sql);
                if (client.keepResult(result, .{ .format = format, .show_create = show_create, .elapsed_ns = self.elapsed_ns, .warnings = stored.warnings })) stored.result = null;
                try renderResult(client, &self.context.repl, show_create, result, format, render_options, self.stderr, self.elapsed_ns, stored.warnings);
            },
            .ok => |ok| try Mysql.render_ok_timed(self.stdout, ok, self.elapsed_ns),
        };
        try client.afterStatement(db, self.stdout, self.poll_results.lastWarnings(), 0);
        try self.stdout.flush();
    }

    pub fn discard(self: *WatchRunner) void {
        self.poll_results.deinit(self.context.db.allocator);
    }

    pub fn interrupted(_: *WatchRunner) bool {
        return Watch.interrupted();
    }

    pub fn wait(self: *WatchRunner, interval_ns: u64) bool {
        return Watch.wait(self.context.io, interval_ns);
    }
};

const BatchContext = struct {
    db: *Mysql.DB,
    options: *const Options.Options,
    stdin_is_tty: bool,
    client: *Client,
    switcher: *ConnectionSwitch,
    /// Flush NDJSON rows as they are written. False when stdout is a regular file.
    flush_rows: bool,
    /// Shared by every statement in the run: CSV puts a blank line before each result set after the first.
    csv_started: *bool,
};

/// Runs one batch statement. Results go to stdout, and errors go to stderr
/// with the statement's line number. Returns false on error.
fn executeBatchQuery(context: BatchContext, stdout: *std.Io.Writer, stderr: *std.Io.Writer, query: Batch.Query) !bool {
    const db = context.db;
    if (query.sql.len == 0) {
        return true;
    }

    if (ClientCommand.parse(query.sql)) |command| {
        return try runClientCommand(context.client, db, stdout, stderr, query.line, null, context.options.delimiter, context.switcher, command);
    }
    if (query.terminator == .watch) {
        try stderr.print("ERROR: \\L works only at the interactive prompt at line {d}\n", .{query.line});
        return false;
    }

    var exec_result = db.exec(query.sql) catch |err| {
        switch (err) {
            Mysql.DBError.ExecError, Mysql.DBError.StoreResultError => {
                const error_code = db.lastErrno();
                try db.renderLastErrorAt(stderr, query.line);
                try context.client.afterStatement(db, stdout, 0, error_code);
                return false;
            },
            else => return err,
        }
    };

    const format = context.options.resultFormat(context.stdin_is_tty, query.terminator.format());
    const render_options: Mysql.RenderOptions = .{
        .allocator = db.allocator,
        .column_names = context.options.showColumnNames(format),
        .raw = context.options.raw,
        .stderr = stderr,
        .flush_rows = context.flush_rows,
    };
    var warnings: u32 = 0;
    while (true) {
        switch (exec_result) {
            .result => |result| {
                defer Mysql.freeResult(result);
                warnings = db.warningCount();
                try Mysql.render_script_result(stdout, result, format, render_options, context.csv_started);
            },
            .ok => |ok| warnings = ok.warnings,
        }

        exec_result = (db.nextResult() catch |err| {
            switch (err) {
                Mysql.DBError.ExecError, Mysql.DBError.StoreResultError => {
                    const error_code = db.lastErrno();
                    try db.renderLastErrorAt(stderr, query.line);
                    try context.client.afterStatement(db, stdout, warnings, error_code);
                    return false;
                },
                else => return err,
            }
        }) orelse break;
    }

    try context.client.afterStatement(db, stdout, warnings, 0);
    return true;
}

fn runBatch(
    io: std.Io,
    stdin: std.Io.File,
    stdin_is_tty: bool,
    stderr_is_tty: bool,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    db: *Mysql.DB,
    options: *const Options.Options,
    client: *Client,
    switcher: *ConnectionSwitch,
) !u8 {
    var stdin_buffer: [8192]u8 = undefined;
    var stdin_reader = stdin.reader(io, &stdin_buffer);
    var execute_reader: std.Io.Reader = undefined;
    var input: *std.Io.Reader = &stdin_reader.interface;
    var run_options = Batch.RunOptions{ .force = options.force, .delimiter = options.delimiter, .io = io };

    if (options.executeText()) |text| {
        execute_reader = std.Io.Reader.fixed(text);
        input = &execute_reader;
    } else {
        run_options.progress_total = Batch.stdinProgressTotal(stdin, io);
        run_options.show_progress = stderr_is_tty;
    }

    // Rows reach a pipe or terminal as they are written. A regular file gets them at the end.
    const stdout_stat = std.Io.File.stdout().stat(io) catch null;
    var csv_started = false;
    const context = BatchContext{
        .db = db,
        .options = options,
        .stdin_is_tty = stdin_is_tty,
        .client = client,
        .switcher = switcher,
        .flush_rows = if (stdout_stat) |stat| stat.kind != .file else true,
        .csv_started = &csv_started,
    };
    // `quit` ends the input with success, as in mysql.cc.
    return Batch.run(db.allocator, input, stdout, stderr, run_options, context, executeBatchQuery) catch |err| switch (err) {
        error.ClientQuit => 0,
        else => return err,
    };
}

pub fn runREPL(
    allocator: Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    process_args: std.process.Args,
    env: *const std.process.Environ.Map,
) !u8 {
    var args_iter = try std.process.Args.Iterator.initAllocator(process_args, allocator);
    defer args_iter.deinit();

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    while (args_iter.next()) |arg| {
        try args.append(allocator, arg);
    }

    if (args.items.len > 1 and std.mem.eql(u8, args.items[1], "complete")) {
        return try Completion.run(allocator, io, stdout, stderr, args.items, env);
    }
    if (args.items.len > 1 and std.mem.eql(u8, args.items[1], "keychain")) {
        return try KeychainCommand.run(allocator, io, stdout, stderr, args.items, env);
    }
    if (args.items.len > 1 and std.mem.eql(u8, args.items[1], "completion")) {
        return try CompletionScript.run(stdout, stderr, args.items);
    }

    // Option files come before the command line, as in mysql.cc's load_defaults.
    var loaded = OptionFile.load(allocator, io, env, args.items, stderr) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.OptionFileFailed => return 1,
    };
    defer loaded.deinit();
    const stdin = std.Io.File.stdin();
    const stdin_is_tty = try stdin.isTty(io);
    const stderr_is_tty = try std.Io.File.stderr().isTty(io);
    // The connection tag is coloured only on a terminal, and NO_COLOR, when set, turns colour off.
    const stdout_is_tty = try std.Io.File.stdout().isTty(io);
    const no_color = envValue(env, "NO_COLOR") orelse "";
    const use_color = stdout_is_tty and no_color.len == 0;

    // -C adds the saved connection's settings after the option files, so the connection wins. The
    // switcher keeps that connection for `\C`, which replaces it.
    var switcher: ConnectionSwitch = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .stderr = stderr,
        .stdin_is_tty = stdin_is_tty,
        .stdout = stdout,
        .use_color = use_color,
        .args = args.items,
        .first = loaded.next,
        .base = loaded.settings,
        .selection = Connections.select(allocator, io, env, stderr, args.items, loaded.next, loaded.settings) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ConnectionFailed => return 1,
        },
    };
    defer switcher.deinit();
    if (loaded.print_defaults) {
        try OptionFile.renderPrintDefaults(stdout, args.items[0], switcher.selection.settings, args.items[loaded.next..]);
        try stdout.flush();
        return 0;
    }

    var options = Options.parseWithSettings(allocator, args.items, loaded.next, env, switcher.selection.settings) catch |err| {
        try Options.renderError(stderr, err);
        try Options.renderUsage(stderr);
        return 1;
    };
    defer options.deinit(allocator);
    options.connection = switcher.selection.name();

    if (options.show_help) {
        try Options.renderUsage(stdout);
        try stdout.flush();
        return 0;
    }
    if (options.show_version) {
        try renderVersion(stdout);
        return 0;
    }

    // --theme wins over the connection's theme, which wins over the config file's theme.
    const config = ConfigFile.load(allocator, io, env, stderr) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ConfigFailed => return 1,
    };
    switcher.file_theme = config.theme;
    const theme_choice = Theme.effective(options.theme, switcher.selection.theme(), config.theme);

    // The password is fetched on every connect. A prompt is asked once, here, and kept for reconnects.
    const supplier = try newSupplier(&switcher, &options);
    switcher.supplier = supplier;
    supplier.prime() catch |err| switch (err) {
        error.NeedsPrompt => {
            try stderr.print("Cannot prompt for a password while reading SQL from stdin; use MYSQL_PWD.\n", .{});
            return 1;
        },
        else => return err,
    };

    var db = Mysql.DB.init(allocator, connectInfo(&options, passwordProvider(supplier))) catch |err| switch (err) {
        // connect() has already printed the server's error message.
        error.ConnectError => return 1,
        // The password source has printed its error message.
        error.PasswordFailed => return 1,
        else => return err,
    };
    defer db.close();

    var client = Client.init(allocator, io, stdout, options.isBatch(stdin_is_tty));
    client.environment = env;
    defer client.deinit();
    client.show_warnings = options.show_warnings;

    if (options.isBatch(stdin_is_tty)) {
        return try runBatch(io, stdin, stdin_is_tty, stderr_is_tty, stdout, stderr, &db, &options, &client, &switcher);
    }

    // The parser warms up on its own thread while the names load. It follows the server's version and sql_mode.
    var syntax = Syntax.init(allocator, options.parser);
    defer syntax.deinit();
    try syntax.refresh(&db);

    // The pager and the tee file are for interactive use only, as in mysql.cc.
    try client.configurePager(options.pager, env.get("PAGER"));
    client.configureClipboard(&options, env);
    if (options.tee) |path| {
        try client.cmdTee(stdout, path);
    }

    // Everything the REPL prints goes through this, so the tee file gets a copy.
    var repl_out = Client.Mirror.init(stdout, &client);
    const out = repl_out.writer();

    // The prompt comes from --prompt, else MYSQL_PS1, else the built-in connection prompt.
    var names = SqlCompletion.Names.init(allocator);
    defer names.deinit();
    var prompt_state = try Prompt.State.init(allocator, env.get("MYSQL_PS1"), options.prompt);
    defer prompt_state.deinit();
    var history_ignore = try Readline.Ignore.init(allocator, env.get("MYSQL_HISTIGNORE"));
    defer history_ignore.deinit();
    var repl: Repl = .{
        .names = &names,
        .prompt = &prompt_state,
        .history_ignore = &history_ignore,
        .auto_rehash = options.auto_rehash,
        .reconnect = options.reconnect,
        .silent = options.silent > 0,
        .syntax = &syntax,
        .connection = options.connection orelse "",
        .connection_color = switcher.selection.promptColor(),
        .use_color = use_color,
        .theme = themeFor(&switcher, theme_choice),
        .uuid_display = if (stdout_is_tty) options.uuid_display else .full,
        .stdout_is_tty = stdout_is_tty,
    };

    // The line editor draws on stdout directly, not through the tee Mirror: its redraws are terminal
    // control, and `Client.echoInput` already copies each prompt and line to the tee file in plain text.
    const readline = try Readline.Session.setup(allocator, io, env, stdout, &names, &syntax, repl.theme);
    defer readline.deinit();
    repl.readline = readline;
    // Names load before the banner, as mysql.cc does at connect.
    try loadNames(&repl, &db, out, true);
    try renderConnectionBanner(out, db.serverName(), db.connectionId(), db.serverVersion(), Mysql.clientInfo());

    var interrupt_worker = QueryInterruptWorker{ .db = &db };
    try interrupt_worker.start();
    defer interrupt_worker.stop();

    var interactive_scanner: Batch.Scanner = .{};
    defer interactive_scanner.deinit(allocator);
    try interactive_scanner.setDelimiter(options.delimiter);
    var last_query: std.ArrayList(u8) = .empty;
    defer last_query.deinit(allocator);
    var context = ReplContext{
        .db = &db,
        .io = io,
        .options = &options,
        .switcher = &switcher,
        .scanner = &interactive_scanner,
        .last_query = &last_query,
        .session = Batch.Session.init(allocator, io, options.force),
        .client = &client,
        .repl = repl,
        .readline = readline,
        .resume_enabled = stdout_is_tty and env.get("OSC7577_TOKEN") != null,
    };
    readline.setResumeCallback(&context, reportResumeCallback);
    // The session's REPL is the one in the context, which holds a copy of `repl`. The theme is
    // applied here, so a pair starts listening for appearance changes.
    switcher.repl = &context.repl;
    applyTheme(&switcher, &context.repl, theme_choice);
    defer if (context.next_line) |text| allocator.free(text);
    while (true) {
        reportResume(&context);
        const done = try readOneLine(&context, out, stderr, env);
        if (done) {
            break;
        }
    }

    return 0;
}

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

test {
    _ = @import("keychain.zig");
    _ = @import("keychain_command.zig");
}

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}

test "use strips backticks around a database name" {
    try std.testing.expectEqualStrings("my-db", unquoteName("`my-db`"));
    try std.testing.expectEqualStrings("test", unquoteName("test"));
    try std.testing.expectEqualStrings("`", unquoteName("`"));
}

test "version line shows the build version and commit" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(std.testing.allocator, &buf);
    defer buf = writer.toArrayList();

    try writeVersion(&writer.writer, "0.1.0", "abc123", "3.4.9");
    try std.testing.expectEqualStrings("thysql 0.1.0 (abc123), client library 3.4.9\n", writer.written());
}

test "version line leaves out an empty commit" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(std.testing.allocator, &buf);
    defer buf = writer.toArrayList();

    try writeVersion(&writer.writer, "0.1.0", "", "3.4.9");
    try std.testing.expectEqualStrings("thysql 0.1.0, client library 3.4.9\n", writer.written());
}

test "connection banner shows connection and version details" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(std.testing.allocator, &buf);
    defer buf = writer.toArrayList();

    try renderConnectionBanner(&writer.writer, "MariaDB", 42, "12.3.2-MariaDB", "3.4.9");
    try std.testing.expectEqualStrings(
        \\Welcome to thysql.  Commands end with ; or \g.
        \\Your MariaDB connection id is 42
        \\Server version: 12.3.2-MariaDB
        \\Client library version: 3.4.9
        \\
        \\
    , writer.written());
}

test "history entry folds multiline query outside strings" {
    const entry = try formatHistoryEntry(std.testing.allocator, .{
        .sql = "select\n'kept\nnewline'\nfrom dual",
        .terminator = .none,
    }, ";");
    defer std.testing.allocator.free(entry);

    try std.testing.expectEqualStrings("select 'kept\nnewline' from dual;", entry);
}

test "history entry ends with the delimiter in effect" {
    const entry = try formatHistoryEntry(std.testing.allocator, .{
        .sql = "create procedure p() begin select 1; end",
        .terminator = .none,
    }, "$$");
    defer std.testing.allocator.free(entry);

    try std.testing.expectEqualStrings("create procedure p() begin select 1; end$$", entry);
}

test "history entry keeps vertical and ndjson terminators" {
    const vertical = try formatHistoryEntry(std.testing.allocator, .{
        .sql = "select 1",
        .terminator = .vertical,
    }, ";");
    defer std.testing.allocator.free(vertical);
    try std.testing.expectEqualStrings("select 1\\G", vertical);

    const ndjson = try formatHistoryEntry(std.testing.allocator, .{
        .sql = "select 1",
        .terminator = .ndjson,
    }, ";");
    defer std.testing.allocator.free(ndjson);
    try std.testing.expectEqualStrings("select 1\\J", ndjson);

    const watch = try formatHistoryEntry(std.testing.allocator, Batch.parseQueryInput("select 1 \\L 5"), ";");
    defer std.testing.allocator.free(watch);
    try std.testing.expectEqualStrings("select 1\\L 5", watch);
}

test "editor initial query prefers pending input over last query" {
    var scanner: Batch.Scanner = .{};
    defer scanner.deinit(std.testing.allocator);

    var last_query: std.ArrayList(u8) = .empty;
    defer last_query.deinit(std.testing.allocator);
    try last_query.appendSlice(std.testing.allocator, "select 1");

    try std.testing.expectEqualStrings("select 1", editorInitialQuery(&scanner, &last_query));

    try scanner.replacePending(std.testing.allocator, "select 2");
    try std.testing.expectEqualStrings("select 2", editorInitialQuery(&scanner, &last_query));
}

test "\\f recalls a statement with the active delimiter, or with its \\G" {
    const allocator = std.testing.allocator;
    var scanner: Batch.Scanner = .{};
    defer scanner.deinit(allocator);
    try scanner.setDelimiter("$$");
    var last_query: std.ArrayList(u8) = .empty;
    defer last_query.deinit(allocator);

    try rememberLastQuery(allocator, &last_query, .{ .sql = "select a from t where b = 1", .terminator = .none });
    var recalled = (try recallLastQuery(allocator, &last_query)).?;
    defer recalled.deinit(allocator);
    const text = try formatToolText(allocator, &recalled, scanner.delimiterText(), .{});
    defer allocator.free(text);
    try std.testing.expectEqualStrings("select a\nfrom t\nwhere b = 1$$", text);

    try rememberLastQuery(allocator, &last_query, .{ .sql = "select a from t", .terminator = .vertical });
    var vertical = (try recallLastQuery(allocator, &last_query)).?;
    defer vertical.deinit(allocator);
    const vertical_text = try formatToolText(allocator, &vertical, scanner.delimiterText(), .{});
    defer allocator.free(vertical_text);
    try std.testing.expectEqualStrings("select a\nfrom t\\G", vertical_text);

    try rememberLastQuery(allocator, &last_query, Batch.parseQueryInput("select a from t \\L 0.5"));
    try std.testing.expectEqualStrings("select a from t\\L 0.5", last_query.items);
    var watched = (try recallLastQuery(allocator, &last_query)).?;
    defer watched.deinit(allocator);
    try std.testing.expectEqualStrings("0.5", watched.query().watch_arg);
    const watched_text = try formatToolText(allocator, &watched, scanner.delimiterText(), .{});
    defer allocator.free(watched_text);
    try std.testing.expectEqualStrings("select a\nfrom t\\L 0.5", watched_text);
}

test "\\f leaves a pending statement without a terminator" {
    const allocator = std.testing.allocator;
    var target: ToolTarget = .{ .text = try allocator.dupe(u8, "select id, name from people where id = 7"), .pending = true };
    defer target.deinit(allocator);
    const text = try formatToolText(allocator, &target, ";", .{});
    defer allocator.free(text);
    try std.testing.expectEqualStrings("select id, name\nfrom people\nwhere id = 7", text);
}

test "detect edit client command" {
    try std.testing.expect(isEditCommand("\\e"));
    try std.testing.expect(isEditCommand(" edit "));
    try std.testing.expect(isEditCommand("edit;"));
    try std.testing.expect(!isEditCommand("select '\\e';"));
    try std.testing.expect(!isEditCommand("edited"));
}

test "detect clear client command" {
    try std.testing.expect(isClearCommand("\\c"));
    try std.testing.expect(isClearCommand(" clear "));
    try std.testing.expect(isClearCommand("clear;"));
    try std.testing.expect(!isClearCommand("select '\\c';"));
    try std.testing.expect(!isClearCommand("cleared"));
}

test "editor command falls back past empty environment values" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    try std.testing.expectEqualStrings("vi", editorCommand(&env));
    try env.put("EDITOR", "");
    try env.put("VISUAL", "code -w");
    try std.testing.expectEqualStrings("code -w", editorCommand(&env));
    try env.put("EDITOR", "vim -f");
    try std.testing.expectEqualStrings("vim -f", editorCommand(&env));
}

test "trim right bytes keeps leading whitespace" {
    try std.testing.expectEqualStrings("  select 1", trimRightBytes("  select 1\r\n", "\r\n"));
    try std.testing.expectEqualStrings("  \nselect 1", trimRightBytes("  \nselect 1", "\r\n"));
}

test "ctrl-c at a continuation prompt discards the pending statement" {
    // readOneLine calls scanner.reset() when the line is cancelled. The next prompt must then be the main one.
    var scanner: Batch.Scanner = .{};
    defer scanner.deinit(std.testing.allocator);

    for ("select 1") |byte| {
        _ = try scanner.feed(std.testing.allocator, byte);
    }
    try std.testing.expectEqual(Batch.Scanner.PromptKind.continuation, scanner.promptKind());

    scanner.reset();
    try std.testing.expectEqual(Batch.Scanner.PromptKind.main, scanner.promptKind());
    try std.testing.expectEqualStrings("", scanner.buffer.items);
}

test {
    _ = .{
        @import("batch.zig"),
        @import("client.zig"),
        @import("client_command.zig"),
        @import("completion.zig"),
        @import("config_file.zig"),
        @import("completion_script.zig"),
        @import("connections.zig"),
        @import("csv_output.zig"),
        @import("history_file.zig"),
        @import("json_output.zig"),
        @import("mysql.zig"),
        @import("option_file.zig"),
        @import("options.zig"),
        @import("password.zig"),
        @import("prompt.zig"),
        @import("readline.zig"),
        @import("replicas.zig"),
        @import("result_value.zig"),
        @import("sql/keywords.zig"),
        @import("sql/lexer.zig"),
        @import("sql/context.zig"),
        @import("sql/format.zig"),
        @import("sql/lexer_test.zig"),
        @import("sql/parser.zig"),
        @import("sql/semantics.zig"),
        @import("diagnostic.zig"),
        @import("server_error.zig"),
        @import("plan.zig"),
        @import("plan_labels.zig"),
        @import("program_resume.zig"),
        @import("sql_completion.zig"),
        @import("sql_highlight.zig"),
        @import("syntax.zig"),
        @import("theme.zig"),
        @import("unicode.zig"),
        @import("uuid_display.zig"),
        @import("watch.zig"),
    };
}

test "a pair theme takes the background once, and then keeps the answer" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var stderr_buffer: [256]u8 = undefined;
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    var stdout_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var switcher: ConnectionSwitch = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = &env,
        .stderr = &stderr,
        .stdin_is_tty = false,
        .args = &.{},
        .first = 1,
        .base = &.{},
        .selection = .{ .gpa = allocator, .settings = &.{} },
        .stdout = &stdout,
        .use_color = false,
    };

    // A fixed theme does not need the background, so it is not asked for.
    const fixed = Theme.parseChoice("catppuccin-latte").?;
    try std.testing.expectEqualStrings(Theme.find("catppuccin-latte").?.keyword, themeFor(&switcher, fixed).keyword);
    try std.testing.expectEqual(@as(?bool, null), switcher.dark_background);

    // Without a terminal the background is taken to be dark, and that answer is kept.
    const pair = Theme.parseChoice("light:catppuccin-latte,dark:catppuccin-mocha").?;
    try std.testing.expectEqualStrings(Theme.find("catppuccin-mocha").?.keyword, themeFor(&switcher, pair).keyword);
    try std.testing.expectEqual(@as(?bool, true), switcher.dark_background);

    // The kept answer is used for later pairs, so the terminal is not asked again.
    switcher.dark_background = false;
    try std.testing.expectEqualStrings(Theme.find("catppuccin-latte").?.keyword, themeFor(&switcher, pair).keyword);
}

test "applyTheme listens for appearance changes only for a pair with colour on" {
    const allocator = std.testing.allocator;
    var names = SqlCompletion.Names.init(allocator);
    defer names.deinit();
    var syntax = Syntax.init(allocator, false);
    defer syntax.deinit();
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const session = try Readline.Session.setup(allocator, std.testing.io, &env, &output.writer, &names, &syntax, Theme.default);
    defer session.deinit();
    var prompt_state = try Prompt.State.init(allocator, null, null);
    defer prompt_state.deinit();
    var history_ignore = try Readline.Ignore.init(allocator, null);
    defer history_ignore.deinit();
    var repl: Repl = .{
        .names = &names,
        .prompt = &prompt_state,
        .history_ignore = &history_ignore,
        .auto_rehash = false,
        .reconnect = false,
        .silent = true,
        .syntax = &syntax,
        .readline = session,
    };
    var switcher: ConnectionSwitch = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = &env,
        .stderr = &output.writer,
        .stdin_is_tty = false,
        .args = &.{},
        .first = 1,
        .base = &.{},
        .selection = .{ .gpa = allocator, .settings = &.{} },
        .stdout = &output.writer,
        .use_color = true,
        .dark_background = true,
        .repl = &repl,
    };
    const pair = Theme.parseChoice("catppuccin").?;

    // A pair listens, and starts on the dark side.
    applyTheme(&switcher, &repl, pair);
    try std.testing.expect(session.config.color_scheme != null);
    try std.testing.expectEqualStrings(Theme.find("catppuccin-mocha").?.keyword, session.config.theme.keyword);

    // A change to light picks the light side and keeps listening.
    appearanceChanged(&switcher, false);
    try std.testing.expectEqual(@as(?bool, false), switcher.dark_background);
    try std.testing.expectEqualStrings(Theme.find("catppuccin-latte").?.keyword, repl.theme.keyword);
    try std.testing.expectEqualStrings(Theme.find("catppuccin-latte").?.keyword, session.config.theme.keyword);
    try std.testing.expect(session.config.color_scheme != null);

    // A fixed theme stops listening.
    applyTheme(&switcher, &repl, .{ .fixed = "catppuccin-mocha" });
    try std.testing.expect(session.config.color_scheme == null);

    // Without colour, a pair does not listen either.
    switcher.use_color = false;
    applyTheme(&switcher, &repl, pair);
    try std.testing.expect(session.config.color_scheme == null);
}
