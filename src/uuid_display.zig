//! How the REPL shows UUIDs in table and vertical results. A UUID is a 36-character text UUID, or a
//! 16-byte binary value, which tables show as hex. Each one is shortened, and other values in the
//! same column are shown as they are. `short` shows `…` and the shortest tail that tells the column's
//! distinct UUIDs apart, at least 4 characters past any zeros they all end in. `head-tail` puts the first 4 characters in front of
//! that. `full` leaves the values alone. Batch output, the other formats and `\y` always use the whole
//! value. With links on, each shortened value is an OSC 8 hyperlink whose target is the whole value
//! (the `0x` hex for binary), so a terminal's Copy Link gives it.

const std = @import("std");

pub const Mode = enum {
    short,
    head_tail,
    full,

    /// The value of `uuid-display`: `short`, `head-tail` or `full`.
    pub fn parse(text: []const u8) ?Mode {
        if (std.mem.eql(u8, text, "short")) return .short;
        if (std.mem.eql(u8, text, "head-tail")) return .head_tail;
        if (std.mem.eql(u8, text, "full")) return .full;
        return null;
    }
};

pub const uuid_len = 36;
pub const min_tail = 4;
const head_len = 4;
const ellipsis = "\u{2026}";

/// True for the 8-4-4-4-12 text form of a UUID, in either case.
pub fn isUuid(value: []const u8) bool {
    if (value.len != uuid_len) return false;
    for (value, 0..) |byte, index| {
        switch (index) {
            8, 13, 18, 23 => if (byte != '-') return false,
            else => if (!std.ascii.isHex(byte)) return false,
        }
    }
    return true;
}

/// How one column is shown. A `tail` of 0 means the whole value.
pub const Column = struct {
    head: u8 = 0,
    tail: u8 = 0,

    pub fn shortened(self: Column) bool {
        return self.tail != 0;
    }

    /// The display width of a shortened value: the head, the ellipsis and the tail.
    pub fn width(self: Column) usize {
        return @as(usize, self.head) + 1 + self.tail;
    }

    /// How the UUIDs in `values`, all from one column, are shown in `mode`. The tail is the shortest
    /// that ends no two distinct values the same, and at least `min_tail` characters past the zeros
    /// every value ends in, so `…7B00000000` and not `…0000`. When the short form would
    /// be at least `full_width`, the width of a value shown whole, the column is shown whole.
    /// `values` is reordered.
    pub fn plan(mode: Mode, values: [][]const u8, full_width: usize) Column {
        if (mode == .full or values.len == 0) return .{};
        std.mem.sortUnstable([]const u8, values, {}, lessBySuffix);
        var zeros: usize = std.math.maxInt(usize);
        for (values) |value| zeros = @min(zeros, trailingZeros(value));
        var shared: usize = 0;
        for (values[0 .. values.len - 1], values[1..]) |a, b| {
            const common = commonSuffixLen(a, b);
            // Equal values are the same UUID, so they need not differ.
            if (common < a.len) shared = @max(shared, common);
        }
        const column: Column = .{
            .head = if (mode == .head_tail) head_len else 0,
            .tail = @intCast(@min(@max(min_tail + zeros, shared + 1), full_width)),
        };
        if (column.width() >= full_width) return .{};
        return column;
    }

    /// Writes `value`, a UUID as `plan` saw it, in this column's short form. With `link`, the text
    /// is an OSC 8 hyperlink to `target`, the whole value. It is one write, so the tee copy can drop
    /// the escape whole.
    pub fn write(self: Column, out: *std.Io.Writer, value: []const u8, target: []const u8, link: bool) !void {
        std.debug.assert(self.shortened() and value.len >= self.head + self.tail and target.len <= uuid_len);
        var buffer: [96]u8 = undefined;
        var text: std.Io.Writer = .fixed(&buffer);
        if (link) try text.print("\x1b]8;;{s}\x1b\\", .{target});
        try text.writeAll(value[0..self.head]);
        try text.writeAll(ellipsis);
        try text.writeAll(value[value.len - self.tail ..]);
        if (link) try text.writeAll("\x1b]8;;\x1b\\");
        try out.writeAll(text.buffered());
    }
};

/// Orders by the bytes from the end, so values with a long shared tail sort next to each other.
fn lessBySuffix(_: void, a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    while (i < a.len and i < b.len) : (i += 1) {
        const x = a[a.len - 1 - i];
        const y = b[b.len - 1 - i];
        if (x != y) return x < y;
    }
    return a.len < b.len;
}

fn trailingZeros(value: []const u8) usize {
    var count: usize = 0;
    while (count < value.len and value[value.len - 1 - count] == '0') : (count += 1) {}
    return count;
}

fn commonSuffixLen(a: []const u8, b: []const u8) usize {
    var i: usize = 0;
    while (i < a.len and i < b.len and a[a.len - 1 - i] == b[b.len - 1 - i]) : (i += 1) {}
    return i;
}

test "isUuid takes the 8-4-4-4-12 form in either case and nothing else" {
    try std.testing.expect(isUuid("3f2a9c1e-5b7d-4e8a-9c0f-1d2e3b4a5c6d"));
    try std.testing.expect(isUuid("3F2A9C1E-5B7D-4E8A-9C0F-1D2E3B4A5C6D"));
    try std.testing.expect(!isUuid("3f2a9c1e5b7d4e8a9c0f1d2e3b4a5c6d"));
    try std.testing.expect(!isUuid("3f2a9c1e-5b7d-4e8a-9c0f-1d2e3b4a5c6g"));
    try std.testing.expect(!isUuid("3f2a9c1e-5b7d-4e8a-9c0f_1d2e3b4a5c6d"));
    try std.testing.expect(!isUuid(" 3f2a9c1e-5b7d-4e8a-9c0f-1d2e3b4a5c6"));
    try std.testing.expect(!isUuid(""));
}

test "Mode.parse takes the three option values" {
    try std.testing.expectEqual(Mode.short, Mode.parse("short").?);
    try std.testing.expectEqual(Mode.head_tail, Mode.parse("head-tail").?);
    try std.testing.expectEqual(Mode.full, Mode.parse("full").?);
    try std.testing.expectEqual(@as(?Mode, null), Mode.parse("head_tail"));
    try std.testing.expectEqual(@as(?Mode, null), Mode.parse("Short"));
}

test "the tail is 4 characters when those already differ" {
    var values = [_][]const u8{
        "0193b4c2-7e1a-7c3f-9a2d-5f8e1b6c4d27",
        "0193b4c2-7e1b-7a01-b3c4-2e9f0a7d1c88",
        "0193b4c2-8004-7d55-8e12-c4a9b3f60e1a",
    };
    const short = Column.plan(.short, &values, uuid_len);
    try std.testing.expectEqual(Column{ .head = 0, .tail = 4 }, short);
    try std.testing.expectEqual(@as(usize, 5), short.width());
    try std.testing.expectEqual(Column{ .head = 4, .tail = 4 }, Column.plan(.head_tail, &values, uuid_len));
    try std.testing.expectEqual(Column{}, Column.plan(.full, &values, uuid_len));
}

test "the tail grows until distinct values differ, and repeats of one value do not count" {
    var values = [_][]const u8{
        "aaaaaaaa-0000-4000-8000-000000a1b2c3",
        "bbbbbbbb-0000-4000-8000-000000f1b2c3",
        "cccccccc-0000-4000-8000-0000000000c3",
        "cccccccc-0000-4000-8000-0000000000c3",
    };
    // The first two share their last 5 characters, `1b2c3`, so the tail is 6.
    try std.testing.expectEqual(@as(u8, 6), Column.plan(.short, &values, uuid_len).tail);

    var across_dash = [_][]const u8{
        "aaaaaaaa-0000-4000-8000-000000a1b2c3",
        "aaaaaaaa-0000-4000-9000-000000a1b2c3",
    };
    // They share `000-000000a1b2c3`, so the tail reaches past the dash into the fourth group.
    try std.testing.expectEqual(@as(u8, 17), Column.plan(.short, &across_dash, uuid_len).tail);

    var repeats = [_][]const u8{
        "3f2a9c1e-5b7d-4e8a-9c0f-1d2e3b4a5c6d",
        "3f2a9c1e-5b7d-4e8a-9c0f-1d2e3b4a5c6d",
    };
    try std.testing.expectEqual(@as(u8, min_tail), Column.plan(.short, &repeats, uuid_len).tail);
}

test "the tail keeps 4 characters past the zeros every value ends in" {
    var values = [_][]const u8{
        "6B29CDBD8DED3917A314D8F000000000",
        "6B29BDF0D97632416E53527B00000000",
        "6B29DD1030319CAF33CAA08A00000000",
    };
    // All end in 8 zeros; one ends in 9, which does not count.
    try std.testing.expectEqual(@as(u8, 12), Column.plan(.short, &values, 34).tail);

    var text = [_][]const u8{
        "0193b4c2-7e1a-7c3f-9a2d-5f8e1b6c4000",
        "0193b4c2-7e1b-7a01-b3c4-2e9f0a7d1000",
    };
    try std.testing.expectEqual(@as(u8, 7), Column.plan(.short, &text, uuid_len).tail);

    var some_zero = [_][]const u8{
        "0193b4c2-7e1a-7c3f-9a2d-5f8e1b6c4000",
        "0193b4c2-7e1b-7a01-b3c4-2e9f0a7d1c88",
    };
    try std.testing.expectEqual(@as(u8, min_tail), Column.plan(.short, &some_zero, uuid_len).tail);
}

test "a column whose short form would be as wide as the value is shown whole" {
    var values = [_][]const u8{
        "aaaaaaaa-0000-4000-8000-000000000000",
        "baaaaaaa-0000-4000-8000-000000000000",
    };
    try std.testing.expectEqual(Column{}, Column.plan(.short, &values, uuid_len));
    try std.testing.expectEqual(Column{}, Column.plan(.head_tail, &values, uuid_len));
}

test "write prints the short form, as a hyperlink when asked" {
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const value = "0193b4c2-7e1a-7c3f-9a2d-5f8e1b6c4d27";

    try (Column{ .tail = 4 }).write(&out, value, value, false);
    try std.testing.expectEqualStrings("\u{2026}4d27", out.buffered());

    out = .fixed(&buffer);
    try (Column{ .head = 4, .tail = 4 }).write(&out, value, value, false);
    try std.testing.expectEqualStrings("0193\u{2026}4d27", out.buffered());

    out = .fixed(&buffer);
    try (Column{ .tail = 4 }).write(&out, value, value, true);
    try std.testing.expectEqualStrings("\x1b]8;;" ++ value ++ "\x1b\\\u{2026}4d27\x1b]8;;\x1b\\", out.buffered());
}
