"""PTY coverage for OSC 7577 program resume reports."""

import base64
import hashlib
import os
import pty
import re
import signal
import subprocess
import time

import harness
from harness import E2ETestCase, ROOT_PASSWORD, ROOT_USER, TEST_DB, run_thysql


TOKEN = "thysql-e2e-fake-token-0123456789"
OSC = re.compile(rb"\x1b\]7577;([^\x1b]*)\x1b\\")
ENTER = "\r"


def authenticated_reports(raw):
    """Returns parsed report bodies and argv after checking each protocol MAC."""
    reports = []
    for match in OSC.finditer(raw):
        body = match.group(1)
        without_mac, separator, mac = body.rpartition(b":mac=")
        if not separator:
            continue
        expected = hashlib.sha256(without_mac + b":" + TOKEN.encode()).hexdigest().encode()
        if mac != expected:
            raise AssertionError("invalid OSC 7577 MAC")
        report = {"body": body.decode("ascii")}
        argv_match = re.search(rb"(?:^|:)argv=([^:]*)", without_mac)
        if argv_match:
            report["argv"] = [base64.b64decode(arg) for arg in argv_match.group(1).split(b",")]
        reports.append(report)
    return reports


def command_value(argv, name):
    prefix = f"--{name}=".encode()
    return next((arg[len(prefix):].decode() for arg in argv if arg.startswith(prefix)), None)


class ProgramResumeTests(E2ETestCase):
    def connect_args(self, server, database=TEST_DB):
        socket_path = os.environ.get("THYSQL_RESUME_TEST_SOCKET")
        if socket_path:
            if database == TEST_DB:
                database = "resume_a"
            return ["--no-defaults", "--socket=" + socket_path, "--user=root", "--no-password", "--database=" + database]
        return [*server.connect_args(ROOT_USER), "--skip-ssl", database]

    def connect_env(self, *, token=True):
        run_env = {} if os.environ.get("THYSQL_RESUME_TEST_SOCKET") else harness.password_env(ROOT_USER)
        if token:
            run_env["OSC7577_TOKEN"] = TOKEN
        return run_env

    def start(self, server, database=TEST_DB, *, token=True, extra=(), env=None):
        run_env = self.connect_env(token=token)
        run_env.update(env or {})
        return self.interactive([*self.connect_args(server, database), *extra], env=run_env)

    def last_report(self, session, previous=0):
        reports = authenticated_reports(session.raw)
        self.assertGreater(len(reports), previous, session.raw_text())
        return reports[-1]

    def expect_prompt(self, session):
        return session.expect(re.compile(r"(?:root@[^>]*|\[[^]]+\][^>]*)> "))

    def test_startup_use_failed_switch_and_explicit_clears(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server)
                self.expect_prompt(session)
                first = self.last_report(session)
                self.assertIsNotNone(command_value(first["argv"], "database"))

                count = len(authenticated_reports(session.raw))
                session.send("/* USE must be ignored here */ USE information_schema;" + ENTER)
                session.expect("Query OK")
                self.expect_prompt(session)
                changed = self.last_report(session, count)
                self.assertEqual(command_value(changed["argv"], "database"), "information_schema")

                count = len(authenticated_reports(session.raw))
                session.send("USE thysql_resume_missing_database;" + ENTER)
                session.expect(re.compile(r"Unknown database|doesn't exist"))
                self.expect_prompt(session)
                failed_use = self.last_report(session, count)
                self.assertEqual(command_value(failed_use["argv"], "database"), "information_schema")

                os.makedirs(os.path.join(self.home, ".config", "thysql", "connections"), exist_ok=True)
                with open(os.path.join(self.home, ".config", "thysql", "connections", "resume-test"), "w") as handle:
                    if os.environ.get("THYSQL_RESUME_TEST_SOCKET"):
                        handle.write(f"socket = {os.environ['THYSQL_RESUME_TEST_SOCKET']}\nuser = root\ndatabase = resume_b\nno-password = true\n")
                    else:
                        handle.write(f"host = 127.0.0.1\nport = {server.port}\nuser = root\ndatabase = information_schema\npassword\n")

                count = len(authenticated_reports(session.raw))
                session.send("\\C resume-test" + ENTER)
                if not os.environ.get("THYSQL_RESUME_TEST_SOCKET"):
                    session.expect("Enter password:")
                    session.send(ROOT_PASSWORD + ENTER)
                session.expect("Connected to \"resume-test\".")
                self.expect_prompt(session)
                switched = self.last_report(session, count)
                self.assertEqual(command_value(switched["argv"], "connection"), "resume-test")
                self.assertEqual(command_value(switched["argv"], "database"), "resume_b" if os.environ.get("THYSQL_RESUME_TEST_SOCKET") else "information_schema")

                count = len(authenticated_reports(session.raw))
                session.send("\\C missing-resume-target" + ENTER)
                session.expect("no connection named \"missing-resume-target\"")
                self.expect_prompt(session)
                retained = self.last_report(session)
                self.assertGreaterEqual(len(authenticated_reports(session.raw)), count)
                self.assertEqual(command_value(retained["argv"], "connection"), "resume-test")

                session.send("quit" + ENTER)
                session.wait_exit()
                self.assertIn("clear=1", authenticated_reports(session.raw)[-1]["body"])

    def test_report_command_reconnects_to_same_target_after_environment_changes(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                session = self.start(server, "information_schema")
                self.expect_prompt(session)
                report = self.last_report(session)
                argv = report["argv"]
                self.assertNotIn(TOKEN.encode(), b"\0".join(argv))
                changed_env = {"MYSQL_HOST": "127.0.0.99", "MYSQL_TCP_PORT": "1", "MYSQL_PWD": "wrong-password"}
                rerun = self.interactive(argv[1:], env={**changed_env, "HOME": self.home})
                if b"--password" in b"\0".join(argv):
                    rerun.expect("Enter password:")
                    rerun.send(ROOT_PASSWORD + ENTER)
                self.expect_prompt(rerun)
                rerun.send("SELECT DATABASE();" + ENTER)
                rerun.expect("information_schema")
                self.expect_prompt(rerun)
                rerun.send("quit" + ENTER)
                self.assertEqual(rerun.wait_exit(), 0)
                session.send("quit" + ENTER)
                session.wait_exit()

    def test_ctrl_d_clears_but_hup_term_retain_and_sigcont_refreshes(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                eof_session = self.start(server)
                self.expect_prompt(eof_session)
                eof_session.send("\x04")
                eof_session.wait_exit()
                self.assertIn("clear=1", authenticated_reports(eof_session.raw)[-1]["body"])

                for signum in (signal.SIGHUP, signal.SIGTERM):
                    session = self.start(server)
                    self.expect_prompt(session)
                    os.kill(session.pid, signum)
                    session.wait_exit()
                    self.assertTrue(authenticated_reports(session.raw))
                    self.assertTrue(all("clear=1" not in report["body"] for report in authenticated_reports(session.raw)))

                resumed = self.start(server)
                self.expect_prompt(resumed)
                before = len(authenticated_reports(resumed.raw))
                os.kill(resumed.pid, signal.SIGSTOP)
                os.waitpid(resumed.pid, os.WUNTRACED)
                os.kill(resumed.pid, signal.SIGCONT)
                deadline = time.monotonic() + 3
                while len(authenticated_reports(resumed.raw)) <= before and time.monotonic() < deadline:
                    resumed._read_some(0.1)
                self.assertGreater(len(authenticated_reports(resumed.raw)), before)
                resumed.send("quit" + ENTER)
                resumed.wait_exit()

    def test_reports_require_fake_token_interactive_terminal_and_exclude_tee(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                plain = self.start(server, token=False)
                self.expect_prompt(plain)
                self.assertEqual(authenticated_reports(plain.raw), [])
                plain.send("quit" + ENTER)
                plain.wait_exit()

                batch = run_thysql([*self.connect_args(server), "--execute=SELECT 1"], env=self.connect_env())
                self.assertEqual(batch.returncode, 0, batch.stdout + batch.stderr)
                self.assertNotIn(b"\x1b]7577;", batch.stdout_bytes)
                self.assertNotIn("\x1b]7577;", batch.stderr)

                output_path = os.path.join(self.home, "redirected-stdout.log")
                terminal_fd, input_fd = pty.openpty()
                try:
                    with open(output_path, "wb") as output:
                        process = subprocess.Popen(
                            [harness.BINARY, *self.connect_args(server)],
                            stdin=input_fd, stdout=output, stderr=input_fd,
                            cwd=self.home,
                            env=harness.base_env(self.home, self.connect_env()),
                        )
                        try:
                            deadline = time.monotonic() + 10
                            while time.monotonic() < deadline:
                                with open(output_path, "rb") as handle:
                                    if re.search(rb"root@[^\n]*> ", handle.read()):
                                        break
                                self.assertIsNone(process.poll(), "redirected session exited before its prompt")
                                time.sleep(0.02)
                            else:
                                self.fail("redirected session never reached its prompt")
                            os.write(terminal_fd, b"\x04")
                            self.assertEqual(process.wait(timeout=10), 0)
                        finally:
                            if process.poll() is None:
                                process.kill()
                                process.wait()
                finally:
                    os.close(input_fd)
                    os.close(terminal_fd)
                with open(output_path, "rb") as handle:
                    self.assertNotIn(b"\x1b]7577;", handle.read())

                tee_path = os.path.join(self.home, "resume-tee.log")
                tee = self.start(server, extra=["--tee=" + tee_path])
                self.expect_prompt(tee)
                self.assertGreater(len(authenticated_reports(tee.raw)), 0)
                tee.send("SELECT 1;" + ENTER)
                tee.expect("1 row in set")
                self.expect_prompt(tee)
                tee.send("quit" + ENTER)
                tee.wait_exit()
                with open(tee_path, "rb") as handle:
                    self.assertNotIn(b"\x1b]7577;", handle.read())

    def test_saved_connection_refreshes_auth_helper_context(self):
        for server in self.each_server():
            with self.subTest(server=server.name):
                socket_path = os.environ.get("THYSQL_RESUME_TEST_SOCKET")
                host = "localhost" if socket_path else "127.0.0.1"
                log_path = os.path.join(self.home, "auth-context.log")
                helper = os.path.join(self.home, "auth-helper.sh")
                with open(helper, "w") as handle:
                    handle.write(r"""#!/bin/sh
test -z "$OSC7577_TOKEN" || exit 64
printf '%s|%s|%s|%s|%s\n' "$THYSQL_REASON" "$THYSQL_HOST" "$THYSQL_USER" "$THYSQL_DATABASE" "$THYSQL_CONNECTION" >> "$THYSQL_RESUME_LOG"
printf '{"password":"%s"}\n' "$THYSQL_RESUME_PASSWORD"
""")
                os.chmod(helper, 0o755)

                os.makedirs(os.path.join(self.home, ".config", "thysql", "connections"), exist_ok=True)
                with open(os.path.join(self.home, ".config", "thysql", "connections", "auth-resume"), "w") as handle:
                    transport = f"socket = {socket_path}" if socket_path else f"port = {server.port}"
                    handle.write(f"host = {host}\n{transport}\nuser = root\ndatabase = information_schema\nauth-command = {helper}\n")

                helper_env = {"THYSQL_RESUME_LOG": log_path, "THYSQL_RESUME_PASSWORD": "" if socket_path else ROOT_PASSWORD}
                session = self.start(server, env=helper_env)
                self.expect_prompt(session)
                session.send("\\C auth-resume" + ENTER)
                session.expect('Connected to "auth-resume".')
                self.expect_prompt(session)
                expected_context = f"connect|{host}|root|information_schema|auth-resume"
                with open(log_path) as handle:
                    self.assertEqual(handle.read().splitlines(), [expected_context])

                report = self.last_report(session)
                self.assertEqual(command_value(report["argv"], "connection"), "auth-resume")
                self.assertIn(helper.encode(), b"\0".join(report["argv"]))
                resumed = self.interactive(report["argv"][1:], env={
                    **helper_env, "OSC7577_TOKEN": TOKEN,
                    "MYSQL_HOST": "wrong-host", "MYSQL_PWD": "wrong-password",
                })
                self.expect_prompt(resumed)
                with open(log_path) as handle:
                    self.assertEqual(handle.read().splitlines(), [expected_context, expected_context])
                self.assertEqual(command_value(self.last_report(resumed)["argv"], "database"), "information_schema")
                resumed.send("quit" + ENTER)
                self.assertEqual(resumed.wait_exit(), 0)
                session.send("quit" + ENTER)
                self.assertEqual(session.wait_exit(), 0)
