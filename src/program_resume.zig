//! OSC 7577 program resume reports. The encoder is pure; callers pass a writer that
//! targets the terminal directly so reports do not enter query or tee output.

const std = @import("std");
const Options = @import("options.zig");
const OptionFile = @import("option_file.zig");
const Password = @import("password.zig");

pub const max_sequence_bytes = 2048;
pub const max_arguments = 64;
const Environ = std.process.Environ;

pub const TargetSnapshot = struct {
    host: []const u8,
    user: []const u8,
    database: []const u8,
    port: u32,
    socket: []const u8,
    protocol: []const u8,
    connect_timeout: u32,
    tls_enabled: bool,
    tls_verify: bool,
    tls_values: [8][]const u8 = .{ "", "", "", "", "", "", "", "" },
    auth: AuthSnapshot,
    delimiter: []const u8 = ";",
    connection: []const u8 = "",
};

pub const AuthSnapshot = union(enum) {
    command: []const u8,
    keychain: []const u8,
    prompt,
    passwordless,
};

/// Build a restart command from resolved target values. Defaults are disabled first;
/// protocol=default is deliberately represented by omitting the protocol option.
pub fn buildArguments(allocator: std.mem.Allocator, executable: []const u8, target: TargetSnapshot) ![][]const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    errdefer args.deinit(allocator);
    try args.append(allocator, executable);
    try args.append(allocator, "--no-defaults");
    if (target.connection.len > 0) try addOption(allocator, &args, "connection", target.connection);

    try addOption(allocator, &args, "host", target.host);
    try addOption(allocator, &args, "user", target.user);
    try addOption(allocator, &args, "database", target.database);
    try addNumber(allocator, &args, "port", target.port);
    if (target.protocol.len != 0 and !std.mem.eql(u8, target.protocol, "default")) {
        if (std.mem.eql(u8, target.protocol, "socket")) {
            try addOption(allocator, &args, "socket", target.socket);
        } else if (std.mem.eql(u8, target.protocol, "tcp")) {
            try addOption(allocator, &args, "socket", "");
            try args.append(allocator, "--protocol=tcp");
        } else return error.InvalidProtocol;
    } else if (target.socket.len > 0) {
        try addOption(allocator, &args, "socket", target.socket);
    }
    try addNumber(allocator, &args, "connect-timeout", target.connect_timeout);
    inline for (.{ "ssl-ca", "ssl-capath", "ssl-cert", "ssl-key", "ssl-cipher", "ssl-crl", "ssl-crlpath", "tls-version" }, 0..) |name, i| {
        try addOption(allocator, &args, name, target.tls_values[i]);
    }
    try args.append(allocator, if (target.tls_enabled) "--ssl" else "--skip-ssl");
    try args.append(allocator, if (target.tls_verify) "--ssl-verify-server-cert=1" else "--ssl-verify-server-cert=0");
    try addOption(allocator, &args, "delimiter", target.delimiter);
    switch (target.auth) {
        .command => |command| try addOption(allocator, &args, "auth-command", command),
        .keychain => |account| {
            try args.append(allocator, "--keychain");
            if (account.len > 0) try addOption(allocator, &args, "keychain-account", account);
        },
        .prompt => try args.append(allocator, "--password"),
        .passwordless => try args.append(allocator, "--no-password"),
    }
    return args.toOwnedSlice(allocator);
}

fn addOption(allocator: std.mem.Allocator, args: *std.ArrayList([]const u8), name: []const u8, value: []const u8) !void {
    const option = try std.fmt.allocPrint(allocator, "--{s}={s}", .{ name, value });
    try args.append(allocator, option);
}

fn addNumber(allocator: std.mem.Allocator, args: *std.ArrayList([]const u8), name: []const u8, value: u32) !void {
    const option = try std.fmt.allocPrint(allocator, "--{s}={d}", .{ name, value });
    try args.append(allocator, option);
}

fn hasArgument(args: []const []const u8, wanted: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, wanted)) return true;
    }
    return false;
}

pub const EncodeError = error{
    InvalidToken,
    InvalidPid,
    InvalidTime,
    InvalidArguments,
    InvalidExecutable,
    InvalidCwd,
    InvalidText,
    ReportTooLarge,
};

/// Encode a complete OSC 7577 register or clear sequence.
pub fn encode(
    allocator: std.mem.Allocator,
    pid: u32,
    unix_time: u64,
    argv: ?[]const []const u8,
    cwd: ?[]const u8,
    token: []const u8,
) (EncodeError || std.mem.Allocator.Error)![]u8 {
    try validateToken(token);
    if (pid == 0) return error.InvalidPid;
    if (unix_time == 0) return error.InvalidTime;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);

    if (argv) |args| {
        if (args.len == 0 or args.len > max_arguments) return error.InvalidArguments;
        try validateText(args[0]);
        if (args[0].len == 0) return error.InvalidExecutable;
        if (!isAbsolutePath(args[0]) and (args[0][0] == '-' or std.mem.indexOfScalar(u8, args[0], '/') != null)) {
            return error.InvalidExecutable;
        }

        try appendFormat(allocator, &body, "pid={d}:time={d}:argv=", .{ pid, unix_time });
        for (args, 0..) |arg, i| {
            try validateText(arg);
            if (i > 0) try body.append(allocator, ',');
            const encoded_len = std.base64.standard.Encoder.calcSize(arg.len);
            const encoded = try allocator.alloc(u8, encoded_len);
            defer allocator.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, arg);
            try body.appendSlice(allocator, encoded);
        }
        if (cwd) |directory| {
            try validateText(directory);
            if (!isAbsolutePath(directory)) return error.InvalidCwd;
            try body.appendSlice(allocator, ":cwd=");
            const encoded_len = std.base64.standard.Encoder.calcSize(directory.len);
            const encoded = try allocator.alloc(u8, encoded_len);
            defer allocator.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, directory);
            try body.appendSlice(allocator, encoded);
        }
    } else {
        if (cwd != null) return error.InvalidCwd;
        try appendFormat(allocator, &body, "pid={d}:time={d}:clear=1", .{ pid, unix_time });
    }

    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(body.items);
    hash.update(":");
    hash.update(token);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hash.final(&digest);

    try body.appendSlice(allocator, ":mac=");
    for (digest) |byte| {
        const hex = "0123456789abcdef";
        try body.append(allocator, hex[byte >> 4]);
        try body.append(allocator, hex[byte & 0x0f]);
    }

    const sequence_len = "\x1b]7577;".len + body.items.len + "\x1b\\".len;
    if (sequence_len > max_sequence_bytes) return error.ReportTooLarge;
    var sequence: std.ArrayList(u8) = .empty;
    errdefer sequence.deinit(allocator);
    try sequence.appendSlice(allocator, "\x1b]7577;");
    try sequence.appendSlice(allocator, body.items);
    try sequence.appendSlice(allocator, "\x1b\\");
    return sequence.toOwnedSlice(allocator);
}

/// Best-effort report using OSC7577_TOKEN from the supplied environment map. A
/// missing or malformed token or terminal write failure is ignored. Invalid
/// replacement commands clear older records rather than leaving them stale.
pub fn report(
    allocator: std.mem.Allocator,
    environment: *const Environ.Map,
    terminal: *std.Io.Writer,
    pid: u32,
    unix_time: u64,
    argv: []const []const u8,
    cwd: ?[]const u8,
) void {
    const token = environment.get("OSC7577_TOKEN") orelse return;
    const sequence = encode(allocator, pid, unix_time, argv, cwd, token) catch {
        writeClear(allocator, terminal, pid, unix_time, token);
        return;
    };
    defer allocator.free(sequence);
    terminal.writeAll(sequence) catch return;
    terminal.flush() catch {};
}

/// Best-effort removal of this process's resume record.
pub fn clear(
    allocator: std.mem.Allocator,
    environment: *const Environ.Map,
    terminal: *std.Io.Writer,
    pid: u32,
    unix_time: u64,
) void {
    const token = environment.get("OSC7577_TOKEN") orelse return;
    writeClear(allocator, terminal, pid, unix_time, token);
}

fn writeClear(
    allocator: std.mem.Allocator,
    terminal: *std.Io.Writer,
    pid: u32,
    unix_time: u64,
    token: []const u8,
) void {
    const sequence = encode(allocator, pid, unix_time, null, null, token) catch return;
    defer allocator.free(sequence);
    terminal.writeAll(sequence) catch return;
    terminal.flush() catch {};
}

fn validateToken(token: []const u8) EncodeError!void {
    if (token.len < 22 or token.len > 64) return error.InvalidToken;
    for (token) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.InvalidToken;
    }
}

fn validateText(text: []const u8) EncodeError!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        if (byte < 0x20 or byte == 0x7f) return error.InvalidText;
        if (byte == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) {
            return error.InvalidText;
        }
    }
}

fn isAbsolutePath(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
}

fn appendFormat(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(u8),
    comptime format: []const u8,
    args: anytype,
) std.mem.Allocator.Error!void {
    const text = try std.fmt.allocPrint(allocator, format, args);
    defer allocator.free(text);
    try list.appendSlice(allocator, text);
}

test "register and clear match protocol vectors" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "nvim", "-S", "/home/user/.local/state/nvim/sessions/8f2c1d.vim" };
    const register = try encode(allocator, 74877, 1795543200, &args, null, "dummy-token-replace-me");
    defer allocator.free(register);
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:argv=bnZpbQ==,LVM=,L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt:mac=9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b\x1b\\",
        register,
    );

    const clear_report = try encode(allocator, 74877, 1795543200, null, null, "dummy-token-replace-me");
    defer allocator.free(clear_report);
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\",
        clear_report,
    );
}

test "encoder validates arguments, executable, cwd, token and UTF-8 controls" {
    const allocator = std.testing.allocator;
    const token = "0123456789012345678901";
    try std.testing.expectError(error.InvalidArguments, encode(allocator, 1, 1, &.{}, null, token));
    try std.testing.expectError(error.InvalidExecutable, encode(allocator, 1, 1, &.{""}, null, token));
    try std.testing.expectError(error.InvalidExecutable, encode(allocator, 1, 1, &.{"./thysql"}, null, token));
    try std.testing.expectError(error.InvalidExecutable, encode(allocator, 1, 1, &.{"-thysql"}, null, token));
    try std.testing.expectError(error.InvalidCwd, encode(allocator, 1, 1, &.{"thysql"}, "relative", token));
    try std.testing.expectError(error.InvalidText, encode(allocator, 1, 1, &.{ "thysql", "bad\narg" }, null, token));
    try std.testing.expectError(error.InvalidText, encode(allocator, 1, 1, &.{ "thysql", "bad\xC2\x85arg" }, null, token));
    try std.testing.expectError(error.InvalidText, encode(allocator, 1, 1, &.{ "thysql", "bad\xffarg" }, null, token));
    try std.testing.expectError(error.InvalidToken, encode(allocator, 1, 1, &.{"thysql"}, null, "short"));
}

test "encoder preserves Unicode and empty non-executable arguments" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "thysql", "", "数据库" };
    const report_bytes = try encode(allocator, 7, 8, &args, "/tmp", "0123456789012345678901");
    defer allocator.free(report_bytes);
    try std.testing.expect(std.mem.indexOf(u8, report_bytes, "argv=dGh5c3Fs,,") != null);
    try std.testing.expect(std.mem.indexOf(u8, report_bytes, ":cwd=L3RtcA==:mac=") != null);
}

test "encoder enforces argument and byte limits" {
    const allocator = std.testing.allocator;
    const token = "0123456789012345678901";
    var too_many: [max_arguments + 1][]const u8 = undefined;
    @memset(&too_many, "x");
    try std.testing.expectError(error.InvalidArguments, encode(allocator, 1, 1, &too_many, null, token));

    const large_arg = try allocator.alloc(u8, max_sequence_bytes);
    defer allocator.free(large_arg);
    @memset(large_arg, 'a');
    try std.testing.expectError(error.ReportTooLarge, encode(allocator, 1, 1, &.{ "thysql", large_arg }, null, token));
}

test "report and clear do nothing without a token" {
    const allocator = std.testing.allocator;
    var environment = Environ.Map.init(allocator);
    defer environment.deinit();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &output);
    defer output = writer.toArrayList();
    report(allocator, &environment, &writer.writer, 1, 1, &.{"thysql"}, null);
    clear(allocator, &environment, &writer.writer, 1, 1);
    try std.testing.expectEqual(@as(usize, 0), writer.written().len);
}

test "invalid replacement command clears the previous record" {
    const allocator = std.testing.allocator;
    var environment = Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("OSC7577_TOKEN", "0123456789012345678901");

    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    report(allocator, &environment, &writer.writer, 1, 1, &.{ "thysql", "bad\narg" }, null);

    const expected = try encode(allocator, 1, 1, null, null, environment.get("OSC7577_TOKEN").?);
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, writer.written());
}

test "canonical arguments parse as a locked target and retain credential precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base = TargetSnapshot{
        .host = "localhost",
        .user = "root",
        .database = "resume_a",
        .port = 3306,
        .socket = "/private/tmp/thysql-resume-mariadb/db.sock",
        .protocol = "socket",
        .connect_timeout = 0,
        .tls_enabled = false,
        .tls_verify = false,
        .auth = .passwordless,
        .connection = "primary",
    };
    const args = try buildArguments(allocator, "/usr/local/bin/thysql", base);
    try std.testing.expectEqualStrings("/usr/local/bin/thysql", args[0]);
    try std.testing.expect(hasArgument(args, "--connection=primary"));

    var env = Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("MYSQL_PWD", "environment-secret");

    var parsed = try Options.parseWithSettings(allocator, args, 2, &env, &.{});
    defer parsed.deinit(allocator);
    try std.testing.expectEqualStrings("localhost", parsed.host);
    try std.testing.expectEqualStrings("root", parsed.user);
    try std.testing.expectEqualStrings("resume_a", parsed.database);
    try std.testing.expectEqualStrings("/private/tmp/thysql-resume-mariadb/db.sock", parsed.socket);
    try std.testing.expectEqual(Options.Protocol.socket, parsed.protocol);
    try std.testing.expect(!parsed.tls.enabled);
    try std.testing.expectEqualStrings("", parsed.tls.ca);
    try std.testing.expect(parsed.password_source == .literal);
    try std.testing.expectEqualStrings("", parsed.password_source.literal);

    const locked = parsed.lockedFields();
    inline for (.{ .host, .port, .user, .database, .socket, .protocol, .ssl }) |field| {
        try std.testing.expect(locked.contains(field));
    }

    const json_settings = Password.Settings{
        .host = "changed.example",
        .port = 4406,
        .user = "changed-user",
        .database = "changed-db",
        .socket = "/tmp/changed.sock",
        .protocol = .tcp,
    };
    Password.applySettings(&parsed, json_settings, locked);
    try std.testing.expectEqualStrings("localhost", parsed.host);
    try std.testing.expectEqualStrings("root", parsed.user);
    try std.testing.expectEqualStrings("resume_a", parsed.database);
    try std.testing.expectEqual(@as(u32, 3306), parsed.port);
    try std.testing.expectEqualStrings("/private/tmp/thysql-resume-mariadb/db.sock", parsed.socket);
    try std.testing.expectEqual(Options.Protocol.socket, parsed.protocol);
    const password_env_args = [_][]const u8{ "thysql", "--no-defaults", "--host=localhost" };
    const no_password_args = [_][]const u8{ "thysql", "--no-defaults", "--host=localhost", "--no-password" };
    var no_password = try Options.parseWithSettings(allocator, &no_password_args, 2, &env, &.{});
    defer no_password.deinit(allocator);
    try std.testing.expectEqualStrings("", no_password.password_source.literal);

    const disabled_no_password = [_]OptionFile.Setting{.{ .name = "no-password", .value = "0" }};
    var existing_source = try Options.parseWithSettings(allocator, &password_env_args, 2, &env, &disabled_no_password);
    defer existing_source.deinit(allocator);
    try std.testing.expectEqualStrings("environment-secret", existing_source.password_source.literal);

    var tcp = base;
    tcp.protocol = "tcp";
    tcp.socket = "";
    tcp.auth = .{ .command = "print-secret" };
    const tcp_args = try buildArguments(allocator, "/bin/thysql", tcp);
    try std.testing.expect(hasArgument(tcp_args, "--protocol=tcp"));
    try std.testing.expect(hasArgument(tcp_args, "--auth-command=print-secret"));

    tcp.auth = .{ .keychain = "prod-account" };
    const keychain_args = try buildArguments(allocator, "thysql", tcp);
    try std.testing.expect(hasArgument(keychain_args, "--keychain-account=prod-account"));
    try std.testing.expect(!hasArgument(keychain_args, "--password"));

    tcp.protocol = "mystery";
    try std.testing.expectError(error.InvalidProtocol, buildArguments(allocator, "thysql", tcp));
}
