"""`\\replicas N` under a pseudo-terminal.

Each fixture is a single server, so every attempt reaches the same backend: the
statement runs once and the other attempts are repeats. Sampling opens its own
connections, so the user's session keeps its connection ID and variables.
"""

import re
import time

from harness import ROOT_USER, TEST_DB, E2ETestCase, password_env

ENTER = "\r"
LABEL = r"\S+:\d+ \(server_id \d+\)"


def main_prompt(user, server, database=TEST_DB):
    return f"{user}@127.0.0.1:{server.port}/{database}> "


class ReplicasTests(E2ETestCase):
    def start(self, server):
        session = self.interactive(
            server.connect_args(ROOT_USER) + [TEST_DB], env=password_env(ROOT_USER)
        )
        session.expect("Welcome to thysql.")
        session.expect(main_prompt(ROOT_USER, server))
        return session

    def session_state(self, session, server):
        """Returns the main session's connection ID and @x, as text."""
        session.send("select connection_id() as cid, @x as x;" + ENTER)
        consumed = session.expect("1 row in set")
        session.expect(main_prompt(ROOT_USER, server))
        match = re.search(r"\|\s*(\d+)\s*\|\s*(\S+)\s*\|", consumed)
        self.assertIsNotNone(match, consumed)
        return match.groups()

    def test_replicas_runs_once_per_backend_and_keeps_the_session(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("set @x = 42;" + ENTER)
                session.expect("Query OK")
                session.expect(main_prompt(ROOT_USER, server))
                before = self.session_state(session, server)
                self.assertEqual(before[1], "42")

                # The pending statement is the one sampled. Each sample starts a fresh session.
                session.send("select @x is null as fresh_session" + ENTER)
                session.expect("    -> ")
                session.send("\\replicas 3" + ENTER)
                consumed = session.expect("3 attempts, 1 distinct replica, 2 repeats, 0 connection failures\n")
                session.expect(main_prompt(ROOT_USER, server))
                self.assertRegex(consumed, re.compile(r"\[1/3\] " + LABEL + r"\n"))
                self.assertRegex(consumed, re.compile(r"\[2/3\] " + LABEL + r" \(already seen on attempt 1\)\n"))
                self.assertRegex(consumed, re.compile(r"\[3/3\] " + LABEL + r" \(already seen on attempt 1\)\n"))
                self.assertEqual(consumed.count("1 row in set"), 1, consumed)
                self.assertRegex(consumed, re.compile(r"\|\s*1\s*\|"))
                self.assertNotIn("ERROR", consumed)

                self.assertEqual(self.session_state(session, server), before)

    def test_replicas_reports_a_query_error_once(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("select * from no_such_table;" + ENTER)
                session.expect("ERROR 1146")
                session.expect(main_prompt(ROOT_USER, server))
                # The last statement is used, even though it failed.
                session.send("\\replicas 2" + ENTER)
                consumed = session.expect(
                    "2 attempts, 1 distinct replica, 1 repeat, 0 connection failures, 1 query error\n"
                )
                session.expect(main_prompt(ROOT_USER, server))
                self.assertEqual(consumed.count("ERROR 1146"), 1, consumed)
                self.assertRegex(consumed, re.compile(r"\[2/2\] " + LABEL + r" \(already seen on attempt 1\)\n"))

    def test_replicas_needs_a_positive_count(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                for line in ["\\replicas 0", "\\replicas x"]:
                    session.send(line + ENTER)
                    session.expect("\\replicas takes a positive whole number of connection attempts")
                    session.expect(main_prompt(ROOT_USER, server))

    def test_ctrl_c_ends_sampling_and_keeps_the_session(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                session.send("set @x = 7;" + ENTER)
                session.expect("Query OK")
                session.expect(main_prompt(ROOT_USER, server))
                before = self.session_state(session, server)

                session.send("select sleep(30) as slept" + ENTER)
                session.expect("    -> ")
                started = time.monotonic()
                session.send("\\replicas 3" + ENTER)
                session.expect(re.compile(r"\[1/3\] " + LABEL + r"\n"))
                # Give the statement time to reach the server before Ctrl-C.
                time.sleep(1)
                session.send("\x03")
                consumed = session.expect(re.compile(r"Interrupted\. 1 of 3 attempts.*\n"), timeout=15)
                session.expect(main_prompt(ROOT_USER, server))
                self.assertLess(time.monotonic() - started, 20)
                self.assertNotIn("[2/3]", consumed)

                # KILL QUERY reached the backend, so the statement is not still running there.
                session.send(
                    "select count(*) as sleepers from information_schema.processlist"
                    " where info like 'select sleep(30)%';" + ENTER
                )
                consumed = session.expect("1 row in set")
                session.expect(main_prompt(ROOT_USER, server))
                self.assertRegex(consumed, re.compile(r"\|\s*0\s*\|"))

                self.assertEqual(self.session_state(session, server), before)
