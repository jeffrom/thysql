//! OSC 7577 program resume reports. The encoder is pure; callers pass a writer that
//! targets the terminal directly so reports do not enter query or tee output.

const std = @import("std");

pub const max_sequence_bytes = 2048;
pub const max_arguments = 64;
const Environ = std.process.Environ;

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
