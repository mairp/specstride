#!/usr/bin/env python3
"""The run lock's owner record (.specstride/lock) and its lifecycle.

The orchestrator writes one JSON line {pid, starttime, run_id, host, started}
into the flocked lock file and removes the file on exit, after run_end/run_stop.
Readers (specstride status, the dsh kanban) classify a lock with
specstride_lock_state: live / dead / foreign / legacy / absent.

The run-level cases drive the real orchestrator with a fake Prime Agent (the
hermetic injection point test_specstride_state_dir.py uses): no model, network
or credential is touched.
"""
import fcntl
import json
import os
import signal
import socket
import stat
import subprocess
import sys
import time

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
LIB = os.path.join(ROOT, "specstride-lib.sh")
sys.path.insert(0, HERE)
import specstride_env  # noqa: E402
ORCHESTRATOR = os.path.join(ROOT, "orchestrator.sh")

SPEC = """# Run lock regression

## Phase 1 — Only phase
### Acceptance criteria
- [ ] Create a durable phase-one result artifact
"""

# Plays both roles. As the proposer it optionally waits for a release file, so a
# test can observe the run while it holds the lock.
FAKE_PRIME = r"""#!/bin/bash
prompt="$(cat)"
if [[ " $* " == *" --no-tools "* ]]; then
  nonce="$(printf '%s\n' "$prompt" \
    | grep -oE "VERDICT [0-9a-f]{16}: APPROVED" | head -1 | awk '{print $2}' | tr -d ':')"
  printf 'Criterion review complete.\nVERDICT %s: APPROVED\n' "$nonce"
else
  if [[ -n "${HOLD_FILE:-}" ]]; then
    : > "$HOLD_FILE.started"
    for _ in $(seq 1 600); do [[ -e "$HOLD_FILE" ]] && break; sleep 0.1; done
  fi
  rel="$(printf '%s\n' "$prompt" \
    | grep -oE '\.specstride/features/[^ ]*/gates/GATE[0-9]+-EVIDENCE\.md' | head -1)"
  mkdir -p "$(dirname "$WORKDIR_ABS/$rel")"
  printf '# Evidence\nPhase work complete.\n' > "$WORKDIR_ABS/$rel"
fi
"""


def clean_env():
    # specstride_env holds both prefixes (the legacy one stays out of this file).
    prefixes = (specstride_env.ENV_PREFIX, specstride_env.LEGACY_ENV_PREFIX)
    return {k: v for k, v in os.environ.items() if not k.startswith(prefixes)}


def bash(script, **kw):
    return subprocess.run(["bash", "-c", '. "%s"; %s' % (LIB, script)],
                          capture_output=True, text=True, env=clean_env(),
                          timeout=30, **kw)


def lock_state(path):
    p = bash('specstride_lock_state "%s"' % path)
    assert p.returncode == 0, p.stderr
    return p.stdout.strip()


def starttime(pid):
    with open("/proc/%d/stat" % pid) as fh:
        return fh.read().rsplit(") ", 1)[1].split()[19]


def record(pid, st, host=None, run_id="20261215-000000-1"):
    return json.dumps({"pid": pid, "starttime": st, "run_id": run_id,
                       "host": host or socket.gethostname(),
                       "started": "2026-12-15T00:00:00+00:00"}) + "\n"


# ── the helpers ──────────────────────────────────────────────────────────────
def test_proc_starttime_is_stat_field_22():
    p = bash("specstride_proc_starttime $$; awk '{print $22}' /proc/$$/stat")
    a, b = p.stdout.split()
    assert a == b and a.isdigit()


def test_proc_starttime_unknown_pid_fails():
    assert bash("specstride_proc_starttime 999999999").returncode == 1


def test_owner_json_shape():
    p = bash('specstride_lock_owner_json "run-1" $$; echo "$$"')
    line, pid = p.stdout.splitlines()
    o = json.loads(line)
    assert set(o) == {"pid", "starttime", "run_id", "host", "started"}
    assert o["pid"] == int(pid) and o["run_id"] == "run-1"
    assert isinstance(o["starttime"], int)


# ── classification: live / dead / legacy / foreign / absent ─────────────────
def test_state_absent(tmp_path):
    assert lock_state(tmp_path / "lock") == "absent"


def test_state_live(tmp_path):
    proc = subprocess.Popen(["sleep", "30"])
    try:
        (tmp_path / "lock").write_text(record(proc.pid, int(starttime(proc.pid))))
        assert lock_state(tmp_path / "lock") == "live"
    finally:
        proc.kill(); proc.wait()


def test_state_dead_pid_gone(tmp_path):
    proc = subprocess.Popen(["true"]); proc.wait()
    (tmp_path / "lock").write_text(record(proc.pid, 12345))
    assert lock_state(tmp_path / "lock") == "dead"


def test_state_dead_pid_reused(tmp_path):
    # this pid is alive, but the recorded starttime is not its own: a reused pid
    pid = os.getpid()
    (tmp_path / "lock").write_text(record(pid, int(starttime(pid)) + 1))
    assert lock_state(tmp_path / "lock") == "dead"


@pytest.mark.parametrize("content", ["20261110-101010-4242 2026-11-10T10:10:10+04:00\n", "", "{broken"])
def test_state_legacy(tmp_path, content):
    (tmp_path / "lock").write_text(content)
    assert lock_state(tmp_path / "lock") == "legacy"


def test_state_foreign_host(tmp_path):
    (tmp_path / "lock").write_text(record(os.getpid(), 1, host="some-other-host.invalid"))
    assert lock_state(tmp_path / "lock") == "foreign"


# ── lifecycle through the real orchestrator ──────────────────────────────────
def start_orchestrator(tmp_path, workdir, hold=None):
    spec = tmp_path / "spec.md"
    spec.write_text(SPEC)
    fake = tmp_path / "fake-prime-agent"
    fake.write_text(FAKE_PRIME)
    fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
    env = clean_env()
    env.update({
        "SPECSTRIDE_PRIME_AGENT_BIN": str(fake),
        "WORKDIR_ABS": str(workdir),
        "SPECSTRIDE_AGENT_STREAM": "false",
        "SPECSTRIDE_GIT_COMMITS": "off",
    })
    if hold:
        env["HOLD_FILE"] = str(hold)
    argv = ["/usr/bin/bash", ORCHESTRATOR, "--workdir", str(workdir),
            "--specs", str(spec), "--proposer", "prime", "--critic", "prime",
            "--verification", "off", "--max-iter", "1", "--feature", "rl",
            "--no-live"]
    return subprocess.Popen(argv, cwd=str(workdir), env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def wait_for(pred, timeout=60):
    end = time.time() + timeout
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.1)
    return False


def last_event(workdir):
    ev = workdir / ".specstride" / "events.jsonl"
    names = [json.loads(l).get("event") for l in ev.read_text().splitlines() if l.strip()]
    return names


def test_lock_record_while_running_and_removed_after_run_end(tmp_path):
    wd = tmp_path / "work"; wd.mkdir()
    hold = tmp_path / "release"
    proc = start_orchestrator(tmp_path, wd, hold=hold)
    lock = wd / ".specstride" / "lock"
    try:
        assert wait_for(lambda: (tmp_path / "release.started").exists()), "proposer never started"
        o = json.loads(lock.read_text())
        assert o["pid"] == proc.pid
        assert str(o["starttime"]) == starttime(proc.pid)
        assert o["host"] and o["run_id"].endswith("-%d" % proc.pid)
        assert lock_state(lock) == "live"
        hold.touch()
        out, err = proc.communicate(timeout=180)
    finally:
        if proc.poll() is None:
            proc.kill(); proc.wait()
    assert proc.returncode == 0, out[-2000:] + err[-2000:]
    assert "run_end" in last_event(wd)
    assert not lock.exists()


def test_sigterm_removes_the_lock(tmp_path):
    wd = tmp_path / "work"; wd.mkdir()
    hold = tmp_path / "release"
    proc = start_orchestrator(tmp_path, wd, hold=hold)
    lock = wd / ".specstride" / "lock"
    try:
        assert wait_for(lambda: (tmp_path / "release.started").exists()), "proposer never started"
        assert lock_state(lock) == "live"
        proc.send_signal(signal.SIGTERM)
        hold.touch()          # let the fake proposer finish so nothing lingers
        proc.communicate(timeout=60)
    finally:
        if proc.poll() is None:
            proc.kill(); proc.wait()
    assert not lock.exists()


def test_sigkill_leaves_a_dead_lock(tmp_path):
    wd = tmp_path / "work"; wd.mkdir()
    hold = tmp_path / "release"
    proc = start_orchestrator(tmp_path, wd, hold=hold)
    lock = wd / ".specstride" / "lock"
    try:
        assert wait_for(lambda: (tmp_path / "release.started").exists()), "proposer never started"
        proc.kill(); proc.wait()
    finally:
        hold.touch()
    assert wait_for(lambda: lock_state(lock) == "dead", timeout=10)
    assert "run_end" not in last_event(wd)


def test_losing_launch_keeps_the_owner_record(tmp_path):
    wd = tmp_path / "work"; (wd / ".specstride").mkdir(parents=True)
    lock = wd / ".specstride" / "lock"
    owner = record(os.getpid(), int(starttime(os.getpid())), run_id="holder")
    lock.write_text(owner)
    with open(lock, "r+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        proc = start_orchestrator(tmp_path, wd)
        out, err = proc.communicate(timeout=60)
    assert proc.returncode == 5, out[-2000:] + err[-2000:]
    assert "another run holds the lock" in err
    assert lock.read_text() == owner          # not truncated by the loser


def test_legacy_lock_file_is_taken_over(tmp_path):
    # A leftover pre-JSON lock (no holder) must not block a new run; the run
    # rewrites it as JSON and removes it at the end.
    wd = tmp_path / "work"; (wd / ".specstride").mkdir(parents=True)
    lock = wd / ".specstride" / "lock"
    lock.write_text("20261110-101010-4242 2026-11-10T10:10:10+04:00\n")
    proc = start_orchestrator(tmp_path, wd)
    out, err = proc.communicate(timeout=180)
    assert proc.returncode == 0, out[-2000:] + err[-2000:]
    assert not lock.exists()
