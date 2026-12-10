//! By convention, root.zig is the root source file when making a package.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const display = @import("display.zig");
pub const terminal = @import("terminal.zig");
const unicode = @import("unicode.zig");
const history_mod = @import("history.zig");

pub const highlight = @import("highlight.zig");
pub const kitty = @import("kitty.zig");
pub const Span = highlight.Span;
pub const Style = highlight.Style;
pub const Theme = highlight.Theme;
pub const History = history_mod.History;
pub const FileHistory = history_mod.FileHistory;
pub const HistoryOptions = history_mod.Options;
pub const HistoryDeduplication = history_mod.Deduplication;
const kill = @import("kill.zig");

pub const TermState = terminal.TermState;

pub const ReplError = Io.Writer.Error || Io.Reader.Error || std.mem.Allocator.Error || error{
    Cancelled,
};

const ReadEditState = enum {
    More,
    Done,
    Cancel,
    EOF,
};

const LastCommand = enum {
    other,
    kill,
    yank,
    insert,
};

/// How much of a hint `acceptHint` takes.
const HintPart = enum { whole, word };

/// The end of the first word of a hint: its leading blanks, then the non-blank bytes after them.
fn hintWordEnd(hint: []const u8) usize {
    var end: usize = 0;
    while (end < hint.len and std.ascii.isWhitespace(hint[end])) end += 1;
    while (end < hint.len and !std.ascii.isWhitespace(hint[end])) end += 1;
    return end;
}

const KeyCode = enum(u8) {
    KEY_NULL = 0,
    CTRL_A = 1,
    CTRL_B = 2,
    CTRL_C = 3,
    CTRL_D = 4,
    CTRL_E = 5,
    CTRL_F = 6,
    CTRL_H = 8,
    TAB = 9,
    CTRL_J = 10,
    CTRL_K = 11,
    CTRL_L = 12,
    ENTER = 13,
    CTRL_N = 14,
    CTRL_P = 16,
    CTRL_Q = 17,
    CTRL_R = 18,
    CTRL_S = 19,
    CTRL_T = 20,
    CTRL_U = 21,
    CTRL_V = 22,
    CTRL_W = 23,
    CTRL_X = 24,
    CTRL_Y = 25,
    ESC = 27,
    CTRL_UNDERSCORE = 31,
    BACKSPACE = 127,
};

const MaxLine = 1024 * 1024;

/// A listing with more candidates than this asks before it is shown, as readline does.
const query_items = 100;

pub const ReplConfig = struct {
    /// Text or a richer encoded prompt. Kitty PNG prompts can be produced with
    /// kitty.pngPrompt while ordinary string prompts require no special setup.
    prompt: []const u8,
    /// Used when prompt contains Kitty graphics commands but the terminal does
    /// not answer the Kitty graphics capability query.
    fallback_prompt: ?[]const u8 = null,
    in: *Io.Reader,
    out: *Io.Writer,
    /// Override the detected terminal width. Intended for embedders and tests
    /// that do not have a real terminal attached.
    columns: ?usize = null,
    /// Override the detected terminal height. Intended for embedders and tests.
    rows: ?usize = null,
    /// Ask the terminal to delimit pasted text so it can be inserted without
    /// executing editing commands. Matches GNU Readline's default.
    bracketed_paste: bool = true,
    /// Optional command history used by navigation and search. Like GNU
    /// Readline, adding accepted lines remains the caller's responsibility.
    history: ?*History = null,
    /// Optional tab completion. Without it, Tab does nothing.
    completer: ?Completer = null,
    /// Colors for candidate listings and highlighted text.
    theme: highlight.Theme = .{},
    /// Optional syntax highlighting, run on each redraw of the line.
    highlighter: ?Highlighter = null,
    /// Optional suggestion of text to add after the cursor, shown dim. See `historyHinter`.
    hinter: ?Hinter = null,
    /// Optional message about the line, drawn on the rows below it.
    diagnoser: ?Diagnoser = null,
    /// Optional work done while the input is idle, such as parsing the line for a diagnostic.
    idle: ?Idle = null,
    /// Optional change of the terminal's light or dark appearance. When set, the editor asks the
    /// terminal to report changes (mode 2031) while a line is read, and see `ColorScheme`.
    color_scheme: ?ColorScheme = null,
};

/// Told when the terminal's appearance changes, from mode 2031. The reports are not text: they
/// never reach the line. After `changed` runs, the line is drawn again, with whatever theme it set.
pub const ColorScheme = struct {
    /// Passed to `changed` as its first argument.
    context: *anyopaque,
    /// Called with true for a dark appearance and false for a light one.
    changed: *const fn (context: *anyopaque, dark: bool) void,
};

/// Runs work while the user is not typing. `tick` runs once when input has been idle for `delay_ms`,
/// and again each time a signal interrupts the wait for input, such as a window resize. It gets the
/// line and the cursor offset, and returns true when the line must be drawn again. It runs on the
/// thread that reads the line, so it must not block for long.
pub const Idle = struct {
    /// Passed to `tick` as its first argument.
    context: ?*anyopaque = null,
    /// How long input must be idle, in milliseconds, before `tick` first runs.
    delay_ms: i32 = 200,
    tick: *const fn (context: ?*anyopaque, line: []const u8, cursor: usize) bool,
    /// How the wait for input is done. Tests replace it; the default is `terminal.waitInput`.
    wait: *const fn (timeout_ms: i32) terminal.Wait = terminal.waitInput,
};

/// What a completion names. A listing colors each candidate by its kind.
pub const CandidateKind = enum {
    other,
    keyword,
    database,
    table,
    column,
    function,
};

/// One completion for the word being completed.
pub const Candidate = struct {
    /// The text that replaces the word.
    text: []const u8,
    /// Listed instead of `text`, for example with a kind in brackets.
    display: ?[]const u8 = null,
    kind: CandidateKind = .other,
    /// Whether a space follows `text` when it is the only candidate. Set it to false
    /// when the next thing typed continues the same name, as after `table.`.
    space: bool = true,
};

/// Styles parts of the line as it is drawn. `highlight` gets the whole line and
/// returns its spans; the slice it returns must stay valid until the next call.
/// Spans may overlap or come in any order, and bytes they miss are plain.
pub const Highlighter = struct {
    /// Passed to `highlight` as its first argument.
    context: ?*anyopaque = null,
    highlight: *const fn (context: ?*anyopaque, line: []const u8) []const highlight.Span,
};

/// Suggests text to add at the end of the line. It is called only with the cursor at the
/// end, and `hint` returns the suggestion, or null for none. The suggestion is drawn after
/// the cursor and is not part of the line; Right, Ctrl-F or End at the end of the line
/// accepts all of it, and Meta-F accepts its first word. The slice it returns must stay
/// valid until the line is accepted or the next call.
pub const Hinter = struct {
    /// Passed to `hint` as its first argument.
    context: ?*anyopaque = null,
    hint: *const fn (context: ?*anyopaque, line: []const u8, cursor: usize) ?[]const u8,
};

/// Reports a problem with the line. `diagnose` gets the whole line and returns the
/// message, or null when there is none. The message is drawn on the rows below the line
/// and is removed when the line is accepted or cancelled. The slice it returns must stay
/// valid until the next call.
pub const Diagnoser = struct {
    /// Passed to `diagnose` as its first argument.
    context: ?*anyopaque = null,
    diagnose: *const fn (context: ?*anyopaque, line: []const u8) ?[]const u8,
};

/// A `Hinter` whose context is a `*const History`. It suggests the rest of the newest
/// history entry that starts with the line, and nothing for an empty line.
pub fn historyHinter(context: ?*anyopaque, line: []const u8, cursor: usize) ?[]const u8 {
    if (line.len == 0 or cursor != line.len) return null;
    const history: *const History = @ptrCast(@alignCast(context.?));
    var index = history.len();
    while (index > 0) {
        index -= 1;
        const entry = history.get(index) orelse continue;
        if (entry.line.len > line.len and std.mem.startsWith(u8, entry.line, line)) {
            return entry.line[line.len..];
        }
    }
    return null;
}

/// The candidates a `Completer` offers for the word being completed. Each candidate
/// must stay valid until the completer returns, since replete only reads it during
/// that Tab press.
pub const Candidates = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(Candidate) = .empty,

    /// Offers `text`. Candidates are shown in the order they are added.
    pub fn add(self: *Candidates, text: []const u8) std.mem.Allocator.Error!void {
        try self.addCandidate(.{ .text = text });
    }

    /// Offers a candidate with its display text, kind and spacing.
    pub fn addCandidate(self: *Candidates, candidate: Candidate) std.mem.Allocator.Error!void {
        try self.list.append(self.gpa, candidate);
    }

    pub fn deinit(self: *Candidates) void {
        self.list.deinit(self.gpa);
    }
};

/// Supplies tab completions. `complete` is called with the whole line and the cursor
/// offset. It adds the candidates for the word that ends at the cursor, and returns
/// the offset where that word starts. The word is what gets replaced.
pub const Completer = struct {
    /// Passed to `complete` as its first argument.
    context: ?*anyopaque = null,
    complete: *const fn (
        context: ?*anyopaque,
        line: []const u8,
        cursor: usize,
        candidates: *Candidates,
    ) std.mem.Allocator.Error!usize,
};

/// The line and cursor as they were before an undoable change.
const UndoEntry = struct {
    text: std.ArrayList(u8),
    pos: usize,

    fn deinit(entry: UndoEntry, gpa: std.mem.Allocator) void {
        var text = entry.text;
        text.deinit(gpa);
    }
};

pub const Repl = struct {
    gpa: std.mem.Allocator,
    cfg: *const ReplConfig,
    buf: std.ArrayList(u8),
    pos: usize,
    yankPos: usize, // for cycling the kill ring (ctrl-y, meta-y)
    cols: usize,
    rows: usize,
    rendered_rows: usize,
    rendered_cursor_row: usize,
    quoted_next: bool,
    bracketed_paste_enabled: bool,
    /// Whether mode 2031 (colour scheme reports) was turned on for the line being read.
    color_scheme_enabled: bool,
    /// Prompt for the next `readline`; see `setPrompt`.
    prompt: []const u8,
    /// Prompt drawn for the current line; `prompt`, or the fallback when Kitty graphics are unavailable.
    active_prompt: []const u8,
    /// Whether the terminal answered the Kitty graphics query. Null until queried.
    kitty_graphics: ?bool,
    kills: kill.Ring,
    history_index: usize,
    saved_line: std.ArrayList(u8),
    saved_line_valid: bool,
    /// The original text of each history entry edited during the current
    /// line, restored when the line ends, as readline's revert-all-at-newline.
    history_originals: std.ArrayList(HistoryOriginal) = .empty,
    last_search: std.ArrayList(u8),
    /// States to restore on undo, oldest first. Cleared for each new line.
    undo: std.ArrayList(UndoEntry),
    lastCommand: LastCommand = .other,
    /// Whether the previous key was Tab, so a second Tab lists the candidates.
    tab_pending: bool = false,
    /// Set while the line is drawn for the last time, when it is accepted or cancelled.
    /// The hint is then left off, so that it does not stay on screen.
    final_draw: bool = false,
    /// Whether the last drawing of the line showed a hint or a diagnostic.
    decorated: bool = false,
    /// Whether the last drawing of the line showed a hint. Tab takes only a hint the user has seen.
    hint_shown: bool = false,
    /// Whether the last drawing skipped the highlighter, because input was still buffered.
    unhighlighted: bool = false,
    /// The text the next line starts with, set by `setNextLine`. Empty for an empty line.
    next_line: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, cfg: *const ReplConfig) !Repl {
        return .{
            .gpa = gpa,
            .cfg = cfg,
            .buf = try std.ArrayList(u8).initCapacity(gpa, 1024),
            .pos = 0,
            .yankPos = 0,
            .cols = 0,
            .rows = 0,
            .rendered_rows = 0,
            .rendered_cursor_row = 0,
            .quoted_next = false,
            .bracketed_paste_enabled = false,
            .color_scheme_enabled = false,
            .prompt = cfg.prompt,
            .active_prompt = cfg.prompt,
            .kitty_graphics = null,
            .kills = try kill.Ring.init(gpa),
            .history_index = 0,
            .saved_line = .empty,
            .saved_line_valid = false,
            .last_search = .empty,
            .undo = .empty,
            .tab_pending = false,
        };
    }

    pub fn deinit(self: *Repl) void {
        self.buf.deinit(self.gpa);
        self.kills.deinit();
        self.saved_line.deinit(self.gpa);
        self.revertEditedHistory();
        self.history_originals.deinit(self.gpa);
        self.last_search.deinit(self.gpa);
        self.clearUndo();
        self.undo.deinit(self.gpa);
        self.next_line.deinit(self.gpa);
    }

    /// Sets the prompt used by later `readline` calls. The slice is not copied:
    /// it must stay valid until the prompt is changed or the last call finishes.
    pub fn setPrompt(self: *Repl, prompt: []const u8) void {
        self.prompt = prompt;
    }

    /// Makes the next `readline` start with `text` already in the line, with the cursor at its
    /// end, so the user can change it before accepting it. It applies to that one line only.
    /// The text is copied, and it may hold newlines, which stay in the line.
    pub fn setNextLine(self: *Repl, text: []const u8) std.mem.Allocator.Error!void {
        self.next_line.clearRetainingCapacity();
        try self.next_line.appendSlice(self.gpa, text);
    }

    /// Sets the prompt with `setPrompt`, then reads one line.
    pub fn readlinePrompt(self: *Repl, prompt: []const u8) ![]u8 {
        self.setPrompt(prompt);
        return self.readline();
    }

    /// Reads one line and returns it without the newline. The slice points into
    /// the Repl's own buffer, so it is valid only until the next call that reads
    /// or edits a line, or until `deinit`. Copy it to keep it longer, or use
    /// `readlineOwned`.
    pub fn readline(self: *Repl) ![]u8 {
        // Edits to recalled entries last only while this line is edited.
        defer self.revertEditedHistory();
        errdefer {
            // Only a hint or diagnostic left on screen needs removing. A line that was
            // already redrawn for its last time is past that point.
            if (self.decorated) self.redrawFinal() catch {};
            self.disableBracketedPaste() catch {};
            self.disableColorScheme() catch {};
            self.cfg.out.flush() catch {};
        }
        try self.editStart();

        while (true) {
            const state: ReadEditState = try self.readEditKey();
            switch (state) {
                ReadEditState.EOF => {
                    try self.redrawFinal();
                    try self.finishAtBottom();
                    return Io.Reader.Error.EndOfStream;
                },

                ReadEditState.Cancel => {
                    try self.redrawFinal();
                    try self.finishAtBottom();
                    return ReplError.Cancelled;
                    // try self.editStart();
                    // try self.refreshLine();
                },
                ReadEditState.Done => {
                    try self.redrawFinal();
                    try self.finishAtBottom();
                    return self.buf.items;
                },
                ReadEditState.More => {
                    continue;
                },
            }
        }
        // std.debug.print("key: {}\n", .{c});
    }

    /// Like `readline`, but returns a sentinel-terminated copy that the caller
    /// owns and frees with `allocator`. The copy stays valid across later lines.
    pub fn readlineOwned(self: *Repl, allocator: std.mem.Allocator) ![:0]u8 {
        return allocator.dupeSentinel(u8, try self.readline(), 0);
    }

    /// Reads one line with the terminal `fd` in raw mode. The previous settings
    /// are restored before this returns, whether the line was accepted,
    /// cancelled, hit end of input, or failed. Callers that need raw mode across
    /// several lines should use `TermState` and `readline` directly.
    /// The returned slice follows the rules of `readline`.
    pub fn readlineTerminal(self: *Repl, fd: i32) ![]u8 {
        const term = try TermState.enable(fd);
        defer term.disable();
        return self.readline();
    }

    fn editStart(self: *Repl) !void {
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.gpa, self.next_line.items);
        self.next_line.clearRetainingCapacity();
        self.pos = self.buf.items.len;
        const size = terminal.size();
        self.cols = self.cfg.columns orelse size.columns;
        self.rows = self.cfg.rows orelse size.rows;
        self.rendered_rows = 0;
        self.rendered_cursor_row = 0;
        self.quoted_next = false;
        self.saved_line.clearRetainingCapacity();
        self.saved_line_valid = false;
        self.history_index = if (self.cfg.history) |history| history.len() else 0;
        self.clearUndo();

        try self.selectPrompt();

        if (self.cfg.bracketed_paste) {
            try self.cfg.out.writeAll("\x1b[?2004h");
            self.bracketed_paste_enabled = true;
        }
        if (self.cfg.color_scheme != null) {
            try self.cfg.out.writeAll("\x1b[?2031h");
            self.color_scheme_enabled = true;
        }
        // Each line may use a different prompt, so its Kitty setup is sent
        // here, once per line, rather than while the line is repainted.
        try self.writePromptSetup();
        try self.refreshLine();
    }

    /// Chooses `active_prompt` for this line. The Kitty graphics query runs at
    /// most once per Repl, and only when a fallback exists for a Kitty prompt.
    fn selectPrompt(self: *Repl) !void {
        self.active_prompt = self.prompt;
        const fallback = self.cfg.fallback_prompt orelse return;
        if (std.mem.indexOf(u8, self.prompt, "\x1b_G") == null) return;
        if (self.kitty_graphics == null) {
            self.kitty_graphics = try self.detectKittyGraphics();
        }
        if (!self.kitty_graphics.?) self.active_prompt = fallback;
    }

    fn writePromptSetup(self: *Repl) !void {
        var i: usize = 0;
        while (i < self.active_prompt.len) {
            const len = display.kittyGraphicsLen(self.active_prompt[i..]);
            if (len > 0) {
                try self.cfg.out.writeAll(self.active_prompt[i .. i + len]);
                i += len;
            } else {
                i += 1;
            }
        }
    }

    const kitty_query_id = 2_147_483_646;

    fn detectKittyGraphics(self: *Repl) !bool {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return false;

        try self.cfg.out.print(
            "\x1b_Gi={d},s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c",
            .{kitty_query_id},
        );
        try self.cfg.out.flush();

        var response: std.ArrayList(u8) = .empty;
        defer response.deinit(self.gpa);
        while (response.items.len < 4096) {
            if (self.cfg.in.bufferedLen() == 0 and !terminal.stdinReady(200)) return false;
            const byte = self.cfg.in.takeByte() catch return false;
            try response.append(self.gpa, byte);
            if (hasDeviceAttributesResponse(response.items)) break;
        }
        return hasKittyOkResponse(response.items);
    }

    fn hasKittyOkResponse(response: []const u8) bool {
        var expected: [64]u8 = undefined;
        const ok = std.fmt.bufPrint(&expected, "\x1b_Gi={d};OK\x1b\\", .{kitty_query_id}) catch unreachable;
        return std.mem.indexOf(u8, response, ok) != null;
    }

    fn hasDeviceAttributesResponse(response: []const u8) bool {
        var i: usize = 0;
        while (i + 2 < response.len) : (i += 1) {
            if (response[i] != 0x1b or response[i + 1] != '[') continue;
            var end = i + 2;
            while (end < response.len and response[end] >= 0x20 and response[end] <= 0x3f) : (end += 1) {}
            if (end < response.len and response[end] == 'c') return true;
        }
        return false;
    }

    /// Waits for the next key. When input pauses, or a signal interrupts the wait, the idle
    /// callback runs and the line is drawn again if it asks. Without an idle callback this does nothing.
    fn awaitInput(self: *Repl) !void {
        const idle = self.cfg.idle orelse return;
        if (self.cfg.in.bufferedLen() > 0) return;
        var timeout = idle.delay_ms;
        while (true) {
            switch (idle.wait(timeout)) {
                .ready => return,
                .timeout => {
                    // Once the pause has been handled, wait without a limit until the next key or signal.
                    timeout = -1;
                    try self.runIdle(idle);
                },
                .interrupted => try self.runIdle(idle),
            }
        }
    }

    fn runIdle(self: *Repl, idle: Idle) !void {
        if (idle.tick(idle.context, self.buf.items, self.pos)) try self.refreshLine();
    }

    fn readEditKey(self: *Repl) !ReadEditState {
        try self.awaitInput();
        const c = try self.cfg.in.takeByte();
        var command: LastCommand = .other;
        defer self.lastCommand = command;
        const after_tab = self.tab_pending;
        self.tab_pending = false;

        if (self.quoted_next) {
            self.quoted_next = false;
            try self.recordUndo(false);
            try self.editInputByte(c, true);
            return ReadEditState.More;
        }
        // std.debug.print("readEditKey c: {c}\n", .{c});

        switch (c) {
            // Ctrl-J is a line feed, and readline binds it to accept-line like Enter.
            @intFromEnum(KeyCode.ENTER), @intFromEnum(KeyCode.CTRL_J) => {
                return ReadEditState.Done;
            },
            @intFromEnum(KeyCode.CTRL_C) => {
                return ReadEditState.Cancel;
            },
            @intFromEnum(KeyCode.CTRL_D) => {
                // TODO only if the line is empty should we exit
                // otherwise remove the char to the right of the cursor
                if (self.buf.items.len > 0) {
                    try self.recordUndo(false);
                    try self.editDelete();
                    return ReadEditState.More;
                }
                return ReadEditState.EOF;
            },
            @intFromEnum(KeyCode.BACKSPACE), @intFromEnum(KeyCode.CTRL_H) => {
                if (self.pos > 0) try self.recordUndo(false);
                try self.editBackspace();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_A) => {
                try self.editStartOfLine();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_B) => {
                try self.editMoveLeft();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_E) => {
                try self.editEndKey();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_F) => {
                try self.editMoveRight();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_P) => {
                try self.editPreviousHistory();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_N) => {
                try self.editNextHistory();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_R) => {
                return try self.undoableIncrementalSearch(.backward);
            },
            @intFromEnum(KeyCode.CTRL_S) => {
                return try self.undoableIncrementalSearch(.forward);
            },
            @intFromEnum(KeyCode.CTRL_X) => {
                // Ctrl-X prefixes two-key commands. Ctrl-X Ctrl-U undoes; any
                // other second key is ignored, as an unbound key would be.
                const second = try self.cfg.in.takeByte();
                if (second == @intFromEnum(KeyCode.CTRL_U)) {
                    try self.editUndo();
                }
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_UNDERSCORE) => {
                try self.editUndo();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_Q), @intFromEnum(KeyCode.CTRL_V) => {
                self.quoted_next = true;
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_K) => {
                command = .kill;
                try self.editKillLine();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_U) => {
                command = .kill;
                try self.editBackwardsKillLine();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_L) => {
                try self.editClearScreen();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_T) => {
                try self.editTransposeChars();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.TAB) => {
                try self.editComplete(after_tab);
                self.tab_pending = true;
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_W) => {
                command = .kill;
                try self.editUnixWordRubout();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.CTRL_Y) => {
                command = .yank;
                try self.editYank();
                return ReadEditState.More;
            },
            @intFromEnum(KeyCode.ESC) => {
                command = try self.editEscapeSequence();
                return ReadEditState.More;
            },
            else => {
                // Only printable input is a self-insert; other bytes change nothing.
                if (c >= 0x80 or std.ascii.isPrint(c)) {
                    command = .insert;
                    try self.recordUndo(true);
                }
                try self.editInputByte(c, false);
                return ReadEditState.More;
            },
        }

        return ReadEditState.Done;
    }

    /// Records the current line so that undo can restore it. With `group`, a
    /// self-insert that follows another self-insert joins that undo unit.
    fn recordUndo(self: *Repl, group: bool) !void {
        if (group and self.lastCommand == .insert) return;
        try self.pushUndo(try self.captureState());
    }

    fn captureState(self: *const Repl) !UndoEntry {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(self.gpa);
        try text.appendSlice(self.gpa, self.buf.items);
        return .{ .text = text, .pos = self.pos };
    }

    /// Takes ownership of `entry`, even when the push fails.
    fn pushUndo(self: *Repl, entry: UndoEntry) !void {
        errdefer entry.deinit(self.gpa);
        try self.undo.append(self.gpa, entry);
    }

    /// Forgets the undo history. Used at the start of each line and when the
    /// line is replaced from history, as readline keeps undo per history entry.
    fn clearUndo(self: *Repl) void {
        for (self.undo.items) |entry| entry.deinit(self.gpa);
        self.undo.clearRetainingCapacity();
    }

    /// Restores the state before the most recent undo unit.
    fn editUndo(self: *Repl) !void {
        const entry = self.undo.pop() orelse return;
        defer entry.deinit(self.gpa);
        try self.replaceBuffer(entry.text.items, entry.pos);
        try self.refreshLine();
    }

    /// Runs an incremental search as one undo unit, kept only if it changed the line.
    fn undoableIncrementalSearch(self: *Repl, direction: history_mod.Direction) !ReadEditState {
        const before = try self.captureState();
        const state = self.editIncrementalSearch(direction) catch |err| {
            before.deinit(self.gpa);
            return err;
        };
        try self.keepUndoIfChanged(before);
        return state;
    }

    /// Runs a prompted non-incremental search as one undo unit, kept only if it changed the line.
    fn undoableNonIncrementalSearch(self: *Repl, direction: history_mod.Direction) !void {
        const before = try self.captureState();
        self.editNonIncrementalSearch(direction) catch |err| {
            before.deinit(self.gpa);
            return err;
        };
        try self.keepUndoIfChanged(before);
    }

    fn keepUndoIfChanged(self: *Repl, before: UndoEntry) !void {
        if (before.pos == self.pos and std.mem.eql(u8, before.text.items, self.buf.items)) {
            before.deinit(self.gpa);
            return;
        }
        try self.pushUndo(before);
    }

    fn editInputByte(self: *Repl, first: u8, quoted: bool) !void {
        var utf8: [4]u8 = undefined;
        const utf8len = std.unicode.utf8ByteSequenceLength(first) catch 1;
        utf8[0] = first;
        if (utf8len > 1) {
            for (1..utf8len) |i| utf8[i] = try self.cfg.in.takeByte();
        } else if (!quoted and !std.ascii.isPrint(first)) {
            return;
        }
        try self.editInsert(utf8, utf8len);
    }

    fn editInsert(self: *Repl, utf8: [4]u8, utf8len: usize) !void {
        try self.editInsertSlice(utf8[0..utf8len]);
    }

    fn editInsertSlice(self: *Repl, bytes: []const u8) !void {
        if (self.buf.items.len + bytes.len > MaxLine) {
            return error.LineTooLong;
        }

        const oldLen = self.buf.items.len;
        try self.buf.resize(self.gpa, oldLen + bytes.len);
        @memmove(
            self.buf.items[self.pos + bytes.len ..],
            self.buf.items[self.pos..oldLen],
        );
        @memcpy(self.buf.items[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
        try self.refreshLine();
    }

    fn editBackspace(self: *Repl) !void {
        if (self.pos == 0 or self.buf.items.len == 0) {
            return;
        }

        const newPos = unicode.codepointStartBefore(self.buf.items, self.pos);
        const removedLen = self.pos - newPos;

        const tailLen = self.buf.items.len - self.pos;
        @memmove(
            self.buf.items[newPos..][0..tailLen],
            self.buf.items[self.pos..],
        );
        self.buf.items.len -= removedLen;
        self.pos = newPos;

        try self.refreshLine();
    }

    fn editStartOfLine(self: *Repl) !void {
        if (self.pos != 0) {
            self.pos = 0;
            try self.refreshLine();
        }
    }

    fn editEndOfLine(self: *Repl) !void {
        if (self.pos != self.buf.items.len) {
            self.pos = self.buf.items.len;
            try self.refreshLine();
        }
    }

    fn editMoveLeft(self: *Repl) !void {
        if (self.pos > 0) {
            self.pos = unicode.codepointStartBefore(self.buf.items, self.pos);
            try self.refreshLine();
        }
    }

    fn editMoveRight(self: *Repl) !void {
        if (self.pos < self.buf.items.len) {
            self.pos += unicode.codepointLenAt(self.buf.items, self.pos);
            try self.refreshLine();
        } else {
            _ = try self.acceptHint(.whole);
        }
    }

    /// The End key. At the end of the line it accepts the hint, and otherwise it moves to the end.
    fn editEndKey(self: *Repl) !void {
        if (try self.acceptHint(.whole)) return;
        try self.editEndOfLine();
    }

    /// The hint for the line, when the cursor is at its end and the hinter has one.
    fn currentHint(self: *const Repl) ?[]const u8 {
        const hinter = self.cfg.hinter orelse return null;
        if (self.pos != self.buf.items.len) return null;
        const hint = hinter.hint(hinter.context, self.buf.items, self.pos) orelse return null;
        return if (hint.len == 0) null else hint;
    }

    /// Inserts the hint, or its first word, at the end of the line. Returns false when no
    /// hint is shown.
    fn acceptHint(self: *Repl, part: HintPart) !bool {
        const hint = self.currentHint() orelse return false;
        const take = switch (part) {
            .whole => hint.len,
            .word => hintWordEnd(hint),
        };
        try self.recordUndo(false);
        try self.editInsertSlice(hint[0..take]);
        return true;
    }

    /// Like `acceptHint`, but only for a hint the user has seen. Hints are drawn once the input is
    /// idle, so keys typed in one burst never show theirs.
    fn acceptShownHint(self: *Repl, part: HintPart) !bool {
        if (!self.hint_shown) return false;
        return self.acceptHint(part);
    }

    /// The message from the diagnoser for the line, or null for none.
    fn currentDiagnostic(self: *const Repl) ?[]const u8 {
        const diagnoser = self.cfg.diagnoser orelse return null;
        const message = diagnoser.diagnose(diagnoser.context, self.buf.items) orelse return null;
        return if (message.len == 0) null else message;
    }

    /// Redraws the line before the caller takes over the terminal. This removes a hint or
    /// diagnostic that is on screen, and adds the highlighting that a paste skipped.
    fn redrawFinal(self: *Repl) !void {
        if (!self.decorated and !self.unhighlighted) return;
        self.final_draw = true;
        defer self.final_draw = false;
        try self.refreshLine();
    }

    fn replaceBuffer(self: *Repl, line: []const u8, point: ?usize) !void {
        if (line.len > MaxLine) return error.LineTooLong;
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.gpa, line);
        self.pos = @min(point orelse line.len, line.len);
    }

    /// Keeps the edits to the recalled entry while the user moves through
    /// history. `revertEditedHistory` restores the original when the line ends.
    fn saveEditedHistoryEntry(self: *Repl) !void {
        const history = self.cfg.history orelse return;
        if (self.history_index >= history.len()) return;
        const index = self.history_index;
        if (std.mem.eql(u8, history.get(index).?.line, self.buf.items)) return;

        const recorded = for (self.history_originals.items) |original| {
            if (original.index == index) break true;
        } else false;
        if (!recorded) try self.history_originals.ensureUnusedCapacity(self.gpa, 1);

        const old = history.swapLine(index, try history.gpa.dupe(u8, self.buf.items));
        if (recorded) {
            history.gpa.free(old);
        } else {
            self.history_originals.appendAssumeCapacity(.{ .index = index, .line = old });
        }
    }

    /// Restores every history entry edited during the current line.
    fn revertEditedHistory(self: *Repl) void {
        const history = self.cfg.history orelse return;
        for (self.history_originals.items) |original| {
            history.gpa.free(history.swapLine(original.index, original.line));
        }
        self.history_originals.clearRetainingCapacity();
    }

    fn saveUnfinishedLine(self: *Repl) !void {
        if (self.saved_line_valid) return;
        self.saved_line.clearRetainingCapacity();
        try self.saved_line.appendSlice(self.gpa, self.buf.items);
        self.saved_line_valid = true;
    }

    fn editPreviousHistory(self: *Repl) !void {
        const history = self.cfg.history orelse return;
        if (history.len() == 0 or self.history_index == 0) return;
        self.clearUndo();

        if (self.history_index == history.len()) {
            try self.saveUnfinishedLine();
        } else {
            try self.saveEditedHistoryEntry();
        }
        self.history_index -= 1;
        try self.replaceBuffer(history.get(self.history_index).?.line, null);
        try self.refreshLine();
    }

    fn editNextHistory(self: *Repl) !void {
        const history = self.cfg.history orelse return;
        if (self.history_index >= history.len()) return;

        self.clearUndo();
        try self.saveEditedHistoryEntry();
        self.history_index += 1;
        if (self.history_index == history.len()) {
            try self.replaceBuffer(if (self.saved_line_valid) self.saved_line.items else "", null);
        } else {
            try self.replaceBuffer(history.get(self.history_index).?.line, null);
        }
        try self.refreshLine();
    }

    /// Moves to the first history entry (`to_start`) or back to the unfinished
    /// line at the end of history, as readline's beginning- and end-of-history.
    fn editHistoryEdge(self: *Repl, to_start: bool) !void {
        const history = self.cfg.history orelse return;
        const target: usize = if (to_start) 0 else history.len();
        if (self.history_index == target) return;

        self.clearUndo();
        if (self.history_index == history.len()) {
            try self.saveUnfinishedLine();
        } else {
            try self.saveEditedHistoryEntry();
        }
        self.history_index = target;
        if (target == history.len()) {
            try self.replaceBuffer(if (self.saved_line_valid) self.saved_line.items else "", null);
        } else {
            try self.replaceBuffer(history.get(target).?.line, null);
        }
        try self.refreshLine();
    }

    fn isWordCodepointAt(self: *const Repl, pos: usize) bool {
        const len = unicode.codepointLenAt(self.buf.items, pos);
        const codepoint = std.unicode.utf8Decode(self.buf.items[pos .. pos + len]) catch return false;

        // Readline's default word predicate is iswalnum(3). Zig does not ship
        // Unicode character-category tables, so retain its exact ASCII behavior
        // and regard valid non-ASCII codepoints as word characters.
        return if (codepoint <= 0x7f)
            std.ascii.isAlphanumeric(@intCast(codepoint))
        else
            true;
    }

    /// Position of the start of the word before the cursor.
    fn backwardWordStart(self: *const Repl) usize {
        if (self.pos == 0) return 0;

        var next = self.pos;
        var previous = unicode.codepointStartBefore(self.buf.items, next);
        while (!self.isWordCodepointAt(previous)) {
            next = previous;
            if (next == 0) break;
            previous = unicode.codepointStartBefore(self.buf.items, next);
        }
        while (next > 0) {
            previous = unicode.codepointStartBefore(self.buf.items, next);
            if (!self.isWordCodepointAt(previous)) break;
            next = previous;
        }
        return next;
    }

    /// Position just past the end of the word after the cursor.
    fn forwardWordEnd(self: *const Repl) usize {
        var next = self.pos;
        while (next < self.buf.items.len and !self.isWordCodepointAt(next)) {
            next += unicode.codepointLenAt(self.buf.items, next);
        }
        while (next < self.buf.items.len and self.isWordCodepointAt(next)) {
            next += unicode.codepointLenAt(self.buf.items, next);
        }
        return next;
    }

    fn editBackwardWord(self: *Repl) !void {
        const next = self.backwardWordStart();
        if (next != self.pos) {
            self.pos = next;
            try self.refreshLine();
        }
    }

    fn editForwardWord(self: *Repl) !void {
        const next = self.forwardWordEnd();
        if (next != self.pos) {
            self.pos = next;
            try self.refreshLine();
        }
    }

    fn editBackwardKillWord(self: *Repl) !void {
        try self.killTo(self.backwardWordStart());
    }

    fn editKillWord(self: *Repl) !void {
        try self.killTo(self.forwardWordEnd());
    }

    /// Readline's transpose-chars: swaps the codepoint before the cursor with
    /// the one at it and moves past both. At the end of the line, it swaps the
    /// last two codepoints and leaves the cursor where it was.
    fn editTransposeChars(self: *Repl) !void {
        if (self.pos == 0) return;

        const buf = self.buf.items;
        var first: usize = undefined;
        var middle: usize = undefined;
        var end: usize = undefined;
        var next_pos: usize = undefined;
        if (self.pos == buf.len) {
            middle = unicode.codepointStartBefore(buf, self.pos);
            if (middle == 0) return;
            first = unicode.codepointStartBefore(buf, middle);
            end = self.pos;
            next_pos = self.pos;
        } else {
            first = unicode.codepointStartBefore(buf, self.pos);
            middle = self.pos;
            end = middle + unicode.codepointLenAt(buf, middle);
            next_pos = end;
        }

        try self.recordUndo(false);
        // Rotating left by the first segment's length swaps the two segments in place.
        std.mem.rotate(u8, buf[first..end], middle - first);
        self.pos = next_pos;
        try self.refreshLine();
    }

    /// Tab completion as in GNU Readline. The word before the cursor is replaced by the
    /// longest common prefix of the candidates, if that is longer than the word. A single
    /// candidate is inserted with a space after it. When neither applies, a Tab that
    /// follows another Tab lists the candidates below the line.
    fn editComplete(self: *Repl, list_on_miss: bool) !void {
        const completer = self.cfg.completer orelse return;
        var candidates: Candidates = .{ .gpa = self.gpa };
        defer candidates.deinit();

        const start = try completer.complete(completer.context, self.buf.items, self.pos, &candidates);
        if (start > self.pos or candidates.list.items.len == 0) return;

        const found = candidates.list.items;
        var common_len = found[0].text.len;
        for (found[1..]) |candidate| {
            common_len = caseInsensitivePrefixLen(found[0].text[0..common_len], candidate.text);
        }
        const typed_len = self.pos - start;
        const extend = common_len > typed_len;
        const space = found.len == 1 and found[0].space and
            !(self.pos < self.buf.items.len and isBlankByte(self.buf.items[self.pos]));
        if (!extend and !space) {
            if (list_on_miss and found.len > 1) try self.listCandidates(found);
            return;
        }

        // The typed part keeps the case the user typed; the rest takes the first candidate's case.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.gpa);
        try text.appendSlice(self.gpa, self.buf.items[start..self.pos]);
        if (extend) try text.appendSlice(self.gpa, found[0].text[typed_len..common_len]);
        if (space) try text.append(self.gpa, ' ');
        try self.recordUndo(false);
        try self.replaceBeforeCursor(start, text.items);
    }

    /// Replaces the text from `start` to the cursor with `text`. The cursor ends after it.
    fn replaceBeforeCursor(self: *Repl, start: usize, text: []const u8) !void {
        const tail_len = self.buf.items.len - self.pos;
        const new_len = start + text.len + tail_len;
        if (new_len > MaxLine) return error.LineTooLong;

        const old_len = self.buf.items.len;
        if (new_len > old_len) try self.buf.resize(self.gpa, new_len);
        @memmove(self.buf.items[start + text.len ..][0..tail_len], self.buf.items[self.pos..][0..tail_len]);
        @memcpy(self.buf.items[start..][0..text.len], text);
        if (new_len < old_len) self.buf.items.len = new_len;
        self.pos = start + text.len;
        try self.refreshLine();
    }

    /// Prints the candidates in columns below the line, then draws the line again under
    /// them. Like readline, it asks first when there are more than `query_items`.
    fn listCandidates(self: *Repl, found: []const Candidate) !void {
        // Leave the line from its last row, which may be below the cursor's.
        if (self.rendered_rows > 0 and self.rendered_rows - 1 > self.rendered_cursor_row) {
            try self.cfg.out.print("\x1b[{d}B", .{self.rendered_rows - 1 - self.rendered_cursor_row});
        }
        try self.cfg.out.writeAll("\r\n");
        if (found.len > query_items) {
            try self.cfg.out.print("Display all {d} possibilities? (y or n)", .{found.len});
            try self.cfg.out.flush();
            const answer = try self.cfg.in.takeByte();
            if (answer != 'y' and answer != 'Y' and answer != ' ') {
                try self.cfg.out.writeAll("\r\n");
                self.rendered_rows = 0;
                self.rendered_cursor_row = 0;
                return self.refreshLine();
            }
            try self.cfg.out.writeAll("\r\n");
        }

        var width: usize = 0;
        for (found) |candidate| width = @max(width, unicode.displayWidth(shownText(candidate)));
        const column = width + 2;
        const per_row = @max(self.cols / column, 1);
        for (found, 0..) |candidate, i| {
            const text = shownText(candidate);
            const sgr = self.cfg.theme.sgr(kindStyle(candidate.kind));
            try self.cfg.out.writeAll(sgr);
            try self.cfg.out.writeAll(text);
            if (sgr.len > 0) try self.cfg.out.writeAll("\x1b[0m");
            if ((i + 1) % per_row == 0 or i + 1 == found.len) {
                try self.cfg.out.writeAll("\r\n");
            } else {
                for (0..column - unicode.displayWidth(text)) |_| try self.cfg.out.writeByte(' ');
            }
        }
        // The line is drawn below the list, so the redraw must not move up.
        self.rendered_rows = 0;
        self.rendered_cursor_row = 0;
        try self.refreshLine();
    }

    fn editClearScreen(self: *Repl) !void {
        try self.cfg.out.writeAll("\x1b[H\x1b[2J");
        // Nothing above the cursor is rendered any more, so the redraw must not move up.
        self.rendered_rows = 0;
        self.rendered_cursor_row = 0;
        try self.refreshLine();
    }

    fn editDelete(self: *Repl) !void {
        if (self.pos < self.buf.items.len) {
            const removedLen = unicode.codepointLenAt(self.buf.items, self.pos);
            const tailStart = self.pos + removedLen;
            const tailLen = self.buf.items.len - tailStart;
            @memmove(
                self.buf.items[self.pos..][0..tailLen],
                self.buf.items[tailStart..],
            );
            self.buf.items.len -= removedLen;
            try self.refreshLine();
        }
    }

    fn editKillLine(self: *Repl) !void {
        if (self.pos == self.buf.items.len) {
            return;
        }
        try self.killTo(self.buf.items.len);
    }

    fn editBackwardsKillLine(self: *Repl) !void {
        if (self.pos == 0) {
            return;
        }
        try self.killTo(0);
    }

    /// Kills the text between the cursor and `target` (either side of it) onto
    /// the kill ring. Consecutive kills join the same ring entry, appending
    /// forward kills and prepending backward ones, as in GNU Readline.
    fn killTo(self: *Repl, target: usize) !void {
        const start = @min(self.pos, target);
        const end = @max(self.pos, target);
        if (start == end) return;

        try self.recordUndo(false);
        try self.kills.push(self.buf.items, self.pos, target, self.lastCommand == .kill);
        const tail = self.buf.items[end..];
        @memmove(self.buf.items[start..][0..tail.len], tail);
        self.buf.items.len -= end - start;
        self.pos = start;
        try self.refreshLine();
    }

    /// Start of the word behind the cursor when whitespace (space or tab) is the
    /// only word boundary, as in readline's unix-word-rubout.
    fn unixWordStart(self: *const Repl) usize {
        var start = self.pos;
        while (start > 0) {
            const previous = unicode.codepointStartBefore(self.buf.items, start);
            if (!isBlankByte(self.buf.items[previous])) break;
            start = previous;
        }
        while (start > 0) {
            const previous = unicode.codepointStartBefore(self.buf.items, start);
            if (isBlankByte(self.buf.items[previous])) break;
            start = previous;
        }
        return start;
    }

    fn isBlankByte(byte: u8) bool {
        return byte == ' ' or byte == '\t';
    }

    fn editUnixWordRubout(self: *Repl) !void {
        if (self.pos == 0) return;
        try self.killTo(self.unixWordStart());
    }

    fn editYank(self: *Repl) !void {
        const k = self.kills.get() orelse return;
        try self.recordUndo(false);
        try self.yankText(k);
    }

    fn yankText(self: *Repl, text: []const u8) !void {
        self.yankPos = self.pos;
        try self.editInsertSlice(text);
    }

    fn editYankPop(self: *Repl) !LastCommand {
        if (self.lastCommand != .yank) return .other;

        const previous = self.kills.get() orelse return .other;
        const changed = self.kills.yankPop();
        if (changed) {
            try self.recordUndo(false);
            const tail_start = self.yankPos + previous.len;
            const tail_len = self.buf.items.len - tail_start;
            @memmove(
                self.buf.items[self.yankPos..][0..tail_len],
                self.buf.items[tail_start..],
            );
            self.buf.items.len -= previous.len;
            self.pos = self.yankPos;
            try self.yankText(self.kills.get().?);
        }
        return if (changed) .yank else .other;
    }

    const HistoryOriginal = struct {
        index: usize,
        /// Owned by the history's allocator.
        line: []u8,
    };

    const SearchOriginal = struct {
        line: []u8,
        point: usize,
        history_index: usize,

        fn deinit(original: SearchOriginal, gpa: std.mem.Allocator) void {
            gpa.free(original.line);
        }
    };

    fn searchOriginal(self: *Repl) !SearchOriginal {
        return .{
            .line = try self.gpa.dupe(u8, self.buf.items),
            .point = self.pos,
            .history_index = self.history_index,
        };
    }

    fn searchStart(history_len: usize, position: usize, direction: history_mod.Direction) ?usize {
        if (history_len == 0) return null;
        return switch (direction) {
            .backward => if (position >= history_len) history_len - 1 else position,
            .forward => if (position + 1 < history_len) position + 1 else null,
        };
    }

    fn searchNext(history_len: usize, index: usize, direction: history_mod.Direction) ?usize {
        return switch (direction) {
            .backward => if (index == 0) null else index - 1,
            .forward => if (index + 1 < history_len) index + 1 else null,
        };
    }

    fn showIncrementalSearch(
        self: *Repl,
        query: []const u8,
        direction: history_mod.Direction,
        match: ?history_mod.Match,
        failed: bool,
    ) !void {
        const history = self.cfg.history.?;
        const label = switch (direction) {
            .backward => "reverse-i-search",
            .forward => "forward-i-search",
        };
        const prompt = if (failed)
            try std.fmt.allocPrint(self.gpa, "(failed {s})`{s}': ", .{ label, query })
        else
            try std.fmt.allocPrint(self.gpa, "({s})`{s}': ", .{ label, query });
        defer self.gpa.free(prompt);

        const normal_prompt = self.active_prompt;
        self.active_prompt = prompt;
        defer self.active_prompt = normal_prompt;
        if (match) |found| {
            try self.replaceBuffer(history.get(found.index).?.line, found.offset + query.len);
        }
        try self.refreshLine();
    }

    fn acceptSearchMatch(self: *Repl, original: SearchOriginal, match: history_mod.Match) !void {
        const history = self.cfg.history.?;
        if (original.history_index == history.len()) {
            try self.replaceBuffer(original.line, original.point);
            try self.saveUnfinishedLine();
        }
        self.history_index = match.index;
        try self.replaceBuffer(history.get(match.index).?.line, match.offset);
    }

    fn editIncrementalSearch(self: *Repl, initial_direction: history_mod.Direction) !ReadEditState {
        const history = self.cfg.history orelse return .More;
        if (history.len() == 0) return .More;

        const original = try self.searchOriginal();
        defer original.deinit(self.gpa);
        var query: std.ArrayList(u8) = .empty;
        defer query.deinit(self.gpa);
        var direction = initial_direction;
        var match: ?history_mod.Match = null;

        if (searchStart(history.len(), original.history_index, direction)) |start| {
            match = history.find(query.items, start, direction, .substring);
        }
        try self.showIncrementalSearch(query.items, direction, match, match == null);

        while (true) {
            const byte = try self.cfg.in.takeByte();
            switch (byte) {
                @intFromEnum(KeyCode.ENTER) => {
                    if (match) |found| {
                        try self.acceptSearchMatch(original, found);
                        try self.refreshLine();
                        return .Done;
                    }
                    try self.replaceBuffer(original.line, original.point);
                    self.history_index = original.history_index;
                    try self.refreshLine();
                    return .More;
                },
                @intFromEnum(KeyCode.ESC), @intFromEnum(KeyCode.CTRL_C), 7 => {
                    try self.replaceBuffer(original.line, original.point);
                    self.history_index = original.history_index;
                    try self.refreshLine();
                    return .More;
                },
                @intFromEnum(KeyCode.CTRL_R), @intFromEnum(KeyCode.CTRL_S) => {
                    direction = if (byte == @intFromEnum(KeyCode.CTRL_R)) .backward else .forward;
                    const start = if (match) |found|
                        searchNext(history.len(), found.index, direction)
                    else
                        searchStart(history.len(), original.history_index, direction);
                    match = if (start) |at| history.find(query.items, at, direction, .substring) else null;
                },
                @intFromEnum(KeyCode.BACKSPACE), @intFromEnum(KeyCode.CTRL_H) => {
                    if (query.items.len > 0) {
                        query.items.len = unicode.codepointStartBefore(query.items, query.items.len);
                    }
                    const start = searchStart(history.len(), original.history_index, direction);
                    match = if (start) |at| history.find(query.items, at, direction, .substring) else null;
                },
                else => {
                    if (!std.ascii.isPrint(byte) and byte < 0x80) {
                        if (match) |found| try self.acceptSearchMatch(original, found) else {
                            try self.replaceBuffer(original.line, original.point);
                            self.history_index = original.history_index;
                        }
                        switch (byte) {
                            @intFromEnum(KeyCode.CTRL_A) => try self.editStartOfLine(),
                            @intFromEnum(KeyCode.CTRL_B) => try self.editMoveLeft(),
                            @intFromEnum(KeyCode.CTRL_D) => try self.editDelete(),
                            @intFromEnum(KeyCode.CTRL_E) => try self.editEndOfLine(),
                            @intFromEnum(KeyCode.CTRL_F) => try self.editMoveRight(),
                            else => try self.refreshLine(),
                        }
                        return .More;
                    }
                    const utf8_len = std.unicode.utf8ByteSequenceLength(byte) catch 1;
                    try query.append(self.gpa, byte);
                    for (1..utf8_len) |_| try query.append(self.gpa, try self.cfg.in.takeByte());
                    const start = searchStart(history.len(), original.history_index, direction);
                    match = if (start) |at| history.find(query.items, at, direction, .substring) else null;
                },
            }
            try self.showIncrementalSearch(query.items, direction, match, match == null);
        }
    }

    fn editNonIncrementalSearch(self: *Repl, direction: history_mod.Direction) !void {
        const history = self.cfg.history orelse return;
        if (history.len() == 0) return;
        const original = try self.searchOriginal();
        defer original.deinit(self.gpa);

        const normal_prompt = self.active_prompt;
        self.active_prompt = ": ";
        try self.replaceBuffer("", 0);
        try self.refreshLine();

        var cancelled = false;
        while (true) {
            const byte = try self.cfg.in.takeByte();
            switch (byte) {
                @intFromEnum(KeyCode.ENTER) => break,
                @intFromEnum(KeyCode.ESC), @intFromEnum(KeyCode.CTRL_C), 7 => {
                    cancelled = true;
                    break;
                },
                @intFromEnum(KeyCode.BACKSPACE), @intFromEnum(KeyCode.CTRL_H) => try self.editBackspace(),
                else => try self.editInputByte(byte, false),
            }
        }

        self.active_prompt = normal_prompt;
        if (cancelled) {
            try self.replaceBuffer(original.line, original.point);
            self.history_index = original.history_index;
            try self.refreshLine();
            return;
        }

        if (self.buf.items.len > 0) {
            self.last_search.clearRetainingCapacity();
            try self.last_search.appendSlice(self.gpa, self.buf.items);
        }
        const start = switch (direction) {
            .backward => if (original.history_index == 0) null else @min(original.history_index, history.len()) - 1,
            .forward => if (original.history_index + 1 < history.len())
                original.history_index + 1
            else
                null,
        };
        const match = if (start) |at|
            history.find(self.last_search.items, at, direction, .substring)
        else
            null;
        if (match) |found| {
            try self.acceptSearchMatch(original, found);
        } else {
            try self.replaceBuffer(original.line, original.point);
            self.history_index = original.history_index;
            try self.cfg.out.writeByte(7);
        }
        try self.refreshLine();
    }

    fn takeEscapeByte(self: *Repl) Io.Reader.Error!?u8 {
        return self.cfg.in.takeByte() catch |err| switch (err) {
            Io.Reader.Error.EndOfStream => null,
            else => return err,
        };
    }

    fn editEscapeSequence(self: *Repl) !LastCommand {
        const introducer = (try self.takeEscapeByte()) orelse return .other;

        switch (introducer) {
            '[' => {
                try self.editCsiSequence();
                return .other;
            },
            'O' => {
                const final = (try self.takeEscapeByte()) orelse return .other;
                try self.editEscapeFinal(final, null);
                return .other;
            },
            'b', 'B' => {
                try self.editBackwardWord();
                return .other;
            },
            // Meta-W accepts the hint to the end of the word, or completes the word when no hint
            // is shown. Meta-L accepts the whole hint.
            'w', 'W' => {
                if (!(try self.acceptShownHint(.word))) try self.editComplete(false);
                return .other;
            },
            'l', 'L' => {
                _ = try self.acceptShownHint(.whole);
                return .other;
            },
            'f', 'F' => {
                // With a hint shown, Meta-F accepts its first word.
                if (!(try self.acceptHint(.word))) try self.editForwardWord();
                return .other;
            },
            'd', 'D' => {
                try self.editKillWord();
                return .kill;
            },
            // Meta-Backspace sends ESC DEL on most terminals and ESC BS on some.
            127, 8 => {
                try self.editBackwardKillWord();
                return .kill;
            },
            'p', 'P' => {
                try self.undoableNonIncrementalSearch(.backward);
                return .other;
            },
            'n', 'N' => {
                try self.undoableNonIncrementalSearch(.forward);
                return .other;
            },
            '<' => {
                try self.editHistoryEdge(true);
                return .other;
            },
            '>' => {
                try self.editHistoryEdge(false);
                return .other;
            },
            'y', 'Y' => return self.editYankPop(),
            else => return .other,
        }
    }

    fn editCsiSequence(self: *Repl) !void {
        var parameter: usize = 0;
        var hasParameter = false;
        var parsingFirstParameter = true;
        // The `?` of a private sequence, and the second parameter with how many fields came before it.
        var private = false;
        var fields: usize = 0;
        var second: usize = 0;

        // A CSI sequence ends with a byte in the 0x40-0x7e range. Only the
        // first numeric parameter selects an editing action; later parameters
        // are usually key modifiers, such as the 5 in ESC [ 1 ; 5 D.
        var sequenceLen: usize = 0;
        while (sequenceLen < 32) : (sequenceLen += 1) {
            const byte = (try self.takeEscapeByte()) orelse return;
            if (byte >= 0x40 and byte <= 0x7e) {
                // CSI ? 997 ; 1 n is dark and CSI ? 997 ; 2 n is light (mode 2031).
                if (private and byte == 'n' and hasParameter and parameter == 997 and fields == 1 and (second == 1 or second == 2)) {
                    try self.colorSchemeReported(second == 1);
                    return;
                }
                try self.editEscapeFinal(
                    byte,
                    if (hasParameter) parameter else null,
                );
                return;
            }

            if (sequenceLen == 0 and byte == '?') {
                private = true;
            } else if (parsingFirstParameter and byte >= '0' and byte <= '9') {
                hasParameter = true;
                if (parameter < 1000) parameter = parameter * 10 + byte - '0';
            } else if (byte == ';') {
                parsingFirstParameter = false;
                fields += 1;
            } else if (fields == 1 and byte >= '0' and byte <= '9') {
                if (second < 1000) second = second * 10 + byte - '0';
            }
        }
    }

    /// Handles a mode 2031 report: the callback, if any, changes the theme, and the line is drawn
    /// again. Without a callback the report is dropped, and it is never inserted into the line.
    fn colorSchemeReported(self: *Repl, dark: bool) !void {
        const scheme = self.cfg.color_scheme orelse return;
        scheme.changed(scheme.context, dark);
        try self.refreshLine();
    }

    fn editEscapeFinal(self: *Repl, final: u8, parameter: ?usize) !void {
        switch (final) {
            'A' => try self.editPreviousHistory(),
            'B' => try self.editNextHistory(),
            'C' => try self.editMoveRight(),
            'D' => try self.editMoveLeft(),
            'H' => try self.editStartOfLine(),
            'F' => try self.editEndKey(),
            '~' => switch (parameter orelse return) {
                1, 7 => try self.editStartOfLine(),
                3 => if (self.pos < self.buf.items.len) {
                    try self.recordUndo(false);
                    try self.editDelete();
                },
                4, 8 => try self.editEndKey(),
                200 => try self.editBracketedPaste(),
                else => {},
            },
            else => {},
        }
    }

    fn editBracketedPaste(self: *Repl) !void {
        const suffix = "\x1b[201~";
        var pasted: std.ArrayList(u8) = .empty;
        defer pasted.deinit(self.gpa);

        while (true) {
            var byte = try self.cfg.in.takeByte();
            if (byte == '\r') byte = '\n';
            try pasted.append(self.gpa, byte);

            if (pasted.items.len >= suffix.len and std.mem.endsWith(u8, pasted.items, suffix)) {
                pasted.items.len -= suffix.len;
                break;
            }
        }

        if (pasted.items.len > 0) try self.recordUndo(false);
        try self.editInsertSlice(pasted.items);
    }

    fn refreshLine(self: *Repl) !void {
        if (self.cfg.columns == null or self.cfg.rows == null) {
            const current_size = terminal.size();
            if (self.cfg.columns == null) self.cols = current_size.columns;
            if (self.cfg.rows == null) self.rows = current_size.rows;
        }
        // The callbacks run only once the input is idle, so that a paste is not
        // highlighted byte by byte. Until then the line is drawn plain.
        const idle = self.cfg.in.bufferedLen() == 0;
        self.unhighlighted = !idle and self.cfg.highlighter != null;
        const styles = if (idle) try self.lineStyles() else null;
        defer if (styles) |byte_styles| self.gpa.free(byte_styles);
        const interactive = idle and !self.final_draw;
        const hint = if (interactive) (self.currentHint() orelse "") else "";
        const diagnostic = if (interactive) (self.currentDiagnostic() orelse "") else "";
        self.decorated = hint.len > 0 or diagnostic.len > 0;
        self.hint_shown = hint.len > 0;
        var next = try display.layoutWith(self.gpa, self.active_prompt, self.buf.items, self.pos, self.cols, .{
            .styles = styles,
            .theme = self.cfg.theme,
            .hint = hint,
            .diagnostic = diagnostic,
        });
        defer next.deinit(self.gpa);

        const visible_rows = @min(next.rows.items.len, @max(self.rows, 1));
        var first_row: usize = 0;
        if (next.cursor_row >= visible_rows) {
            first_row = next.cursor_row - visible_rows + 1;
        }
        if (first_row + visible_rows > next.rows.items.len) {
            first_row = next.rows.items.len - visible_rows;
        }
        const cursor_row = next.cursor_row - first_row;

        if (self.rendered_rows > 0) {
            try self.cfg.out.writeAll("\r");
            if (self.rendered_cursor_row > 0) {
                try self.cfg.out.print("\x1b[{d}A", .{self.rendered_cursor_row});
            }
        }

        const paint_rows = @max(self.rendered_rows, visible_rows);
        for (0..paint_rows) |row| {
            if (row < visible_rows) try self.cfg.out.writeAll(next.row(first_row + row));
            try self.cfg.out.writeAll("\x1b[0K");
            if (row + 1 < paint_rows) try self.cfg.out.writeAll("\r\n");
        }

        const bottom_row = paint_rows - 1;
        if (bottom_row > cursor_row) {
            try self.cfg.out.print("\x1b[{d}A", .{bottom_row - cursor_row});
        }
        try self.cfg.out.writeAll("\r");
        if (next.cursor_col > 0) {
            try self.cfg.out.print("\x1b[{d}C", .{next.cursor_col});
        }
        try self.cfg.out.flush();

        self.rendered_rows = visible_rows;
        self.rendered_cursor_row = cursor_row;
    }

    /// The style of each byte of the line, from the highlighter. Null without one.
    /// The caller frees the result with `self.gpa`.
    fn lineStyles(self: *Repl) !?[]highlight.Style {
        const highlighter = self.cfg.highlighter orelse return null;
        const spans = highlighter.highlight(highlighter.context, self.buf.items);
        return try highlight.styleBytes(self.gpa, self.buf.items.len, spans);
    }

    fn finishAtBottom(self: *Repl) !void {
        // If point is in an earlier viewport, display the final viewport before
        // handing control back to the caller. This leaves subsequent output
        // below the complete accepted or cancelled input.
        if (self.pos != self.buf.items.len) {
            const saved_pos = self.pos;
            self.pos = self.buf.items.len;
            defer self.pos = saved_pos;
            try self.refreshLine();
        }
        if (self.rendered_rows > 0) {
            const bottom_row = self.rendered_rows - 1;
            if (bottom_row > self.rendered_cursor_row) {
                try self.cfg.out.print("\x1b[{d}B", .{bottom_row - self.rendered_cursor_row});
            }
            try self.cfg.out.writeAll("\r");
            self.rendered_cursor_row = bottom_row;
        }
        try self.disableBracketedPaste();
        try self.disableColorScheme();
        try self.cfg.out.flush();
    }

    fn disableBracketedPaste(self: *Repl) !void {
        if (!self.bracketed_paste_enabled) return;
        try self.cfg.out.writeAll("\x1b[?2004l");
        self.bracketed_paste_enabled = false;
    }

    fn disableColorScheme(self: *Repl) !void {
        if (!self.color_scheme_enabled) return;
        try self.cfg.out.writeAll("\x1b[?2031l");
        self.color_scheme_enabled = false;
    }

    pub fn debugMode(self: Repl) ReplError!void {
        //
        var quit: [4]u8 = undefined;
        @memset(&quit, ' ');
        try self.cfg.out.print("key code debugging mode.\r\nPress keys to see codes. Type 'quit' to exit\r\n", .{});
        try self.cfg.out.flush();

        while (true) {
            const c = self.cfg.in.takeByte() catch |err| switch (err) {
                Io.Reader.Error.EndOfStream => {
                    continue;
                },
                else => return err,
            };

            // shift string to left
            std.mem.rotate(u8, &quit, 1);
            quit[quit.len - 1] = c;
            if (std.mem.eql(u8, &quit, "quit")) break;

            try self.cfg.out.print("'{c}' 0x{x} ({d: >3}) (type quit to exit)\n", .{ if (std.ascii.isPrint(c)) c else '?', c, c });
            try self.cfg.out.print("\r", .{}); // go to left edge manually
            try self.cfg.out.flush();
        }
    }
};

const testKeys = struct {
    const tab = "\t";
    const enter = "\r";
    const ctrl_j = "\x0a";
    const ctrl_v = "\x16";
    const paste_begin = "\x1b[200~";
    const paste_end = "\x1b[201~";
    const backspace = "\x7f";
    const ctrl_c = "\x03";
    const ctrl_d = "\x04";
    const ctrl_e = "\x05";
    const ctrl_f = "\x06";
    const ctrl_l = "\x0c";
    const ctrl_n = "\x0e";
    const ctrl_p = "\x10";
    const ctrl_r = "\x12";
    const ctrl_s = "\x13";
    const ctrl_t = "\x14";
    const ctrl_u = "\x15";
    const ctrl_underscore = "\x1f";
    const ctrl_x = "\x18";
    const ctrl_w = "\x17";
    const ctrl_y = "\x19";
    const left = "\x1b[D";
    const right = "\x1b[C";
    const up = "\x1b[A";
    const down = "\x1b[B";
    const home = "\x1b[H";
    const end = "\x1b[F";
    const meta_b = "\x1bb";
    const meta_d = "\x1bd";
    const meta_backspace = "\x1b\x7f";
    const meta_f = "\x1bf";
    const meta_w = "\x1bw";
    const meta_l = "\x1bl";
    const meta_y = "\x1by";
    const meta_p = "\x1bp";
};

fn expectReadline(inputBytes: []const u8, columns: usize, expectedLine: []const u8) !void {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed(inputBytes);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();

    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = columns,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings(expectedLine, try repl.readline());
}

test "readline reads an ordinary line" {
    try expectReadline("hello" ++ testKeys.enter, 80, "hello");
}

test "setPrompt and readlinePrompt change the prompt for later lines" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("one" ++ testKeys.enter ++ "two" ++ testKeys.enter ++ "three" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "db> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("one", try repl.readline());
    repl.setPrompt("db2-> ");
    try std.testing.expectEqualStrings("two", try repl.readline());
    try std.testing.expectEqualStrings("three", try repl.readlinePrompt("-> "));

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "db> one") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "db2-> two") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "-> three") != null);
}

test "readlineOwned copies the line so it survives the next read" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("first" ++ testKeys.enter ++ "second" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    const first = try repl.readlineOwned(allocator);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("second", try repl.readlinePrompt("> "));
    try std.testing.expectEqualStrings("first", first);
    try std.testing.expectEqual(@as(u8, 0), first[first.len]);
}

test "setNextLine starts one line with editable text, newlines included" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed(" = 8" ++ testKeys.enter ++ "next" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try repl.setNextLine("select id\nfrom t\nwhere id");
    try std.testing.expectEqualStrings("select id\nfrom t\nwhere id = 8", try repl.readline());
    // The text was for that line only.
    try std.testing.expectEqualStrings("next", try repl.readline());
}

test "a line started with setNextLine is dropped when it is cancelled" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed(testKeys.ctrl_c ++ "after" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try repl.setNextLine("select 1");
    try std.testing.expectError(ReplError.Cancelled, repl.readline());
    try std.testing.expectEqualStrings("after", try repl.readline());
}

test "readlineTerminal fails without reading input when fd is not a terminal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "not-a-tty", .{});
    defer file.close(io);

    var input: Io.Reader = .fixed("x" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectError(error.NotATerminal, repl.readlineTerminal(file.handle));
    try std.testing.expectEqual(@as(u8, 'x'), try input.takeByte());
}

test "kitty fallback prompt is chosen once and used for every line" {
    const allocator = std.testing.allocator;
    // A device-attributes reply without the Kitty OK means no graphics support.
    var input: Io.Reader = .fixed("\x1b[?1;2c" ++ "a" ++ testKeys.enter ++ "b" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const setup = "\x1b_Ga=p,U=1,i=42,c=1,r=1,q=2\x1b\\";
    const cfg: ReplConfig = .{
        .prompt = "\x01" ++ setup ++ "\x02> ",
        .fallback_prompt = "$ ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .rows = 24,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("a", try repl.readline());
    try std.testing.expectEqualStrings("b", try repl.readline());
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, output.written(), setup));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "$ b") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.written(), "a=q,t=d"));
}

test "kitty prompt setup is emitted only once while placeholders repaint" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("a" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const setup = "\x1b_Ga=p,U=1,i=42,c=1,r=1,q=2\x1b\\";
    const cfg: ReplConfig = .{
        .prompt = "\x01" ++ setup ++ "\x02\u{10eeee}\u{0305}> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .rows = 24,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("a", try repl.readline());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.written(), setup));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output.written(), "\u{10eeee}"));
}

test "kitty capability responses are recognized before device attributes" {
    var ok_response: [128]u8 = undefined;
    const ok = try std.fmt.bufPrint(
        &ok_response,
        "\x1b_Gi={d};OK\x1b\\\x1b[?1;2c",
        .{Repl.kitty_query_id},
    );
    try std.testing.expect(Repl.hasKittyOkResponse(ok));
    try std.testing.expect(Repl.hasDeviceAttributesResponse(ok));

    var error_response: [128]u8 = undefined;
    const unsupported = try std.fmt.bufPrint(
        &error_response,
        "\x1b_Gi={d};EINVAL\x1b\\\x1b[?1;2c",
        .{Repl.kitty_query_id},
    );
    try std.testing.expect(!Repl.hasKittyOkResponse(unsupported));
    try std.testing.expect(Repl.hasDeviceAttributesResponse(unsupported));
}

test "quoted ctrl-j inserts a literal newline" {
    try expectReadline(
        "first" ++ testKeys.ctrl_v ++ testKeys.ctrl_j ++ "second" ++ testKeys.enter,
        80,
        "first\nsecond",
    );
}

test "ctrl-j accepts the line like enter" {
    try expectReadline("first" ++ testKeys.ctrl_j, 80, "first");
}

test "bracketed paste inserts newlines and controls without executing them" {
    try expectReadline(
        "before" ++ testKeys.paste_begin ++ "first\rsecond\x03" ++ testKeys.paste_end ++
            "after" ++ testKeys.enter,
        80,
        "beforefirst\nsecond\x03after",
    );
}

const SchemeCounter = struct {
    calls: usize = 0,
    dark: bool = false,

    fn changed(context: *anyopaque, dark: bool) void {
        const counter: *SchemeCounter = @ptrCast(@alignCast(context));
        counter.calls += 1;
        counter.dark = dark;
    }
};

test "colour scheme reports call the callback and never reach the line" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("ab\x1b[?997;2nc\x1b[?997;1n" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var counter: SchemeCounter = .{};
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .color_scheme = .{ .context = &counter, .changed = SchemeCounter.changed },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("abc", try repl.readline());
    try std.testing.expectEqual(@as(usize, 2), counter.calls);
    try std.testing.expect(counter.dark);
}

test "other private reports are still ignored and do not call the colour scheme" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x\x1b[?997;3ny\x1b[?25ny" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var counter: SchemeCounter = .{};
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .color_scheme = .{ .context = &counter, .changed = SchemeCounter.changed },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("xyy", try repl.readline());
    try std.testing.expectEqual(@as(usize, 0), counter.calls);
}

test "mode 2031 is switched on for a line only when a colour scheme is set" {
    const allocator = std.testing.allocator;
    var counter: SchemeCounter = .{};

    var input: Io.Reader = .fixed("a" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const with: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .color_scheme = .{ .context = &counter, .changed = SchemeCounter.changed },
    };
    var repl = try Repl.init(allocator, &with);
    defer repl.deinit();
    try std.testing.expectEqualStrings("a", try repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[?2031h") != null);
    try std.testing.expect(std.mem.endsWith(u8, output.written(), "\x1b[?2031l"));

    var plain_input: Io.Reader = .fixed("a" ++ testKeys.enter);
    var plain_output: Io.Writer.Allocating = .init(allocator);
    defer plain_output.deinit();
    const without: ReplConfig = .{
        .prompt = "> ",
        .in = &plain_input,
        .out = &plain_output.writer,
        .columns = 80,
    };
    var plain = try Repl.init(allocator, &without);
    defer plain.deinit();
    try std.testing.expectEqualStrings("a", try plain.readline());
    try std.testing.expect(std.mem.indexOf(u8, plain_output.written(), "2031") == null);
}

test "readline backspace removes the previous character" {
    try expectReadline("hello!" ++ testKeys.backspace ++ testKeys.enter, 80, "hello");
}

test "readline home and end reposition the cursor" {
    try expectReadline(
        "middle" ++ testKeys.home ++ "before-" ++ testKeys.end ++ "-after" ++ testKeys.enter,
        80,
        "before-middle-after",
    );
}

test "readline left arrow allows insertion in the middle" {
    try expectReadline("ac" ++ testKeys.left ++ "b" ++ testKeys.enter, 80, "abc");
}

test "history navigation preserves edits and the unfinished line" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("old", 1);
    _ = try history.add("new", 2);

    // The first line returns to an edited entry; the second to the unfinished line.
    var input: Io.Reader = .fixed(
        "unfinished" ++ testKeys.ctrl_p ++ "!" ++ testKeys.up ++ testKeys.ctrl_n ++ testKeys.enter ++
            "unfinished" ++ testKeys.ctrl_p ++ "!" ++ testKeys.up ++
            testKeys.ctrl_n ++ testKeys.down ++ testKeys.enter,
    );
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("new!", try repl.readline());
    try std.testing.expectEqualStrings("new", history.get(1).?.line);
    try std.testing.expectEqualStrings("unfinished", try repl.readline());
    try std.testing.expectEqualStrings("new", history.get(1).?.line);
}

test "accepting an edited history entry leaves the original in history" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{ .deduplication = .consecutive });
    defer history.deinit();
    _ = try history.add("select 1", 1);
    _ = try history.add("select 2", 2);

    // Edit both entries; accept the first edit.
    var input: Io.Reader = .fixed(
        testKeys.ctrl_p ++ "0" ++ testKeys.ctrl_p ++ "0" ++ testKeys.enter ++
            testKeys.ctrl_p ++ testKeys.ctrl_p ++ testKeys.ctrl_p ++ testKeys.enter,
    );
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    const line = try repl.readline();
    try std.testing.expectEqualStrings("select 10", line);
    try std.testing.expectEqualStrings("select 1", history.get(0).?.line);
    try std.testing.expectEqualStrings("select 2", history.get(1).?.line);
    _ = try history.add(line, 3);

    // Three steps back from the new entry reach the original.
    try std.testing.expectEqualStrings("select 1", try repl.readline());
}

test "cancelling a line reverts edited history entries" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("select 1", 1);

    var input: Io.Reader = .fixed(testKeys.ctrl_p ++ "0" ++ testKeys.ctrl_n ++ testKeys.ctrl_c);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectError(ReplError.Cancelled, repl.readline());
    try std.testing.expectEqualStrings("select 1", history.get(0).?.line);
}

test "incremental search changes direction and accepts a match" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("git status", 1);
    _ = try history.add("zig build", 2);
    _ = try history.add("git diff", 3);

    var input: Io.Reader = .fixed(
        testKeys.ctrl_r ++ "git" ++ testKeys.ctrl_r ++ testKeys.ctrl_s ++ testKeys.enter,
    );
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("git diff", try repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "reverse-i-search") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "forward-i-search") != null);
}

test "ctrl-e accepts an incremental search match and moves to its end" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("echo matching command", 1);

    var input: Io.Reader = .fixed(testKeys.ctrl_r ++ "matching" ++ "\x05" ++ "!" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("echo matching command!", try repl.readline());
}

test "meta-p performs a prompted non-incremental history search" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("git status", 1);
    _ = try history.add("zig build", 2);

    var input: Io.Reader = .fixed(testKeys.meta_p ++ "build" ++ testKeys.enter ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("zig build", try repl.readline());
}

test "yank pop replaces differently sized kills without removing following text" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed(
        "leftright" ++ testKeys.home ++ testKeys.ctrl_f ++ testKeys.ctrl_f ++
            testKeys.ctrl_f ++ testKeys.ctrl_f ++ testKeys.ctrl_y ++
            testKeys.meta_y ++ testKeys.meta_y ++ testKeys.enter,
    );
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try repl.kills.push("medium", 0, 6, false);
    try repl.kills.push("x", 0, 1, false);
    try repl.kills.push("most-recent", 0, 11, false);

    try std.testing.expectEqualStrings("leftmediumright", try repl.readline());
}

test "ctrl-w kills the word behind the cursor up to whitespace" {
    try expectReadline(
        "one two-three" ++ testKeys.ctrl_w ++ "!" ++ testKeys.enter,
        80,
        "one !",
    );
}

test "consecutive ctrl-w kills join one kill ring entry in order" {
    // Killing "c", then "b " backwards, prepends so the yank restores "b c".
    try expectReadline(
        "a b c" ++ testKeys.ctrl_w ++ testKeys.ctrl_w ++ testKeys.ctrl_y ++ testKeys.enter,
        80,
        "a b c",
    );
}

test "meta-backspace kills the Readline word before the cursor" {
    try expectReadline(
        "one two" ++ testKeys.meta_backspace ++ "!" ++ testKeys.ctrl_y ++ testKeys.enter,
        80,
        "one !two",
    );
}

test "meta-d kills the Readline word after the cursor" {
    try expectReadline(
        "one two" ++ testKeys.home ++ testKeys.meta_d ++ "!" ++ testKeys.ctrl_y ++ testKeys.enter,
        80,
        "!one two",
    );
}

test "ctrl-l clears the screen and redraws the line at the top" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("abc" ++ testKeys.ctrl_l ++ "d" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .rows = 24,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("abcd", try repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[H\x1b[2J> abc") != null);
}

test "undo removes a whole run of typed characters at once" {
    try expectReadline("hello" ++ testKeys.ctrl_underscore ++ testKeys.enter, 80, "");
}

test "undo starts a new unit after cursor movement" {
    try expectReadline(
        "abc" ++ testKeys.left ++ "d" ++ testKeys.ctrl_underscore ++ testKeys.enter,
        80,
        "abc",
    );
}

test "undo restores the text and cursor removed by a kill" {
    try expectReadline(
        "one two" ++ testKeys.ctrl_w ++ testKeys.ctrl_underscore ++ "!" ++ testKeys.enter,
        80,
        "one two!",
    );
}

test "repeated undo walks back through earlier units" {
    try expectReadline(
        "one two" ++ testKeys.ctrl_w ++ testKeys.ctrl_underscore ++ testKeys.ctrl_underscore ++
            testKeys.enter,
        80,
        "",
    );
}

test "ctrl-x ctrl-u undoes like ctrl-underscore" {
    try expectReadline("hello" ++ testKeys.ctrl_x ++ testKeys.ctrl_u ++ testKeys.enter, 80, "");
}

test "undo with nothing to undo leaves the line alone" {
    try expectReadline(testKeys.ctrl_underscore ++ "x" ++ testKeys.enter, 80, "x");
}

test "undo reverts transpose-chars, kill-yank and delete-char" {
    try expectReadline("ab" ++ testKeys.ctrl_t ++ testKeys.ctrl_underscore ++ testKeys.enter, 80, "ab");
    try expectReadline(
        "abc" ++ testKeys.ctrl_w ++ testKeys.ctrl_y ++ testKeys.ctrl_underscore ++ testKeys.enter,
        80,
        "",
    );
    try expectReadline(
        "abc" ++ testKeys.home ++ testKeys.ctrl_d ++ testKeys.ctrl_underscore ++ testKeys.enter,
        80,
        "abc",
    );
}

test "history navigation clears undo so it cannot revert the recalled line" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("old", 1);

    var input: Io.Reader = .fixed("typed" ++ testKeys.ctrl_p ++ testKeys.ctrl_underscore ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("old", try repl.readline());
}

test "undo reverts an incremental search as one unit" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("git status", 1);

    // Ctrl-E accepts the match but keeps the line open, unlike Enter.
    var input: Io.Reader = .fixed(
        "x" ++ testKeys.ctrl_r ++ "git" ++ "\x05" ++ testKeys.ctrl_underscore ++ testKeys.enter,
    );
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("x", try repl.readline());
}

test "meta-< and meta-> move to the first history entry and back to the unfinished line" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("old", 1);
    _ = try history.add("new", 2);

    // The second line returns to its edited first entry before accepting it.
    var input: Io.Reader = .fixed("draft\x1b<" ++ "!" ++ "\x1b>" ++ "?" ++ testKeys.enter ++
        "\x1b<" ++ "!" ++ "\x1b>" ++ "\x1b<" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .history = &history,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("draft?", try repl.readline());
    try std.testing.expectEqualStrings("old", history.get(0).?.line);
    try std.testing.expectEqualStrings("old!", try repl.readline());
    try std.testing.expectEqualStrings("old", history.get(0).?.line);
}

test "ctrl-t at the end of the line swaps the last two characters" {
    try expectReadline("ab" ++ testKeys.ctrl_t ++ testKeys.enter, 80, "ba");
}

test "ctrl-t in the middle swaps around the cursor and advances past both" {
    try expectReadline(
        "abc" ++ testKeys.home ++ testKeys.ctrl_f ++ testKeys.ctrl_t ++ "!" ++ testKeys.enter,
        80,
        "ba!c",
    );
}

test "ctrl-t at the start of the line does nothing" {
    try expectReadline("ab" ++ testKeys.home ++ testKeys.ctrl_t ++ testKeys.enter, 80, "ab");
}

test "ctrl-t swaps whole UTF-8 codepoints" {
    try expectReadline("aé界" ++ testKeys.ctrl_t ++ testKeys.enter, 80, "a界é");
}

test "ctrl-w at the start of the line does nothing" {
    try expectReadline(
        testKeys.home ++ testKeys.ctrl_w ++ "x" ++ testKeys.enter,
        80,
        "x",
    );
}

test "meta-b and meta-f move by Readline words" {
    try expectReadline(
        "one two.three" ++ testKeys.meta_b ++ testKeys.meta_b ++ "-" ++
            testKeys.meta_f ++ "!" ++ testKeys.enter,
        80,
        "one -two!.three",
    );
}

test "meta-b and meta-f respect UTF-8 boundaries" {
    try expectReadline(
        "é界 ok" ++ testKeys.meta_b ++ testKeys.meta_b ++ "!" ++
            testKeys.meta_f ++ "?" ++ testKeys.enter,
        80,
        "!é界? ok",
    );
}

test "readline editing respects UTF-8 boundaries" {
    try expectReadline(
        "aé界" ++ testKeys.left ++ testKeys.backspace ++ testKeys.enter,
        80,
        "a界",
    );
}

/// Marks the word "select" at the start of the line, and the first byte of an error.
const KeywordHighlighter = struct {
    fn highlight(context: ?*anyopaque, line: []const u8) []const Span {
        _ = context;
        if (std.mem.startsWith(u8, line, "select")) return &.{.{ .start = 0, .len = 6, .style = .keyword }};
        if (std.mem.startsWith(u8, line, "x")) return &.{.{ .start = 0, .len = 1, .style = .@"error" }};
        return &.{};
    }
};

test "highlighter styles the line when it is drawn and does not change it" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("select 1" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .highlighter = .{ .highlight = KeywordHighlighter.highlight },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("select 1", try repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[1;38;5;32mselect\x1b[0m 1") != null);
}

test "errors are drawn as a curly underline, or a straight one without undercurl" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .highlighter = .{ .highlight = KeywordHighlighter.highlight },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    try std.testing.expectEqualStrings("x", try repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[4:3mx\x1b[0m") != null);

    var plain_input: Io.Reader = .fixed("x" ++ testKeys.enter);
    var plain_output: Io.Writer.Allocating = .init(allocator);
    defer plain_output.deinit();
    const plain_cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &plain_input,
        .out = &plain_output.writer,
        .columns = 80,
        .theme = .{ .undercurl = false },
        .highlighter = .{ .highlight = KeywordHighlighter.highlight },
    };
    var plain_repl = try Repl.init(allocator, &plain_cfg);
    defer plain_repl.deinit();
    try std.testing.expectEqualStrings("x", try plain_repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, plain_output.written(), "\x1b[4mx\x1b[0m") != null);
}

/// Suggests " world" after "hello", and the rest of "select * from t" after any start of it from "sel" on.
const TestHinter = struct {
    fn hint(context: ?*anyopaque, line: []const u8, cursor: usize) ?[]const u8 {
        _ = context;
        _ = cursor;
        if (std.mem.eql(u8, line, "hello")) return " world";
        // Like a history hint, the rest of "select * from t" for any start of it from "sel" on.
        const entry = "select * from t";
        if (line.len >= 3 and line.len < entry.len and std.mem.startsWith(u8, entry, line)) return entry[line.len..];
        return null;
    }
};

const hello_hinter: Hinter = .{ .hint = TestHinter.hint };

test "right arrow accepts the hint at the end of the line" {
    try expectReadlineWithHinter("hello" ++ testKeys.right ++ testKeys.enter, "hello world");
}

test "ctrl-f accepts the hint at the end of the line" {
    try expectReadlineWithHinter("hello" ++ testKeys.ctrl_f ++ testKeys.enter, "hello world");
}

test "end accepts the hint at the end of the line" {
    try expectReadlineWithHinter("hello" ++ testKeys.end ++ testKeys.enter, "hello world");
}

test "right arrow in the middle of the line does not accept the hint" {
    try expectReadlineWithHinter("hello" ++ testKeys.left ++ testKeys.right ++ testKeys.enter, "hello");
}

test "a hint is not part of the line unless it is accepted" {
    try expectReadlineWithHinter("hello" ++ testKeys.enter, "hello");
}

test "ctrl-e accepts the hint at the end of the line" {
    try expectReadlineWithHinter("hello" ++ testKeys.ctrl_e ++ testKeys.enter, "hello world");
}

test "ctrl-e in the middle of the line moves to the end without accepting the hint" {
    try expectReadlineWithHinter("hello" ++ testKeys.left ++ testKeys.ctrl_e ++ testKeys.enter, "hello");
}

test "meta-f accepts the first word of the hint" {
    try expectReadlineWithHinter("hello" ++ testKeys.meta_f ++ testKeys.enter, "hello world");
}

test "the hint is drawn dim after the cursor and removed when the read ends" {
    const allocator = std.testing.allocator;
    // The input ends after "hello", so the line is idle and drawn with its hint. The read
    // then fails, and the hint must not stay on screen.
    var input: Io.Reader = .fixed("hello");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .hinter = hello_hinter,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    try std.testing.expectError(Io.Reader.Error.EndOfStream, repl.readline());

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "> hello\x1b[2m world\x1b[0m") != null);
    // The last drawing of the line leaves the hint off.
    const last_hint = std.mem.lastIndexOf(u8, written, "world").?;
    try std.testing.expect(std.mem.lastIndexOf(u8, written, "> hello\x1b[0K").? > last_hint);
}

test "tab completes the word even when a hint is shown" {
    try expectWithHint(&.{ "hello", testKeys.tab, testKeys.enter }, "hello_there ");
}

test "tab with a hinter and a completer completes when no hint is shown" {
    try expectWithHint(&.{ "or", testKeys.tab, testKeys.enter }, "orders ");
}

test "meta-w accepts the hint to the end of the word being typed" {
    try expectWithHint(&.{ "sel", testKeys.meta_w, testKeys.enter }, "select");
}

test "meta-w takes the next word of a hint that starts with a blank" {
    try expectWithHint(&.{ "hello", testKeys.meta_w, testKeys.enter }, "hello world");
}

test "meta-w twice takes two words of the hint" {
    try expectWithHint(&.{ "sel", testKeys.meta_w, testKeys.meta_w, testKeys.enter }, "select *");
}

test "meta-w completes the word when no hint is shown" {
    try expectWithHint(&.{ "or", testKeys.meta_w, testKeys.enter }, "orders ");
}

test "meta-l accepts the whole hint" {
    try expectWithHint(&.{ "sel", testKeys.meta_l, testKeys.enter }, "select * from t");
}

test "meta-l does nothing when no hint is shown" {
    try expectWithHint(&.{ "or", testKeys.meta_l, testKeys.enter }, "or");
}

test "meta-w and meta-l take only a hint that was drawn" {
    try expectWithHint(&.{ "sel" ++ testKeys.meta_l, testKeys.enter }, "sel");
}

/// Reads a line with `hello_hinter` and a completer. Each element of `reads` arrives as its own
/// read, so the line goes idle, and its hint is drawn, between them.
fn expectWithHint(reads: []const []const u8, expectedLine: []const u8) !void {
    const allocator = std.testing.allocator;
    var calls: [8]std.testing.Reader.Call = undefined;
    for (reads, 0..) |bytes, i| calls[i] = .{ .buffer = bytes };
    var buffer: [64]u8 = undefined;
    var input: std.testing.Reader = .init(&buffer, calls[0..reads.len]);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "hello_there", "orders" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input.interface,
        .out = &output.writer,
        .columns = 80,
        .hinter = hello_hinter,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings(expectedLine, try repl.readline());
}

fn expectReadlineWithHinter(inputBytes: []const u8, expectedLine: []const u8) !void {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed(inputBytes);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .hinter = hello_hinter,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings(expectedLine, try repl.readline());
}

test "history hinter suggests the rest of the newest matching entry" {
    const allocator = std.testing.allocator;
    var history = History.init(allocator, .{});
    defer history.deinit();
    _ = try history.add("select 1", 0);
    _ = try history.add("select 2 from t", 0);
    _ = try history.add("show tables", 0);

    try std.testing.expectEqualStrings(" 2 from t", historyHinter(&history, "select", 6).?);
    try std.testing.expectEqualStrings("ables", historyHinter(&history, "show t", 6).?);
    try std.testing.expect(historyHinter(&history, "select 2 from t", 15) == null);
    try std.testing.expect(historyHinter(&history, "", 0) == null);
    try std.testing.expect(historyHinter(&history, "drop", 4) == null);
}

/// Reports "syntax error" for any line that contains "bad".
const TestDiagnoser = struct {
    fn diagnose(context: ?*anyopaque, line: []const u8) ?[]const u8 {
        _ = context;
        if (std.mem.indexOf(u8, line, "bad") != null) return "syntax error";
        return null;
    }
};

test "diagnostic is drawn below the line and removed when the read ends" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("bad");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .diagnoser = .{ .diagnose = TestDiagnoser.diagnose },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    try std.testing.expectError(Io.Reader.Error.EndOfStream, repl.readline());

    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b[38;5;160msyntax error\x1b[0m") != null);
    const last_message = std.mem.lastIndexOf(u8, written, "syntax error").?;
    try std.testing.expect(std.mem.lastIndexOf(u8, written, "> bad\x1b[0K").? > last_message);
}

test "diagnostic rows are counted, so that a redraw without them clears them" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .rows = 24,
        .diagnoser = .{ .diagnose = TestDiagnoser.diagnose },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    repl.cols = 80;
    repl.rows = 24;
    try repl.buf.appendSlice(allocator, "bad");
    repl.pos = 3;

    try repl.refreshLine();
    try std.testing.expectEqual(@as(usize, 2), repl.rendered_rows);
    try repl.editBackspace();
    try std.testing.expectEqual(@as(usize, 1), repl.rendered_rows);
    try std.testing.expectEqual(@as(usize, 0), repl.rendered_cursor_row);
}

/// Counts how often the highlighter runs.
const CountingHighlighter = struct {
    calls: usize = 0,

    fn highlight(context: ?*anyopaque, line: []const u8) []const Span {
        _ = line;
        const self: *CountingHighlighter = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        return &.{};
    }
};

test "callbacks wait until the input is idle" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("select" ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var counter: CountingHighlighter = .{};
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .highlighter = .{ .context = &counter, .highlight = CountingHighlighter.highlight },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("select", try repl.readline());
    // Only the final drawing runs after the last key has been read.
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
}

/// The results of `fakeWait`, in order. Each call takes the first one.
var fake_waits: []const terminal.Wait = &.{};

fn fakeWait(timeout_ms: i32) terminal.Wait {
    _ = timeout_ms;
    const next = fake_waits[0];
    fake_waits = fake_waits[1..];
    return next;
}

/// Counts the idle ticks, and records the length and cursor of the last line.
const CountingIdle = struct {
    ticks: usize = 0,
    last_len: usize = 0,
    last_cursor: usize = 0,

    fn tick(context: ?*anyopaque, line: []const u8, cursor: usize) bool {
        const self: *CountingIdle = @ptrCast(@alignCast(context.?));
        self.ticks += 1;
        self.last_len = line.len;
        self.last_cursor = cursor;
        return true;
    }
};

test "idle callback runs after a pause and after each interrupt, with the line" {
    const allocator = std.testing.allocator;
    // "a" is typed. Then the wait times out, a signal interrupts the next wait, and the one after
    // reports input. The input is used up, so the read ends.
    fake_waits = &.{ .timeout, .interrupted, .ready };
    var input: Io.Reader = .fixed("a");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var idle: CountingIdle = .{};
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .idle = .{ .context = &idle, .tick = CountingIdle.tick, .wait = fakeWait },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    try std.testing.expectError(Io.Reader.Error.EndOfStream, repl.readline());

    try std.testing.expectEqual(@as(usize, 2), idle.ticks);
    try std.testing.expectEqual(@as(usize, 1), idle.last_len);
    try std.testing.expectEqual(@as(usize, 1), idle.last_cursor);
    try std.testing.expectEqual(@as(usize, 0), fake_waits.len);
}

test "cancelling with type-ahead does not repaint the line after it ends" {
    const allocator = std.testing.allocator;
    // The "x" after Ctrl-C is still buffered when the line is cancelled, so the line was drawn plain.
    var input: Io.Reader = .fixed("abc" ++ testKeys.ctrl_c ++ "x");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var counter: CountingHighlighter = .{};
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .highlighter = .{ .context = &counter, .highlight = CountingHighlighter.highlight },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectError(ReplError.Cancelled, repl.readline());
    // The last thing written is the end of the line, with the cursor on its row.
    try std.testing.expect(std.mem.endsWith(u8, output.written(), "\r\x1b[?2004l"));
}

test "a 100 KB bracketed paste is inserted and drawn once" {
    const allocator = std.testing.allocator;
    const size = 100 * 1024;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, testKeys.paste_begin);
    try bytes.appendNTimes(allocator, 'a', size);
    try bytes.appendSlice(allocator, testKeys.paste_end ++ testKeys.enter);

    var input: Io.Reader = .fixed(bytes.items);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var counter: CountingHighlighter = .{};
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .highlighter = .{ .context = &counter, .highlight = CountingHighlighter.highlight },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    const line = try repl.readline();
    try std.testing.expectEqual(@as(usize, size), line.len);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
}

test "readline ctrl-c cancels the current line" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("partial" ++ testKeys.ctrl_c);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectError(ReplError.Cancelled, repl.readline());
}

test "readline ctrl-d on an empty line returns EOF" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed(testKeys.ctrl_d);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectError(Io.Reader.Error.EndOfStream, repl.readline());
}

test "backspace removes one UTF-8 codepoint and refreshes the cursor" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    repl.cols = 80;
    try repl.buf.appendSlice(allocator, "aé界z");
    repl.pos = 6; // Immediately after 界, with z to the right of the cursor.

    try repl.editBackspace();

    try std.testing.expectEqualStrings("aéz", repl.buf.items);
    try std.testing.expectEqual(@as(usize, 3), repl.pos);
    try std.testing.expectEqualStrings("> aéz\x1b[0K\r\x1b[4C", output.written());
}

test "redisplay clears physical rows left after reflow" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 4,
        .rows = 24,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    repl.cols = 4;
    repl.rows = 24;
    try repl.buf.appendSlice(allocator, "abcdef");
    repl.pos = repl.buf.items.len;
    try repl.refreshLine();

    output.writer.end = 0;
    repl.buf.items.len = 1;
    repl.pos = 1;
    try repl.refreshLine();

    try std.testing.expectEqualStrings(
        "\r\x1b[2A> a\x1b[0K\r\n\x1b[0K\r\n\x1b[0K\x1b[2A\r\x1b[3C",
        output.written(),
    );
}

test "redisplay keeps the cursor visible when input exceeds terminal height" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 4,
        .rows = 2,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    repl.cols = 4;
    repl.rows = 2;
    try repl.buf.appendSlice(allocator, "abcdef");
    repl.pos = repl.buf.items.len;

    try repl.refreshLine();

    try std.testing.expectEqual(@as(usize, 2), repl.rendered_rows);
    try std.testing.expectEqual(@as(usize, 1), repl.rendered_cursor_row);
    try std.testing.expectEqualStrings("cdef\x1b[0K\r\n\x1b[0K\r", output.written());
}

test "move left and right across UTF-8 codepoints" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    repl.cols = 80;
    try repl.buf.appendSlice(allocator, "aé界🙂");
    repl.pos = repl.buf.items.len;

    try repl.editMoveLeft();
    try std.testing.expectEqual(@as(usize, 6), repl.pos);
    try repl.editMoveLeft();
    try std.testing.expectEqual(@as(usize, 3), repl.pos);
    try repl.editMoveRight();
    try std.testing.expectEqual(@as(usize, 6), repl.pos);
    try repl.editMoveRight();
    try std.testing.expectEqual(repl.buf.items.len, repl.pos);
}

test "escape sequences move across UTF-8 codepoints" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("\x1b[D\x1b[1;5D\x1b[C\x1b[H\x1bOF");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    repl.cols = 80;
    try repl.buf.appendSlice(allocator, "aé界🙂");
    repl.pos = repl.buf.items.len;

    try std.testing.expectEqual(ReadEditState.More, try repl.readEditKey());
    try std.testing.expectEqual(@as(usize, 6), repl.pos);
    try std.testing.expectEqual(ReadEditState.More, try repl.readEditKey());
    try std.testing.expectEqual(@as(usize, 3), repl.pos);
    try std.testing.expectEqual(ReadEditState.More, try repl.readEditKey());
    try std.testing.expectEqual(@as(usize, 6), repl.pos);
    try std.testing.expectEqual(ReadEditState.More, try repl.readEditKey());
    try std.testing.expectEqual(@as(usize, 0), repl.pos);
    try std.testing.expectEqual(ReadEditState.More, try repl.readEditKey());
    try std.testing.expectEqual(repl.buf.items.len, repl.pos);
}

test "delete escape sequence removes one UTF-8 codepoint" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("\x1b[3~");
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    repl.cols = 80;
    try repl.buf.appendSlice(allocator, "aé界");
    repl.pos = 1;

    try std.testing.expectEqual(ReadEditState.More, try repl.readEditKey());
    try std.testing.expectEqualStrings("a界", repl.buf.items);
    try std.testing.expectEqual(@as(usize, 1), repl.pos);
}

/// The text a listing shows for a candidate.
fn shownText(candidate: Candidate) []const u8 {
    return candidate.display orelse candidate.text;
}

/// The highlight style that colors a candidate of `kind` in a listing.
fn kindStyle(kind: CandidateKind) highlight.Style {
    return switch (kind) {
        .other => .plain,
        .keyword => .keyword,
        .database, .table, .column => .identifier,
        .function => .function,
    };
}

/// Returns the length of the common prefix of `a` and `b`, ignoring ASCII case.
fn caseInsensitivePrefixLen(a: []const u8, b: []const u8) usize {
    var n: usize = 0;
    while (n < a.len and n < b.len and std.ascii.toLower(a[n]) == std.ascii.toLower(b[n])) n += 1;
    return n;
}

/// Offers the names that start with the word before the cursor, ignoring case, for the tests.
/// `space` is the spacing of each candidate.
const TestCompleter = struct {
    names: []const []const u8,
    space: bool = true,

    fn complete(context: ?*anyopaque, line: []const u8, cursor: usize, candidates: *Candidates) std.mem.Allocator.Error!usize {
        const self: *const TestCompleter = @ptrCast(@alignCast(context.?));
        var start = cursor;
        while (start > 0 and std.ascii.isAlphanumeric(line[start - 1])) start -= 1;
        for (self.names) |name| {
            if (std.ascii.startsWithIgnoreCase(name, line[start..cursor])) {
                try candidates.addCandidate(.{ .text = name, .space = self.space });
            }
        }
        return start;
    }
};

test "tab completes a single candidate" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x pe" ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "people", "orders" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("x people ", try repl.readline());
}

test "a single candidate with spacing turned off is inserted without a space" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x pe" ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "people", "orders" }, .space = false };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("x people", try repl.readline());
}

test "a single candidate is not followed by a second space when one already follows" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("pe rson" ++ testKeys.left ++ testKeys.left ++ testKeys.left ++ testKeys.left ++ testKeys.left ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "people", "orders" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("people rson", try repl.readline());
}

test "tab inserts the common prefix, and a second tab lists the candidates" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x p" ++ testKeys.tab ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "people", "person" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("x pe", try repl.readline());
    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "\r\npeople") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "person") != null);
}

test "a single tab with several candidates and no common prefix lists nothing" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x p" ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "people", "person" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("x pe", try repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\r\npeople") == null);
}

const DisplayCompleter = struct {
    fn complete(context: ?*anyopaque, line: []const u8, cursor: usize, candidates: *Candidates) std.mem.Allocator.Error!usize {
        _ = context;
        var start = cursor;
        while (start > 0 and std.ascii.isAlphanumeric(line[start - 1])) start -= 1;
        const word = line[start..cursor];
        if (std.ascii.startsWithIgnoreCase("users", word)) {
            try candidates.addCandidate(.{ .text = "users", .display = "users [table]", .kind = .table });
        }
        if (std.ascii.startsWithIgnoreCase("usage", word)) {
            try candidates.addCandidate(.{ .text = "usage", .display = "usage [function]", .kind = .function });
        }
        return start;
    }
};

test "a listing shows display text colored by candidate kind" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("us" ++ testKeys.tab ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = null, .complete = DisplayCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("us", try repl.readline());
    const written = output.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "users [table]") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b[38;5;31musage [function]\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b[38;5;31musage [function]") != null);
}

const many_names = blk: {
    @setEvalBranchQuota(100_000);
    var names: [query_items + 1][]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("name{d}", .{i});
    const final = names;
    break :blk final;
};

test "more than 100 candidates are listed only when the user says yes" {
    const allocator = std.testing.allocator;
    var yes_output: Io.Writer.Allocating = .init(allocator);
    defer yes_output.deinit();
    var yes_input: Io.Reader = .fixed("n" ++ testKeys.tab ++ testKeys.tab ++ "y" ++ testKeys.enter);
    var yes_names: TestCompleter = .{ .names = &many_names };
    const yes_cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &yes_input,
        .out = &yes_output.writer,
        .columns = 80,
        .completer = .{ .context = &yes_names, .complete = TestCompleter.complete },
    };
    var yes_repl = try Repl.init(allocator, &yes_cfg);
    defer yes_repl.deinit();
    try std.testing.expectEqualStrings("name", try yes_repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, yes_output.written(), "Display all 101 possibilities? (y or n)") != null);
    try std.testing.expect(std.mem.indexOf(u8, yes_output.written(), "name100") != null);

    var no_output: Io.Writer.Allocating = .init(allocator);
    defer no_output.deinit();
    var no_input: Io.Reader = .fixed("n" ++ testKeys.tab ++ testKeys.tab ++ "n" ++ testKeys.enter);
    var no_names: TestCompleter = .{ .names = &many_names };
    const no_cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &no_input,
        .out = &no_output.writer,
        .columns = 80,
        .completer = .{ .context = &no_names, .complete = TestCompleter.complete },
    };
    var no_repl = try Repl.init(allocator, &no_cfg);
    defer no_repl.deinit();
    try std.testing.expectEqualStrings("name", try no_repl.readline());
    try std.testing.expect(std.mem.indexOf(u8, no_output.written(), "Display all 101 possibilities? (y or n)") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_output.written(), "name100") == null);
}

test "tab with no candidates, or no completer, leaves the line alone" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x zz" ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{"people"} };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();
    try std.testing.expectEqualStrings("x zz", try repl.readline());

    try expectReadline("ab" ++ testKeys.tab ++ testKeys.enter, 80, "ab");
}

test "undo reverts a tab completion" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x pe" ++ testKeys.tab ++ testKeys.ctrl_underscore ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "people", "orders" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("x pe", try repl.readline());
}

test "tab extends the common prefix ignoring case, keeping the typed case" {
    const allocator = std.testing.allocator;
    var input: Io.Reader = .fixed("x ORD" ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "orders", "ordering" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("x ORDer", try repl.readline());
}

test "tab completes at the cursor and keeps the text after it" {
    const allocator = std.testing.allocator;
    // Five lefts put the cursor after "pe", so the word being completed is "pe".
    var input: Io.Reader = .fixed("pe rson" ++ testKeys.left ++ testKeys.left ++ testKeys.left ++ testKeys.left ++ testKeys.left ++ testKeys.tab ++ testKeys.enter);
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var names: TestCompleter = .{ .names = &.{ "people", "orders" } };
    const cfg: ReplConfig = .{
        .prompt = "> ",
        .in = &input,
        .out = &output.writer,
        .columns = 80,
        .completer = .{ .context = &names, .complete = TestCompleter.complete },
    };
    var repl = try Repl.init(allocator, &cfg);
    defer repl.deinit();

    try std.testing.expectEqualStrings("people rson", try repl.readline());
}
