//! `\watch`: runs a statement on the current session again and again, and shows its results
//! only when they change. Each poll stores every result the statement returns and reduces them
//! to a `Fingerprint`, so that a poll can be compared with the last one shown without keeping
//! its rows.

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

const table_a: TestTable = .{ .columns = &.{ "id", "name" }, .rows = &.{ &.{ "1", "alice" }, &.{ "2", "bob" } } };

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
