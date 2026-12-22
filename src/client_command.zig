//! Client commands: the words and backslash forms that mysql.cc runs instead of
//! sending SQL. `parse` is pure, so it is tested without a server. Batch and
//! REPL input both run what it returns, from src/root.zig.

const std = @import("std");
const UuidDisplay = @import("uuid_display.zig");

pub const Kind = enum {
    quit,
    help,
    status,
    use,
    print,
    pager,
    nopager,
    tee,
    notee,
    warnings,
    nowarnings,
    connect,
    connection,
    prompt,
    rehash,
    yank,
};

pub const Command = struct {
    kind: Kind,
    /// The text after the command, trimmed. Empty when there is none.
    arg: []const u8 = "",
    /// The text after the command with only the leading whitespace removed. Trailing
    /// spaces stay, because a prompt may end with one.
    rest: []const u8 = "",
};

const Named = struct { name: []const u8, kind: Kind, takes_arg: bool };
const Short = struct { char: u8, kind: Kind, takes_arg: bool };

/// Word forms, matched case-insensitively. A word with an argument must allow one.
const named = [_]Named{
    .{ .name = "?", .kind = .help, .takes_arg = true },
    .{ .name = "connect", .kind = .connect, .takes_arg = true },
    .{ .name = "connection", .kind = .connection, .takes_arg = true },
    .{ .name = "exit", .kind = .quit, .takes_arg = false },
    .{ .name = "help", .kind = .help, .takes_arg = true },
    .{ .name = "nopager", .kind = .nopager, .takes_arg = false },
    .{ .name = "notee", .kind = .notee, .takes_arg = false },
    .{ .name = "nowarning", .kind = .nowarnings, .takes_arg = false },
    .{ .name = "pager", .kind = .pager, .takes_arg = true },
    .{ .name = "print", .kind = .print, .takes_arg = false },
    .{ .name = "prompt", .kind = .prompt, .takes_arg = true },
    .{ .name = "quit", .kind = .quit, .takes_arg = false },
    .{ .name = "rehash", .kind = .rehash, .takes_arg = false },
    .{ .name = "status", .kind = .status, .takes_arg = false },
    .{ .name = "tee", .kind = .tee, .takes_arg = true },
    .{ .name = "use", .kind = .use, .takes_arg = true },
    .{ .name = "warnings", .kind = .warnings, .takes_arg = false },
    .{ .name = "yank", .kind = .yank, .takes_arg = true },
};

/// Backslash forms such as \s. The character must be followed by whitespace or the end.
const short = [_]Short{
    .{ .char = 'q', .kind = .quit, .takes_arg = false },
    .{ .char = 'h', .kind = .help, .takes_arg = true },
    .{ .char = '?', .kind = .help, .takes_arg = true },
    .{ .char = 's', .kind = .status, .takes_arg = false },
    .{ .char = 'u', .kind = .use, .takes_arg = true },
    .{ .char = 'p', .kind = .print, .takes_arg = false },
    .{ .char = 'P', .kind = .pager, .takes_arg = true },
    .{ .char = 'n', .kind = .nopager, .takes_arg = false },
    .{ .char = 'T', .kind = .tee, .takes_arg = true },
    .{ .char = 't', .kind = .notee, .takes_arg = false },
    .{ .char = 'W', .kind = .warnings, .takes_arg = false },
    .{ .char = 'w', .kind = .nowarnings, .takes_arg = false },
    .{ .char = 'r', .kind = .connect, .takes_arg = true },
    .{ .char = 'C', .kind = .connection, .takes_arg = true },
    .{ .char = 'R', .kind = .prompt, .takes_arg = true },
    .{ .char = '#', .kind = .rehash, .takes_arg = false },
    .{ .char = 'y', .kind = .yank, .takes_arg = true },
};

const whitespace = " \t\r\n";

/// True when a backslash followed by `byte` starts a client command.
pub fn isShortChar(byte: u8) bool {
    for (short) |entry| {
        if (entry.char == byte) return true;
    }
    return false;
}

/// Returns the client command that `input` holds, or null when it is SQL. A
/// trailing `;` is ignored, as it is when a statement ends with the delimiter.
pub fn parse(input: []const u8) ?Command {
    // `body` keeps trailing spaces for `rest`. Only the line ending is removed from it.
    const body = std.mem.trimEnd(u8, std.mem.trimStart(u8, input, whitespace), "\r\n");
    var text = std.mem.trim(u8, body, whitespace);
    if (text.len > 0 and text[text.len - 1] == ';') {
        text = std.mem.trimEnd(u8, text[0 .. text.len - 1], whitespace);
    }
    if (text.len == 0) {
        return null;
    }
    if (text[0] == '\\') {
        return parseShort(text, body);
    }
    return parseNamed(text, body);
}

fn parseNamed(text: []const u8, body: []const u8) ?Command {
    const split = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
    const word = text[0..split];
    const arg = std.mem.trim(u8, text[split..], " \t");
    for (named) |entry| {
        if (!std.ascii.eqlIgnoreCase(word, entry.name)) {
            continue;
        }
        if (arg.len > 0 and !entry.takes_arg) {
            return null;
        }
        return .{ .kind = entry.kind, .arg = arg, .rest = std.mem.trimStart(u8, body[split..], " \t") };
    }
    return null;
}

fn parseShort(text: []const u8, body: []const u8) ?Command {
    if (text.len < 2) {
        return null;
    }
    if (text.len > 2 and !std.ascii.isWhitespace(text[2])) {
        return null;
    }
    for (short) |entry| {
        if (entry.char != text[1]) {
            continue;
        }
        const arg = std.mem.trim(u8, text[2..], whitespace);
        if (arg.len > 0 and !entry.takes_arg) {
            return null;
        }
        return .{ .kind = entry.kind, .arg = arg, .rest = std.mem.trimStart(u8, body[2..], " \t") };
    }
    return null;
}

/// A statement tool: a backslash command that acts on the pending statement, or on the last one
/// submitted when nothing is pending. The interactive client reads these only from a whole line
/// at its main or continuation prompt, so they have no word form and never reach batch input.
pub const Tool = union(enum) {
    /// `\f`: put the statement, formatted, in the line editor.
    format,
    /// `\replicas N`: open N fresh connections and run the statement once per backend reached.
    replicas: u32,
    /// `\watch [seconds]`: run the statement, then again each interval, printing changed results.
    /// The interval is in nanoseconds.
    watch: u64,
    /// `\ids [short|head-tail|full]`: show UUIDs in this style, `full` when none is given, for the
    /// pending statement, which it runs, else for the last result set, which it prints again.
    ids: UuidDisplay.Mode,
};

pub const ToolParse = union(enum) {
    tool: Tool,
    /// The line names a tool, but its argument is wrong. The text is the message to print.
    invalid: []const u8,
};

pub const default_watch_ns: u64 = 2 * std.time.ns_per_s;
/// The longest `\watch` interval: one day.
pub const max_watch_ns: u64 = 24 * 60 * 60 * std.time.ns_per_s;

const replicas_usage = "\\replicas takes a positive whole number of connection attempts, as in \\replicas 5.\n";
const watch_usage = "\\watch takes a positive number of seconds, up to a day, as in \\watch 2 or \\watch 0.5.\n";
const format_usage = "\\f takes no argument.\n";
const ids_usage = "\\ids takes short, head-tail or full, as in \\ids full.\n";
/// The message for a `\L` terminator whose interval `watchInterval` refuses.
pub const watch_terminator_usage = "\\L takes a positive number of seconds, up to a day, as in select 1 \\L 2 or select 1 \\L 0.5.\n";

/// The interval of a `\L` terminator, from the rest of its line: `default_watch_ns` when that is
/// empty, else seconds as `\watch` takes them. A `;` at the end is ignored. Null when it is wrong.
pub fn watchInterval(arg: []const u8) ?u64 {
    var text = std.mem.trim(u8, arg, whitespace);
    if (text.len > 0 and text[text.len - 1] == ';') {
        text = std.mem.trimEnd(u8, text[0 .. text.len - 1], whitespace);
    }
    if (text.len == 0) return default_watch_ns;
    return parseSeconds(text);
}

/// Returns the statement tool that `line` holds, or null when it holds something else. The name is
/// case-sensitive and must be followed by whitespace or the end. A trailing `;` is ignored, as `parse`
/// ignores it.
pub fn parseTool(line: []const u8) ?ToolParse {
    var text = std.mem.trim(u8, line, whitespace);
    if (text.len > 0 and text[text.len - 1] == ';') {
        text = std.mem.trimEnd(u8, text[0 .. text.len - 1], whitespace);
    }
    if (text.len < 2 or text[0] != '\\') return null;
    const split = std.mem.indexOfAny(u8, text, whitespace) orelse text.len;
    const name = text[1..split];
    const arg = std.mem.trim(u8, text[split..], whitespace);
    if (std.mem.eql(u8, name, "f")) {
        if (arg.len > 0) return .{ .invalid = format_usage };
        return .{ .tool = .format };
    }
    if (std.mem.eql(u8, name, "replicas")) {
        const count = std.fmt.parseInt(u32, arg, 10) catch return .{ .invalid = replicas_usage };
        if (count == 0 or arg[0] == '+') return .{ .invalid = replicas_usage };
        return .{ .tool = .{ .replicas = count } };
    }
    if (std.mem.eql(u8, name, "watch")) {
        if (arg.len == 0) return .{ .tool = .{ .watch = default_watch_ns } };
        const interval = parseSeconds(arg) orelse return .{ .invalid = watch_usage };
        return .{ .tool = .{ .watch = interval } };
    }
    if (std.mem.eql(u8, name, "ids")) {
        if (arg.len == 0) return .{ .tool = .{ .ids = .full } };
        const mode = UuidDisplay.Mode.parse(arg) orelse return .{ .invalid = ids_usage };
        return .{ .tool = .{ .ids = mode } };
    }
    return null;
}

/// Seconds written as digits with at most one `.`, such as `2`, `0.5` or `.25`, in nanoseconds.
/// Null when the text is not such a number, or when it is zero or longer than `max_watch_ns`.
fn parseSeconds(text: []const u8) ?u64 {
    var digits: usize = 0;
    var dots: usize = 0;
    for (text) |byte| {
        if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (byte == '.') {
            dots += 1;
        } else {
            return null;
        }
    }
    if (digits == 0 or dots > 1) return null;
    const seconds = std.fmt.parseFloat(f64, text) catch return null;
    const ns = seconds * @as(f64, @floatFromInt(std.time.ns_per_s));
    if (!(ns >= 1) or ns > @as(f64, @floatFromInt(max_watch_ns))) return null;
    return @intFromFloat(ns);
}

/// Where the connection name starts when `line` is `\C name` or `connection name`, with any case for
/// the word, and the cursor is in the name. Null otherwise. The name is the text from there to `cursor`,
/// and it has no whitespace in it. Only a line that starts with the command counts.
pub fn connectionNameStart(line: []const u8, cursor: usize) ?usize {
    return firstArgumentStart(line, cursor, "\\C", "connection");
}

/// Where the format starts when `line` is `\y format` or `yank format`, with any case for the word,
/// and the cursor is in the format. Null otherwise, as for `connectionNameStart`.
pub fn yankFormatStart(line: []const u8, cursor: usize) ?usize {
    return firstArgumentStart(line, cursor, "\\y", "yank");
}

/// Where the first argument starts when `line` starts with the backslash form `short`, or with the
/// word `word` in any case, then whitespace, and the cursor is in that argument. Null otherwise. The
/// argument is the text from there to `cursor`, and it has no whitespace in it.
fn firstArgumentStart(line: []const u8, cursor: usize, short_form: []const u8, word: []const u8) ?usize {
    const first = std.mem.indexOfNone(u8, line, whitespace) orelse return null;
    if (cursor <= first) return null;
    const head = line[first..cursor];

    const command_len: usize = if (std.mem.startsWith(u8, head, short_form))
        short_form.len
    else if (head.len > word.len and std.ascii.eqlIgnoreCase(head[0..word.len], word))
        word.len
    else
        return null;
    if (command_len >= head.len or !std.ascii.isWhitespace(head[command_len])) return null;

    var name = command_len;
    while (name < head.len and std.ascii.isWhitespace(head[name])) name += 1;
    for (head[name..]) |byte| {
        if (std.ascii.isWhitespace(byte)) return null;
    }
    return first + name;
}

/// Lines for `help`, in mysql.cc's order. Only commands that thysql runs are listed.
pub const help_items = [_]struct { name: []const u8, char: u8, doc: []const u8 }{
    .{ .name = "?", .char = '?', .doc = "Synonym for `help'." },
    .{ .name = "clear", .char = 'c', .doc = "Clear the current input statement." },
    .{ .name = "connect", .char = 'r', .doc = "Reconnect to the server. Optional arguments are db and host." },
    .{ .name = "connection", .char = 'C', .doc = "Switch to a saved connection. With no name, list them." },
    .{ .name = "delimiter", .char = 'd', .doc = "Set statement delimiter." },
    .{ .name = "edit", .char = 'e', .doc = "Edit command with $EDITOR." },
    .{ .name = "exit", .char = 'q', .doc = "Exit thysql. Same as quit." },
    .{ .name = "help", .char = 'h', .doc = "Display this help." },
    .{ .name = "nopager", .char = 'n', .doc = "Disable pager, print to stdout." },
    .{ .name = "notee", .char = 't', .doc = "Don't write into outfile." },
    .{ .name = "nowarning", .char = 'w', .doc = "Don't show warnings after every statement." },
    .{ .name = "pager", .char = 'P', .doc = "Set PAGER [to_pager]. Print the query results via PAGER." },
    .{ .name = "print", .char = 'p', .doc = "Print current command." },
    .{ .name = "prompt", .char = 'R', .doc = "Change your mysql prompt." },
    .{ .name = "quit", .char = 'q', .doc = "Quit thysql." },
    .{ .name = "rehash", .char = '#', .doc = "Rebuild completion hash." },
    .{ .name = "source", .char = '.', .doc = "Execute an SQL script file. Takes a file name as an argument." },
    .{ .name = "status", .char = 's', .doc = "Get status information from the server." },
    .{ .name = "tee", .char = 'T', .doc = "Set outfile [to_outfile]. Append everything into given outfile." },
    .{ .name = "use", .char = 'u', .doc = "Use another database. Takes database name as argument." },
    .{ .name = "warnings", .char = 'W', .doc = "Show warnings after every statement." },
    .{ .name = "yank", .char = 'y', .doc = "Copy the last result set to the clipboard. Optional format, or a row and column for one value." },
};

/// Lines for the statement tools in `help`, after mysql.cc's list. `name` is what follows the backslash.
pub const tool_help_items = [_]struct { name: []const u8, usage: []const u8, doc: []const u8 }{
    .{ .name = "f", .usage = "\\f", .doc = "Put the statement, formatted, in the line editor to change and run." },
    .{ .name = "ids", .usage = "\\ids [style]", .doc = "Print the last result again, or run the statement, with UUIDs short, head-tail or full (default)." },
    .{ .name = "replicas", .usage = "\\replicas N", .doc = "Run the statement once per backend that N fresh connections reach." },
    .{ .name = "watch", .usage = "\\watch [s]", .doc = "Run the statement every s seconds (default 2) and print each change." },
};

/// Prints the list for `help`, in the format of mysql.cc's com_help, then the statement tools.
pub fn renderHelp(out: *std.Io.Writer) !void {
    try out.print("List of all client commands:\n", .{});
    for (help_items) |item| {
        try out.print("{s: <11}(\\{c}) {s}\n", .{ item.name, item.char, item.doc });
    }
    try out.print("\nStatement tools, on their own line. They use the pending statement, else the last one:\n", .{});
    for (tool_help_items) |item| {
        try out.print("{s: <15}{s}\n", .{ item.usage, item.doc });
    }
    try out.print("\nEnd a statement with \\L [s], as in select 1 \\L 5, to watch it as \\watch does.\n", .{});
}

test "a \\L interval defaults to two seconds and takes seconds as \\watch does" {
    try std.testing.expectEqual(default_watch_ns, watchInterval("").?);
    try std.testing.expectEqual(default_watch_ns, watchInterval(" ; ").?);
    try std.testing.expectEqual(@as(u64, 5 * std.time.ns_per_s), watchInterval("5").?);
    try std.testing.expectEqual(@as(u64, 500 * std.time.ns_per_ms), watchInterval("0.5;").?);
    for ([_][]const u8{ "0", "-1", "abc", "2 3", "86401", "5; select 2;" }) |arg| {
        try std.testing.expectEqual(@as(?u64, null), watchInterval(arg));
    }
}

test "named commands match case-insensitively and take an argument only where allowed" {
    try std.testing.expectEqual(Kind.quit, parse("quit").?.kind);
    try std.testing.expectEqual(Kind.quit, parse("EXIT;").?.kind);
    try std.testing.expectEqual(Kind.status, parse("  status  ").?.kind);
    try std.testing.expectEqual(@as(?Command, null), parse("quit now"));
    try std.testing.expectEqual(@as(?Command, null), parse("warnings extra"));
    try std.testing.expectEqual(@as(?Command, null), parse("select 1"));
    try std.testing.expectEqual(@as(?Command, null), parse("statuses"));

    const use = parse("use `my db`;").?;
    try std.testing.expectEqual(Kind.use, use.kind);
    try std.testing.expectEqualStrings("`my db`", use.arg);

    const pager = parse("pager less -R").?;
    try std.testing.expectEqual(Kind.pager, pager.kind);
    try std.testing.expectEqualStrings("less -R", pager.arg);
}

test "backslash commands need whitespace before an argument" {
    try std.testing.expectEqual(Kind.status, parse("\\s").?.kind);
    try std.testing.expectEqual(Kind.warnings, parse("\\W").?.kind);
    try std.testing.expectEqual(Kind.nowarnings, parse("\\w;").?.kind);

    const pager = parse("\\P   less ").?;
    try std.testing.expectEqual(Kind.pager, pager.kind);
    try std.testing.expectEqualStrings("less", pager.arg);

    const bare_pager = parse("\\P").?;
    try std.testing.expectEqualStrings("", bare_pager.arg);

    try std.testing.expectEqual(@as(?Command, null), parse("\\Pless"));
    try std.testing.expectEqual(@as(?Command, null), parse("\\W extra"));
    try std.testing.expectEqual(@as(?Command, null), parse("\\G"));
    try std.testing.expectEqual(@as(?Command, null), parse("\\"));
}

test "only backslash forms with a command letter are client commands" {
    try std.testing.expect(isShortChar('P'));
    try std.testing.expect(isShortChar('?'));
    try std.testing.expect(isShortChar('#'));
    try std.testing.expect(!isShortChar('G'));
    try std.testing.expect(!isShortChar('c'));
}

test "connect, prompt, and rehash parse in both forms" {
    const connect = parse("connect app db.example").?;
    try std.testing.expectEqual(Kind.connect, connect.kind);
    try std.testing.expectEqualStrings("app db.example", connect.arg);

    try std.testing.expectEqual(Kind.connect, parse("\\r").?.kind);
    try std.testing.expectEqualStrings("app", parse("\\r   app").?.arg);
    try std.testing.expectEqual(Kind.rehash, parse("rehash").?.kind);
    try std.testing.expectEqual(Kind.rehash, parse("\\#").?.kind);
    try std.testing.expectEqual(@as(?Command, null), parse("\\#now"));
    try std.testing.expectEqual(@as(?Command, null), parse("rehash now"));
}

test "prompt keeps the raw text, including trailing spaces" {
    const named_prompt = parse("prompt \\u@\\h> ").?;
    try std.testing.expectEqual(Kind.prompt, named_prompt.kind);
    try std.testing.expectEqualStrings("\\u@\\h> ", named_prompt.rest);
    try std.testing.expectEqualStrings("\\u@\\h>", named_prompt.arg);

    const short_prompt = parse("\\R   \\d>  ").?;
    try std.testing.expectEqualStrings("\\d>  ", short_prompt.rest);

    const bare = parse("\\R").?;
    try std.testing.expectEqualStrings("", bare.rest);
}

test "connection takes a name in both forms, and \\C is a short command" {
    try std.testing.expect(isShortChar('C'));
    const short_form = parse("\\C maria").?;
    try std.testing.expectEqual(Kind.connection, short_form.kind);
    try std.testing.expectEqualStrings("maria", short_form.arg);

    const word_form = parse("CONNECTION main/ro;").?;
    try std.testing.expectEqual(Kind.connection, word_form.kind);
    try std.testing.expectEqualStrings("main/ro", word_form.arg);

    const listing = parse("\\C").?;
    try std.testing.expectEqual(Kind.connection, listing.kind);
    try std.testing.expectEqualStrings("", listing.arg);
    try std.testing.expectEqual(Kind.connect, parse("connect app").?.kind);
}

test "the connection name is where completion of \\C starts" {
    try std.testing.expectEqual(@as(?usize, 3), connectionNameStart("\\C ma", 5));
    try std.testing.expectEqual(@as(?usize, 3), connectionNameStart("\\C ", 3));
    try std.testing.expectEqual(@as(?usize, 13), connectionNameStart("  connection main/", 18));
    try std.testing.expectEqual(@as(?usize, null), connectionNameStart("\\C", 2));
    try std.testing.expectEqual(@as(?usize, null), connectionNameStart("\\Cx ma", 6));
    try std.testing.expectEqual(@as(?usize, null), connectionNameStart("select \\C", 9));
    try std.testing.expectEqual(@as(?usize, null), connectionNameStart("\\C ma x", 6));
    try std.testing.expectEqual(@as(?usize, null), connectionNameStart("connections ma", 14));
}

test "help lists each command with its backslash form" {
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try renderHelp(&out);
    const text = out.buffered();

    try std.testing.expect(std.mem.startsWith(u8, text, "List of all client commands:\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "help       (\\h) Display this help.\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "connection (\\C) Switch to a saved connection. With no name, list them.\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "tee        (\\T) Set outfile [to_outfile].") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "warnings   (\\W) Show warnings after every statement.\n") != null);
}

test "yank takes an optional format in both forms" {
    try std.testing.expect(isShortChar('y'));
    const short_form = parse("\\y csv;").?;
    try std.testing.expectEqual(Kind.yank, short_form.kind);
    try std.testing.expectEqualStrings("csv", short_form.arg);

    const bare = parse("\\y").?;
    try std.testing.expectEqual(Kind.yank, bare.kind);
    try std.testing.expectEqualStrings("", bare.arg);

    const word_form = parse("YANK json").?;
    try std.testing.expectEqual(Kind.yank, word_form.kind);
    try std.testing.expectEqualStrings("json", word_form.arg);
    try std.testing.expectEqual(@as(?Command, null), parse("\\yank"));
}

test "statement tools parse with their arguments" {
    try std.testing.expectEqual(Tool.format, parseTool("\\f").?.tool);
    try std.testing.expectEqual(Tool.format, parseTool("  \\f ;").?.tool);
    try std.testing.expectEqual(@as(u32, 5), parseTool("\\replicas 5").?.tool.replicas);
    try std.testing.expectEqual(default_watch_ns, parseTool("\\watch").?.tool.watch);
    try std.testing.expectEqual(@as(u64, 500 * std.time.ns_per_ms), parseTool("\\watch 0.5").?.tool.watch);
    try std.testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), parseTool("\\watch .25;").?.tool.watch);
    try std.testing.expectEqual(@as(u64, 2 * std.time.ns_per_s), parseTool("\\watch 2.").?.tool.watch);
}

test "statement tools reject bad arguments with a message" {
    for ([_][]const u8{ "\\replicas", "\\replicas 0", "\\replicas -1", "\\replicas +2", "\\replicas 1.5", "\\replicas two", "\\replicas 2 3" }) |line| {
        try std.testing.expectEqualStrings(replicas_usage, parseTool(line).?.invalid);
    }
    for ([_][]const u8{ "\\watch 0", "\\watch -1", "\\watch 1e3", "\\watch inf", "\\watch nan", "\\watch .", "\\watch 1.2.3", "\\watch 86401", "\\watch 2 3" }) |line| {
        try std.testing.expectEqualStrings(watch_usage, parseTool(line).?.invalid);
    }
    try std.testing.expectEqualStrings(format_usage, parseTool("\\f now").?.invalid);
    try std.testing.expectEqual(UuidDisplay.Mode.full, parseTool("\\ids").?.tool.ids);
    try std.testing.expectEqual(UuidDisplay.Mode.short, parseTool("\\ids short;").?.tool.ids);
    try std.testing.expectEqual(UuidDisplay.Mode.head_tail, parseTool("  \\ids head-tail ").?.tool.ids);
    for ([_][]const u8{ "\\ids Full", "\\ids head_tail", "\\ids full short" }) |line| {
        try std.testing.expectEqualStrings(ids_usage, parseTool(line).?.invalid);
    }
    try std.testing.expectEqual(@as(?ToolParse, null), parseTool("\\idsfull"));
}

test "other lines are not statement tools" {
    for ([_][]const u8{ "\\w", "\\W", "\\fx", "\\watcher", "\\Watch", "\\REPLICAS 2", "watch 2", "select '\\watch'", "\\", "" }) |line| {
        try std.testing.expectEqual(@as(?ToolParse, null), parseTool(line));
    }
}

test "help lists the statement tools after the client commands" {
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try renderHelp(&out);
    const text = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "\\watch [s]     Run the statement every s seconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\\replicas N    Run the statement once per backend") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "End a statement with \\L [s]") != null);
}

test "the format is where completion of \\y starts" {
    try std.testing.expectEqual(@as(?usize, 3), yankFormatStart("\\y ", 3));
    try std.testing.expectEqual(@as(?usize, 3), yankFormatStart("\\y j", 4));
    try std.testing.expectEqual(@as(?usize, 5), yankFormatStart("YANK nd", 7));
    try std.testing.expectEqual(@as(?usize, 9), yankFormatStart("  yank   cs", 11));
    try std.testing.expectEqual(@as(?usize, null), yankFormatStart("\\y", 2));
    try std.testing.expectEqual(@as(?usize, null), yankFormatStart("\\Y j", 4));
    try std.testing.expectEqual(@as(?usize, null), yankFormatStart("yanks j", 7));
    try std.testing.expectEqual(@as(?usize, null), yankFormatStart("\\y json c", 9));
    try std.testing.expectEqual(@as(?usize, null), yankFormatStart("select '\\y j", 12));
}
