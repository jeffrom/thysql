"""`\\watch`: polling a statement under a pseudo-terminal, and Ctrl-C while it runs.

Each test makes its own scratch table, so updates from another connection do not touch the
shared fixtures.
"""

import contextlib
import re
import time

from harness import ROOT_PASSWORD, ROOT_USER, TEST_DB, E2ETestCase, password_env, run_thysql

ENTER = "\r"
CTRL_C = "\x03"


def main_prompt(server):
    return f"{ROOT_USER}@127.0.0.1:{server.port}/{TEST_DB}> "


def root_sql(server, sql):
    """Runs `sql` as root on a separate connection."""
    result = run_thysql(
        server.connect_args(ROOT_USER) + [TEST_DB],
        stdin=sql,
        env={"MYSQL_PWD": ROOT_PASSWORD},
    )
    if result.returncode != 0:
        raise AssertionError(result.stdout + result.stderr)


def output_for(session, seconds):
    """Everything the session prints in the next `seconds`."""
    with contextlib.suppress(AssertionError):
        session.expect("\x00 not printed \x00", timeout=seconds)
    text = session.buffer
    session.buffer = ""
    return text


class WatchTests(E2ETestCase):
    def start(self, server):
        session = self.interactive(server.connect_args(ROOT_USER) + [TEST_DB], env=password_env(ROOT_USER))
        session.expect("Welcome to thysql.")
        session.expect(main_prompt(server))
        return session

    def assert_prompt_works(self, session, server):
        """Waits for the prompt, checks that a query runs there, and returns what came before it."""
        before = session.expect(main_prompt(server), timeout=5)
        session.send("select 42 as answer;" + ENTER)
        consumed = session.expect("1 row in set")
        self.assertRegex(consumed, r"\|\s*42\s*\|")
        session.expect(main_prompt(server))
        return before

    def test_watch_shows_only_changes(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                root_sql(
                    server,
                    "drop table if exists watch_items;"
                    "create table watch_items (id int primary key, label varchar(20));"
                    "insert into watch_items values (1, 'alpha'), (2, 'beta');",
                )
                session = self.start(server)
                session.send("select id, label from watch_items order by id" + ENTER)
                session.expect("    -> ")
                session.send("\\watch 0.3" + ENTER)
                first = session.expect(re.compile(r"2 rows in set \([0-9.]+ sec\)"))
                self.assertRegex(first, r"\|\s*2\s*\|\s*beta\s*\|")

                # Unchanged polls print nothing at all.
                self.assertEqual(output_for(session, 1.5).strip(), "")

                root_sql(server, "update watch_items set label = 'gamma' where id = 2;")
                changed = output_for(session, 2)
                self.assertEqual(changed.count("rows in set"), 1, changed)
                self.assertRegex(changed, r"\|\s*1\s*\|\s*alpha\s*\|")
                self.assertRegex(changed, r"\|\s*2\s*\|\s*gamma\s*\|")

                # Rows to no rows is a change too.
                root_sql(server, "delete from watch_items;")
                emptied = output_for(session, 2)
                self.assertEqual(emptied.count("Empty set"), 1, emptied)

                session.send(CTRL_C)
                self.assert_prompt_works(session, server)

    def test_ctrl_c_ends_a_long_wait(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("select 7 as seven;" + ENTER)
                session.expect("1 row in set")
                session.expect(main_prompt(server))
                session.send("\\watch 60" + ENTER)
                session.expect("1 row in set")
                output_for(session, 0.5)
                started = time.monotonic()
                session.send(CTRL_C)
                self.assert_prompt_works(session, server)
                self.assertLess(time.monotonic() - started, 10)

    def test_ctrl_c_ends_a_running_poll(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("select sleep(30) as slept" + ENTER)
                session.expect("    -> ")
                session.send("\\watch 1" + ENTER)
                output_for(session, 1)
                started = time.monotonic()
                session.send(CTRL_C)
                # The poll ends with the error the interrupted query gives, and the next
                # statement works, after a reconnect when the error dropped the connection.
                before = self.assert_prompt_works(session, server)
                self.assertLess(time.monotonic() - started, 10)
                # The killed poll is not shown.
                self.assertNotIn("slept", before)
