#!/usr/bin/env python3
"""`--set KEY=VALUE` on the launch paths reaches the engine as a SPECSTRIDE_* knob.

The CLI documents `--set KEY=VALUE` (repeatable), but orchestrator.sh reads its knobs
from SPECSTRIDE_* variables and refuses arguments it does not know, so a forwarded
pair failed the launch with "unknown arg: --set" (exit 3). These tests pin the mapping
in specstride-lib.sh and the three launch paths of the front door (run/start, bare
flag, resume): pairs become exported variables, everything else is forwarded, and a
malformed or unknown key is refused by name before anything is launched.
"""
import os
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
LIB_SH = os.path.join(ROOT, "specstride-lib.sh")
SPECSTRIDE = os.path.join(ROOT, "specstride")


def bash(script, **kw):
    return subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                          timeout=60, **kw)


def test_pairs_become_engine_knobs_and_leave_the_passthrough():
    p = bash(
        f'. "{LIB_SH}"; specstride_absorb_set_flags --set PROPOSER_TIMEOUT=3600 '
        '--set=max_rejects=7 --set critic.timeout=900 -w . --feature f '
        '|| echo "rc=$?"; '
        'printf "PASSTHRU=%s\\n" "${SPECSTRIDE_SET_PASSTHRU[*]}"; '
        'printf "PT=%s MR=%s CT=%s\\n" "$SPECSTRIDE_PROPOSER_TIMEOUT" '
        '"$SPECSTRIDE_MAX_REJECTS" "$SPECSTRIDE_CRITIC_TIMEOUT"')
    assert p.returncode == 0, p.stderr
    assert "rc=" not in p.stdout
    assert "PASSTHRU=-w . --feature f\n" in p.stdout
    assert "PT=3600 MR=7 CT=900" in p.stdout


def test_knobs_come_from_orchestrator_and_cover_the_documented_ones():
    p = bash(f'. "{LIB_SH}"; specstride_engine_knobs')
    knobs = p.stdout.split()
    for k in ("SPECSTRIDE_PROPOSER_TIMEOUT", "SPECSTRIDE_MAX_REJECTS", "SPECSTRIDE_MAX_ITER",
              "SPECSTRIDE_OTEL_URL", "SPECSTRIDE_LOKI_URL", "SPECSTRIDE_GIT_COMMITS"):
        assert k in knobs


def test_unknown_key_is_refused_by_name():
    p = bash(f'. "{LIB_SH}"; specstride_absorb_set_flags --set NOT_A_KNOB=1; echo "rc=$?"')
    assert "rc=1" in p.stdout
    assert "'NOT_A_KNOB' is not a knob orchestrator.sh reads" in p.stderr


def test_malformed_pairs_are_refused():
    p = bash(f'. "{LIB_SH}"; specstride_absorb_set_flags --set NOEQUALS; echo "rc=$?"')
    assert "rc=1" in p.stdout and "--set needs KEY=VALUE" in p.stderr
    p = bash(f'. "{LIB_SH}"; specstride_absorb_set_flags --set; echo "rc=$?"')
    assert "rc=1" in p.stdout and "--set needs KEY=VALUE" in p.stderr


def test_run_consumes_set_before_the_engine_sees_arguments(tmp_path):
    # The engine still refuses an argument it does not know — and that is the proof the
    # pair was consumed: the refusal names the other flag, never --set.
    p = subprocess.run(["bash", SPECSTRIDE, "run", "-w", str(tmp_path),
                        "--set", "PROPOSER_TIMEOUT=3600", "--definitely-not-a-flag"],
                       capture_output=True, text=True, timeout=60)
    assert p.returncode == 3
    assert "unknown arg: --definitely-not-a-flag" in p.stderr
    assert "--set" not in p.stderr


def test_run_refuses_an_unknown_set_key_without_launching(tmp_path):
    p = subprocess.run(["bash", SPECSTRIDE, "run", "-w", str(tmp_path),
                        "--set", "NOT_A_KNOB=1"],
                       capture_output=True, text=True, timeout=60)
    assert p.returncode == 3
    assert "'NOT_A_KNOB' is not a knob orchestrator.sh reads" in p.stderr
    assert not (tmp_path / ".specstride").exists()
