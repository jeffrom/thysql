//! `\watch`: runs a statement on the current session again and again, and shows its results
//! only when they change. Each poll stores every result the statement returns, reduces them to
//! a `Fingerprint`, and renders them only when that differs from the one last shown, so an
//! unchanged poll prints nothing at all. `run` is the loop. It takes the poll, the display and
//! the wait from a runner, so it is tested here without a server. src/root.zig has the runner
//! for the REPL.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Mysql = @import("mysql.zig");

/// A hash of what a poll returned that the user can see: the result-set boundaries, the column
/// names and types in order, every row in order with NULL told apart from an empty string, each
/// field in full, the warning counts, and for an OK response its affected rows and info. Timing
/// is left out. Each value is written with its length, so where one ends is part of the hash.
pub const Fingerprint = struct {
    hasher: std.hash.Wyhash = .init(0),

    const Tag = enum(u8) { result, ok, row, null_field, field };

    /// Starts a result set with `warnings`. `Mysql.visitResult` then adds its columns and rows.
    pub fn resultSet(self: *Fingerprint, warnings: u32) void {
        self.tag(.result);
        self.int(warnings);
    }

    pub fn columns(self: *Fingerprint, count: usize) void {
        self.int(@as(u64, count));
    }

    pub fn column(self: *Fingerprint, name: []const u8, kind: u32) void {
        self.bytes(name);
        self.int(kind);
    }

    pub fn row(self: *Fingerprint) void {
        self.tag(.row);
    }

    pub fn field(self: *Fingerprint, value: ?[]const u8) void {
        const text = value orelse return self.tag(.null_field);
        self.tag(.field);
        self.bytes(text);
    }

    /// An OK response: a statement with no result set.
    pub fn ok(self: *Fingerprint, affected_rows: u64, warnings: u32, info: ?[]const u8) void {
        self.tag(.ok);
        self.int(affected_rows);
        self.int(warnings);
        self.field(info);
    }

    pub fn final(self: *Fingerprint) u64 {
        return self.hasher.final();
    }

    fn tag(self: *Fingerprint, value: Tag) void {
        self.int(@backingInt(value));
    }

    fn int(self: *Fingerprint, value: anytype) void {
        self.hasher.update(std.mem.asBytes(&value));
    }

    fn bytes(self: *Fingerprint, text: []const u8) void {
        self.int(@as(u64, text.len));
        self.hasher.update(text);
    }
};

/// Everything one run of the statement returned, in order, kept until it is rendered or dropped.
pub const Poll = struct {
    items: std.ArrayList(Item) = .empty,

    pub const Item = union(enum) {
        /// A stored result set. Null once the client has kept it for `yank`.
        result: struct { result: ?Mysql.Result, warnings: u32 },
        /// An OK response. `info` is owned, because the connection reuses its buffer.
        ok: Mysql.OKResult,
    };

    /// Runs `sql` on `db` and stores every result it returns. On an error the results before it
    /// stay in the poll, and the error is the connection's last error.
    pub fn collect(self: *Poll, allocator: Allocator, db: *Mysql.DB, sql: []const u8) Mysql.DBError!void {
        var next: ?Mysql.ExecResult = try db.exec(sql);
        while (next) |exec_result| {
            try self.append(allocator, exec_result, db.warningCount());
            next = try db.nextResult();
        }
    }

    fn append(self: *Poll, allocator: Allocator, exec_result: Mysql.ExecResult, warnings: u32) !void {
        switch (exec_result) {
            .result => |result| {
                errdefer Mysql.freeResult(result);
                try self.items.append(allocator, .{ .result = .{ .result = result, .warnings = warnings } });
            },
            .ok => |ok| {
                const info = if (ok.info) |text| try allocator.dupe(u8, text) else null;
                errdefer if (info) |text| allocator.free(text);
                try self.items.append(allocator, .{ .ok = .{ .affected_rows = ok.affected_rows, .warnings = ok.warnings, .info = info } });
            },
        }
    }

    pub fn fingerprint(self: *const Poll) u64 {
        var hash: Fingerprint = .{};
        for (self.items.items) |item| switch (item) {
            .result => |stored| {
                hash.resultSet(stored.warnings);
                Mysql.visitResult(stored.result.?, &hash);
            },
            .ok => |ok| hash.ok(ok.affected_rows, ok.warnings, ok.info),
        };
        return hash.final();
    }

    /// The warning count of the last result, as the REPL shows after a statement.
    pub fn lastWarnings(self: *const Poll) u32 {
        if (self.items.items.len == 0) return 0;
        return switch (self.items.items[self.items.items.len - 1]) {
            .result => |stored| stored.warnings,
            .ok => |ok| ok.warnings,
        };
    }

    pub fn deinit(self: *Poll, allocator: Allocator) void {
        for (self.items.items) |item| switch (item) {
            .result => |stored| if (stored.result) |result| Mysql.freeResult(result),
            .ok => |ok| if (ok.info) |text| allocator.free(text),
        };
        self.items.deinit(allocator);
        self.* = .{};
    }
};

/// Polls with `runner` until a poll fails or Ctrl-C is pressed. The first result is shown at
/// once, and after that only one whose fingerprint differs from the last one shown. Each wait
/// starts when the poll before it, and its display, have finished. The runner has:
///
/// - `poll() !?u64`: runs the statement and keeps what it returned. Returns its fingerprint, or
///   null after printing an error, which ends the watch.
/// - `show() !void`: renders what the last poll kept.
/// - `discard() void`: frees what the last poll kept.
/// - `interrupted() bool`: whether Ctrl-C was pressed.
/// - `wait(interval_ns) bool`: waits, and returns false when Ctrl-C ends the wait.
pub fn run(runner: anytype, interval_ns: u64) !void {
    var shown: ?u64 = null;
    while (true) {
        {
            const fingerprint = (try runner.poll()) orelse return;
            defer runner.discard();
            // A Ctrl-C that came after the query ended still ends the watch, without showing it.
            if (runner.interrupted()) return;
            if (shown == null or shown.? != fingerprint) {
                try runner.show();
                shown = fingerprint;
            }
        }
        if (!runner.wait(interval_ns)) return;
    }
}

/// True while a watch runs, so that the SIGINT handler records Ctrl-C between queries too.
var watching = std.atomic.Value(bool).init(false);
/// Set by the SIGINT handler while a watch runs.
var interrupt_requested = std.atomic.Value(bool).init(false);

/// For the SIGINT handler: ends the watch, if one runs. It only stores a flag, which is safe there.
pub fn noteSigint() void {
    if (watching.load(.monotonic)) interrupt_requested.store(true, .release);
}

/// Marks the start of a watch, so that Ctrl-C is recorded until `end`.
pub fn begin() void {
    interrupt_requested.store(false, .release);
    watching.store(true, .release);
}

pub fn end() void {
    watching.store(false, .release);
    interrupt_requested.store(false, .release);
}

pub fn interrupted() bool {
    return interrupt_requested.load(.acquire);
}

/// How often a wait checks for Ctrl-C.
const wait_slice_ns: i96 = 50 * std.time.ns_per_ms;

/// Waits `interval_ns` in short sleeps, so that Ctrl-C ends the wait soon after it is pressed.
/// Returns false when it does.
pub fn wait(io: std.Io, interval_ns: u64) bool {
    const deadline = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromNanoseconds(interval_ns), .clock = .awake });
    while (!interrupted()) {
        const remaining = std.Io.Clock.Timestamp.now(io, .awake).durationTo(deadline).raw.nanoseconds;
        if (remaining <= 0) return true;
        io.sleep(.fromNanoseconds(@min(remaining, wait_slice_ns)), .awake) catch return false;
    }
    return false;
}

/// A fake table for the tests: column names and rows of fields, where null is NULL.
const TestTable = struct {
    columns: []const []const u8,
    rows: []const []const ?[]const u8,

    fn fingerprint(self: TestTable) u64 {
        var hash: Fingerprint = .{};
        hash.resultSet(0);
        hash.columns(self.columns.len);
        for (self.columns) |name| hash.column(name, 253);
        for (self.rows) |cells| {
            hash.row();
            for (cells) |cell| hash.field(cell);
        }
        return hash.final();
    }
};

/// A runner that returns one table per poll, each with its own timing, and renders shown tables
/// into `out` as a table with a timing footer. The wait ends the watch after the last table.
const TestRunner = struct {
    tables: []const TestTable,
    out: *std.Io.Writer,
    polls: usize = 0,
    shows: usize = 0,
    discards: usize = 0,
    waits: usize = 0,

    fn current(self: *const TestRunner) TestTable {
        return self.tables[self.polls - 1];
    }

    pub fn poll(self: *TestRunner) !?u64 {
        self.polls += 1;
        return self.current().fingerprint();
    }

    pub fn show(self: *TestRunner) !void {
        self.shows += 1;
        const table = self.current();
        for (table.rows) |cells| {
            for (cells) |cell| try self.out.print("|{s}", .{cell orelse "NULL"});
            try self.out.writeAll("|\n");
        }
        // Each poll takes a different time, which shows in the footer but is not compared.
        try self.out.print("{d} rows in set (0.{d:0>2} sec)\n", .{ table.rows.len, self.polls });
    }

    pub fn discard(self: *TestRunner) void {
        self.discards += 1;
    }

    pub fn interrupted(_: *TestRunner) bool {
        return false;
    }

    pub fn wait(self: *TestRunner, interval_ns: u64) bool {
        std.debug.assert(interval_ns == std.time.ns_per_s);
        self.waits += 1;
        return self.polls < self.tables.len;
    }
};

fn expectWatch(tables: []const TestTable, shows: usize, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var runner: TestRunner = .{ .tables = tables, .out = &out.writer };
    try run(&runner, std.time.ns_per_s);
    try std.testing.expectEqual(tables.len, runner.polls);
    try std.testing.expectEqual(tables.len, runner.discards);
    try std.testing.expectEqual(tables.len, runner.waits);
    try std.testing.expectEqual(shows, runner.shows);
    try std.testing.expectEqualStrings(expected, out.written());
}

const table_a: TestTable = .{ .columns = &.{ "id", "name" }, .rows = &.{ &.{ "1", "alice" }, &.{ "2", "bob" } } };
const table_b: TestTable = .{ .columns = &.{ "id", "name" }, .rows = &.{ &.{ "1", "alice" }, &.{ "2", "carol" } } };
const table_empty: TestTable = .{ .columns = &.{ "id", "name" }, .rows = &.{} };

test "watch shows A, A, B, B, empty as three displays, whatever each poll took" {
    try expectWatch(&.{ table_a, table_a, table_b, table_b, table_empty }, 3,
        \\|1|alice|
        \\|2|bob|
        \\2 rows in set (0.01 sec)
        \\|1|alice|
        \\|2|carol|
        \\2 rows in set (0.03 sec)
        \\0 rows in set (0.05 sec)
        \\
    );
}

test "watch shows an empty first result, and nothing more while it stays empty" {
    try expectWatch(&.{ table_empty, table_empty }, 1, "0 rows in set (0.01 sec)\n");
}

test "watch shows a change in row order" {
    const reversed: TestTable = .{ .columns = &.{ "id", "name" }, .rows = &.{ &.{ "2", "bob" }, &.{ "1", "alice" } } };
    try expectWatch(&.{ table_a, reversed }, 2,
        \\|1|alice|
        \\|2|bob|
        \\2 rows in set (0.01 sec)
        \\|2|bob|
        \\|1|alice|
        \\2 rows in set (0.02 sec)
        \\
    );
}

test "watch ends without a display when a poll fails" {
    const Failing = struct {
        polls: usize = 0,
        pub fn poll(self: *@This()) !?u64 {
            self.polls += 1;
            return null;
        }
        pub fn show(_: *@This()) !void {
            return error.Unexpected;
        }
        pub fn discard(_: *@This()) void {}
        pub fn interrupted(_: *@This()) bool {
            return false;
        }
        pub fn wait(_: *@This(), _: u64) bool {
            return true;
        }
    };
    var runner: Failing = .{};
    try run(&runner, 1);
    try std.testing.expectEqual(1, runner.polls);
}

test "watch ends without a display when Ctrl-C came during the poll" {
    const Interrupted = struct {
        discards: usize = 0,
        pub fn poll(_: *@This()) !?u64 {
            return 1;
        }
        pub fn show(_: *@This()) !void {
            return error.Unexpected;
        }
        pub fn discard(self: *@This()) void {
            self.discards += 1;
        }
        pub fn interrupted(_: *@This()) bool {
            return true;
        }
        pub fn wait(_: *@This(), _: u64) bool {
            return true;
        }
    };
    var runner: Interrupted = .{};
    try run(&runner, 1);
    try std.testing.expectEqual(1, runner.discards);
}

test "fingerprint tells NULL from an empty string" {
    const with_null: TestTable = .{ .columns = &.{"v"}, .rows = &.{&.{null}} };
    const with_empty: TestTable = .{ .columns = &.{"v"}, .rows = &.{&.{""}} };
    const with_text: TestTable = .{ .columns = &.{"v"}, .rows = &.{&.{"NULL"}} };
    try std.testing.expect(with_null.fingerprint() != with_empty.fingerprint());
    try std.testing.expect(with_null.fingerprint() != with_text.fingerprint());
}

test "fingerprint keeps field and row boundaries" {
    const split: TestTable = .{ .columns = &.{ "a", "b" }, .rows = &.{&.{ "ab", "c" }} };
    const moved: TestTable = .{ .columns = &.{ "a", "b" }, .rows = &.{&.{ "a", "bc" }} };
    try std.testing.expect(split.fingerprint() != moved.fingerprint());

    const one_row: TestTable = .{ .columns = &.{"a"}, .rows = &.{&.{"x"}} };
    const no_rows: TestTable = .{ .columns = &.{"a"}, .rows = &.{} };
    try std.testing.expect(one_row.fingerprint() != no_rows.fingerprint());

    const renamed: TestTable = .{ .columns = &.{ "id", "nick" }, .rows = table_a.rows };
    try std.testing.expect(table_a.fingerprint() != renamed.fingerprint());
}

test "fingerprint counts a change far past the display width" {
    var wide: [2048]u8 = @splat('a');
    const before: TestTable = .{ .columns = &.{"v"}, .rows = &.{&.{&wide}} };
    const before_hash = before.fingerprint();
    wide[2000] = 'b';
    try std.testing.expect(before_hash != before.fingerprint());
}

test "fingerprint compares OK responses by affected rows, warnings and info" {
    var first: Fingerprint = .{};
    first.ok(3, 0, "Rows matched: 3  Changed: 3  Warnings: 0");
    var same: Fingerprint = .{};
    same.ok(3, 0, "Rows matched: 3  Changed: 3  Warnings: 0");
    var changed: Fingerprint = .{};
    changed.ok(3, 0, "Rows matched: 3  Changed: 0  Warnings: 0");
    var warned: Fingerprint = .{};
    warned.ok(3, 1, "Rows matched: 3  Changed: 3  Warnings: 0");
    const hash = first.final();
    try std.testing.expectEqual(hash, same.final());
    try std.testing.expect(hash != changed.final());
    try std.testing.expect(hash != warned.final());
}

test "fingerprint keeps result-set boundaries in a sequence" {
    // One result with two rows differs from two results with one row each.
    var together: Fingerprint = .{};
    together.resultSet(0);
    together.columns(1);
    together.column("v", 3);
    together.row();
    together.field("1");
    together.row();
    together.field("2");

    var apart: Fingerprint = .{};
    for ([_][]const u8{ "1", "2" }) |value| {
        apart.resultSet(0);
        apart.columns(1);
        apart.column("v", 3);
        apart.row();
        apart.field(value);
    }
    try std.testing.expect(together.final() != apart.final());
}

test "a wait ends at once after Ctrl-C, and only while watching" {
    const io = std.testing.io;
    noteSigint();
    try std.testing.expect(!interrupted());

    begin();
    defer end();
    try std.testing.expect(wait(io, 1));
    noteSigint();
    try std.testing.expect(interrupted());
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expect(!wait(io, 60 * std.time.ns_per_s));
    const waited = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    try std.testing.expect(waited < std.time.ns_per_s);

    end();
    try std.testing.expect(!interrupted());
}
