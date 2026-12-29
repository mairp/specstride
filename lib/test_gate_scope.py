"""The CPU-quota scope a gate command runs in: a name unique to one invocation,
and a scope that is stopped when its command times out.

The regression of 2026-12-29 (agentflow 006): a full-suite pytest left two
vite dev servers behind, its `specstride-gate-<id>.scope` stayed loaded for 17
minutes because `--collect` waits for every process of the cgroup, and the next
start of that same cumulative command failed with "Failed to start transient
scope unit: Unit … was already loaded or has a fragment file." — a gate whose
every other command was green was rejected on the engine's own unit name.
"""
import os
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import verification_plan  # noqa: E402

COMMAND = {
    "id": "CMD-2446bbe56a2a9bc1ae65",
    "executable": "/bin/true",
    "args": [],
    "cwd": "/",
    "timeoutSec": 5,
    "kind": "test",
}


def _completed():
    return mock.Mock(returncode=0, stdout="", stderr="")


class ScopeNameTests(unittest.TestCase):
    def test_the_same_command_never_reuses_a_scope_name(self):
        first = verification_plan._scope_unit_name(COMMAND["id"])
        second = verification_plan._scope_unit_name(COMMAND["id"])
        self.assertNotEqual(first, second)
        prefix = "specstride-gate-%s-%d-" % (COMMAND["id"][-12:], os.getpid())
        self.assertTrue(first.startswith(prefix), first)
        self.assertTrue(second.startswith(prefix), second)
        # systemd unit names: letters, digits, and a few separators.
        for name in (first, second):
            self.assertRegex(name, r"^[A-Za-z0-9:_.\\-]+$")


class ExecuteCommandScopeTests(unittest.TestCase):
    def test_the_wrap_names_a_scope_unique_to_the_invocation(self):
        with mock.patch.object(verification_plan, "_systemd_scope_works",
                               return_value=True), \
             mock.patch.object(verification_plan.subprocess, "run",
                               return_value=_completed()) as run:
            verification_plan._execute_command(dict(COMMAND))
            verification_plan._execute_command(dict(COMMAND))
        argvs = [call.args[0] for call in run.call_args_list
                 if call.args[0][0] == "systemd-run"]
        self.assertEqual(len(argvs), 2)
        for argv in argvs:
            self.assertEqual(argv[0], "systemd-run")
            self.assertIn("--collect", argv)
        units = [argv[argv.index("--unit") + 1] for argv in argvs]
        self.assertNotEqual(units[0], units[1])

    def test_a_timed_out_command_stops_its_scope(self):
        started = {}

        def fake_run(argv, **kwargs):
            if argv[0] == "systemd-run":
                started["unit"] = argv[argv.index("--unit") + 1]
                raise subprocess.TimeoutExpired(argv, kwargs.get("timeout"))
            return _completed()

        with mock.patch.object(verification_plan, "_systemd_scope_works",
                               return_value=True), \
             mock.patch.object(verification_plan.subprocess, "run",
                               side_effect=fake_run) as run:
            record = verification_plan._execute_command(dict(COMMAND))
        self.assertEqual(record["signal"], "TIMEOUT")
        self.assertFalse(record["passed"])
        stops = [call.args[0] for call in run.call_args_list
                 if call.args[0][:2] == ["systemctl", "stop"]]
        self.assertEqual(len(stops), 1, run.call_args_list)
        self.assertEqual(stops[0][2], started["unit"])

    def test_a_completed_command_stops_its_scope_too(self):
        # A command that exits 0 may still leave a child behind (a test's dev
        # server); with --collect the scope then stays loaded until that child
        # dies. The scope is stopped once the command has returned, so no gate
        # command leaks processes into the next one.
        started = {}

        def fake_run(argv, **kwargs):
            if argv[0] == "systemd-run":
                started["unit"] = argv[argv.index("--unit") + 1]
            return _completed()

        with mock.patch.object(verification_plan, "_systemd_scope_works",
                               return_value=True), \
             mock.patch.object(verification_plan.subprocess, "run",
                               side_effect=fake_run) as run:
            record = verification_plan._execute_command(dict(COMMAND))
        self.assertTrue(record["passed"])
        stops = [call.args[0] for call in run.call_args_list
                 if call.args[0][:2] == ["systemctl", "stop"]]
        self.assertEqual(stops, [["systemctl", "stop", started["unit"]]])

    def test_an_unstoppable_scope_never_fails_the_gate_record(self):
        def fake_run(argv, **kwargs):
            if argv[0] == "systemd-run":
                raise subprocess.TimeoutExpired(argv, kwargs.get("timeout"))
            raise OSError("systemctl: not found")

        with mock.patch.object(verification_plan, "_systemd_scope_works",
                               return_value=True), \
             mock.patch.object(verification_plan.subprocess, "run",
                               side_effect=fake_run):
            record = verification_plan._execute_command(dict(COMMAND))
        self.assertEqual(record["signal"], "TIMEOUT")

    def test_without_the_wrap_nothing_is_stopped(self):
        with mock.patch.object(verification_plan, "_systemd_scope_works",
                               return_value=False), \
             mock.patch.object(verification_plan.subprocess, "run",
                               return_value=_completed()) as run:
            verification_plan._execute_command(dict(COMMAND))
        argv = run.call_args_list[0].args[0]
        self.assertEqual(argv, [COMMAND["executable"]])


if __name__ == "__main__":
    unittest.main()
