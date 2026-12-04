"""\\f puts the formatted statement in the line editor, and the syntax error of a statement too
wide for the terminal is drawn on the formatted statement, under a pseudo-terminal.

Keys: Enter is "\r", Backspace is "\x7f" and Ctrl-C is "\x03".
"""

import re
import unicodedata

from harness import ROOT_USER, TEST_DB, E2ETestCase, password_env

ENTER = "\r"
BACKSPACE = "\x7f"
CTRL_C = "\x03"

# A one-line SELECT wider than the 160-column pty, with a doubled `=`. Wide characters come
# before the error.
MALFORMED = (
    "select id, name, nickname, note, concat(name, ' / ', coalesce(nickname, '-')) as label, "
    "length(note) as note_length, upper(name) as shouted from people "
    "where name = '東京 ✓' and id = = 2 order by id"
)


def main_prompt(server, user=ROOT_USER, database=TEST_DB):
    return f"{user}@127.0.0.1:{server.port}/{database}> "


def display_width(text):
    return sum(2 if unicodedata.east_asian_width(char) in "WF" else 1 for char in text)


def text_at_column(line, column):
    """The rest of `line` from display column `column`."""
    width = 0
    for index, char in enumerate(line):
        if width == column:
            return line[index:]
        width += display_width(char)
    return ""


class FormatTests(E2ETestCase):
    def start(self, server, args=()):
        session = self.interactive(
            server.connect_args(ROOT_USER) + list(args) + [TEST_DB], env=password_env(ROOT_USER)
        )
        session.expect("Welcome to thysql.")
        session.expect(main_prompt(server))
        return session

    def quit(self, session, server, prompt_seen=False):
        if not prompt_seen:
            session.expect(main_prompt(server))
        session.send("\x04")
        self.assertEqual(session.wait_exit(), 0)

    def test_format_a_pending_statement_then_edit_and_run_it(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("select id, name from people where id = 1" + ENTER)
                session.expect("    -> ")
                session.send("\\f" + ENTER)
                # The formatted statement is back at the main prompt, and nothing ran.
                shown = session.expect(main_prompt(server) + "select id, name\nfrom people\nwhere id = 1")
                self.assertNotIn("row in set", shown)
                # Change 1 to 3, end the statement and submit it once.
                session.send(BACKSPACE + "3;" + ENTER)
                result = session.expect("1 row in set")
                self.assertRegex(result, r"\|\s*3\s*\|\s*bob\s*\|")
                self.assertNotIn("alice", result)
                self.quit(session, server)

    def test_format_a_failed_statement_then_repair_it(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("select id, name from people where id < 3 order by nam;" + ENTER)
                session.expect("ERROR 1054")
                session.expect(main_prompt(server))
                session.send("\\f" + ENTER)
                # A recalled statement gets its delimiter back, with the cursor after it.
                session.expect(main_prompt(server) + "select id, name\nfrom people\nwhere id < 3\norder by nam;")
                session.send(BACKSPACE + "e desc;" + ENTER)
                result = session.expect("2 rows in set")
                self.assertNotIn("ERROR", result)
                self.assertRegex(result, r"\|\s*2\s*\|[^\n]*\n\|\s*1\s*\|\s*alice\s*\|")
                self.quit(session, server)

    def test_format_a_vertical_statement_and_rerun_it_with_enter(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("select name from people where id = 1\\G" + ENTER)
                session.expect("1 row in set")
                session.expect(main_prompt(server))
                session.send("\\f" + ENTER)
                session.expect(main_prompt(server) + "select name\nfrom people\nwhere id = 1\\G")
                session.send(ENTER)
                result = session.expect("1 row in set")
                self.assertRegex(result, r"name: alice")
                self.quit(session, server)

    def test_cancel_a_formatted_edit(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("select name from people" + ENTER)
                session.expect("    -> ")
                session.send("where id = 1" + ENTER)
                session.expect("    -> ")
                session.send("\\f" + ENTER)
                session.expect(main_prompt(server) + "select name\nfrom people\nwhere id = 1")
                session.send(CTRL_C)
                # The edit is dropped, nothing ran, and the next prompt is the main one.
                dropped = session.expect("^C\n" + main_prompt(server))
                self.assertNotIn("row in set", dropped)
                session.send("select 42 as answer;" + ENTER)
                result = session.expect("1 row in set")
                self.assertNotIn("ERROR", result)
                self.assertNotIn("alice", result)
                self.assertRegex(result, r"\|\s*42\s*\|")
                self.quit(session, server)

    def test_syntax_error_caret_follows_the_token_into_the_formatted_statement(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send(MALFORMED + ";" + ENTER)
                # The server's message comes first, as it was sent.
                session.expect(re.compile(r"ERROR 1064 \(42000\): You have an error in your SQL syntax[^\n]*\n"))
                # Then the snippet, on the formatted statement: the WHERE clause is its third line.
                session.expect(" --> query:3:")
                shown = session.expect(main_prompt(server))
                lines = shown.split("\n")
                caret_index = next(i for i, line in enumerate(lines) if "| " in line and "^" in line)
                source, caret = lines[caret_index - 1], lines[caret_index]
                self.assertEqual(source, "3 | where name = '東京 ✓' and id = = 2", shown)
                # Both rows have the gutter `|` at the same place; the text starts two columns on.
                text_start = caret.index("|") + 2
                column = caret.index("^") - text_start
                self.assertTrue(caret[caret.index("^") + 1 :].startswith(" "), shown)
                # The caret is under the second `=`, past the wide characters.
                self.assertEqual(text_at_column(source[source.index("|") + 2 :], column), "= 2", shown)
                self.quit(session, server, prompt_seen=True)

    def test_no_parser_prints_only_the_server_error(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server, ["--no-parser"])
                session.send(MALFORMED + ";" + ENTER)
                session.expect("ERROR 1064 (42000)")
                shown = session.expect(main_prompt(server))
                self.assertNotIn("-->", shown)
                self.assertNotIn("^", shown)
                self.quit(session, server, prompt_seen=True)
