//! Command-line options. Every flag is one entry in `specs`; the parser maps a
//! matched entry to an `Id`, and `apply` stores its effect in `Options`.
//! To add a flag: add an `Id`, add a `Spec`, and add a case to `apply`.
//! `renderUsage` is generated from `specs`, so help stays in sync.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Batch = @import("batch.zig");
const OptionFile = @import("option_file.zig");
const Theme = @import("theme.zig");
const UuidDisplay = @import("uuid_display.zig");

pub const Error = error{
    MissingOptionValue,
    InvalidTheme,
    InvalidPort,
    InvalidDelimiter,
    TooManyDatabases,
    UnknownOption,
    UnexpectedOptionValue,
    PasswordOnCommandLine,
    InvalidProtocol,
    InvalidConnectTimeout,
    InvalidBoolValue,
    InvalidResultFormat,
    InvalidSize,
    InvalidUuidDisplay,
    DefaultsOptionMisplaced,
    OutOfMemory,
};

/// The shape of a statement's result. `table`, `tab` and `vertical` are the mysql.cc
/// formats; `ndjson` writes one JSON object per row, `json` one array per result set.
pub const ResultFormat = enum { table, tab, vertical, json, ndjson, csv };

/// How to reach the server. `default` lets the library choose: a socket for
/// host "localhost", TCP otherwise. -P selects tcp and -S selects socket.
pub const Protocol = enum { default, tcp, socket };

/// Where the password comes from. The last source set wins, as with the other options.
/// `password.fetch` turns it into the password for each connect.
pub const PasswordSource = union(enum) {
    /// MYSQL_PWD, a my.cnf `password=`, or "" for none.
    literal: []const u8,
    /// -p, or a bare `password` in an option file.
    prompt,
    /// `--auth-command`: the command prints the password, on every connect.
    command: []const u8,
    /// The keychain item for this account. Empty means the connection name, which
    /// `password.fetch` fills in.
    keychain: []const u8,
};

pub const Id = enum {
    host,
    database,
    port,
    user,
    password,
    no_password,
    socket,
    protocol,
    connect_timeout,
    connection,
    auth_command,
    keychain,
    keychain_account,
    ssl,
    skip_ssl,
    ssl_ca,
    ssl_capath,
    ssl_cert,
    ssl_key,
    ssl_cipher,
    ssl_crl,
    ssl_crlpath,
    tls_version,
    ssl_verify_server_cert,
    skip_ssl_verify_server_cert,
    execute,
    force,
    delimiter,
    batch,
    table,
    vertical,
    json,
    csv,
    result_format,
    clipboard_command,
    clipboard_format,
    clipboard_max_bytes,
    osc52_max_bytes,
    uuid_display,
    raw,
    silent,
    skip_column_names,
    column_names,
    pager,
    tee,
    show_warnings,
    prompt,
    theme,
    auto_rehash,
    no_auto_rehash,
    skip_auto_rehash,
    reconnect,
    skip_reconnect,
    no_parser,
    help,
    version,
};

pub const ArgKind = enum { none, required, optional };

pub const Group = enum { connection, execution, output, other };

pub const Spec = struct {
    id: Id,
    long: []const u8,
    short: ?u8 = null,
    arg: ArgKind = .none,
    arg_name: []const u8 = "",
    group: Group,
    help: []const u8,
};

pub const specs = [_]Spec{
    .{ .id = .host, .long = "host", .short = 'h', .arg = .required, .arg_name = "name", .group = .connection, .help = "Connect to host. Defaults to $MARIADB_HOST, $MYSQL_HOST, then localhost." },
    .{ .id = .database, .long = "database", .short = 'D', .arg = .required, .arg_name = "name", .group = .connection, .help = "Database to use." },
    .{ .id = .port, .long = "port", .short = 'P', .arg = .required, .arg_name = "#", .group = .connection, .help = "Port number. Defaults to $MYSQL_TCP_PORT, then 3306. Selects TCP." },
    .{ .id = .user, .long = "user", .short = 'u', .arg = .required, .arg_name = "name", .group = .connection, .help = "User for login. Defaults to $USER when set." },
    .{ .id = .password, .long = "password", .short = 'p', .arg = .optional, .group = .connection, .help = "Prompt for password without echoing input." },
    .{ .id = .no_password, .long = "no-password", .group = .connection, .help = "Do not use a password." },
    .{ .id = .socket, .long = "socket", .short = 'S', .arg = .required, .arg_name = "path", .group = .connection, .help = "Unix socket file to use. Selects the socket protocol." },
    .{ .id = .protocol, .long = "protocol", .arg = .required, .arg_name = "name", .group = .connection, .help = "Connection protocol: tcp or socket. Socket applies only to host localhost." },
    .{ .id = .connect_timeout, .long = "connect-timeout", .arg = .required, .arg_name = "#", .group = .connection, .help = "Seconds to wait for the connection to open. Defaults to the library's timeout." },
    .{ .id = .connection, .long = "connection", .short = 'C', .arg = .required, .arg_name = "name", .group = .connection, .help = "Connect with a saved connection from ~/.config/thysql/connections." },
    .{ .id = .auth_command, .long = "auth-command", .arg = .required, .arg_name = "command", .group = .connection, .help = "Run this shell command on every connect. It prints the password, or a JSON object of connection settings." },
    .{ .id = .keychain, .long = "keychain", .group = .connection, .help = "Get the password from the macOS keychain, for the connection name or --keychain-account." },
    .{ .id = .keychain_account, .long = "keychain-account", .arg = .required, .arg_name = "name", .group = .connection, .help = "Keychain account for the password. Defaults to the connection name." },
    .{ .id = .ssl, .long = "ssl", .arg = .optional, .group = .connection, .help = "Use TLS when the server offers it. This is the default." },
    .{ .id = .skip_ssl, .long = "skip-ssl", .group = .connection, .help = "Do not use TLS." },
    .{ .id = .ssl_ca, .long = "ssl-ca", .arg = .required, .arg_name = "file", .group = .connection, .help = "CA certificate file in PEM format. Implies --ssl." },
    .{ .id = .ssl_capath, .long = "ssl-capath", .arg = .required, .arg_name = "dir", .group = .connection, .help = "Directory of CA certificates in PEM format. Implies --ssl." },
    .{ .id = .ssl_cert, .long = "ssl-cert", .arg = .required, .arg_name = "file", .group = .connection, .help = "Client certificate file in PEM format. Implies --ssl." },
    .{ .id = .ssl_key, .long = "ssl-key", .arg = .required, .arg_name = "file", .group = .connection, .help = "Client private key file in PEM format. Implies --ssl." },
    .{ .id = .ssl_cipher, .long = "ssl-cipher", .arg = .required, .arg_name = "list", .group = .connection, .help = "TLS cipher list. Implies --ssl." },
    .{ .id = .ssl_crl, .long = "ssl-crl", .arg = .required, .arg_name = "file", .group = .connection, .help = "Certificate revocation list file. Implies --ssl." },
    .{ .id = .ssl_crlpath, .long = "ssl-crlpath", .arg = .required, .arg_name = "dir", .group = .connection, .help = "Directory of certificate revocation lists. Implies --ssl." },
    .{ .id = .tls_version, .long = "tls-version", .arg = .required, .arg_name = "list", .group = .connection, .help = "TLS protocol versions to allow, such as TLSv1.2,TLSv1.3. Implies --ssl." },
    .{ .id = .ssl_verify_server_cert, .long = "ssl-verify-server-cert", .arg = .optional, .group = .connection, .help = "Verify the server certificate. Takes 1 or 0. Verifies by default when --ssl-ca or --ssl-capath is given." },
    .{ .id = .skip_ssl_verify_server_cert, .long = "skip-ssl-verify-server-cert", .group = .connection, .help = "Do not verify the server certificate, even when a CA is given." },
    .{ .id = .execute, .long = "execute", .short = 'e', .arg = .required, .arg_name = "sql", .group = .execution, .help = "Run the statements and exit. Implies batch mode. Repeat to add more." },
    .{ .id = .delimiter, .long = "delimiter", .arg = .required, .arg_name = "str", .group = .execution, .help = "Statement delimiter for batch and REPL input. Defaults to ';'." },
    .{ .id = .force, .long = "force", .short = 'f', .group = .execution, .help = "Keep going after SQL errors in batch and -e mode." },
    .{ .id = .batch, .long = "batch", .short = 'B', .group = .output, .help = "Tab-separated output with no footers. Implied when stdin is not a terminal." },
    .{ .id = .table, .long = "table", .short = 't', .group = .output, .help = "Table output, even in batch mode." },
    .{ .id = .vertical, .long = "vertical", .short = 'E', .group = .output, .help = "Print every row vertically." },
    .{ .id = .json, .long = "json", .short = 'J', .group = .output, .help = "One JSON object per row. Same as --result-format=ndjson." },
    .{ .id = .csv, .long = "csv", .group = .output, .help = "CSV with a header line. Same as --result-format=csv." },
    .{ .id = .result_format, .long = "result-format", .arg = .required, .arg_name = "format", .group = .output, .help = "Output format: table, tab, vertical, json, ndjson or csv. The last output flag given wins." },
    .{ .id = .skip_column_names, .long = "skip-column-names", .short = 'N', .group = .output, .help = "Don't write column names in results." },
    .{ .id = .column_names, .long = "column-names", .group = .output, .help = "Write column names in results. This is the default." },
    .{ .id = .silent, .long = "silent", .short = 's', .group = .output, .help = "Tab-separated results. Give -s twice to also omit column names." },
    .{ .id = .raw, .long = "raw", .short = 'r', .group = .output, .help = "Write tab-separated fields without escaping." },
    .{ .id = .clipboard_command, .long = "clipboard-command", .arg = .required, .arg_name = "command", .group = .output, .help = "Shell command that copies the text it reads from stdin, for \\y. Defaults to the system clipboard." },
    .{ .id = .clipboard_format, .long = "clipboard-format", .arg = .required, .arg_name = "format", .group = .output, .help = "Format \\y uses when none is given. Defaults to tab." },
    .{ .id = .clipboard_max_bytes, .long = "clipboard-max-bytes", .arg = .required, .arg_name = "size", .group = .output, .help = "Largest result that \\y keeps, such as 64M. 0 turns \\y off. Defaults to 64M." },
    .{ .id = .osc52_max_bytes, .long = "osc52-max-bytes", .arg = .required, .arg_name = "size", .group = .output, .help = "Largest copy sent with the OSC 52 escape, which terminals may cut short. Defaults to 100000." },
    .{ .id = .uuid_display, .long = "uuid-display", .arg = .required, .arg_name = "style", .group = .output, .help = "How the REPL shows UUID columns in table and vertical results: short, head-tail or full. Defaults to short." },
    .{ .id = .pager, .long = "pager", .arg = .optional, .arg_name = "command", .group = .output, .help = "Print results through this shell command. With no command, uses $PAGER. Interactive only." },
    .{ .id = .tee, .long = "tee", .arg = .required, .arg_name = "file", .group = .output, .help = "Append all output to this file. Interactive only." },
    .{ .id = .show_warnings, .long = "show-warnings", .group = .output, .help = "Show warnings after every statement." },
    .{ .id = .prompt, .long = "prompt", .arg = .required, .arg_name = "fmt", .group = .output, .help = "Set the interactive prompt. Escapes such as \\u, \\h, and \\d work as in mysql. Defaults to $MYSQL_PS1." },
    .{ .id = .theme, .long = "theme", .arg = .required, .arg_name = "name", .group = .output, .help = "Colour theme, such as catppuccin-mocha or catppuccin (latte or mocha, by background). Defaults to the config file's theme, then default." },
    .{ .id = .auto_rehash, .long = "auto-rehash", .group = .output, .help = "Load database, table, and column names for completion. This is the default." },
    .{ .id = .no_auto_rehash, .long = "no-auto-rehash", .short = 'A', .group = .output, .help = "Do not load names for completion. Use rehash to load them." },
    .{ .id = .skip_auto_rehash, .long = "skip-auto-rehash", .group = .output, .help = "Same as --no-auto-rehash." },
    .{ .id = .reconnect, .long = "reconnect", .group = .connection, .help = "Reconnect once if the server has gone away, in the interactive client. This is the default." },
    .{ .id = .skip_reconnect, .long = "skip-reconnect", .group = .connection, .help = "Do not reconnect when the server has gone away." },
    .{ .id = .no_parser, .long = "no-parser", .group = .output, .help = "Do not parse statements as you type, or report parser errors. Interactive only." },
    .{ .id = .help, .long = "help", .short = '?', .group = .other, .help = "Display this help and exit." },
    .{ .id = .version, .long = "version", .short = 'V', .group = .other, .help = "Output version information and exit." },
};

const group_titles = [_]struct { group: Group, title: []const u8 }{
    .{ .group = .connection, .title = "Connection options:" },
    .{ .group = .execution, .title = "Execution options:" },
    .{ .group = .output, .title = "Output options:" },
    .{ .group = .other, .title = "Help and version:" },
};

/// TLS settings. As in mysql.cc, TLS is used when the server offers it, a path
/// option implies --ssl, and --skip-ssl turns TLS off. The last of these flags wins.
pub const Tls = struct {
    enabled: bool = true,
    ca: []const u8 = "",
    capath: []const u8 = "",
    cert: []const u8 = "",
    key: []const u8 = "",
    cipher: []const u8 = "",
    crl: []const u8 = "",
    crlpath: []const u8 = "",
    tls_version: []const u8 = "",
    /// null means "verify when a CA is given", as mysql.cc does. Otherwise
    /// the server certificate is not verified.
    verify_server_cert: ?bool = null,
};

/// The connection settings that `--auth-command` JSON can set. A command-line flag
/// for one of them locks it against the JSON.
pub const ConnectField = enum {
    host,
    port,
    user,
    password,
    database,
    socket,
    protocol,
    ssl,
    ssl_ca,
    ssl_capath,
    ssl_cert,
    ssl_key,
    ssl_cipher,
    ssl_crl,
    ssl_crlpath,
    tls_version,
    ssl_verify_server_cert,
};

pub const ConnectFieldSet = std.EnumSet(ConnectField);

pub const Options = struct {
    host: []const u8 = "",
    user: []const u8 = "",
    password_source: PasswordSource = .{ .literal = "" },
    /// From --keychain-account. Null when not given. It names the account whenever a keychain source is set.
    keychain_account: ?[]const u8 = null,
    database: []const u8 = "",
    port: u32 = 3306,
    socket: []const u8 = "",
    protocol: Protocol = .default,
    tls: Tls = .{},
    /// Seconds to wait for the connection to open. 0 keeps the library default.
    connect_timeout: u32 = 0,
    /// The resolved name of the -C connection, such as "main/ro". Borrowed from the
    /// connections.Selection that the caller keeps alive. Null without -C.
    connection: ?[]const u8 = null,
    execute: ?std.ArrayList(u8) = null,
    force: bool = false,
    /// Delimiter for batch and REPL input. Checked when it is set.
    delimiter: []const u8 = ";",
    /// Batch mode, from -B. It is separate from the format, so -B still makes
    /// batch mode when -t or -E picks the format.
    batch: bool = false,
    /// The format given by -B, -t, -E, -J, --csv or --result-format. The last one wins.
    /// Null when none was given, and the format is then picked per statement.
    result_format: ?ResultFormat = null,
    /// The shell command for \y, from --clipboard-command. Empty means the system clipboard.
    clipboard_command: []const u8 = "",
    /// The format \y uses when it is given no format.
    clipboard_format: ResultFormat = .tab,
    /// Results larger than this are not kept for \y. 0 turns \y off.
    clipboard_max_bytes: u64 = 64 * 1024 * 1024,
    /// The largest copy sent with OSC 52, which many terminals cut short.
    osc52_max_bytes: u64 = 100_000,
    /// How the REPL shows UUID columns in table and vertical results.
    uuid_display: UuidDisplay.Mode = .short,
    raw: bool = false,
    column_names: bool = true,
    /// Number of explicit -s flags.
    silent: u8 = 0,
    /// From --pager. Null when not given, empty when given without a command.
    pager: ?[]const u8 = null,
    /// From --tee. Null when not given.
    tee: ?[]const u8 = null,
    show_warnings: bool = false,
    /// From --prompt. Null when not given. Used only by the interactive client.
    prompt: ?[]const u8 = null,
    /// From --theme. Null when not given, and then the config file's theme applies.
    theme: ?Theme.Choice = null,
    /// Load names for completion when the interactive client connects and changes databases.
    auto_rehash: bool = true,
    /// Reconnect when the server has gone away. The interactive client only, as in mysql.cc.
    reconnect: bool = true,
    /// Parse statements as they are typed, and report parser errors. The interactive client only.
    parser: bool = true,
    show_help: bool = false,
    show_version: bool = false,
    /// The options given on the command line, not in files or the environment.
    cli_set: std.EnumSet(Id) = .{},

    pub fn deinit(self: *Options, allocator: Allocator) void {
        if (self.execute) |*text| {
            text.deinit(allocator);
        }
        self.execute = null;
    }

    /// The -e statements joined by newlines, or null when -e was not given.
    pub fn executeText(self: *const Options) ?[]const u8 {
        return if (self.execute) |text| text.items else null;
    }

    /// The connection fields that a command-line flag set, which `--auth-command` JSON may not change.
    pub fn lockedFields(self: *const Options) ConnectFieldSet {
        var locked: ConnectFieldSet = .{};
        var ids = self.cli_set.iterator();
        while (ids.next()) |id| {
            locked = locked.unionWith(fieldsSetBy(id));
        }
        return locked;
    }

    /// Batch mode suppresses footers and uses the batch error format.
    pub fn isBatch(self: *const Options, stdin_is_tty: bool) bool {
        return self.batch or self.execute != null or !stdin_is_tty;
    }

    /// Picks the output format for one statement's result. A trailing \G or \J
    /// (`query_format`, null for neither) always wins. Otherwise the format given by a flag wins.
    /// Without one, tab output is the default in batch mode (-B, -e, or non-tty input) and with
    /// -s, as mysql.cc sets status.batch for -e.
    pub fn resultFormat(self: *const Options, stdin_is_tty: bool, query_format: ?ResultFormat) ResultFormat {
        if (query_format) |format| {
            return format;
        }
        if (self.result_format) |format| {
            return format;
        }
        const tab_output = self.isBatch(stdin_is_tty) or self.silent > 0;
        return if (tab_output) .tab else .table;
    }

    /// As in mysql.cc, -ss hides column names in tab output only. Table output keeps them.
    pub fn showColumnNames(self: *const Options, format: ResultFormat) bool {
        if (!self.column_names) {
            return false;
        }
        return format != .tab or self.silent < 2;
    }
};

fn envValue(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    return env.get(name);
}

fn defaultPort(env: *const std.process.Environ.Map) Error!u32 {
    const value = envValue(env, "MYSQL_TCP_PORT") orelse return 3306;
    return parsePort(value);
}

fn parsePort(value: []const u8) Error!u32 {
    return std.fmt.parseUnsigned(u32, value, 10) catch Error.InvalidPort;
}

fn defaultOptions(env: *const std.process.Environ.Map) Error!Options {
    return .{
        .host = envValue(env, "MARIADB_HOST") orelse envValue(env, "MYSQL_HOST") orelse "localhost",
        .user = envValue(env, "USER") orelse "",
        .password_source = .{ .literal = envValue(env, "MYSQL_PWD") orelse "" },
        .port = try defaultPort(env),
    };
}

/// Parses argv (args[0] is the program name). The caller must call `deinit`
/// on the result.
pub fn parse(allocator: Allocator, args: []const []const u8, env: *const std.process.Environ.Map) Error!Options {
    return parseWithSettings(allocator, args, 1, env, &.{});
}

/// Builds the options from the environment, then the option-file `settings` in
/// order, then args[first..]. As in mysql.cc, each later source overrides the
/// earlier ones. `args[0]` is the program name and is not parsed.
pub fn parseWithSettings(
    allocator: Allocator,
    args: []const []const u8,
    first: usize,
    env: *const std.process.Environ.Map,
    settings: []const OptionFile.Setting,
) Error!Options {
    var options = try defaultOptions(env);
    errdefer options.deinit(allocator);

    for (settings) |setting| {
        try applySetting(allocator, &options, setting);
    }

    var seen_database = false;
    var positional_only = false;
    var i: usize = first;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (positional_only or arg.len < 2 or arg[0] != '-') {
            try setPositionalDatabase(&options, &seen_database, arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            positional_only = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            try parseLong(allocator, &options, args, &i, arg[2..]);
        } else {
            try parseShortCluster(allocator, &options, args, &i, arg[1..]);
        }
    }

    return options;
}

fn setPositionalDatabase(options: *Options, seen_database: *bool, database: []const u8) Error!void {
    if (seen_database.*) {
        return Error.TooManyDatabases;
    }
    seen_database.* = true;
    options.database = database;
    options.cli_set.insert(.database);
}

/// The connection fields that a command-line flag sets. Flags also set the fields they imply:
/// -P and -S select a protocol, and a TLS path option turns TLS on.
fn fieldsSetBy(id: Id) ConnectFieldSet {
    return switch (id) {
        .host => ConnectFieldSet.initOne(.host),
        .database => ConnectFieldSet.initOne(.database),
        .user => ConnectFieldSet.initOne(.user),
        .password => ConnectFieldSet.initOne(.password),
        .port => ConnectFieldSet.initMany(&.{ .port, .protocol }),
        .socket => ConnectFieldSet.initMany(&.{ .socket, .protocol }),
        .protocol => ConnectFieldSet.initOne(.protocol),
        .ssl, .skip_ssl => ConnectFieldSet.initOne(.ssl),
        .ssl_ca => ConnectFieldSet.initMany(&.{ .ssl_ca, .ssl }),
        .ssl_capath => ConnectFieldSet.initMany(&.{ .ssl_capath, .ssl }),
        .ssl_cert => ConnectFieldSet.initMany(&.{ .ssl_cert, .ssl }),
        .ssl_key => ConnectFieldSet.initMany(&.{ .ssl_key, .ssl }),
        .ssl_cipher => ConnectFieldSet.initMany(&.{ .ssl_cipher, .ssl }),
        .ssl_crl => ConnectFieldSet.initMany(&.{ .ssl_crl, .ssl }),
        .ssl_crlpath => ConnectFieldSet.initMany(&.{ .ssl_crlpath, .ssl }),
        .tls_version => ConnectFieldSet.initMany(&.{ .tls_version, .ssl }),
        .ssl_verify_server_cert, .skip_ssl_verify_server_cert => ConnectFieldSet.initOne(.ssl_verify_server_cert),
        else => .{},
    };
}

/// Matches a long option name. As in MariaDB, "-" and "_" are interchangeable.
fn findLong(name: []const u8) ?Spec {
    for (specs) |spec| {
        if (OptionFile.sameName(spec.long, name)) {
            return spec;
        }
    }
    return null;
}

fn findShort(flag: u8) ?Spec {
    for (specs) |spec| {
        if (spec.short == flag) {
            return spec;
        }
    }
    return null;
}

fn parseLong(allocator: Allocator, options: *Options, args: []const []const u8, index: *usize, body: []const u8) Error!void {
    const eq_index = std.mem.indexOfScalar(u8, body, '=');
    const name = if (eq_index) |idx| body[0..idx] else body;
    if (OptionFile.isLeadingOnly(name)) return Error.DefaultsOptionMisplaced;
    const spec = findLong(name) orelse return Error.UnknownOption;
    options.cli_set.insert(spec.id);
    const inline_value = if (eq_index) |idx| body[idx + 1 ..] else null;
    const value = try argumentValue(spec, args, index, inline_value);
    try apply(allocator, options, spec.id, value);
}

/// Handles a cluster of short flags such as `-sNE` or `-hlocalhost`. A flag
/// that takes a value ends the cluster.
fn parseShortCluster(allocator: Allocator, options: *Options, args: []const []const u8, index: *usize, cluster: []const u8) Error!void {
    for (cluster, 0..) |flag, pos| {
        const spec = findShort(flag) orelse return Error.UnknownOption;
        options.cli_set.insert(spec.id);
        if (spec.arg == .none) {
            try apply(allocator, options, spec.id, null);
            continue;
        }

        const rest = cluster[pos + 1 ..];
        const inline_value: ?[]const u8 = if (rest.len > 0) rest else null;
        const value = try argumentValue(spec, args, index, inline_value);
        try apply(allocator, options, spec.id, value);
        return;
    }
}

/// Returns the value for a matched spec. Optional values are only taken
/// inline, so `-p db` leaves `db` as a positional argument.
fn argumentValue(spec: Spec, args: []const []const u8, index: *usize, inline_value: ?[]const u8) Error!?[]const u8 {
    switch (spec.arg) {
        .none => {
            if (inline_value != null) {
                return Error.UnexpectedOptionValue;
            }
            return null;
        },
        .optional => return inline_value,
        .required => {
            if (inline_value) |value| {
                return value;
            }
            index.* += 1;
            if (index.* >= args.len) {
                return Error.MissingOptionValue;
            }
            return args[index.*];
        },
    }
}

fn requiredValue(value: ?[]const u8) Error![]const u8 {
    return value orelse Error.MissingOptionValue;
}

fn delimiterValue(value: ?[]const u8) Error![]const u8 {
    const text = try requiredValue(value);
    _ = Batch.checkDelimiter(text) catch return Error.InvalidDelimiter;
    return text;
}

/// As in mysql.cc, an empty value means "not set" and anything but tcp or socket is rejected.
pub fn protocolValue(value: ?[]const u8) Error!Protocol {
    const text = try requiredValue(value);
    if (text.len == 0) {
        return .default;
    }
    if (std.ascii.eqlIgnoreCase(text, "tcp")) {
        return .tcp;
    }
    if (std.ascii.eqlIgnoreCase(text, "socket")) {
        return .socket;
    }
    return Error.InvalidProtocol;
}

/// A format name, exactly as the ResultFormat tag is spelled.
fn resultFormatValue(value: ?[]const u8) Error!ResultFormat {
    return std.meta.stringToEnum(ResultFormat, try requiredValue(value)) orelse Error.InvalidResultFormat;
}

/// A `--theme` value: a theme name, `catppuccin`, or a light and dark pair.
fn themeValue(value: ?[]const u8) Error!Theme.Choice {
    return Theme.parseChoice(try requiredValue(value)) orelse Error.InvalidTheme;
}

/// A byte count with an optional K, M or G suffix, for powers of 1024. The suffix may be lower case.
fn parseSize(text: []const u8) Error!u64 {
    const last = if (text.len > 0) std.ascii.toUpper(text[text.len - 1]) else 0;
    const multiplier: u64 = switch (last) {
        'K' => 1 << 10,
        'M' => 1 << 20,
        'G' => 1 << 30,
        else => 1,
    };
    const digits = if (multiplier == 1) text else text[0 .. text.len - 1];
    const count = std.fmt.parseUnsigned(u64, digits, 10) catch return Error.InvalidSize;
    return std.math.mul(u64, count, multiplier) catch Error.InvalidSize;
}

fn sizeValue(value: ?[]const u8) Error!u64 {
    return parseSize(try requiredValue(value));
}

/// As in mysql.cc, the value is a count of seconds. 0 means the library default.
fn connectTimeoutValue(value: ?[]const u8) Error!u32 {
    return std.fmt.parseUnsigned(u32, try requiredValue(value), 10) catch Error.InvalidConnectTimeout;
}

/// Boolean values for --ssl and --ssl-verify-server-cert. A bare flag means true.
pub fn boolValue(value: ?[]const u8) Error!bool {
    const text = value orelse return true;
    const truthy = [_][]const u8{ "1", "on", "true", "yes" };
    const falsy = [_][]const u8{ "0", "off", "false", "no" };
    for (truthy) |word| {
        if (std.ascii.eqlIgnoreCase(text, word)) return true;
    }
    for (falsy) |word| {
        if (std.ascii.eqlIgnoreCase(text, word)) return false;
    }
    return Error.InvalidBoolValue;
}

/// Sets the port and selects TCP, as --port does. A field in `locked` is left as it is.
pub fn setPort(options: *Options, port: u32, locked: ConnectFieldSet) void {
    if (!locked.contains(.port)) options.port = port;
    if (!locked.contains(.protocol)) options.protocol = .tcp;
}

/// Sets the socket path and selects the socket protocol, as --socket does. A field in `locked` is left as it is.
pub fn setSocket(options: *Options, path: []const u8, locked: ConnectFieldSet) void {
    if (!locked.contains(.socket)) options.socket = path;
    if (!locked.contains(.protocol)) options.protocol = .socket;
}

/// Sets the protocol, as --protocol does. A field in `locked` is left as it is.
pub fn setProtocol(options: *Options, protocol: Protocol, locked: ConnectFieldSet) void {
    if (!locked.contains(.protocol)) options.protocol = protocol;
}

/// Sets one TLS path, as the mysql.cc --ssl-ca family does, and turns TLS on. `field` names the
/// path, so a locked path is left as it is.
pub fn setTlsPath(options: *Options, field: ConnectField, value: []const u8, locked: ConnectFieldSet) void {
    const path: *[]const u8 = switch (field) {
        .ssl_ca => &options.tls.ca,
        .ssl_capath => &options.tls.capath,
        .ssl_cert => &options.tls.cert,
        .ssl_key => &options.tls.key,
        .ssl_cipher => &options.tls.cipher,
        .ssl_crl => &options.tls.crl,
        .ssl_crlpath => &options.tls.crlpath,
        .tls_version => &options.tls.tls_version,
        else => unreachable,
    };
    if (!locked.contains(field)) path.* = value;
    if (!locked.contains(.ssl)) options.tls.enabled = true;
}

/// The value of the last -C/--connection in args[first..], or null when there is none. It
/// scans the arguments the way `parseWithSettings` does, so a -C that is the value of
/// another option, as in `-e -C`, is not a connection. A -C with no value is null here,
/// and parsing reports it.
pub fn connectionArg(args: []const []const u8, first: usize) ?[]const u8 {
    var found: ?[]const u8 = null;
    var positional_only = false;
    var i: usize = first;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (positional_only or arg.len < 2 or arg[0] != '-') {
            continue;
        } else if (std.mem.eql(u8, arg, "--")) {
            positional_only = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            const body = arg[2..];
            const eq_index = std.mem.indexOfScalar(u8, body, '=');
            const spec = findLong(if (eq_index) |idx| body[0..idx] else body) orelse continue;
            const inline_value = if (eq_index) |idx| body[idx + 1 ..] else null;
            const value = argumentValue(spec, args, &i, inline_value) catch null;
            if (spec.id == .connection) found = value;
        } else {
            for (arg[1..], 0..) |flag, pos| {
                const spec = findShort(flag) orelse break;
                if (spec.arg == .none) continue;
                const rest = arg[pos + 2 ..];
                const inline_value: ?[]const u8 = if (rest.len > 0) rest else null;
                const value = argumentValue(spec, args, &i, inline_value) catch null;
                if (spec.id == .connection) found = value;
                break;
            }
        }
    }
    return found;
}

/// The command line for `\C`: args[0], then the flags in args[first..] that do not choose the
/// connection. Every flag in the connection group is dropped, with its value, and so is a database
/// given as a plain word. --connect-timeout and --reconnect or --skip-reconnect are kept, because
/// they are not about the connection. Each short flag in a cluster is kept or dropped on its own.
/// The words are allocated in `allocator`. The values are borrowed from `args`.
pub fn withoutConnectionArgs(allocator: Allocator, args: []const []const u8, first: usize) Allocator.Error![]const []const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    errdefer kept.deinit(allocator);
    try kept.append(allocator, args[0]);

    var positional_only = false;
    var i: usize = first;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (positional_only or arg.len < 2 or arg[0] != '-') {
            continue;
        } else if (std.mem.eql(u8, arg, "--")) {
            positional_only = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            const body = arg[2..];
            const eq_index = std.mem.indexOfScalar(u8, body, '=');
            const spec = findLong(if (eq_index) |idx| body[0..idx] else body) orelse continue;
            const start = i;
            const inline_value = if (eq_index) |idx| body[idx + 1 ..] else null;
            _ = argumentValue(spec, args, &i, inline_value) catch continue;
            if (keptForSession(spec)) try kept.appendSlice(allocator, args[start .. i + 1]);
        } else {
            try keepShortFlags(allocator, &kept, args, &i, arg);
        }
    }
    return kept.toOwnedSlice(allocator);
}

/// Appends the kept flags of the short cluster `arg` (args[i.*]), as separate words. Advances `i`
/// past a value that the cluster takes from the next word.
fn keepShortFlags(allocator: Allocator, kept: *std.ArrayList([]const u8), args: []const []const u8, i: *usize, arg: []const u8) Allocator.Error!void {
    for (arg[1..], 0..) |flag, pos| {
        const spec = findShort(flag) orelse return;
        if (spec.arg == .none) {
            if (keptForSession(spec)) try kept.append(allocator, try std.fmt.allocPrint(allocator, "-{c}", .{flag}));
            continue;
        }
        // A flag that takes a value ends the cluster, as in parseShortCluster.
        const rest = arg[pos + 2 ..];
        const inline_value: ?[]const u8 = if (rest.len > 0) rest else null;
        const value_index = i.*;
        const value = argumentValue(spec, args, i, inline_value) catch return;
        if (!keptForSession(spec)) return;
        if (inline_value) |text| {
            try kept.append(allocator, try std.fmt.allocPrint(allocator, "-{c}{s}", .{ flag, text }));
        } else {
            try kept.append(allocator, try std.fmt.allocPrint(allocator, "-{c}", .{flag}));
            if (value != null) try kept.append(allocator, args[value_index + 1]);
        }
        return;
    }
}

/// Whether a flag stays in the command line that `\C` rebuilds from. See `withoutConnectionArgs`.
fn keptForSession(spec: Spec) bool {
    return spec.group != .connection or spec.id == .connect_timeout or spec.id == .reconnect or spec.id == .skip_reconnect;
}

/// Applies one option-file setting. Unknown names are ignored, and so are
/// help and version, which only make sense on the command line.
/// Passwords are allowed here, unlike on the command line.
fn applySetting(allocator: Allocator, options: *Options, setting: OptionFile.Setting) Error!void {
    const name = OptionFile.withoutLoose(setting.name);
    const spec = findLong(name) orelse return;
    if (spec.group == .other) return;
    // The theme is set in the config file only, so option files do not set it.
    if (spec.id == .theme) return;

    if (spec.id == .password) {
        if (setting.value) |password| {
            options.password_source = .{ .literal = password };
        } else {
            options.password_source = .prompt;
        }
        return;
    }
    if (spec.arg == .none) {
        applyFileFlag(options, spec.id, try boolValue(setting.value));
        return;
    }
    try apply(allocator, options, spec.id, setting.value);
}

/// An option-file format flag. On picks the format. Off clears it, but only when it is
/// the format in effect, so `table = 0` does not undo a `csv` from an earlier source.
fn setFormatFromFile(options: *Options, format: ResultFormat, enabled: bool) void {
    if (enabled) {
        options.result_format = format;
    } else if (options.result_format == format) {
        options.result_format = null;
    }
}

/// Makes the keychain the password source. The account is --keychain-account when it was given, else
/// the connection name, which `password.fetch` fills in.
fn useKeychain(options: *Options) void {
    options.password_source = .{ .keychain = options.keychain_account orelse "" };
}

/// Applies a flag from an option file with its value (a bare flag means on).
/// As in MariaDB, `skip-x=0` turns the positive form on, and `x=0` turns the flag off.
fn applyFileFlag(options: *Options, id: Id, enabled: bool) void {
    switch (id) {
        .skip_ssl => options.tls.enabled = !enabled,
        .skip_ssl_verify_server_cert => options.tls.verify_server_cert = !enabled,
        .skip_column_names => options.column_names = !enabled,
        .column_names => options.column_names = enabled,
        .silent => options.silent = if (enabled) options.silent +| 1 else 0,
        .force => options.force = enabled,
        .batch => options.batch = enabled,
        .table => setFormatFromFile(options, .table, enabled),
        .vertical => setFormatFromFile(options, .vertical, enabled),
        .json => setFormatFromFile(options, .ndjson, enabled),
        .csv => setFormatFromFile(options, .csv, enabled),
        .raw => options.raw = enabled,
        .show_warnings => options.show_warnings = enabled,
        .auto_rehash => options.auto_rehash = enabled,
        .no_auto_rehash, .skip_auto_rehash => options.auto_rehash = !enabled,
        .reconnect => options.reconnect = enabled,
        .skip_reconnect => options.reconnect = !enabled,
        .no_parser => options.parser = !enabled,
        // keychain = 0 leaves the password source as it is.
        .keychain => if (enabled) useKeychain(options),
        .no_password => if (enabled) {
            options.password_source = .{ .literal = "" };
        },
        // Every other flag is caught by the spec-coverage test below.
        else => unreachable,
    }
}

fn apply(allocator: Allocator, options: *Options, id: Id, value: ?[]const u8) Error!void {
    switch (id) {
        .host => options.host = try requiredValue(value),
        .database => options.database = try requiredValue(value),
        .user => options.user = try requiredValue(value),
        .port => setPort(options, try parsePort(try requiredValue(value)), .{}),
        .socket => setSocket(options, try requiredValue(value), .{}),
        .protocol => setProtocol(options, try protocolValue(value), .{}),
        .connect_timeout => options.connect_timeout = try connectTimeoutValue(value),
        // -C is found by connectionArg before parsing, and the resolved name is set by the caller.
        .connection => {},
        .auth_command => options.password_source = .{ .command = try requiredValue(value) },
        .keychain => useKeychain(options),
        .keychain_account => {
            const account = try requiredValue(value);
            options.keychain_account = account;
            options.password_source = .{ .keychain = account };
        },
        .ssl => options.tls.enabled = try boolValue(value),
        .skip_ssl => options.tls.enabled = false,
        .ssl_ca => setTlsPath(options, .ssl_ca, try requiredValue(value), .{}),
        .ssl_capath => setTlsPath(options, .ssl_capath, try requiredValue(value), .{}),
        .ssl_cert => setTlsPath(options, .ssl_cert, try requiredValue(value), .{}),
        .ssl_key => setTlsPath(options, .ssl_key, try requiredValue(value), .{}),
        .ssl_cipher => setTlsPath(options, .ssl_cipher, try requiredValue(value), .{}),
        .ssl_crl => setTlsPath(options, .ssl_crl, try requiredValue(value), .{}),
        .ssl_crlpath => setTlsPath(options, .ssl_crlpath, try requiredValue(value), .{}),
        .tls_version => setTlsPath(options, .tls_version, try requiredValue(value), .{}),
        .ssl_verify_server_cert => options.tls.verify_server_cert = try boolValue(value),
        .skip_ssl_verify_server_cert => options.tls.verify_server_cert = false,
        .password => {
            if (value != null) {
                return Error.PasswordOnCommandLine;
            }
            options.password_source = .prompt;
        },
        .no_password => options.password_source = .{ .literal = "" },
        .execute => {
            const sql = try requiredValue(value);
            if (options.execute) |*text| {
                try text.append(allocator, '\n');
                try text.appendSlice(allocator, sql);
            } else {
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(allocator, sql);
                options.execute = text;
            }
        },
        .force => options.force = true,
        .delimiter => options.delimiter = try delimiterValue(value),
        // As in mysql.cc, -B only turns on batch mode, whose default is tab output.
        // It does not pick a format, so -t or -E wins in either order.
        .batch => options.batch = true,
        .table => options.result_format = .table,
        .vertical => options.result_format = .vertical,
        .json => options.result_format = .ndjson,
        .csv => options.result_format = .csv,
        .result_format => options.result_format = try resultFormatValue(value),
        .clipboard_command => options.clipboard_command = try requiredValue(value),
        .clipboard_format => options.clipboard_format = try resultFormatValue(value),
        .clipboard_max_bytes => options.clipboard_max_bytes = try sizeValue(value),
        .osc52_max_bytes => options.osc52_max_bytes = try sizeValue(value),
        .uuid_display => options.uuid_display = UuidDisplay.Mode.parse(try requiredValue(value)) orelse return Error.InvalidUuidDisplay,
        .raw => options.raw = true,
        .silent => options.silent +|= 1,
        .skip_column_names => options.column_names = false,
        .column_names => options.column_names = true,
        .pager => options.pager = value orelse "",
        .tee => options.tee = try requiredValue(value),
        .show_warnings => options.show_warnings = true,
        .prompt => options.prompt = try requiredValue(value),
        .theme => options.theme = try themeValue(value),
        .auto_rehash => options.auto_rehash = true,
        .no_auto_rehash, .skip_auto_rehash => options.auto_rehash = false,
        .reconnect => options.reconnect = true,
        .skip_reconnect => options.reconnect = false,
        .no_parser => options.parser = false,
        .help => options.show_help = true,
        .version => options.show_version = true,
    }
}

pub fn renderError(out: *std.Io.Writer, err: Error) !void {
    const message = switch (err) {
        Error.MissingOptionValue => "Missing value for option.",
        Error.InvalidPort => "Invalid port. Expected a base-10 unsigned integer.",
        Error.InvalidDelimiter => "Invalid delimiter. It cannot be empty or contain a backslash.",
        Error.TooManyDatabases => "Too many database arguments.",
        Error.UnknownOption => "Unknown option. Run thysql --help for the supported options.",
        Error.UnexpectedOptionValue => "This option does not take a value.",
        Error.PasswordOnCommandLine => "Password values are not accepted on the command line; use -p or MYSQL_PWD.",
        Error.InvalidProtocol => "Invalid protocol. Expected tcp or socket.",
        Error.InvalidConnectTimeout => "Invalid connect timeout. Expected a base-10 unsigned integer of seconds.",
        Error.InvalidBoolValue => "Invalid value for a boolean option. Use 1, 0, on, or off.",
        Error.InvalidResultFormat => "Invalid result format. Expected table, tab, vertical, json, ndjson, or csv.",
        Error.InvalidTheme => "Invalid theme. Expected " ++ Theme.valid_names ++ ".",
        Error.InvalidSize => "Invalid size. Expected a byte count with an optional K, M, or G suffix.",
        Error.InvalidUuidDisplay => "Invalid uuid-display. Expected short, head-tail, or full.",
        Error.DefaultsOptionMisplaced => "--no-defaults, --defaults-file, --defaults-extra-file, and --print-defaults must be the first arguments, each at most once.",
        Error.OutOfMemory => "Out of memory.",
    };
    try out.print("{s}\n", .{message});
}

fn renderSpec(out: *std.Io.Writer, spec: Spec) !void {
    var left_buffer: [64]u8 = undefined;
    var left: std.Io.Writer = .fixed(&left_buffer);
    if (spec.short) |flag| {
        try left.print("-{c}, ", .{flag});
    } else {
        try left.writeAll("    ");
    }
    try left.print("--{s}", .{spec.long});
    if (spec.arg == .required) {
        try left.print("={s}", .{spec.arg_name});
    } else if (spec.arg == .optional and spec.arg_name.len > 0) {
        try left.print("[={s}]", .{spec.arg_name});
    }
    // A long flag takes the whole column, so its help text starts on the next line.
    if (left.buffered().len < 26) {
        try out.print("  {s: <26}{s}\n", .{ left.buffered(), spec.help });
    } else {
        try out.print("  {s}\n  {s: <26}{s}\n", .{ left.buffered(), "", spec.help });
    }
}

pub fn renderUsage(out: *std.Io.Writer) !void {
    try out.print(
        \\Usage: thysql [OPTIONS] [database]
        \\       thysql complete -- WORDS...
        \\       thysql keychain set|delete|status <conn>
        \\       thysql completion bash
    , .{});
    for (group_titles) |group| {
        try out.print("\n{s}\n", .{group.title});
        for (specs) |spec| {
            if (spec.group == group.group) {
                try renderSpec(out, spec);
            }
        }
    }
    try out.print("\nPasswords are not accepted on the command line. Use -p to prompt or MYSQL_PWD for non-interactive use.\n", .{});
}

fn testEnv() std.process.Environ.Map {
    return std.process.Environ.Map.init(std.testing.allocator);
}

test "connection options default from environment" {
    var env = testEnv();
    defer env.deinit();
    try env.put("MARIADB_HOST", "maria.example");
    try env.put("MYSQL_HOST", "mysql.example");
    try env.put("MYSQL_TCP_PORT", "4407");
    try env.put("MYSQL_PWD", "env-secret");
    try env.put("USER", "jeff");

    const args = [_][]const u8{"thysql"};
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("maria.example", options.host);
    try std.testing.expectEqualStrings("jeff", options.user);
    try std.testing.expectEqualStrings("env-secret", options.password_source.literal);
    try std.testing.expectEqual(@as(u32, 4407), options.port);
    try std.testing.expect(options.password_source != .prompt);
}

test "connection options parse mysql-style connection flags" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "-h127.0.0.1", "-P", "3307", "-u", "root", "-D", "test" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("127.0.0.1", options.host);
    try std.testing.expectEqual(@as(u32, 3307), options.port);
    try std.testing.expectEqualStrings("root", options.user);
    try std.testing.expectEqualStrings("test", options.database);
}

test "positional database follows password prompt flag" {
    var env = testEnv();
    defer env.deinit();
    try env.put("MYSQL_PWD", "ignored-when-prompting");

    const args = [_][]const u8{ "thysql", "-p", "app_db" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expect(options.password_source == .prompt);
    try std.testing.expectEqualStrings("app_db", options.database);
}

test "positional database overrides database option" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "--database=from_flag", "from_positional" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("from_positional", options.database);
}

test "long option with explicit empty value stays empty" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "--database=", "from_positional" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("from_positional", options.database);
}

test "command-line password values are rejected" {
    var env = testEnv();
    defer env.deinit();

    const short_args = [_][]const u8{ "thysql", "-psecret" };
    try std.testing.expectError(Error.PasswordOnCommandLine, parse(std.testing.allocator, &short_args, &env));

    const long_args = [_][]const u8{ "thysql", "--password=secret" };
    try std.testing.expectError(Error.PasswordOnCommandLine, parse(std.testing.allocator, &long_args, &env));
}

test "short flags cluster and -s counts repeats" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "-sNE", "-ss" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 3), options.silent);
    try std.testing.expect(!options.column_names);
    try std.testing.expectEqual(ResultFormat.vertical, options.result_format.?);
}

test "execute collects statements in order and accepts dash-prefixed values" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "-e", "-- note\nselect 1", "--execute=select 2" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("-- note\nselect 1\nselect 2", options.executeText().?);
    try std.testing.expect(options.isBatch(true));
}

test "option values are required where the option needs them" {
    var env = testEnv();
    defer env.deinit();

    const missing = [_][]const u8{ "thysql", "-h" };
    try std.testing.expectError(Error.MissingOptionValue, parse(std.testing.allocator, &missing, &env));

    const unknown = [_][]const u8{ "thysql", "--no-such-option" };
    try std.testing.expectError(Error.UnknownOption, parse(std.testing.allocator, &unknown, &env));

    const bad_short = [_][]const u8{ "thysql", "-z" };
    try std.testing.expectError(Error.UnknownOption, parse(std.testing.allocator, &bad_short, &env));

    const no_value = [_][]const u8{ "thysql", "--batch=yes" };
    try std.testing.expectError(Error.UnexpectedOptionValue, parse(std.testing.allocator, &no_value, &env));
}

test "double dash ends option parsing" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "--", "-h" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("-h", options.database);
}

test "help and version flags" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "-?", "-V" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expect(options.show_help);
    try std.testing.expect(options.show_version);
}

test "result format follows mysql.cc: vertical, tab in batch or with -s, else table" {
    var env = testEnv();
    defer env.deinit();

    const plain = [_][]const u8{"thysql"};
    var interactive = try parse(std.testing.allocator, &plain, &env);
    defer interactive.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.table, interactive.resultFormat(true, null));
    try std.testing.expectEqual(ResultFormat.tab, interactive.resultFormat(false, null));
    try std.testing.expectEqual(ResultFormat.vertical, interactive.resultFormat(false, .vertical));

    const with_e = [_][]const u8{ "thysql", "-e", "select 1" };
    var execute = try parse(std.testing.allocator, &with_e, &env);
    defer execute.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.tab, execute.resultFormat(true, null));

    const with_t = [_][]const u8{ "thysql", "-t", "-B" };
    var forced_table = try parse(std.testing.allocator, &with_t, &env);
    defer forced_table.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.table, forced_table.resultFormat(false, null));

    const table_in_batch = [_][]const u8{ "thysql", "-B", "-t" };
    var table_last = try parse(std.testing.allocator, &table_in_batch, &env);
    defer table_last.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.table, table_last.resultFormat(false, null));
    try std.testing.expect(table_last.isBatch(true));

    const with_e_vertical = [_][]const u8{ "thysql", "-E", "-s" };
    var vertical = try parse(std.testing.allocator, &with_e_vertical, &env);
    defer vertical.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.vertical, vertical.resultFormat(true, null));
}

test "output format flags set the format, and the last one wins" {
    var env = testEnv();
    defer env.deinit();

    const json = [_][]const u8{ "thysql", "-J" };
    var json_options = try parse(std.testing.allocator, &json, &env);
    defer json_options.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.ndjson, json_options.resultFormat(true, null));

    const csv = [_][]const u8{ "thysql", "--csv" };
    var csv_options = try parse(std.testing.allocator, &csv, &env);
    defer csv_options.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.csv, csv_options.resultFormat(false, null));

    const named = [_][]const u8{ "thysql", "--result-format=json", "--csv", "--result-format", "tab" };
    var named_options = try parse(std.testing.allocator, &named, &env);
    defer named_options.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.tab, named_options.resultFormat(true, null));

    const shorthand_then_json = [_][]const u8{ "thysql", "-E", "--json" };
    var json_last = try parse(std.testing.allocator, &shorthand_then_json, &env);
    defer json_last.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.ndjson, json_last.resultFormat(true, null));

    const json_flag = [_][]const u8{ "thysql", "--json" };
    var query_wins = try parse(std.testing.allocator, &json_flag, &env);
    defer query_wins.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.vertical, query_wins.resultFormat(true, .vertical));
    try std.testing.expectEqual(ResultFormat.ndjson, query_wins.resultFormat(true, .ndjson));
}

test "--result-format names each format and rejects anything else" {
    var env = testEnv();
    defer env.deinit();

    const names = [_]struct { text: []const u8, format: ResultFormat }{
        .{ .text = "table", .format = .table },
        .{ .text = "tab", .format = .tab },
        .{ .text = "vertical", .format = .vertical },
        .{ .text = "json", .format = .json },
        .{ .text = "ndjson", .format = .ndjson },
        .{ .text = "csv", .format = .csv },
    };
    for (names) |entry| {
        const args = [_][]const u8{ "thysql", "--result-format", entry.text };
        var options = try parse(std.testing.allocator, &args, &env);
        defer options.deinit(std.testing.allocator);
        try std.testing.expectEqual(entry.format, options.result_format.?);
    }

    const upper = [_][]const u8{ "thysql", "--result-format=CSV" };
    try std.testing.expectError(Error.InvalidResultFormat, parse(std.testing.allocator, &upper, &env));
    const unknown = [_][]const u8{ "thysql", "--result-format=xml" };
    try std.testing.expectError(Error.InvalidResultFormat, parse(std.testing.allocator, &unknown, &env));
    const empty = [_][]const u8{ "thysql", "--result-format=" };
    try std.testing.expectError(Error.InvalidResultFormat, parse(std.testing.allocator, &empty, &env));
}

test "option-file format keys set the format, and off clears only the format in effect" {
    var env = testEnv();
    defer env.deinit();
    const args = [_][]const u8{"thysql"};

    const csv_key = [_]OptionFile.Setting{.{ .name = "result-format", .value = "csv" }};
    var from_key = try parseWithSettings(std.testing.allocator, &args, 1, &env, &csv_key);
    defer from_key.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.csv, from_key.result_format.?);

    const json_bare = [_]OptionFile.Setting{.{ .name = "json", .value = null }};
    var from_json = try parseWithSettings(std.testing.allocator, &args, 1, &env, &json_bare);
    defer from_json.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.ndjson, from_json.result_format.?);

    // table = 0 comes after csv, so it leaves the csv format alone.
    const table_off = [_]OptionFile.Setting{
        .{ .name = "csv", .value = null },
        .{ .name = "table", .value = "0" },
    };
    var kept = try parseWithSettings(std.testing.allocator, &args, 1, &env, &table_off);
    defer kept.deinit(std.testing.allocator);
    try std.testing.expectEqual(ResultFormat.csv, kept.result_format.?);

    const csv_off = [_]OptionFile.Setting{
        .{ .name = "csv", .value = null },
        .{ .name = "csv", .value = "0" },
    };
    var cleared = try parseWithSettings(std.testing.allocator, &args, 1, &env, &csv_off);
    defer cleared.deinit(std.testing.allocator);
    try std.testing.expect(cleared.result_format == null);

    const bad_format = [_]OptionFile.Setting{.{ .name = "result-format", .value = "xml" }};
    try std.testing.expectError(Error.InvalidResultFormat, parseWithSettings(std.testing.allocator, &args, 1, &env, &bad_format));
}

test "byte sizes take a plain count or a K, M or G suffix, and reject anything else" {
    try std.testing.expectEqual(@as(u64, 0), try parseSize("0"));
    try std.testing.expectEqual(@as(u64, 4096), try parseSize("4096"));
    try std.testing.expectEqual(@as(u64, 2048), try parseSize("2K"));
    try std.testing.expectEqual(@as(u64, 3 << 20), try parseSize("3m"));
    try std.testing.expectEqual(@as(u64, 1 << 30), try parseSize("1G"));

    const bad = [_][]const u8{ "", "K", "1T", "-1", "1.5M", "1MB", "99999999999G" };
    for (bad) |text| {
        try std.testing.expectError(Error.InvalidSize, parseSize(text));
    }
}

test "clipboard and OSC 52 options have defaults and take sizes and formats" {
    var env = testEnv();
    defer env.deinit();

    const plain = [_][]const u8{"thysql"};
    var defaults = try parse(std.testing.allocator, &plain, &env);
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", defaults.clipboard_command);
    try std.testing.expectEqual(ResultFormat.tab, defaults.clipboard_format);
    try std.testing.expectEqual(@as(u64, 64 * 1024 * 1024), defaults.clipboard_max_bytes);
    try std.testing.expectEqual(@as(u64, 100_000), defaults.osc52_max_bytes);

    const flags = [_][]const u8{
        "thysql",
        "--clipboard-command=pbcopy",
        "--clipboard-format",
        "csv",
        "--clipboard-max-bytes=512K",
        "--osc52-max-bytes=1g",
    };
    var set = try parse(std.testing.allocator, &flags, &env);
    defer set.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("pbcopy", set.clipboard_command);
    try std.testing.expectEqual(ResultFormat.csv, set.clipboard_format);
    try std.testing.expectEqual(@as(u64, 512 * 1024), set.clipboard_max_bytes);
    try std.testing.expectEqual(@as(u64, 1 << 30), set.osc52_max_bytes);

    const file = [_]OptionFile.Setting{
        .{ .name = "clipboard-max-bytes", .value = "0" },
        .{ .name = "clipboard-format", .value = "json" },
    };
    var from_file = try parseWithSettings(std.testing.allocator, &plain, 1, &env, &file);
    defer from_file.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), from_file.clipboard_max_bytes);
    try std.testing.expectEqual(ResultFormat.json, from_file.clipboard_format);

    const bad_size = [_][]const u8{ "thysql", "--osc52-max-bytes=lots" };
    try std.testing.expectError(Error.InvalidSize, parse(std.testing.allocator, &bad_size, &env));
    const bad_format = [_][]const u8{ "thysql", "--clipboard-format=xml" };
    try std.testing.expectError(Error.InvalidResultFormat, parse(std.testing.allocator, &bad_format, &env));
}

test "uuid-display defaults to short and takes head-tail and full from flags and files" {
    var env = testEnv();
    defer env.deinit();

    const plain = [_][]const u8{"thysql"};
    var defaults = try parse(std.testing.allocator, &plain, &env);
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expectEqual(UuidDisplay.Mode.short, defaults.uuid_display);

    const flag = [_][]const u8{ "thysql", "--uuid-display=head-tail" };
    var from_flag = try parse(std.testing.allocator, &flag, &env);
    defer from_flag.deinit(std.testing.allocator);
    try std.testing.expectEqual(UuidDisplay.Mode.head_tail, from_flag.uuid_display);

    const file = [_]OptionFile.Setting{.{ .name = "uuid-display", .value = "full" }};
    var from_file = try parseWithSettings(std.testing.allocator, &plain, 1, &env, &file);
    defer from_file.deinit(std.testing.allocator);
    try std.testing.expectEqual(UuidDisplay.Mode.full, from_file.uuid_display);

    const bad = [_][]const u8{ "thysql", "--uuid-display=long" };
    try std.testing.expectError(Error.InvalidUuidDisplay, parse(std.testing.allocator, &bad, &env));
}

test "column names hide only in tab output with -ss or -N" {
    var env = testEnv();
    defer env.deinit();

    const one_s = [_][]const u8{ "thysql", "-s" };
    var single = try parse(std.testing.allocator, &one_s, &env);
    defer single.deinit(std.testing.allocator);
    try std.testing.expect(single.showColumnNames(.tab));

    const two_s = [_][]const u8{ "thysql", "-ss" };
    var double = try parse(std.testing.allocator, &two_s, &env);
    defer double.deinit(std.testing.allocator);
    try std.testing.expect(!double.showColumnNames(.tab));
    try std.testing.expect(double.showColumnNames(.table));

    const skip = [_][]const u8{ "thysql", "--skip-column-names", "--column-names" };
    var toggled = try parse(std.testing.allocator, &skip, &env);
    defer toggled.deinit(std.testing.allocator);
    try std.testing.expect(toggled.showColumnNames(.table));

    const dash_n = [_][]const u8{ "thysql", "-N" };
    var skipped = try parse(std.testing.allocator, &dash_n, &env);
    defer skipped.deinit(std.testing.allocator);
    try std.testing.expect(!skipped.showColumnNames(.table));
}

test "delimiter option takes a value that is not empty or backslashed" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "--delimiter=$$" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("$$", options.delimiter);

    const empty = [_][]const u8{ "thysql", "--delimiter=" };
    try std.testing.expectError(Error.InvalidDelimiter, parse(std.testing.allocator, &empty, &env));

    const backslash = [_][]const u8{ "thysql", "--delimiter=\\" };
    try std.testing.expectError(Error.InvalidDelimiter, parse(std.testing.allocator, &backslash, &env));
}

test "usage lists every option in its group" {
    var buffer: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try renderUsage(&out);
    const text = out.buffered();

    try std.testing.expect(std.mem.indexOf(u8, text, "Connection options:\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Execution options:\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Output options:\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  -e, --execute=sql") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  -N, --skip-column-names") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --column-names") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  -?, --help") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  -V, --version") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  -C, --connection=name") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  -S, --socket=path") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --ssl-ca=file") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --skip-ssl") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --keychain-account=name") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  -J, --json") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --csv") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --result-format=format") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --clipboard-command=command") != null);
}

test "usage describes the complete, keychain, and completion subcommands" {
    var buffer: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try renderUsage(&out);
    const text = out.buffered();

    try std.testing.expect(std.mem.indexOf(u8, text, "       thysql complete -- WORDS...\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "       thysql keychain set|delete|status <conn>\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "       thysql completion bash\n") != null);
    // The -D form of complete is gone.
    try std.testing.expect(std.mem.indexOf(u8, text, "-D[prefix]") == null);
}

test "usage puts the help of a long flag on the line after it" {
    var buffer: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try renderUsage(&out);
    const text = out.buffered();

    try std.testing.expect(std.mem.indexOf(u8, text, "      --auth-command=command\n" ++ "                            " ++ "Run this shell command") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "It prints the password, or a JSON object of connection settings.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --skip-ssl-verify-server-cert\n" ++ "                            " ++ "Do not verify") != null);
    // A short flag fits, so its help stays on the same line.
    try std.testing.expect(std.mem.indexOf(u8, text, "  -C, --connection=name     Connect with") != null);
}

test "-P selects tcp and -S selects the socket; the last flag wins" {
    var env = testEnv();
    defer env.deinit();

    const socket_first = [_][]const u8{ "thysql", "-S", "/tmp/mysql.sock" };
    var by_socket = try parse(std.testing.allocator, &socket_first, &env);
    defer by_socket.deinit(std.testing.allocator);
    try std.testing.expectEqual(Protocol.socket, by_socket.protocol);
    try std.testing.expectEqualStrings("/tmp/mysql.sock", by_socket.socket);

    const port_after = [_][]const u8{ "thysql", "--socket=/tmp/mysql.sock", "-P", "3307" };
    var by_port = try parse(std.testing.allocator, &port_after, &env);
    defer by_port.deinit(std.testing.allocator);
    try std.testing.expectEqual(Protocol.tcp, by_port.protocol);
    try std.testing.expectEqual(@as(u32, 3307), by_port.port);

    const explicit = [_][]const u8{ "thysql", "-P", "3307", "--protocol=SOCKET" };
    var by_protocol = try parse(std.testing.allocator, &explicit, &env);
    defer by_protocol.deinit(std.testing.allocator);
    try std.testing.expectEqual(Protocol.socket, by_protocol.protocol);

    const plain = [_][]const u8{"thysql"};
    var none = try parse(std.testing.allocator, &plain, &env);
    defer none.deinit(std.testing.allocator);
    try std.testing.expectEqual(Protocol.default, none.protocol);
}

test "--protocol accepts tcp and socket, treats empty as unset, and rejects the rest" {
    var env = testEnv();
    defer env.deinit();

    const tcp = [_][]const u8{ "thysql", "--protocol=tcp" };
    var options = try parse(std.testing.allocator, &tcp, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqual(Protocol.tcp, options.protocol);

    const empty = [_][]const u8{ "thysql", "--protocol=" };
    var unset = try parse(std.testing.allocator, &empty, &env);
    defer unset.deinit(std.testing.allocator);
    try std.testing.expectEqual(Protocol.default, unset.protocol);

    const pipe = [_][]const u8{ "thysql", "--protocol=pipe" };
    try std.testing.expectError(Error.InvalidProtocol, parse(std.testing.allocator, &pipe, &env));
}

test "TLS path options imply --ssl, and --skip-ssl turns TLS off again" {
    var env = testEnv();
    defer env.deinit();

    const ca_only = [_][]const u8{ "thysql", "--ssl-ca=/tmp/ca.pem" };
    var with_ca = try parse(std.testing.allocator, &ca_only, &env);
    defer with_ca.deinit(std.testing.allocator);
    try std.testing.expect(with_ca.tls.enabled);
    try std.testing.expectEqualStrings("/tmp/ca.pem", with_ca.tls.ca);
    try std.testing.expectEqual(@as(?bool, null), with_ca.tls.verify_server_cert);

    const skipped = [_][]const u8{ "thysql", "--ssl-ca=/tmp/ca.pem", "--skip-ssl" };
    var off = try parse(std.testing.allocator, &skipped, &env);
    defer off.deinit(std.testing.allocator);
    try std.testing.expect(!off.tls.enabled);

    const reenabled = [_][]const u8{ "thysql", "--skip-ssl", "--ssl-cert", "client.pem", "--ssl-key=client-key.pem" };
    var on = try parse(std.testing.allocator, &reenabled, &env);
    defer on.deinit(std.testing.allocator);
    try std.testing.expect(on.tls.enabled);
    try std.testing.expectEqualStrings("client.pem", on.tls.cert);
    try std.testing.expectEqualStrings("client-key.pem", on.tls.key);

    const ssl_zero = [_][]const u8{ "thysql", "--ssl-ca=/tmp/ca.pem", "--ssl=0" };
    var disabled = try parse(std.testing.allocator, &ssl_zero, &env);
    defer disabled.deinit(std.testing.allocator);
    try std.testing.expect(!disabled.tls.enabled);

    const missing = [_][]const u8{ "thysql", "--ssl-capath" };
    try std.testing.expectError(Error.MissingOptionValue, parse(std.testing.allocator, &missing, &env));
}

test "TLS is on by default, and --skip-ssl turns it off" {
    var env = testEnv();
    defer env.deinit();

    const plain = [_][]const u8{"thysql"};
    var default = try parse(std.testing.allocator, &plain, &env);
    defer default.deinit(std.testing.allocator);
    try std.testing.expect(default.tls.enabled);
    try std.testing.expectEqual(@as(?bool, null), default.tls.verify_server_cert);

    const skip = [_][]const u8{ "thysql", "--skip-ssl" };
    var skipped = try parse(std.testing.allocator, &skip, &env);
    defer skipped.deinit(std.testing.allocator);
    try std.testing.expect(!skipped.tls.enabled);
}

test "TLS verify flag takes a boolean, with a skip form" {
    var env = testEnv();
    defer env.deinit();

    const bare = [_][]const u8{ "thysql", "--ssl", "--ssl-verify-server-cert" };
    var verified = try parse(std.testing.allocator, &bare, &env);
    defer verified.deinit(std.testing.allocator);
    try std.testing.expect(verified.tls.enabled);
    try std.testing.expectEqual(@as(?bool, true), verified.tls.verify_server_cert);

    const zero = [_][]const u8{ "thysql", "--ssl-verify-server-cert=0" };
    var unverified = try parse(std.testing.allocator, &zero, &env);
    defer unverified.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, false), unverified.tls.verify_server_cert);

    const skip = [_][]const u8{ "thysql", "--ssl-verify-server-cert", "--skip-ssl-verify-server-cert" };
    var skipped = try parse(std.testing.allocator, &skip, &env);
    defer skipped.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, false), skipped.tls.verify_server_cert);

    const bad = [_][]const u8{ "thysql", "--ssl-verify-server-cert=maybe" };
    try std.testing.expectError(Error.InvalidBoolValue, parse(std.testing.allocator, &bad, &env));
}

test "pager, tee, and show-warnings flags" {
    var env = testEnv();
    defer env.deinit();

    const bare = [_][]const u8{ "thysql", "--pager" };
    var bare_pager = try parse(std.testing.allocator, &bare, &env);
    defer bare_pager.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", bare_pager.pager.?);

    const given = [_][]const u8{ "thysql", "--pager=less -S", "--tee=/tmp/out.txt", "--show-warnings" };
    var options = try parse(std.testing.allocator, &given, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("less -S", options.pager.?);
    try std.testing.expectEqualStrings("/tmp/out.txt", options.tee.?);
    try std.testing.expect(options.show_warnings);

    const plain = [_][]const u8{"thysql"};
    var none = try parse(std.testing.allocator, &plain, &env);
    defer none.deinit(std.testing.allocator);
    try std.testing.expect(none.pager == null);
    try std.testing.expect(none.tee == null);
    try std.testing.expect(!none.show_warnings);

    const missing = [_][]const u8{ "thysql", "--tee" };
    try std.testing.expectError(Error.MissingOptionValue, parse(std.testing.allocator, &missing, &env));
}

test "--no-parser turns the parser off, and an option file can set it either way" {
    var env = testEnv();
    defer env.deinit();

    const plain = [_][]const u8{"thysql"};
    var defaults = try parse(std.testing.allocator, &plain, &env);
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expect(defaults.parser);

    const given = [_][]const u8{ "thysql", "--no-parser" };
    var options = try parse(std.testing.allocator, &given, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expect(!options.parser);

    const file_on = [_]OptionFile.Setting{.{ .name = "no-parser", .value = "0" }};
    var from_file = try parseWithSettings(std.testing.allocator, &plain, 1, &env, &file_on);
    defer from_file.deinit(std.testing.allocator);
    try std.testing.expect(from_file.parser);
}

test "prompt, auto-rehash, and reconnect flags, with their negative forms" {
    var env = testEnv();
    defer env.deinit();

    const plain = [_][]const u8{"thysql"};
    var defaults = try parse(std.testing.allocator, &plain, &env);
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expect(defaults.prompt == null);
    try std.testing.expect(defaults.auto_rehash);
    try std.testing.expect(defaults.reconnect);

    const given = [_][]const u8{ "thysql", "--prompt=\\u> ", "-A", "--skip-reconnect" };
    var options = try parse(std.testing.allocator, &given, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("\\u> ", options.prompt.?);
    try std.testing.expect(!options.auto_rehash);
    try std.testing.expect(!options.reconnect);

    const back_on = [_][]const u8{ "thysql", "--no-auto-rehash", "--auto-rehash", "--reconnect" };
    var restored = try parse(std.testing.allocator, &back_on, &env);
    defer restored.deinit(std.testing.allocator);
    try std.testing.expect(restored.auto_rehash);
    try std.testing.expect(restored.reconnect);

    const missing = [_][]const u8{ "thysql", "--prompt" };
    try std.testing.expectError(Error.MissingOptionValue, parse(std.testing.allocator, &missing, &env));

    const file_settings = [_]OptionFile.Setting{
        .{ .name = "auto-rehash", .value = "0" },
        .{ .name = "skip_reconnect", .value = null },
        .{ .name = "prompt", .value = "[\\d]> " },
    };
    const none = [_][]const u8{"thysql"};
    var from_file = try parseWithSettings(std.testing.allocator, &none, 1, &env, &file_settings);
    defer from_file.deinit(std.testing.allocator);
    try std.testing.expect(!from_file.auto_rehash);
    try std.testing.expect(!from_file.reconnect);
    try std.testing.expectEqualStrings("[\\d]> ", from_file.prompt.?);
}

test "usage describes the optional pager command and the tee file" {
    var buffer: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try renderUsage(&out);
    const text = out.buffered();

    try std.testing.expect(std.mem.indexOf(u8, text, "      --pager[=command]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --tee=file") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      --show-warnings") != null);
}

test "option-file settings sit between the environment and the command line" {
    var env = testEnv();
    defer env.deinit();
    try env.put("MARIADB_HOST", "env-host");
    try env.put("MYSQL_PWD", "env-secret");

    const settings = [_]OptionFile.Setting{
        .{ .name = "host", .value = "file-host" },
        .{ .name = "user", .value = "file-user" },
        .{ .name = "port", .value = "4000" },
    };
    const args = [_][]const u8{ "thysql", "-u", "cli-user" };
    var options = try parseWithSettings(std.testing.allocator, &args, 1, &env, &settings);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("file-host", options.host);
    try std.testing.expectEqualStrings("cli-user", options.user);
    try std.testing.expectEqual(@as(u32, 4000), options.port);
    try std.testing.expectEqualStrings("env-secret", options.password_source.literal);
}

test "parseWithSettings parses from the given index, skipping earlier arguments" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "ignored", "-u", "root", "app" };
    var options = try parseWithSettings(std.testing.allocator, &args, 2, &env, &.{});
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("root", options.user);
    try std.testing.expectEqualStrings("app", options.database);
}

test "a password in an option file beats MYSQL_PWD; a bare one prompts; an empty one clears it" {
    var env = testEnv();
    defer env.deinit();
    try env.put("MYSQL_PWD", "env-secret");
    const args = [_][]const u8{"thysql"};

    const from_file = [_]OptionFile.Setting{.{ .name = "password", .value = "file-secret" }};
    var with_password = try parseWithSettings(std.testing.allocator, &args, 1, &env, &from_file);
    defer with_password.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("file-secret", with_password.password_source.literal);

    const bare = [_]OptionFile.Setting{.{ .name = "password", .value = null }};
    var prompting = try parseWithSettings(std.testing.allocator, &args, 1, &env, &bare);
    defer prompting.deinit(std.testing.allocator);
    try std.testing.expect(prompting.password_source == .prompt);

    const empty = [_]OptionFile.Setting{.{ .name = "password", .value = "" }};
    var cleared = try parseWithSettings(std.testing.allocator, &args, 1, &env, &empty);
    defer cleared.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", cleared.password_source.literal);

    // -p on the command line still prompts over a password from the file.
    const prompt_flag = [_][]const u8{ "thysql", "-p" };
    var cli_prompt = try parseWithSettings(std.testing.allocator, &prompt_flag, 1, &env, &from_file);
    defer cli_prompt.deinit(std.testing.allocator);
    try std.testing.expect(cli_prompt.password_source == .prompt);
}

test "auth-command sets the password source from a flag and from an option file, and the last one wins" {
    var env = testEnv();
    defer env.deinit();
    try env.put("MYSQL_PWD", "env-secret");

    const flag = [_][]const u8{ "thysql", "--auth-command=print-token" };
    var by_flag = try parse(std.testing.allocator, &flag, &env);
    defer by_flag.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("print-token", by_flag.password_source.command);

    const from_file = [_]OptionFile.Setting{.{ .name = "auth_command", .value = "file-token" }};
    const args = [_][]const u8{"thysql"};
    var by_file = try parseWithSettings(std.testing.allocator, &args, 1, &env, &from_file);
    defer by_file.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("file-token", by_file.password_source.command);

    // A -p after the file's auth-command prompts instead.
    const prompt_flag = [_][]const u8{ "thysql", "-p" };
    var prompting = try parseWithSettings(std.testing.allocator, &prompt_flag, 1, &env, &from_file);
    defer prompting.deinit(std.testing.allocator);
    try std.testing.expect(prompting.password_source == .prompt);

    // The option needs a value.
    const bare = [_][]const u8{ "thysql", "--auth-command" };
    try std.testing.expectError(Error.MissingOptionValue, parse(std.testing.allocator, &bare, &env));
}

test "a connection field from the command line is locked; the same field from a file is not" {
    var env = testEnv();
    defer env.deinit();
    try env.put("MYSQL_PWD", "env-secret");

    const settings = [_]OptionFile.Setting{
        .{ .name = "host", .value = "file-host" },
        .{ .name = "ssl-ca", .value = "/file/ca.pem" },
    };
    const file_only = [_][]const u8{"thysql"};
    var from_file = try parseWithSettings(std.testing.allocator, &file_only, 1, &env, &settings);
    defer from_file.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), from_file.lockedFields().count());

    const args = [_][]const u8{ "thysql", "-h", "cli-host", "--ssl-ca=/cli/ca.pem", "app" };
    var from_cli = try parseWithSettings(std.testing.allocator, &args, 1, &env, &settings);
    defer from_cli.deinit(std.testing.allocator);
    const locked = from_cli.lockedFields();
    try std.testing.expect(locked.contains(.host));
    try std.testing.expect(locked.contains(.database));
    try std.testing.expect(locked.contains(.ssl_ca));
    // A path option turns TLS on, so the TLS switch is locked too.
    try std.testing.expect(locked.contains(.ssl));
    try std.testing.expect(!locked.contains(.user));
    try std.testing.expect(!locked.contains(.password));
}

test "-P and -S lock the protocol they select; --skip-ssl locks TLS; -p locks the password; --auth-command locks nothing" {
    var env = testEnv();
    defer env.deinit();

    const port_flag = [_][]const u8{ "thysql", "-P", "3307", "--auth-command=print-json" };
    var by_port = try parseWithSettings(std.testing.allocator, &port_flag, 1, &env, &.{});
    defer by_port.deinit(std.testing.allocator);
    const port_locked = by_port.lockedFields();
    try std.testing.expect(port_locked.contains(.port));
    try std.testing.expect(port_locked.contains(.protocol));
    try std.testing.expect(!port_locked.contains(.host));
    try std.testing.expect(!port_locked.contains(.password));

    const socket_flag = [_][]const u8{ "thysql", "--skip-ssl", "-S", "/tmp/cli.sock" };
    var by_socket = try parseWithSettings(std.testing.allocator, &socket_flag, 1, &env, &.{});
    defer by_socket.deinit(std.testing.allocator);
    const socket_locked = by_socket.lockedFields();
    try std.testing.expect(socket_locked.contains(.socket));
    try std.testing.expect(socket_locked.contains(.protocol));
    try std.testing.expect(socket_locked.contains(.ssl));
    try std.testing.expect(!socket_locked.contains(.port));

    const prompt_flag = [_][]const u8{ "thysql", "--password" };
    var by_prompt = try parseWithSettings(std.testing.allocator, &prompt_flag, 1, &env, &.{});
    defer by_prompt.deinit(std.testing.allocator);
    try std.testing.expect(by_prompt.lockedFields().contains(.password));
}

test "option-file names treat dashes and underscores alike, accept loose-, and ignore unknown names" {
    var env = testEnv();
    defer env.deinit();

    const settings = [_]OptionFile.Setting{
        .{ .name = "skip_column_names", .value = null },
        .{ .name = "loose-port", .value = "4001" },
        .{ .name = "loose_user", .value = "loose-user" },
        .{ .name = "no-such-option", .value = "1" },
        .{ .name = "loose-no-such-option", .value = null },
        .{ .name = "", .value = "nameless" },
    };
    const args = [_][]const u8{"thysql"};
    var options = try parseWithSettings(std.testing.allocator, &args, 1, &env, &settings);
    defer options.deinit(std.testing.allocator);
    try std.testing.expect(!options.column_names);
    try std.testing.expectEqual(@as(u32, 4001), options.port);
    try std.testing.expectEqualStrings("loose-user", options.user);
}

test "command-line long options also accept underscores" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "--skip_column_names", "--database=app" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expect(!options.column_names);
    try std.testing.expectEqualStrings("app", options.database);
}

test "boolean option-file values: bare means on, 0 means off, and skip- inverts" {
    var env = testEnv();
    defer env.deinit();
    const args = [_][]const u8{"thysql"};

    const batch_on = [_]OptionFile.Setting{.{ .name = "batch", .value = null }};
    var on = try parseWithSettings(std.testing.allocator, &args, 1, &env, &batch_on);
    defer on.deinit(std.testing.allocator);
    try std.testing.expect(on.batch);

    const batch_off = [_]OptionFile.Setting{ .{ .name = "batch", .value = null }, .{ .name = "batch", .value = "0" } };
    var off = try parseWithSettings(std.testing.allocator, &args, 1, &env, &batch_off);
    defer off.deinit(std.testing.allocator);
    try std.testing.expect(!off.batch);

    const skip_zero = [_]OptionFile.Setting{.{ .name = "skip-column-names", .value = "0" }};
    var shown = try parseWithSettings(std.testing.allocator, &args, 1, &env, &skip_zero);
    defer shown.deinit(std.testing.allocator);
    try std.testing.expect(shown.column_names);

    const column_zero = [_]OptionFile.Setting{.{ .name = "column-names", .value = "off" }};
    var hidden = try parseWithSettings(std.testing.allocator, &args, 1, &env, &column_zero);
    defer hidden.deinit(std.testing.allocator);
    try std.testing.expect(!hidden.column_names);

    const ssl_skip = [_]OptionFile.Setting{.{ .name = "skip_ssl", .value = null }};
    var no_tls = try parseWithSettings(std.testing.allocator, &args, 1, &env, &ssl_skip);
    defer no_tls.deinit(std.testing.allocator);
    try std.testing.expect(!no_tls.tls.enabled);

    const ssl_skip_zero = [_]OptionFile.Setting{.{ .name = "skip-ssl", .value = "0" }};
    var tls_on = try parseWithSettings(std.testing.allocator, &args, 1, &env, &ssl_skip_zero);
    defer tls_on.deinit(std.testing.allocator);
    try std.testing.expect(tls_on.tls.enabled);

    const verify_skip_zero = [_]OptionFile.Setting{.{ .name = "skip-ssl-verify-server-cert", .value = "0" }};
    var verified = try parseWithSettings(std.testing.allocator, &args, 1, &env, &verify_skip_zero);
    defer verified.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, true), verified.tls.verify_server_cert);

    const ssl_off = [_]OptionFile.Setting{.{ .name = "ssl", .value = "off" }};
    var ssl_disabled = try parseWithSettings(std.testing.allocator, &args, 1, &env, &ssl_off);
    defer ssl_disabled.deinit(std.testing.allocator);
    try std.testing.expect(!ssl_disabled.tls.enabled);

    const silent_twice = [_]OptionFile.Setting{ .{ .name = "silent", .value = null }, .{ .name = "silent", .value = null } };
    var doubled = try parseWithSettings(std.testing.allocator, &args, 1, &env, &silent_twice);
    defer doubled.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 2), doubled.silent);

    const silent_reset = [_]OptionFile.Setting{ .{ .name = "silent", .value = null }, .{ .name = "silent", .value = "0" } };
    var reset = try parseWithSettings(std.testing.allocator, &args, 1, &env, &silent_reset);
    defer reset.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), reset.silent);
}

test "option-file values are checked like command-line values" {
    var env = testEnv();
    defer env.deinit();
    const args = [_][]const u8{"thysql"};

    const bad_port = [_]OptionFile.Setting{.{ .name = "port", .value = "abc" }};
    try std.testing.expectError(Error.InvalidPort, parseWithSettings(std.testing.allocator, &args, 1, &env, &bad_port));

    const bare_host = [_]OptionFile.Setting{.{ .name = "host", .value = null }};
    try std.testing.expectError(Error.MissingOptionValue, parseWithSettings(std.testing.allocator, &args, 1, &env, &bare_host));

    const bad_protocol = [_]OptionFile.Setting{.{ .name = "protocol", .value = "pipe" }};
    try std.testing.expectError(Error.InvalidProtocol, parseWithSettings(std.testing.allocator, &args, 1, &env, &bad_protocol));

    const empty_delimiter = [_]OptionFile.Setting{.{ .name = "delimiter", .value = "" }};
    try std.testing.expectError(Error.InvalidDelimiter, parseWithSettings(std.testing.allocator, &args, 1, &env, &empty_delimiter));

    const bad_bool = [_]OptionFile.Setting{.{ .name = "batch", .value = "maybe" }};
    try std.testing.expectError(Error.InvalidBoolValue, parseWithSettings(std.testing.allocator, &args, 1, &env, &bad_bool));
}

test "--connect-timeout takes seconds, from the command line and from option files" {
    var env = testEnv();
    defer env.deinit();

    const plain = [_][]const u8{"thysql"};
    var none = try parse(std.testing.allocator, &plain, &env);
    defer none.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), none.connect_timeout);

    const flag = [_][]const u8{ "thysql", "--connect-timeout=5" };
    var by_flag = try parse(std.testing.allocator, &flag, &env);
    defer by_flag.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 5), by_flag.connect_timeout);

    const file = [_]OptionFile.Setting{.{ .name = "connect_timeout", .value = "7" }};
    var from_file = try parseWithSettings(std.testing.allocator, &plain, 1, &env, &file);
    defer from_file.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 7), from_file.connect_timeout);

    var flag_over_file = try parseWithSettings(std.testing.allocator, &flag, 1, &env, &file);
    defer flag_over_file.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 5), flag_over_file.connect_timeout);
}

test "a bad --connect-timeout value is rejected, from the command line or an option file" {
    var env = testEnv();
    defer env.deinit();

    const words = [_][]const u8{ "thysql", "--connect-timeout=soon" };
    try std.testing.expectError(Error.InvalidConnectTimeout, parse(std.testing.allocator, &words, &env));

    const negative = [_]OptionFile.Setting{.{ .name = "connect-timeout", .value = "-1" }};
    const plain = [_][]const u8{"thysql"};
    try std.testing.expectError(Error.InvalidConnectTimeout, parseWithSettings(std.testing.allocator, &plain, 1, &env, &negative));
}

test "help and version are not read from option files" {
    var env = testEnv();
    defer env.deinit();

    const settings = [_]OptionFile.Setting{ .{ .name = "help", .value = null }, .{ .name = "version", .value = null } };
    const args = [_][]const u8{"thysql"};
    var options = try parseWithSettings(std.testing.allocator, &args, 1, &env, &settings);
    defer options.deinit(std.testing.allocator);
    try std.testing.expect(!options.show_help);
    try std.testing.expect(!options.show_version);
}

test "--theme sets the choice, and a bad value is an error" {
    var env = testEnv();
    defer env.deinit();

    const flag = [_][]const u8{ "thysql", "--theme=catppuccin" };
    var options = try parse(std.testing.allocator, &flag, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("catppuccin-mocha", options.theme.?.pair.dark);

    const bad = [_][]const u8{ "thysql", "--theme", "purple" };
    try std.testing.expectError(Error.InvalidTheme, parse(std.testing.allocator, &bad, &env));
    const missing = [_][]const u8{ "thysql", "--theme" };
    try std.testing.expectError(Error.MissingOptionValue, parse(std.testing.allocator, &missing, &env));
}

test "theme is not read from option files, so it comes only from --theme or the config file" {
    var env = testEnv();
    defer env.deinit();
    const args = [_][]const u8{"thysql"};
    const settings = [_]OptionFile.Setting{.{ .name = "theme", .value = "catppuccin-mocha" }};
    var options = try parseWithSettings(std.testing.allocator, &args, 1, &env, &settings);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Theme.Choice, null), options.theme);
}

test "every boolean flag can be set from an option file, bare and with a value" {
    var env = testEnv();
    defer env.deinit();
    const args = [_][]const u8{"thysql"};

    for (specs) |spec| {
        if (spec.arg != .none or spec.group == .other) continue;
        for ([_]?[]const u8{ null, "0" }) |value| {
            const settings = [_]OptionFile.Setting{.{ .name = spec.long, .value = value }};
            var options = parseWithSettings(std.testing.allocator, &args, 1, &env, &settings) catch |err| {
                std.debug.panic("--{s} from an option file failed: {s}", .{ spec.long, @errorName(err) });
            };
            options.deinit(std.testing.allocator);
        }
    }
}

test "--defaults-file, --defaults-extra-file, --no-defaults, and --print-defaults must come first" {
    var env = testEnv();
    defer env.deinit();

    const late_file = [_][]const u8{ "thysql", "-u", "root", "--defaults-file=/tmp/a.cnf" };
    try std.testing.expectError(Error.DefaultsOptionMisplaced, parse(std.testing.allocator, &late_file, &env));

    const late_print = [_][]const u8{ "thysql", "--print-defaults" };
    try std.testing.expectError(Error.DefaultsOptionMisplaced, parse(std.testing.allocator, &late_print, &env));

    const late_none = [_][]const u8{ "thysql", "--no-defaults" };
    try std.testing.expectError(Error.DefaultsOptionMisplaced, parse(std.testing.allocator, &late_none, &env));
}

test "connectionArg finds the last -C, in every form" {
    const separate = [_][]const u8{ "thysql", "-C", "local", "-Cmain/ro", "--connection", "first", "--connection=last" };
    try std.testing.expectEqualStrings("last", connectionArg(&separate, 1).?);

    const attached = [_][]const u8{ "thysql", "-Clocal" };
    try std.testing.expectEqualStrings("local", connectionArg(&attached, 1).?);

    const clustered = [_][]const u8{ "thysql", "-sCmain" };
    try std.testing.expectEqualStrings("main", connectionArg(&clustered, 1).?);

    const after_positional = [_][]const u8{ "thysql", "app", "-C", "local" };
    try std.testing.expectEqualStrings("local", connectionArg(&after_positional, 1).?);

    const missing = [_][]const u8{ "thysql", "-C" };
    try std.testing.expectEqual(@as(?[]const u8, null), connectionArg(&missing, 1));
}

test "connectionArg skips -C that is the value of another option or follows --, and starts at first" {
    const execute = [_][]const u8{ "thysql", "-e", "-C" };
    try std.testing.expectEqual(@as(?[]const u8, null), connectionArg(&execute, 1));

    const database = [_][]const u8{ "thysql", "-D", "-C", "--database=-C" };
    try std.testing.expectEqual(@as(?[]const u8, null), connectionArg(&database, 1));

    const host_cluster = [_][]const u8{ "thysql", "-sh", "-C" };
    try std.testing.expectEqual(@as(?[]const u8, null), connectionArg(&host_cluster, 1));

    const after_dd = [_][]const u8{ "thysql", "--", "-C", "local" };
    try std.testing.expectEqual(@as(?[]const u8, null), connectionArg(&after_dd, 1));

    const before_first = [_][]const u8{ "thysql", "-C", "skipped", "-C", "used" };
    try std.testing.expectEqualStrings("used", connectionArg(&before_first, 3).?);
}

test "-C is accepted by parse and does not set the name itself" {
    var env = testEnv();
    defer env.deinit();

    const args = [_][]const u8{ "thysql", "-C", "local", "-e", "select 1" };
    var options = try parse(std.testing.allocator, &args, &env);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?[]const u8, null), options.connection);
    try std.testing.expectEqualStrings("select 1", options.executeText().?);
}

test "withoutConnectionArgs drops the connection flags and keeps the session ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const args = [_][]const u8{ "thysql", "-hx", "-s", "--port", "3307", "--connect-timeout=5", "--reconnect", "db1" };
    const kept = try withoutConnectionArgs(allocator, &args, 1);
    try std.testing.expectEqual(@as(usize, 4), kept.len);
    try std.testing.expectEqualStrings("thysql", kept[0]);
    try std.testing.expectEqualStrings("-s", kept[1]);
    try std.testing.expectEqualStrings("--connect-timeout=5", kept[2]);
    try std.testing.expectEqualStrings("--reconnect", kept[3]);
}

test "withoutConnectionArgs splits a short cluster and drops a value taken from the next word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // -Ns keeps both flags. -sh x drops h and its value x, and keeps s.
    const args = [_][]const u8{ "thysql", "-Ns", "-sh", "x", "-C", "local", "-p", "-N" };
    const kept = try withoutConnectionArgs(allocator, &args, 1);
    try std.testing.expectEqual(@as(usize, 5), kept.len);
    try std.testing.expectEqualStrings("-N", kept[1]);
    try std.testing.expectEqualStrings("-s", kept[2]);
    try std.testing.expectEqualStrings("-s", kept[3]);
    try std.testing.expectEqualStrings("-N", kept[4]);
}

test "a rebuilt command line parses without the connection flags" {
    var env = testEnv();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const args = [_][]const u8{ "thysql", "-h", "other.example", "-P", "9", "--table" };
    const kept = try withoutConnectionArgs(arena.allocator(), &args, 1);
    var options = try parseWithSettings(std.testing.allocator, kept, 1, &env, &.{});
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("localhost", options.host);
    try std.testing.expectEqual(@as(u32, 3306), options.port);
    try std.testing.expectEqual(ResultFormat.table, options.result_format.?);
}
