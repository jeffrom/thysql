//! `\replicas N`: makes N fresh connections through the active endpoint, and runs a statement once
//! on each distinct backend they reach. The user's own connection is not used, so its session,
//! transaction, and connection ID stay as they were.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Mysql = @import("mysql.zig");

/// Names the backend that a connection reached. The hostname can be the same on every replica, so
/// the port and server ID go with it.
pub const identity_sql = "SELECT @@hostname, @@port, @@server_id";

/// What one step of an attempt gives: its value, or the reason it failed. The reason belongs to the
/// runner and is valid until its next step.
pub fn Step(comptime T: type) type {
    return union(enum) {
        ok: T,
        failed: []const u8,
    };
}

/// The counts for the closing line.
pub const Summary = struct {
    requested: u32,
    /// Attempts started, which is fewer than `requested` after Ctrl-C.
    made: u32 = 0,
    replicas: u32 = 0,
    repeats: u32 = 0,
    query_errors: u32 = 0,
    connection_failures: u32 = 0,
    identity_failures: u32 = 0,
    interrupted: bool = false,

    /// Writes `4 attempts, 2 distinct replicas, 1 repeat, 1 connection failure`. Identity lookup
    /// failures and query errors are added when there are any, and Ctrl-C shows as `2 of 4 attempts`.
    pub fn render(self: Summary, out: *std.Io.Writer) !void {
        if (self.interrupted) {
            try out.print("Interrupted. {d} of {d} attempts", .{ self.made, self.requested });
        } else {
            try writeCount(out, self.made, "attempt", "attempts");
        }
        try out.writeAll(", ");
        try writeCount(out, self.replicas, "distinct replica", "distinct replicas");
        try out.writeAll(", ");
        try writeCount(out, self.repeats, "repeat", "repeats");
        try out.writeAll(", ");
        try writeCount(out, self.connection_failures, "connection failure", "connection failures");
        if (self.identity_failures != 0) {
            try out.writeAll(", ");
            try writeCount(out, self.identity_failures, "identity lookup failure", "identity lookup failures");
        }
        if (self.query_errors != 0) {
            try out.writeAll(", ");
            try writeCount(out, self.query_errors, "query error", "query errors");
        }
        try out.writeAll("\n");
    }
};

fn writeCount(out: *std.Io.Writer, count: u32, one: []const u8, many: []const u8) !void {
    try out.print("{d} {s}", .{ count, if (count == 1) one else many });
}

/// A backend seen during sampling, and the attempt that first reached it.
const Visit = struct {
    label: []u8,
    attempt: u32,
};

/// Makes `attempts` attempts through `runner`, prints a `[n/N]` line for each, and runs the
/// statement on the first visit to each backend. Returns the counts, which it has also printed.
///
/// `runner` is a pointer to anything with these methods, so tests can stand in for a server:
/// - `open() !Step(void)` opens a fresh connection.
/// - `identify(allocator) !Step([]u8)` returns the backend's label, owned by the caller.
/// - `run(label, out) !bool` runs the statement once and renders its results or its error to
///   `out`. It returns false when the statement failed.
/// - `close() void` closes the connection that `open` opened.
/// - `cancelled() bool` is true once Ctrl-C asked to stop.
pub fn sample(allocator: Allocator, runner: anytype, out: *std.Io.Writer, attempts: u32) !Summary {
    var summary: Summary = .{ .requested = attempts };
    var visits: std.ArrayList(Visit) = .empty;
    defer {
        for (visits.items) |visit| allocator.free(visit.label);
        visits.deinit(allocator);
    }

    var attempt: u32 = 1;
    while (attempt <= attempts) : (attempt += 1) {
        if (runner.cancelled()) break;
        summary.made += 1;
        try out.print("[{d}/{d}] ", .{ attempt, attempts });
        // The prefix shows while the connect waits.
        try out.flush();
        switch (try runner.open()) {
            .ok => {},
            .failed => |message| {
                summary.connection_failures += 1;
                try out.print("connection failed: {s}\n", .{message});
                continue;
            },
        }
        defer runner.close();
        if (runner.cancelled()) {
            try out.writeAll("interrupted\n");
            break;
        }

        const label = switch (try runner.identify(allocator)) {
            .ok => |label| label,
            .failed => |message| {
                summary.identity_failures += 1;
                try out.print("identity lookup failed: {s}\n", .{message});
                continue;
            },
        };
        if (findVisit(visits.items, label)) |first| {
            allocator.free(label);
            summary.repeats += 1;
            try out.print("{s} (already seen on attempt {d})\n", .{ first.label, first.attempt });
            continue;
        }
        // The visit counts before the statement runs, so a failed run is not retried on a repeat.
        {
            errdefer allocator.free(label);
            try visits.append(allocator, .{ .label = label, .attempt = attempt });
        }
        summary.replicas += 1;
        try out.print("{s}\n", .{label});
        try out.flush();
        if (runner.cancelled()) break;
        if (!try runner.run(label, out)) summary.query_errors += 1;
        try out.flush();
    }
    summary.interrupted = runner.cancelled();
    try summary.render(out);
    return summary;
}

fn findVisit(visits: []const Visit, label: []const u8) ?Visit {
    for (visits) |visit| {
        if (std.mem.eql(u8, visit.label, label)) return visit;
    }
    return null;
}

/// Writes `host:port (server_id N)` for a row of `identity_sql`. A NULL shows as `NULL`.
pub fn formatLabel(allocator: Allocator, row: []const ?[]const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}:{s} (server_id {s})", .{
        cell(row, 0),
        cell(row, 1),
        cell(row, 2),
    });
}

fn cell(row: []const ?[]const u8, index: usize) []const u8 {
    if (index >= row.len) return "NULL";
    return row[index] orelse "NULL";
}

/// Looks up the backend that `db` reached. On failure the reason is the server's message.
pub fn lookupIdentity(allocator: Allocator, db: *Mysql.DB) !Step([]u8) {
    const row = (try db.firstRowCopy(allocator, identity_sql)) orelse {
        const message = db.lastErrorMessage();
        return .{ .failed = if (message.len == 0) "the server returned no row" else message };
    };
    defer Mysql.freeRowCopy(allocator, row);
    return .{ .ok = try formatLabel(allocator, row) };
}

/// Runs the statement on a sample connection and renders its results, for `Live`. The REPL
/// supplies it, so samples look like any other statement.
pub const QueryRunner = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, db: *Mysql.DB, out: *std.Io.Writer) anyerror!bool,
};

/// The runner for `sample` that talks to the server. Each attempt opens its own connection with
/// the settings of `main`, and closes it before the next one.
pub const Live = struct {
    main: *Mysql.DB,
    query: QueryRunner,
    interrupt: *Interrupt,
    connection: ?Mysql.DB = null,
    failure: Mysql.ConnectFailure = .{},

    pub fn open(self: *Live) !Step(void) {
        self.connection = self.main.openSibling(&self.failure) catch |err| switch (err) {
            error.ConnectError => return .{ .failed = self.failure.message() },
            // The password source has printed its error.
            error.PasswordFailed => return .{ .failed = "the password source failed" },
            else => return err,
        };
        return .ok;
    }

    pub fn identify(self: *Live, allocator: Allocator) !Step([]u8) {
        return lookupIdentity(allocator, &self.connection.?);
    }

    /// Runs the statement while Ctrl-C knows which backend to stop it on.
    pub fn run(self: *Live, label: []const u8, out: *std.Io.Writer) !bool {
        const db = &self.connection.?;
        self.interrupt.setRunning(db, label);
        const succeeded = self.query.runFn(self.query.ctx, db, out) catch |err| {
            _ = self.interrupt.clearRunning();
            return err;
        };
        if (self.interrupt.clearRunning()) {
            try out.print("Could not stop the statement on {s}, so its connection was closed. It may still be running there.\n", .{label});
        }
        return succeeded;
    }

    pub fn close(self: *Live) void {
        if (self.connection) |*db| db.close();
        self.connection = null;
    }

    pub fn cancelled(self: *Live) bool {
        return self.interrupt.requested.load(.acquire);
    }
};

/// How Ctrl-C reaches a sample. The interrupt worker calls `request` on its own thread. Sampling
/// stops before the next step, and a statement in flight is stopped with KILL QUERY on the backend
/// that runs it. A fresh connection through a load-balanced endpoint may land on another backend,
/// where the same connection ID belongs to someone else, so the kill connection checks its identity
/// first. When a few tries do not reach the backend, the sample connection is shut instead, which
/// ends the wait here but may leave the statement running there.
///
/// It is a global in the REPL, so a late Ctrl-C never sees a freed one.
pub const Interrupt = struct {
    /// Connects made to find the backend again before giving up on KILL QUERY.
    const kill_tries = 3;

    active: std.atomic.Value(bool) = .init(false),
    requested: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    /// Set by `begin`. The rest are guarded by `mutex`.
    io: std.Io = undefined,
    allocator: Allocator = undefined,
    main: ?*Mysql.DB = null,
    running: ?Running = null,
    /// True when the last kill fell back to shutting the sample connection.
    abandoned: bool = false,

    const Running = struct {
        db: *Mysql.DB,
        label: []const u8,
    };

    /// Starts taking Ctrl-C for a sampling run whose connections use the settings of `main`.
    pub fn begin(self: *Interrupt, io: std.Io, allocator: Allocator, main: *Mysql.DB) void {
        self.io = io;
        self.allocator = allocator;
        self.mutex.lockUncancelable(io);
        self.main = main;
        self.running = null;
        self.abandoned = false;
        self.mutex.unlock(io);
        self.requested.store(false, .release);
        self.active.store(true, .release);
    }

    /// Stops taking Ctrl-C. A `request` still under way finishes first.
    pub fn end(self: *Interrupt) void {
        self.active.store(false, .release);
        self.mutex.lockUncancelable(self.io);
        self.main = null;
        self.running = null;
        self.mutex.unlock(self.io);
    }

    pub fn isActive(self: *Interrupt) bool {
        return self.active.load(.acquire);
    }

    /// Ctrl-C during sampling, from the interrupt worker's thread.
    pub fn request(self: *Interrupt) void {
        if (!self.isActive()) return;
        self.requested.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const main = self.main orelse return;
        const running = self.running orelse return;
        if (killOnBackend(self.allocator, main, running.label, running.db.connectionId())) return;
        running.db.cancel();
        self.abandoned = true;
    }

    fn setRunning(self: *Interrupt, db: *Mysql.DB, label: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running = .{ .db = db, .label = label };
    }

    /// Returns true when Ctrl-C had to shut the connection instead of stopping the statement.
    fn clearRunning(self: *Interrupt) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running = null;
        const abandoned = self.abandoned;
        self.abandoned = false;
        return abandoned;
    }

    /// Opens connections like `main` until one reaches the backend named `label`, then stops
    /// `connection_id`'s statement there. False when no try reached it or the kill failed.
    fn killOnBackend(allocator: Allocator, main: *Mysql.DB, label: []const u8, connection_id: u64) bool {
        for (0..kill_tries) |_| {
            var failure: Mysql.ConnectFailure = .{};
            var killer = main.openSibling(&failure) catch return false;
            defer killer.close();
            const reached = switch (lookupIdentity(allocator, &killer) catch return false) {
                .ok => |found| found,
                .failed => return false,
            };
            defer allocator.free(reached);
            if (!std.mem.eql(u8, reached, label)) continue;

            var buffer: [64]u8 = undefined;
            const sql = std.fmt.bufPrint(&buffer, "KILL QUERY {d}", .{connection_id}) catch unreachable;
            const result = killer.exec(sql) catch return false;
            switch (result) {
                .result => |res| Mysql.freeResult(res),
                .ok => {},
            }
            return true;
        }
        return false;
    }
};

/// Plays back a script of attempts, for the tests.
const FakeRunner = struct {
    const Attempt = union(enum) {
        connect_fails: []const u8,
        identity_fails: []const u8,
        reaches: struct { label: []const u8, query_fails: bool = false },
    };

    script: []const Attempt,
    next: usize = 0,
    current: ?Attempt = null,
    runs: std.ArrayList([]const u8) = .empty,
    open_connections: u32 = 0,
    cancel_after_runs: ?usize = null,

    fn deinit(self: *FakeRunner) void {
        self.runs.deinit(std.testing.allocator);
    }

    fn open(self: *FakeRunner) !Step(void) {
        const attempt = self.script[self.next];
        self.next += 1;
        switch (attempt) {
            .connect_fails => |message| return .{ .failed = message },
            else => {},
        }
        self.current = attempt;
        self.open_connections += 1;
        return .ok;
    }

    fn identify(self: *FakeRunner, allocator: Allocator) !Step([]u8) {
        return switch (self.current.?) {
            .identity_fails => |message| .{ .failed = message },
            .reaches => |backend| .{ .ok = try allocator.dupe(u8, backend.label) },
            .connect_fails => unreachable,
        };
    }

    fn run(self: *FakeRunner, label: []const u8, out: *std.Io.Writer) !bool {
        try self.runs.append(std.testing.allocator, self.current.?.reaches.label);
        if (self.current.?.reaches.query_fails) {
            try out.print("ERROR 1146 (42S02): Table 'jobs' doesn't exist\n", .{});
            return false;
        }
        try out.print("<result for {s}>\n", .{label});
        return true;
    }

    fn close(self: *FakeRunner) void {
        self.open_connections -= 1;
        self.current = null;
    }

    fn cancelled(self: *FakeRunner) bool {
        const limit = self.cancel_after_runs orelse return false;
        return self.runs.items.len >= limit;
    }
};

fn expectSample(runner: *FakeRunner, attempts: u32, expected: []const u8) !Summary {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const summary = try sample(std.testing.allocator, runner, &out.writer, attempts);
    try std.testing.expectEqualStrings(expected, out.written());
    try std.testing.expectEqual(@as(u32, 0), runner.open_connections);
    return summary;
}

test "sample runs the statement once per backend and reports repeats and failures" {
    var runner: FakeRunner = .{ .script = &.{
        .{ .reaches = .{ .label = "reader-a" } },
        .{ .reaches = .{ .label = "reader-a" } },
        .{ .reaches = .{ .label = "reader-b" } },
        .{ .connect_fails = "Can't connect to server on 'reader' (111)" },
    } };
    defer runner.deinit();
    const summary = try expectSample(&runner, 4,
        \\[1/4] reader-a
        \\<result for reader-a>
        \\[2/4] reader-a (already seen on attempt 1)
        \\[3/4] reader-b
        \\<result for reader-b>
        \\[4/4] connection failed: Can't connect to server on 'reader' (111)
        \\4 attempts, 2 distinct replicas, 1 repeat, 1 connection failure
        \\
    );
    try std.testing.expectEqual(@as(usize, 2), runner.runs.items.len);
    try std.testing.expectEqualStrings("reader-a", runner.runs.items[0]);
    try std.testing.expectEqualStrings("reader-b", runner.runs.items[1]);
    try std.testing.expectEqual(@as(u32, 4), summary.made);
    try std.testing.expectEqual(@as(u32, 1), summary.repeats);
}

test "sample does not retry a backend whose statement failed" {
    var runner: FakeRunner = .{ .script = &.{
        .{ .reaches = .{ .label = "reader-a", .query_fails = true } },
        .{ .reaches = .{ .label = "reader-a" } },
    } };
    defer runner.deinit();
    const summary = try expectSample(&runner, 2,
        \\[1/2] reader-a
        \\ERROR 1146 (42S02): Table 'jobs' doesn't exist
        \\[2/2] reader-a (already seen on attempt 1)
        \\2 attempts, 1 distinct replica, 1 repeat, 0 connection failures, 1 query error
        \\
    );
    try std.testing.expectEqual(@as(usize, 1), runner.runs.items.len);
    try std.testing.expectEqual(@as(u32, 1), summary.query_errors);
}

test "sample skips the statement when the identity lookup fails" {
    var runner: FakeRunner = .{ .script = &.{
        .{ .identity_fails = "Lost connection to server during query" },
        .{ .reaches = .{ .label = "reader-a" } },
    } };
    defer runner.deinit();
    _ = try expectSample(&runner, 2,
        \\[1/2] identity lookup failed: Lost connection to server during query
        \\[2/2] reader-a
        \\<result for reader-a>
        \\2 attempts, 1 distinct replica, 0 repeats, 0 connection failures, 1 identity lookup failure
        \\
    );
    try std.testing.expectEqual(@as(usize, 1), runner.runs.items.len);
}

test "sample stops at Ctrl-C" {
    var runner: FakeRunner = .{
        .script = &.{
            .{ .reaches = .{ .label = "reader-a" } },
            .{ .reaches = .{ .label = "reader-b" } },
        },
        .cancel_after_runs = 1,
    };
    defer runner.deinit();
    const summary = try expectSample(&runner, 5,
        \\[1/5] reader-a
        \\<result for reader-a>
        \\Interrupted. 1 of 5 attempts, 1 distinct replica, 0 repeats, 0 connection failures
        \\
    );
    try std.testing.expect(summary.interrupted);
    try std.testing.expectEqual(@as(usize, 1), runner.next);
}

test "formatLabel names the host, port and server ID" {
    const row = [_]?[]const u8{ "db-1", "3306", "17" };
    const label = try formatLabel(std.testing.allocator, &row);
    defer std.testing.allocator.free(label);
    try std.testing.expectEqualStrings("db-1:3306 (server_id 17)", label);

    const partial = [_]?[]const u8{ "db-1", null };
    const fallback = try formatLabel(std.testing.allocator, &partial);
    defer std.testing.allocator.free(fallback);
    try std.testing.expectEqualStrings("db-1:NULL (server_id NULL)", fallback);
}
