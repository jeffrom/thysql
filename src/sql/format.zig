//! Lays out one SQL statement for reading and editing. A query starts each clause (SELECT, FROM,
//! each JOIN, WHERE, GROUP BY, HAVING, WINDOW, ORDER BY, LIMIT, UNION) on its own line, and a
//! subquery in parentheses goes on lines of its own, indented. Everything else stays as it was:
//! the tokens keep their exact bytes, so keyword case, names, literals and comments are unchanged,
//! and two tokens that touched still touch, as a function name and its `(` do. Between other
//! tokens, any run of whitespace becomes one space, or a line break where a clause starts or a
//! line comment ends.
//!
//! A statement that is not a query, such as an UPDATE, is kept as it was typed. The formatter
//! never fails on bad SQL: it reads tokens, not syntax, so an unfinished or malformed statement
//! is laid out as far as its tokens allow. Formatting its own output gives the same text again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const SqlLexer = @import("lexer.zig");
const Token = SqlLexer.Token;

/// A formatted statement, and where each token of the source went. Free it with `deinit`.
pub const Formatted = struct {
    text: []u8,
    /// The tokens of the source in order, with where each now starts in `text`.
    pieces: []Piece,
    /// The length of the source.
    source_len: usize,
    /// True when the text ends in a `--` or `#` comment, so anything added after it on the same
    /// line, such as a delimiter, would be part of the comment.
    ends_in_line_comment: bool,
    /// True when the statement was laid out as a query. False when it was kept as typed.
    laid_out: bool,

    pub fn deinit(self: *Formatted, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.pieces);
    }

    /// Where the byte at `offset` of the source is in `text`. An offset in whitespace that was
    /// dropped maps to the start of the next token, and the end of the source maps to the end of
    /// `text`. Null when the offset is past the end of the source.
    pub fn map(self: *const Formatted, offset: usize) ?usize {
        if (offset > self.source_len) return null;
        for (self.pieces) |piece| {
            if (offset < piece.source) return piece.formatted;
            if (offset < piece.source + piece.len) return piece.formatted + (offset - piece.source);
        }
        return self.text.len;
    }

    /// The bytes of `text` that hold the source bytes `start..end`, end exclusive. Null when either
    /// end cannot be placed.
    pub fn mapSpan(self: *const Formatted, start: usize, end: usize) ?Span {
        const mapped_start = self.map(start) orelse return null;
        if (end <= start) return .{ .start = mapped_start, .end = mapped_start };
        const last = self.map(end - 1) orelse return null;
        return .{ .start = mapped_start, .end = @max(mapped_start, last + 1) };
    }
};

/// One token of the source: `len` bytes at `source`, copied to `formatted` in the text.
pub const Piece = struct {
    source: usize,
    len: usize,
    formatted: usize,
};

/// Byte offsets, end exclusive.
pub const Span = struct { start: usize, end: usize };

/// Spaces per level of a nested query.
const indent_width = 2;

/// Formats `sql`, one statement without its delimiter, read with `options` (the delimiter in it
/// is ignored). The result is owned by the caller.
pub fn format(allocator: Allocator, sql: []const u8, options: SqlLexer.Options) Allocator.Error!Formatted {
    var lexer_options = options;
    lexer_options.delimiter = "";
    const tokens = try readTokens(allocator, sql, lexer_options);
    defer allocator.free(tokens);

    var layout: Layout = .{ .allocator = allocator, .sql = sql, .tokens = tokens };
    defer layout.deinit();
    const laid_out = isQuery(sql, tokens);
    if (laid_out) {
        try layout.run();
    } else {
        try layout.keepAsTyped();
    }

    const ends_in_line_comment = tokens.len > 0 and isLineComment(sql, tokens[tokens.len - 1].token);
    const text = try layout.out.toOwnedSlice(allocator);
    errdefer allocator.free(text);
    return .{
        .text = text,
        .pieces = try layout.pieces.toOwnedSlice(allocator),
        .source_len = sql.len,
        .ends_in_line_comment = ends_in_line_comment,
        .laid_out = laid_out,
    };
}

/// The statement formatted for the line editor, followed by `terminator` when there is one, such
/// as the delimiter or `\G`. After a line comment the text goes on to a new line, so the comment
/// does not take in the terminator, or what the user types at the end. The result is owned by the
/// caller.
pub fn editableText(allocator: Allocator, sql: []const u8, options: SqlLexer.Options, terminator: ?[]const u8) Allocator.Error![]u8 {
    var formatted = try format(allocator, sql, options);
    defer formatted.deinit(allocator);
    const separator: []const u8 = if (formatted.ends_in_line_comment) "\n" else "";
    return std.mem.concat(allocator, u8, &.{ formatted.text, separator, terminator orelse "" });
}

/// A token other than whitespace, and whether whitespace came before it.
const Item = struct {
    token: Token,
    space_before: bool,
};

fn readTokens(allocator: Allocator, sql: []const u8, options: SqlLexer.Options) Allocator.Error![]Item {
    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(allocator);
    var lexer = SqlLexer.Lexer.init(sql, options);
    var space = false;
    while (lexer.next()) |tok| {
        if (tok.kind == .whitespace) {
            space = true;
            continue;
        }
        try items.append(allocator, .{ .token = tok, .space_before = space });
        space = false;
    }
    return items.toOwnedSlice(allocator);
}

/// True when the statement is a query that the clause layout knows: it starts with SELECT, WITH,
/// or a parenthesis, after any comments.
fn isQuery(sql: []const u8, items: []const Item) bool {
    for (items) |item| {
        if (isComment(item.token)) continue;
        if (isPunctuation(sql, item.token, "(")) return true;
        return isWord(sql, item.token, "select") or isWord(sql, item.token, "with");
    }
    return false;
}

/// A level of parentheses. A subquery's clauses are laid out on lines of their own; the inside of
/// other parentheses, such as a function's arguments, stays on one line.
const Frame = struct {
    subquery: bool,
    /// The indent of the frame's lines, in levels.
    indent: usize,
};

const Layout = struct {
    allocator: Allocator,
    sql: []const u8,
    tokens: []const Item,
    out: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    frames: std.ArrayList(Frame) = .empty,

    fn deinit(self: *Layout) void {
        self.out.deinit(self.allocator);
        self.pieces.deinit(self.allocator);
        self.frames.deinit(self.allocator);
    }

    /// Copies the statement as it was typed, without whitespace around it.
    fn keepAsTyped(self: *Layout) Allocator.Error!void {
        if (self.tokens.len == 0) return;
        const start = self.tokens[0].token.start;
        const end = self.tokens[self.tokens.len - 1].token.end;
        try self.out.appendSlice(self.allocator, self.sql[start..end]);
        try self.pieces.append(self.allocator, .{ .source = start, .len = end - start, .formatted = 0 });
    }

    fn run(self: *Layout) Allocator.Error!void {
        try self.frames.append(self.allocator, .{ .subquery = true, .indent = 0 });
        // True until the current frame has a token, so a subquery's first line is broken.
        var frame_start = false;
        for (self.tokens, 0..) |item, index| {
            const tok = item.token;
            const frame = self.frames.items[self.frames.items.len - 1];
            const closes = isPunctuation(self.sql, tok, ")") and self.frames.items.len > 1;

            if (index > 0) {
                const after_line_comment = isLineComment(self.sql, self.tokens[index - 1].token);
                if (closes and frame.subquery) {
                    try self.newline(self.frames.items[self.frames.items.len - 2].indent);
                } else if (after_line_comment or (frame.subquery and (frame_start or self.startsClause(index)))) {
                    try self.newline(frame.indent);
                } else if (item.space_before) {
                    try self.out.append(self.allocator, ' ');
                }
            }
            try self.pieces.append(self.allocator, .{ .source = tok.start, .len = tok.end - tok.start, .formatted = self.out.items.len });
            try self.out.appendSlice(self.allocator, self.sql[tok.start..tok.end]);
            frame_start = false;

            if (closes) {
                _ = self.frames.pop();
            } else if (isPunctuation(self.sql, tok, "(")) {
                const subquery = self.opensSubquery(index);
                try self.frames.append(self.allocator, .{
                    .subquery = subquery,
                    .indent = if (subquery) frame.indent + 1 else frame.indent,
                });
                frame_start = true;
            }
        }
    }

    fn newline(self: *Layout, indent: usize) Allocator.Error!void {
        try self.out.append(self.allocator, '\n');
        try self.out.appendNTimes(self.allocator, ' ', indent * indent_width);
    }

    /// The index of the first token after `index` that is not a comment.
    fn nextWord(self: *const Layout, index: usize) ?usize {
        var next = index + 1;
        while (next < self.tokens.len) : (next += 1) {
            if (!isComment(self.tokens[next].token)) return next;
        }
        return null;
    }

    /// The index of the last token before `index` that is not a comment.
    fn previousWord(self: *const Layout, index: usize) ?usize {
        var previous = index;
        while (previous > 0) {
            previous -= 1;
            if (!isComment(self.tokens[previous].token)) return previous;
        }
        return null;
    }

    fn wordAt(self: *const Layout, index: ?usize, word: []const u8) bool {
        const at = index orelse return false;
        return isWord(self.sql, self.tokens[at].token, word);
    }

    /// True when the `(` at `index` opens a query: SELECT or WITH comes next.
    fn opensSubquery(self: *const Layout, index: usize) bool {
        const next = self.nextWord(index);
        return self.wordAt(next, "select") or self.wordAt(next, "with");
    }

    /// True when the token at `index` is the first word of a clause, such as the `LEFT` of
    /// `LEFT OUTER JOIN` or the `ORDER` of `ORDER BY`.
    fn startsClause(self: *const Layout, index: usize) bool {
        const tok = self.tokens[index].token;
        if (tok.kind != .keyword and tok.kind != .reserved_keyword) return false;
        const previous = self.previousWord(index);
        // After a dot the word is a name, as in `t.from`.
        if (previous) |at| if (self.tokens[at].token.kind == .dot) return false;

        const next = self.nextWord(index);
        for (clause_words) |word| {
            if (self.wordAt(index, word)) return true;
        }
        if (self.wordAt(index, "group") or self.wordAt(index, "order")) return self.wordAt(next, "by");
        // The LEFT of `NATURAL LEFT JOIN` continues the clause that NATURAL started.
        const after_natural = self.wordAt(previous, "natural");
        if (self.wordAt(index, "inner") or self.wordAt(index, "cross")) return !after_natural and self.wordAt(next, "join");
        if (self.wordAt(index, "left") or self.wordAt(index, "right")) {
            if (after_natural) return false;
            const join = if (self.wordAt(next, "outer")) self.nextWord(next.?) else next;
            return self.wordAt(join, "join");
        }
        if (self.wordAt(index, "natural")) {
            return self.wordAt(next, "join") or self.wordAt(next, "inner") or
                self.wordAt(next, "left") or self.wordAt(next, "right");
        }
        if (self.wordAt(index, "join")) {
            // The JOIN of `LEFT JOIN` continues the clause that LEFT started.
            for (join_modifiers) |word| {
                if (self.wordAt(previous, word)) return false;
            }
            return true;
        }
        return false;
    }
};

/// Words that always start a clause of a query.
const clause_words = [_][]const u8{
    "select", "from", "where", "having", "window", "limit", "union", "except", "intersect", "straight_join",
};

/// Words that come before JOIN in the same clause.
const join_modifiers = [_][]const u8{ "inner", "cross", "left", "right", "outer", "natural" };

fn isWord(sql: []const u8, tok: Token, word: []const u8) bool {
    return switch (tok.kind) {
        .keyword, .reserved_keyword, .identifier => std.ascii.eqlIgnoreCase(sql[tok.start..tok.end], word),
        else => false,
    };
}

fn isPunctuation(sql: []const u8, tok: Token, text: []const u8) bool {
    return tok.kind == .punctuation and std.mem.eql(u8, sql[tok.start..tok.end], text);
}

fn isComment(tok: Token) bool {
    return tok.kind == .comment or tok.kind == .optimizer_hint;
}

/// A `--` or `#` comment, which runs to the end of its line.
fn isLineComment(sql: []const u8, tok: Token) bool {
    return tok.kind == .comment and (sql[tok.start] == '#' or sql[tok.start] == '-');
}

fn expectFormat(input: []const u8, expected: []const u8, options: SqlLexer.Options) !void {
    const allocator = std.testing.allocator;
    var formatted = try format(allocator, input, options);
    defer formatted.deinit(allocator);
    try std.testing.expectEqualStrings(expected, formatted.text);

    // Formatting the output again changes nothing.
    var again = try format(allocator, formatted.text, options);
    defer again.deinit(allocator);
    try std.testing.expectEqualStrings(expected, again.text);
}

test "a query puts each clause on its own line" {
    try expectFormat("select id, name from people where id = 7", "select id, name\nfrom people\nwhere id = 7", .{});
    try expectFormat(
        "SELECT a, COUNT(*) AS n FROM t GROUP BY a HAVING n > 1 ORDER BY a DESC LIMIT 10",
        "SELECT a, COUNT(*) AS n\nFROM t\nGROUP BY a\nHAVING n > 1\nORDER BY a DESC\nLIMIT 10",
        .{},
    );
}

test "whitespace between tokens becomes one space, and existing breaks are redone" {
    try expectFormat("  select\ta,\n\n  b   from t  \n", "select a, b\nfrom t", .{});
    try expectFormat("select a\n    from t\n  where b", "select a\nfrom t\nwhere b", .{});
}

test "every kind of join starts a line, with its ON" {
    try expectFormat(
        "select * from a join b on a.id = b.id left outer join c using (id) inner join d on 1 cross join e natural left join f straight_join g on 1",
        "select *\nfrom a\njoin b on a.id = b.id\nleft outer join c using (id)\ninner join d on 1\ncross join e\nnatural left join f\nstraight_join g on 1",
        .{},
    );
}

test "a subquery is indented on lines of its own" {
    try expectFormat(
        "select a from t where id in (select id from u where x = (select max(x) from v)) order by a",
        "select a\nfrom t\nwhere id in (\n  select id\n  from u\n  where x = (\n    select max(x)\n    from v\n  )\n)\norder by a",
        .{},
    );
    try expectFormat(
        "with c as (select 1 as n) select n from c union all select 2",
        "with c as (\n  select 1 as n\n)\nselect n\nfrom c\nunion all\nselect 2",
        .{},
    );
}

test "clause words inside function calls and window specs stay on their line" {
    try expectFormat(
        "select extract(year from d), group_concat(a order by b), rank() over (partition by c order by d) from t",
        "select extract(year from d), group_concat(a order by b), rank() over (partition by c order by d)\nfrom t",
        .{},
    );
}

test "a function name and its parenthesis stay together, and so do other touching tokens" {
    try expectFormat("select count(*),max (a),t.`b`,-1,a+b from t", "select count(*),max (a),t.`b`,-1,a+b\nfrom t", .{});
}

test "a word after a dot is a name, not a clause" {
    try expectFormat("select t.from, t.limit from t", "select t.from, t.limit\nfrom t", .{});
}

test "quoted text that holds SQL keywords is kept as it is" {
    try expectFormat(
        "select 'a from b  where', `select  from`, \"x where\" from t",
        "select 'a from b  where', `select  from`, \"x where\"\nfrom t",
        .{},
    );
}

test "comments are kept, and a line comment still ends its line" {
    try expectFormat(
        "select a, -- the id\n b /* not  from */ from t # trailing",
        "select a, -- the id\nb /* not  from */\nfrom t # trailing",
        .{},
    );
    try expectFormat("-- first\nselect 1", "-- first\nselect 1", .{});
    try expectFormat("select /*+ BKA(t) */ a from t", "select /*+ BKA(t) */ a\nfrom t", .{});
}

test "double quotes follow ANSI_QUOTES" {
    // Without ANSI_QUOTES, the double-quoted text is a string, and the FROM in it is not a clause.
    try expectFormat("select \"a from b\" from t", "select \"a from b\"\nfrom t", .{});
    // With it, the text is a name; either way its bytes are kept.
    try expectFormat("select \"from\" from t", "select \"from\"\nfrom t", .{ .ansi_quotes = true });
}

test "a backslash escapes a quote unless NO_BACKSLASH_ESCAPES is on" {
    // With escapes, `\'` stays inside the string, so FROM is part of it.
    try expectFormat("select 'a\\' from t' from u", "select 'a\\' from t'\nfrom u", .{});
    // Without them, the string ends at `\'`, so the first FROM starts a clause.
    try expectFormat(
        "select 'a\\' from t' from u",
        "select 'a\\'\nfrom t' from u",
        .{ .no_backslash_escapes = true },
    );
}

test "unfinished and malformed statements are laid out as far as their tokens go" {
    try expectFormat("select a from", "select a\nfrom", .{});
    try expectFormat("select a from t where (select", "select a\nfrom t\nwhere (\n  select", .{});
    try expectFormat("select 'abc from t", "select 'abc from t", .{});
    try expectFormat("select a) from t", "select a)\nfrom t", .{});
    try expectFormat("select a from t where /* open", "select a\nfrom t\nwhere /* open", .{});
    try expectFormat("", "", .{});
    try expectFormat("  \n ", "", .{});
}

test "a statement that is not a query is kept as typed" {
    try expectFormat("  update t  set a = 1 where id = 2 \n", "update t  set a = 1 where id = 2", .{});
    try expectFormat("insert into t select * from u", "insert into t select * from u", .{});
}

test "source offsets map to the same token in the formatted text" {
    const allocator = std.testing.allocator;
    const sql = "select  a from   t where b = = 1";
    var formatted = try format(allocator, sql, .{});
    defer formatted.deinit(allocator);
    try std.testing.expectEqualStrings("select a\nfrom t\nwhere b = = 1", formatted.text);

    const second = std.mem.lastIndexOf(u8, sql, "=").?;
    const span = formatted.mapSpan(second, second + 1).?;
    try std.testing.expectEqualStrings("= 1", formatted.text[span.start .. span.end + 2]);
    // Dropped whitespace goes to the next token, and the end to the end.
    try std.testing.expectEqual(@as(?usize, 7), formatted.map(7));
    try std.testing.expectEqual(@as(?usize, formatted.text.len), formatted.map(sql.len));
    try std.testing.expectEqual(@as(?usize, null), formatted.map(sql.len + 1));
}

test "a trailing line comment is reported, so a delimiter can go on the next line" {
    const allocator = std.testing.allocator;
    var formatted = try format(allocator, "select 1 -- note", .{});
    defer formatted.deinit(allocator);
    try std.testing.expect(formatted.ends_in_line_comment);
    var plain = try format(allocator, "select 1 /* note */", .{});
    defer plain.deinit(allocator);
    try std.testing.expect(!plain.ends_in_line_comment);
}

test "editable text ends with the terminator, and a line comment with a new line" {
    const allocator = std.testing.allocator;
    const plain = try editableText(allocator, "select a from t", .{}, null);
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("select a\nfrom t", plain);

    const ended = try editableText(allocator, "select a from t", .{}, "$$");
    defer allocator.free(ended);
    try std.testing.expectEqualStrings("select a\nfrom t$$", ended);

    const commented = try editableText(allocator, "select a from t -- note", .{}, "\\G");
    defer allocator.free(commented);
    try std.testing.expectEqualStrings("select a\nfrom t -- note\n\\G", commented);

    const open = try editableText(allocator, "select a from t -- note", .{}, null);
    defer allocator.free(open);
    try std.testing.expectEqualStrings("select a\nfrom t -- note\n", open);
}
