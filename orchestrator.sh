#!/usr/bin/env bash
# orchestrator.sh — the "Maggie" role: the single driver that runs the whole
# spec-driven Ralph loop with an automated approval gate.
#
#   for each phase N (derived from disk, not a stored counter):
#     (1) PROPOSER  — run proposer.sh until GATE<N>-EVIDENCE.md appears
#     (2) CRITIC    — critic.py judges the evidence vs SPECS.md phase N
#         APPROVED  -> write GATE<N>-APPROVED (critic did), checkpoint, N := N+1
#         REJECTED  -> archive the rejected evidence + feedback, re-run proposer
#                      (bounded by MAX_REJECTS)
#   done when the last phase is APPROVED.
#
# Detection is by convention (no watcher): the proposer loop's gate is a plain
# file-existence test, and the critic is handed the exact path only after that
# loop has already exited — no race window.
#
# NO `-e`: a failing proposer pass must not kill the run; the loop recovers.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/lib"          # all Python components live here
# shellcheck source=/dev/null
. "$SCRIPT_DIR/specstride-lib.sh"

# ─────────────────────────────────────────────────────────────────────────────
#  Exit-code contract (documented in README):
#    0 all phases approved · 1 internal error (incl. critic_unavailable: the
#      critic never answered, see SPECSTRIDE_CRITIC_MALFORMED_LIMIT) ·
#    2 MAX_REJECTS exceeded (human) ·
#    3 invalid spec/config · 4 budget exceeded (wall/MAX_ITER) · 5 lock held ·
#    6 stopped via stop.flag (clean; rerun resumes).
# ─────────────────────────────────────────────────────────────────────────────
E_OK=0; E_INTERNAL=1; E_REJECTS=2; E_SPEC=3; E_BUDGET=4; E_LOCK=5; E_STOP=6

usage() {
  local text
  text=$(cat <<'EOF'
orchestrator.sh — Specstride: spec-driven Ralph loop with an automated critic gate.

USAGE
  orchestrator.sh [options]

Specstride is a utility you install once; the WORKDIR and SPEC live in your project
and can be anywhere. Point -w at the project and -s at its spec (any file name).

OPTIONS
  -w, --workdir DIR     Run/work directory (default: $PWD). Proposer runs here;
                        all generated state lives under .specstride/ (PROGRESS.md in
                        .specstride/, gate files in .specstride/gates/), keeping root clean.
  -s, --specs FILE      Spec file — ANY name, ANY location (default:
                        <workdir>/SPECS.md). A relative path resolves against the
                        directory you launched from, not the workdir. Lets you
                        keep the spec (e.g. ROADMAP.md, plan.md) wherever it lives.
  --spec-format FMT     Spec grammar: native | speckit-tasks | openspec-change.
                        Default: auto-detect. Also settable via
                        SPECSTRIDE_SPEC_FORMAT.
  --feature SLUG        Feature namespace for durable state (.specstride/features/SLUG/).
                        Default: the Spec Kit feature or OpenSpec change directory
                        basename, else "default". Also disambiguates multiple
                        discovered task specs. Also via SPECSTRIDE_FEATURE.
  --proposer BACKEND    Proposer backend: @PROPOSER_BACKENDS@
                        (default: $SPECSTRIDE_PROPOSER or dsh).
  --critic BACKEND      Critic provider: @CRITIC_BACKENDS@ (default: $SPECSTRIDE_CRITIC or claude).
  --max-rejects N       Critic REJECTs per phase before halting (default: 3).
  --max-iter N          Proposer passes per phase (default: 30).
  --proposer-inherit-plugins  claude proposer only: let each pass load the operator's
                        Claude Code user/project settings (plugins, hooks, MCP
                        servers, CLAUDE.md). Default is a pinned, minimal config
                        (lib/claude_harness.py; issue #109). Also
                        SPECSTRIDE_PROPOSER_INHERIT_PLUGINS=1. Learning evaluation
                        excludes runs made this way.
  --proposer-timeout SECONDS  Hard wall-clock limit on a single proposer pass
                        (default: 1800). Also SPECSTRIDE_PROPOSER_TIMEOUT. Raise
                        this when a phase's own verification work (e.g. a
                        long-job command, see --long-job-cmd) genuinely needs
                        longer than the default per pass to converge.
  --proposer-timeout-phase N=SECONDS
                        Override the pass ceiling for phase N only (repeatable).
                        Also SPECSTRIDE_PROPOSER_TIMEOUT_PHASE_<N>, and a
                        "phaseTimeouts": {"N": SECONDS} map in the
                        --verification-commands document. First of those three,
                        in that order, wins; with none set the global value above
                        is used unchanged. Round-trips through last-run.conf, so
                        `specstride resume` keeps it.
  --critic-timeout SECONDS    Hard wall-clock limit on a single critic call
                        (default: 300). Also SPECSTRIDE_CRITIC_TIMEOUT.
                        SPECSTRIDE_CRITIC_MALFORMED_LIMIT (default 3) halts the run
                        after that many consecutive MALFORMED verdicts — a critic
                        that times out or is unreachable produces no feedback, so
                        further proposer attempts run blind. 0 disables it.
  --start-phase N       Override the derived resume phase.
  --verification MODE   Verification lifecycle: off | plan | required.
                        plan creates/attaches a hash-bound TEST_PLAN.md before the
                        proposer loop; required also executes fixed-argv phase and
                        release gates. Default: required. Also SPECSTRIDE_VERIFICATION.
  --test-plan FILE      Absolute TEST_PLAN.md projection path (default when
                        verification is enabled: <workdir>/testautomation/<feature>/TEST_PLAN.md).
                        Also SPECSTRIDE_TEST_PLAN.
  --verification-commands FILE
                        JSON document of phase-scoped commands the gates MUST
                        execute, added to each phase suite after the discovered
                        ones and to the release suite. Without it a gate runs only
                        what discover_project() infers from the filesystem (for a
                        Python project: one `python3 -m pytest <workdir>`), so a
                        spec naming specific verification commands is gated on
                        something it never asked for. Shape:
                          {"commands": [{"id","phase","executable","args",
                                         "cwd","timeoutSec","env"?}, ...]}
                        `executable` may be a bare name (resolved on PATH at plan
                        time and stored absolute); `env` is an overlay on the run
                        environment. Fails closed: an unresolvable executable, a
                        missing cwd or a phase the spec does not define aborts the
                        preflight rather than dropping the command. The document's
                        hash is bound into the plan hash. Optional top-level
                        keys: "phaseTimeouts": {"N": SECONDS} (per-phase pass
                        ceilings, see --proposer-timeout-phase) and
                        "discovery": "none" (gates run ONLY the declared
                        commands, never the discovered ones; every phase then
                        needs a declared command). Also
                        SPECSTRIDE_VERIFICATION_COMMANDS.
  --health-cmd PATH|auto
                        Infrastructure health check: an executable run (no args,
                        in the workdir) before every proposer pass and every few
                        polls of a yield wait. Non-zero exit = unhealthy: the pass
                        is told so first, and a yield wait on a job that needs a
                        healthy environment ends early. Also SPECSTRIDE_HEALTH_CMD.
                        `auto`: the proposer writes and owns the check at
                        <feature state>/health-check (told so in its prompt);
                        healthy-infra yields are refused until it exists.
  --generate-tests DIR  Safely scaffold tests below this absolute directory (default:
                         <workdir>/testautomation/<feature>/generated).
                        Existing changed artifacts are never overwritten. Supplying
                        this flag enables plan mode. Also SPECSTRIDE_GENERATE_TESTS.
  --telemetry           Ship the event stream to Loki (off by default). Receiver
                        status resolves to one of four states — configured /
                        reachable / request-accepted / query-verified — surfaced by
                        `specstride status`, never a collapsed "telemetry: true".
  --loki-url URL        Loki base URL (with --telemetry; default :3100).
  --otel                Ship the event stream to an OTLP collector (off by default).
                        Independent of --telemetry; use both to dual-ship. A failed
                        configured sink is reported as a degradation, not dropped.
  --otel-url URL        OTLP/HTTP base URL (with --otel; default :4318).
  --live                Render a clean, scrolling timeline inline in THIS terminal
                        (like a coding agent working). Raw proposer/critic output
                        goes to the run.log only. No second terminal / `specstride watch`
                        needed. Auto-on when stdout is a TTY; --no-live to force off.
  --no-live             Force the raw tee'd output even on a TTY (old behavior).
  --debug               Verbose: dump phase transitions and retain each pass's raw
                        prompt/response alongside its metadata/result/events under
                        <feature-dir>/debug/invocations/... for both proposer and
                        critic (off by default; retention is opt-in).
  --long-job-phase N    Phase that owns a long-running setup/verification command
                        (e.g. an integration test runner) which can outlive a
                        single proposer pass. Also SPECSTRIDE_LONG_JOB_PHASE.
  --long-job-cmd CMD    Shell command to run for --long-job-phase. The
                        orchestrator launches it fully detached (setsid, own
                        session, reparented to init) BEFORE each proposer pass
                        for that phase — immune to the per-pass --timeout and
                        to the proposer agent's own process exiting, both of
                        which kill any job the agent spawns as a child of
                        itself. Launched at most ONCE per attempt: a live
                        instance is left alone (PID-file check), and once it
                        has ended (success or crash) it is never silently
                        relaunched — many jobs (e.g. a runner that truncates
                        its own log on start) would lose their completed
                        result if re-triggered automatically. A NEW attempt
                        (after a critic REJECT) does get a fresh run, and so
                        does a brand-new orchestrator run even at the SAME
                        attempt number — done-markers are scoped per RUN, so
                        one run's stale evidence can never silently satisfy a
                        later, unrelated run. State lives under <feature-dir>/
                        long-jobs/phase<N>-attempt<M>-<run-id>.{pid,log,done};
                        the log path is also exported as
                        SPECSTRIDE_LONG_JOB_LOG so the proposer prompt can point
                        the agent at it. Also SPECSTRIDE_LONG_JOB_CMD.
  -h, --help            Show this help.

Each agent invocation records a capability mode — structured / raw-text / degraded
— with a stable reason on degradation; `specstride status` shows the active mode and the
latest tool activity. Set SPECSTRIDE_AGENT_STREAM=false to force Prime's raw-text
fallback (no local structure).

Config precedence: built-in defaults < .env (in repo root) < these flags.
See .env.example for every knob and the README for the file contract.
EOF
)
  text=${text//@PROPOSER_BACKENDS@/$(specstride_backend_display proposer)}
  text=${text//@CRITIC_BACKENDS@/$(specstride_backend_display critic)}
  printf '%s\n' "$text"
}

# ── config: built-in defaults < .env < caller env < flags ───────────────────
# Source .env FIRST (set -a exports every SPECSTRIDE_* it sets), so the defaults just
# below read the already-populated environment in one pass — no second re-read.
# Flags come last in the parse loop, so they win.
#
# .env is a *default* source, not an override: a var the caller already exported
# (e.g. `SPECSTRIDE_PROPOSER_TIMEOUT=5400 specstride resume …`, exactly what the abort
# remediation tells you to run) must win over .env. But `set -a; . .env` blindly
# overwrites already-exported vars — so we snapshot the caller's environment and
# re-assert it after sourcing. .env still fills in every var the caller left unset.
if [[ -f "$SCRIPT_DIR/.env" ]]; then
  _caller_env="$(export -p)"
  set -a; # shellcheck source=/dev/null
  . "$SCRIPT_DIR/.env"; set +a
  eval "$_caller_env"        # caller-exported vars beat .env; unset ones keep .env's value
  unset _caller_env
  specstride_env_compat      # a .env still using legacy names maps like the caller env
fi

WORKDIR="$PWD"
SPECS=""
SPEC_FORMAT="${SPECSTRIDE_SPEC_FORMAT:-}"   # empty = auto-detect
FEATURE="${SPECSTRIDE_FEATURE:-}"           # explicit feature slug (Spec Kit multi-feature)
START_PHASE=""
DEBUG="false"
PROPOSER_BACKEND="${SPECSTRIDE_PROPOSER:-dsh}"
CRITIC_BACKEND="${SPECSTRIDE_CRITIC:-claude}"
MAX_REJECTS="${SPECSTRIDE_MAX_REJECTS:-3}"
MAX_ITER="${SPECSTRIDE_MAX_ITER:-30}"
TELEMETRY="${SPECSTRIDE_TELEMETRY_ENABLED:-false}"
LOKI_URL="${SPECSTRIDE_LOKI_URL:-http://localhost:3100}"
OTEL="${SPECSTRIDE_OTEL_ENABLED:-false}"
OTEL_URL="${SPECSTRIDE_OTEL_URL:-http://localhost:4318}"
# LIVE: inline scrolling timeline in this terminal. Default auto = on iff TTY.
LIVE="${SPECSTRIDE_LIVE:-auto}"
PROPOSER_TIMEOUT="${SPECSTRIDE_PROPOSER_TIMEOUT:-1800}"
PROPOSER_INHERIT_PLUGINS="${SPECSTRIDE_PROPOSER_INHERIT_PLUGINS:-0}"
# Per-phase overrides of that ceiling, as raw `N=SECONDS` entries (design §4.1).
# One global number cannot be right for every phase: a phase whose work is a
# 90-minute live suite and a phase that edits three files share it, so it gets
# set for the worst phase and every other phase carries a ceiling that means
# nothing. Collected here, resolved once per phase by resolve_proposer_timeout.
PHASE_TIMEOUT_ARGS=()
CRITIC_TIMEOUT="${SPECSTRIDE_CRITIC_TIMEOUT:-300}"
# Consecutive MALFORMED verdicts (critic timed out / unreachable / produced no
# verdict line) before the run halts instead of spending the rest of MAX_REJECTS
# on proposer passes the critic will never read. 0 disables the breaker.
CRITIC_MALFORMED_LIMIT="${SPECSTRIDE_CRITIC_MALFORMED_LIMIT:-3}"
MAX_WALL_MIN="${SPECSTRIDE_MAX_WALL_MIN:-0}"
GIT_COMMITS="${SPECSTRIDE_GIT_COMMITS:-auto}"
VERIFICATION="${SPECSTRIDE_VERIFICATION:-required}"
TEST_PLAN="${SPECSTRIDE_TEST_PLAN:-}"
VERIFICATION_COMMANDS="${SPECSTRIDE_VERIFICATION_COMMANDS:-}"
GENERATE_TESTS="${SPECSTRIDE_GENERATE_TESTS:-}"
HEALTH_CMD="${SPECSTRIDE_HEALTH_CMD:-}"
LONG_JOB_PHASE="${SPECSTRIDE_LONG_JOB_PHASE:-}"
LONG_JOB_CMD="${SPECSTRIDE_LONG_JOB_CMD:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -w|--workdir)   WORKDIR="${2:?}"; shift 2 ;;
    -s|--specs)     SPECS="${2:?}"; shift 2 ;;
    --spec-format)  SPEC_FORMAT="${2:?}"; shift 2 ;;
    --feature)      FEATURE="${2:?}"; shift 2 ;;
    --proposer)     PROPOSER_BACKEND="${2:?}"; shift 2 ;;
    --critic)       CRITIC_BACKEND="${2:?}"; shift 2 ;;
    --max-rejects)  MAX_REJECTS="${2:?}"; shift 2 ;;
    --max-iter)     MAX_ITER="${2:?}"; shift 2 ;;
    --proposer-timeout) PROPOSER_TIMEOUT="${2:?}"; shift 2 ;;
    --proposer-inherit-plugins) PROPOSER_INHERIT_PLUGINS=1; shift ;;
    --proposer-timeout-phase) PHASE_TIMEOUT_ARGS+=( "${2:?}" ); shift 2 ;;
    --critic-timeout)   CRITIC_TIMEOUT="${2:?}"; shift 2 ;;
    --start-phase)  START_PHASE="${2:?}"; shift 2 ;;
    --verification) VERIFICATION="${2:?}"; shift 2 ;;
    --test-plan)     TEST_PLAN="${2:?}"; shift 2 ;;
    --verification-commands) VERIFICATION_COMMANDS="${2:?}"; shift 2 ;;
    --generate-tests) GENERATE_TESTS="${2:?}"; shift 2 ;;
    --health-cmd)   HEALTH_CMD="${2:?}"; shift 2 ;;
    --telemetry)    TELEMETRY="true"; shift ;;
    --loki-url)     LOKI_URL="${2:?}"; shift 2 ;;
    --otel)         OTEL="true"; shift ;;
    --otel-url)     OTEL_URL="${2:?}"; shift 2 ;;
    --live)         LIVE="true"; shift ;;
    --no-live)      LIVE="false"; shift ;;
    --debug)        DEBUG="true"; shift ;;
    --long-job-phase) LONG_JOB_PHASE="${2:?}"; shift 2 ;;
    --long-job-cmd)   LONG_JOB_CMD="${2:?}"; shift 2 ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "orchestrator.sh: unknown arg: $1" >&2; usage >&2; exit "$E_SPEC" ;;
  esac
done

# proposer.sh runs ensure_long_job() (specstride-lib.sh) from its OWN per-pass loop
# too — the orchestrator only calls it once per attempt, before proposer.sh
# even starts, which starves every later pass of a multi-hour attempt if that
# one check saw a stale marker (confirmed live 2026-08-30). proposer.sh is a
# separate `bash proposer.sh` process, so it needs these as environment, not
# local shell variables.
export LONG_JOB_PHASE LONG_JOB_CMD

# ── per-phase pass ceilings: collect the explicit operator overrides ──────────
# Two spellings, one map. A flag is what a launcher writes; an env var is what a
# `specstride resume` or a wrapper sets. Both are the SAME route (route 1 of §4.1) —
# they are equally explicit, so neither shadows the other silently: the flag wins
# only because it is the more local statement of intent.
declare -A PHASE_TIMEOUT_OVERRIDE=()
_phase_timeout_set() {   # <source-label> <N=SECONDS>
  local src="$1" spec="$2" n="${2%%=*}" secs="${2#*=}"
  [[ "$spec" == *=* && "$n" =~ ^[0-9]+$ && "$secs" =~ ^[0-9]+$ && "$secs" -gt 0 ]] || {
    echo "orchestrator.sh: $src must be N=SECONDS with positive integers (got '$spec')" >&2
    exit "$E_SPEC"
  }
  PHASE_TIMEOUT_OVERRIDE["$n"]="$secs"
}
for _v in $(compgen -v SPECSTRIDE_PROPOSER_TIMEOUT_PHASE_ 2>/dev/null); do
  _phase_timeout_set "$_v" "${_v#SPECSTRIDE_PROPOSER_TIMEOUT_PHASE_}=${!_v}"
done
for _spec in "${PHASE_TIMEOUT_ARGS[@]+"${PHASE_TIMEOUT_ARGS[@]}"}"; do
  _phase_timeout_set "--proposer-timeout-phase" "$_spec"
done
unset _v _spec
# Sorted `N=SECONDS …` for last-run.conf (and for anything else that wants the
# overrides as one stable string). Empty when nothing was overridden.
_phase_timeout_overrides_line() {
  local n out=()
  for n in "${!PHASE_TIMEOUT_OVERRIDE[@]}"; do
    out+=( "$n=${PHASE_TIMEOUT_OVERRIDE[$n]}" )
  done
  [[ ${#out[@]} -eq 0 ]] || printf '%s\n' "${out[@]}" | sort -n -t= | tr '\n' ' ' | sed 's/ $//'
}

# ── resolve workdir + specs ──────────────────────────────────────────────────
# Specstride is the installed utility; the workdir + spec live in the user's project,
# which can be anywhere. Two independent paths:
#   * -w/--workdir  where the proposer operates; all .specstride state (PROGRESS.md in
#                   .specstride/ + the gate files in .specstride/gates/) lives here.
#   * -s/--specs    the spec file (any name, any location). A RELATIVE -s is
#                   resolved against the LAUNCH dir (where the user typed the
#                   command), NOT the workdir — captured here before we cd.
LAUNCH_DIR="$PWD"
[[ -d "$WORKDIR" ]] || { echo "workdir not found: $WORKDIR" >&2; exit "$E_SPEC"; }

if [[ -n "$SPECS" ]]; then
  # Explicit -s: absolute stays; relative resolves against the launch dir.
  case "$SPECS" in
    /*) : ;;
    *)  SPECS="$LAUNCH_DIR/$SPECS" ;;
  esac
fi

cd "$WORKDIR" || exit "$E_INTERNAL"
WORKDIR="$PWD"

case "$VERIFICATION" in
  off|plan|required) ;;
  *) echo "orchestrator.sh: --verification must be off, plan, or required (got: $VERIFICATION)" >&2
     exit "$E_SPEC" ;;
esac
if [[ -n "$GENERATE_TESTS" ]]; then
  case "$GENERATE_TESTS" in
    /*) ;;
    *) echo "orchestrator.sh: --generate-tests must be an absolute path: $GENERATE_TESTS" >&2
       exit "$E_SPEC" ;;
  esac
  [[ "$VERIFICATION" == "off" ]] && VERIFICATION="plan"
fi
if [[ "$VERIFICATION" != "off" && -n "$TEST_PLAN" ]]; then
  case "$TEST_PLAN" in
    /*) ;;
    *) echo "orchestrator.sh: --test-plan must be an absolute path: $TEST_PLAN" >&2
       exit "$E_SPEC" ;;
  esac
fi

# SH-2: the throwaway-config-home scope knob (SPECSTRIDE_<BACKEND>_OVERLAY) is
# operator config, so an invalid value — or an invalid declaration anywhere in
# the registry — is E_SPEC, rejected HERE, in the config-validation block,
# before any proposer attempt starts. `--quiet`: the orchestrator itself never
# warns about a backend without a declaration (the proposer's own startup call
# is where the operator sees that warning); this check only validates.
python3 "$LIB_DIR/backend_overlay.py" scope "$PROPOSER_BACKEND" --quiet >/dev/null || exit "$E_SPEC"

# ── spec resolution (Phase 0): find the spec when -s was NOT given ──────────────
# An explicit -s always wins (resolved above). Otherwise walk an ordered discovery
# so a GitHub Spec Kit project starts with zero flags, without ever silently picking
# between ambiguous candidates:
#   1. <workdir>/SPECS.md            — unchanged precedence; native users unaffected.
#   2. .specify/feature.json         — its feature_directory → <dir>/tasks.md.
#   3. discover Spec Kit and OpenSpec active-change tasks.md files — exactly one
#                                      → use it; --feature selects among many.
#   4. none of the above             — error listing every location tried.
resolve_spec() {
  # 1. native SPECS.md at the workdir root wins (no behavior change).
  if [[ -f "$WORKDIR/SPECS.md" ]]; then
    printf '%s\n' "$WORKDIR/SPECS.md"; return 0
  fi
  # 2. .specify/feature.json names the active feature dir. Parse as JSON (stdlib),
  #    never grep/sed — it is JSON and exists in the wild.
  local fj="$WORKDIR/.specify/feature.json"
  if [[ -f "$fj" ]]; then
    local fdir
    fdir="$(python3 -c 'import json,sys
try:
    d=json.load(open(sys.argv[1]))
    print(d.get("feature_directory","") or "")
except Exception:
    pass' "$fj" 2>/dev/null)"
    if [[ -n "$fdir" ]]; then
      case "$fdir" in /*) : ;; *) fdir="$WORKDIR/$fdir" ;; esac
      if [[ -f "$fdir/tasks.md" ]]; then
        printf '%s\n' "$fdir/tasks.md"; return 0
      fi
    fi
  fi
  # 3. discover Spec Kit features and active OpenSpec changes.
  local -a cands=()
  local t
  shopt -s nullglob
  for t in "$WORKDIR"/specs/*/tasks.md; do cands+=("$t"); done
  for t in "$WORKDIR"/openspec/changes/*/tasks.md; do cands+=("$t"); done
  shopt -u nullglob
  if [[ -n "$FEATURE" ]]; then
    # --feature selects the matching candidate directly (basename of its dir).
    for t in "${cands[@]}"; do
      [[ "$(basename "$(dirname "$t")")" == "$FEATURE" ]] && { printf '%s\n' "$t"; return 0; }
    done
    echo "spec not found: no feature/change '$FEATURE' tasks.md under $WORKDIR" >&2
    return 1
  fi
  if [[ "${#cands[@]}" -eq 1 ]]; then
    printf '%s\n' "${cands[0]}"; return 0
  fi
  if [[ "${#cands[@]}" -gt 1 ]]; then
    {
      echo "multiple feature specs found under $WORKDIR — disambiguate (nothing auto-selected):"
      for t in "${cands[@]}"; do
        echo "    $t"
        echo "      → specstride run -w $WORKDIR -s $t"
        echo "      → specstride run -w $WORKDIR --feature $(basename "$(dirname "$t")")"
      done
    } >&2
    return 2
  fi
  # 4. nothing matched — report every location tried.
  {
    echo "spec not found: no spec resolved for $WORKDIR (pass -s FILE — any name/location)."
    echo "  tried:"
    echo "    - $WORKDIR/SPECS.md              (native default)"
    echo "    - $WORKDIR/.specify/feature.json (Spec Kit feature pointer)"
    echo "    - $WORKDIR/specs/*/tasks.md      (Spec Kit feature glob)"
    echo "    - $WORKDIR/openspec/changes/*/tasks.md (OpenSpec active changes)"
  } >&2
  return 1
}

if [[ -z "$SPECS" ]]; then
  SPECS="$(resolve_spec)"; rc=$?
  if [[ "$rc" -ne 0 ]]; then exit "$E_SPEC"; fi
fi
[[ -f "$SPECS" ]] || { echo "spec not found: $SPECS (pass -s FILE — any name/location)" >&2; exit "$E_SPEC"; }
# Canonicalize to an absolute path so critic.py/proposer.sh (which run in the
# workdir) always receive an unambiguous spec path.
SPECS="$(cd "$(dirname "$SPECS")" && pwd)/$(basename "$SPECS")"

command -v python3 >/dev/null 2>&1 || { echo "python3 required on PATH" >&2; exit "$E_INTERNAL"; }

# Resolve the spec format ONCE and export it, so every downstream consumer — the
# specstride_spec_* shims, the critic subprocess — agrees on the same adapter. An
# explicit --spec-format/SPECSTRIDE_SPEC_FORMAT wins; otherwise auto-detect and pin
# the resolved value so a run never re-sniffs mid-flight.
if [[ -z "$SPEC_FORMAT" ]]; then
  SPEC_FORMAT="$(specstride_spec_detect "$SPECS" 2>/dev/null || echo native)"
fi
export SPECSTRIDE_SPEC_FORMAT="$SPEC_FORMAT"

# ── feature-scoped state dir + per-run log/event stream ──────────────────────
# Durable state is namespaced per FEATURE so multiple Spec Kit features can build
# into ONE repo without their gates/evidence/verdicts colliding. Layout:
#   .specstride/
#     lock, stop.flag          ← STAY at root (one run per repo — concurrency is
#                                per-workdir, not per-feature).
#     last-run.conf            ← root copy = the "active feature" pointer for bare
#                                `specstride resume`; a per-feature copy lives below.
#     run.log, events.jsonl    ← symlinks retargeted into the active feature's run.
#     features/<slug>/
#       gates/ (+ gates/proofs/) attempts/ verdicts/ debug/ runs/  PROGRESS.md
# <slug> = the Spec Kit feature or OpenSpec change directory basename; "default"
# otherwise
# (also the back-compat identity of every pre-v2 .specstride/gates/ on disk).
specstride_resolve_state_dir "$WORKDIR"   # STATE_BASENAME: .specstride, or a legacy dir
STATE_DIR="$WORKDIR/$STATE_BASENAME"
# Resolve the feature slug: explicit --feature/SPECSTRIDE_FEATURE wins (sanitized);
# else derive from the spec's Spec Kit/OpenSpec location.
if [[ -n "$FEATURE" ]]; then
  SLUG="$(printf '%s' "$FEATURE" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^-*//;s/-*$//')"
  [[ -n "$SLUG" ]] || SLUG="default"
else
  SLUG="$(specstride_spec_feature_slug "$SPECS" 2>/dev/null || echo default)"
  [[ -n "$SLUG" ]] || SLUG="default"
fi
FEATURE_DIR="$STATE_DIR/features/$SLUG"
# Human-readable verification artifacts are feature-scoped too. Resolve these only
# after the final sanitized slug is known, so two specifications can never overwrite
# each other's TEST_PLAN.md or generated test scaffolds. Explicit absolute paths and
# environment overrides remain supported.
if [[ "$VERIFICATION" != "off" ]]; then
  TEST_AUTOMATION_DIR="$WORKDIR/testautomation/$SLUG"
  TEST_PLAN="${TEST_PLAN:-$TEST_AUTOMATION_DIR/TEST_PLAN.md}"
  GENERATE_TESTS="${GENERATE_TESTS:-$TEST_AUTOMATION_DIR/generated}"
fi
# Specstride-generated phase files (GATE<N>-EVIDENCE/APPROVED/FEEDBACK) live in the
# feature's gates/ folder; PROGRESS.md lives directly under the feature dir. All
# out of the project root, so the workdir holds only the user's real artifacts.
GATES_DIR="$FEATURE_DIR/gates"
SPECSTRIDE_RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
RUN_DIR="$FEATURE_DIR/runs/$SPECSTRIDE_RUN_ID"
VERIFICATION_JSON="$RUN_DIR/verification/verification-plan.json"
# The lock comes BEFORE the run directory, the workdir symlinks and last-run.conf:
# a launch that loses the lock must leave no trace. Observed 2026-09-08 on
# project B: a second `specstride run` exited 5 as designed but had
# already retargeted .specstride/run.log and events.jsonl at its own empty run dir
# and rewritten last-run.conf, so status/watch/tail went blank for the live run.
mkdir -p "$STATE_DIR"
LOCK="$STATE_DIR/lock"
# ── single-run lock (flock if available, else mkdir) ─────────────────────────
LOCK_FD=""
# EXIT hooks: every piece of end-of-run work registers here, so installing one
# never replaces another (a bare `trap … EXIT` overwrites the previous one).
# The run lock is released LAST, after every hook (run_end/run_stop are already
# in events.jsonl by then), so a reader never sees "no lock" before the end event.
# bash runs this EXIT trap on an untrapped INT/TERM too; only SIGKILL/OOM/power
# loss leave the lock file behind (readers classify it with specstride_lock_state).
EXIT_HOOKS=()
run_exit_hooks() { local h; for h in "${EXIT_HOOKS[@]}"; do "$h" || true; done; release_run_lock || true; }
add_exit_hook() { EXIT_HOOKS+=( "$1" ); trap run_exit_hooks EXIT; }
release_lock_dir() { rm -f "$LOCK.d/owner" 2>/dev/null; rmdir "$LOCK.d" 2>/dev/null || true; }
# "<dev>:<inode>" of a path, or of an fd this shell holds.
lock_inode() { stat -L -c %d:%i "$1" 2>/dev/null; }
LOCK_HELD=""
release_run_lock() {
  case "$LOCK_HELD" in
    flock)
      # Remove the path only while it is still OUR inode (we hold the flock, so
      # nobody else can have replaced it); the fd closes when the shell exits.
      if [[ -n "$LOCK_FD" && "$(lock_inode "/proc/$$/fd/$LOCK_FD")" == "$(lock_inode "$LOCK")" ]]; then
        rm -f "$LOCK"
      fi ;;
    mkdir) release_lock_dir ;;
  esac
  LOCK_HELD=""
}

acquire_lock() {
  if command -v flock >/dev/null 2>&1; then
    local tries=0
    while :; do
      # Read-write open, NO truncation: a launch that loses the race must not wipe
      # the live owner's record (`>` truncates before flock is even tried).
      exec {LOCK_FD}<>"$LOCK"
      if ! flock -n "$LOCK_FD"; then
        echo "orchestrator.sh: another run holds the lock on $WORKDIR ($LOCK). Exiting." >&2
        exit "$E_LOCK"
      fi
      # The previous owner unlinks the file on exit; if we opened it just before
      # that, we now hold a lock on an orphaned inode. Re-open the path.
      [[ "$(lock_inode "/proc/$$/fd/$LOCK_FD")" == "$(lock_inode "$LOCK")" ]] && break
      eval "exec ${LOCK_FD}>&-"
      tries=$((tries + 1))
      if (( tries >= 5 )); then
        echo "orchestrator.sh: could not settle the lock on $WORKDIR ($LOCK). Exiting." >&2
        exit "$E_LOCK"
      fi
    done
    LOCK_HELD=flock
    trap run_exit_hooks EXIT
    specstride_lock_owner_json "$SPECSTRIDE_RUN_ID" > "$LOCK"
  else
    if ! mkdir "$LOCK.d" 2>/dev/null; then
      echo "orchestrator.sh: another run holds the lock on $WORKDIR ($LOCK.d). Exiting." >&2
      exit "$E_LOCK"
    fi
    LOCK_HELD=mkdir
    trap run_exit_hooks EXIT
    specstride_lock_owner_json "$SPECSTRIDE_RUN_ID" > "$LOCK.d/owner"
  fi
}
acquire_lock
# proposer.sh (a separate `bash proposer.sh` process) inherits this SAME open
# fd by number across fork/exec regardless of shell-variable export — but only
# knows what that number MEANS if told. Exporting it lets proposer.sh's own
# ensure_long_job() calls close their inherited copy before backgrounding a
# long-job, the same reason described in specstride-lib.sh. Empty/unset (mkdir
# lock fallback) exports as empty, which ensure_long_job already treats as a
# no-op guard.
export LOCK_FD

mkdir -p "$RUN_DIR" "$FEATURE_DIR/verdicts" "$FEATURE_DIR/attempts" \
         "$FEATURE_DIR/debug" "$GATES_DIR/proofs" "$RUN_DIR/verification"
# Workdir-relative paths for the proposer prompt + critic threading (Phase 2). The
# proposer is TOLD these literal paths, so they must track the feature dir.
STATE_REL="$STATE_BASENAME/features/$SLUG"
GATES_REL="$STATE_REL/gates"

# ── one-time migration: relocate stray control files to their current homes ──
# Three older layouts existed, each migrated once into the CURRENT feature-scoped
# layout so a run started under an old tree resumes cleanly (APPROVED markers must
# be found in their new home). All target features/default/ — pre-v2 state is, by
# definition, the "default" feature's state (a workdir predating Spec Kit awareness
# never had more than one feature). Idempotent: a fresh run finds nothing to move.
#   (1) GATE*/PROGRESS.md at the WORKDIR ROOT               (pre-v1).
#   (2) PROGRESS.md under a flat .specstride/gates/             (interim).
#   (3) flat .specstride/{gates,attempts,verdicts,debug,runs,PROGRESS.md}  (pre-v2 —
#       the whole durable tree at the .specstride root, no features/ layer).
DEFAULT_FEATURE_DIR="$STATE_DIR/features/default"
DEFAULT_GATES_DIR="$DEFAULT_FEATURE_DIR/gates"
migrate_root_gate_files() {
  local moved=0 f base d target
  shopt -s nullglob

  # (3) Pre-v2 flat durable tree → features/default/. A flat .specstride/gates that is
  # NOT the features/ layer is unambiguously pre-v2 (GATES_DIR is now
  # features/<slug>/gates). Move each whole subtree once; merge if the target
  # already holds newer state (target wins).
  if [[ -d "$STATE_DIR/gates" || -f "$STATE_DIR/PROGRESS.md" ]]; then
    mkdir -p "$DEFAULT_FEATURE_DIR"
    for d in gates attempts verdicts debug runs; do
      [[ -e "$STATE_DIR/$d" ]] || continue
      target="$DEFAULT_FEATURE_DIR/$d"
      if [[ ! -e "$target" ]]; then
        mv "$STATE_DIR/$d" "$target"
      else
        # target exists: move any entries that aren't already there, drop the rest.
        for f in "$STATE_DIR/$d"/*; do
          [[ -e "$f" ]] || continue
          base="$(basename "$f")"
          if [[ -e "$target/$base" ]]; then rm -rf "$f"; else mv "$f" "$target/$base"; fi
        done
        rmdir "$STATE_DIR/$d" 2>/dev/null || true
      fi
      moved=$((moved + 1))
    done
    if [[ -f "$STATE_DIR/PROGRESS.md" ]]; then
      if [[ -e "$DEFAULT_FEATURE_DIR/PROGRESS.md" ]]; then rm -f "$STATE_DIR/PROGRESS.md"
      else mv "$STATE_DIR/PROGRESS.md" "$DEFAULT_FEATURE_DIR/PROGRESS.md"; fi
      moved=$((moved + 1))
    fi
  fi

  # (1) Root-level GATE files → features/default/gates.
  for f in "$WORKDIR"/GATE*-EVIDENCE.md "$WORKDIR"/GATE*-APPROVED \
           "$WORKDIR"/GATE*-FEEDBACK.md; do
    [[ -e "$f" ]] || continue
    mkdir -p "$DEFAULT_GATES_DIR"
    base="$(basename "$f")"
    if [[ -e "$DEFAULT_GATES_DIR/$base" ]]; then rm -f "$f"
    else mv "$f" "$DEFAULT_GATES_DIR/$base"; fi
    moved=$((moved + 1))
  done
  # (2) PROGRESS.md under the flat gates dir, or (1)'s root PROGRESS.md → default.
  for f in "$DEFAULT_GATES_DIR"/PROGRESS.md "$WORKDIR"/PROGRESS.md; do
    [[ -e "$f" ]] || continue
    mkdir -p "$DEFAULT_FEATURE_DIR"
    if [[ -e "$DEFAULT_FEATURE_DIR/PROGRESS.md" ]]; then rm -f "$f"
    else mv "$f" "$DEFAULT_FEATURE_DIR/PROGRESS.md"; fi
    moved=$((moved + 1))
  done
  shopt -u nullglob
  (( moved > 0 )) && { log "----- migrated $moved stray control item(s) into features/default/ -----"; specstride_emit gates_migrated count "$moved" dir "$DEFAULT_FEATURE_DIR"; }
}

# The canonical progress note is $FEATURE_DIR/PROGRESS.md. The proposer prompt says
# so, but the LLM occasionally writes PROGRESS.md under the gates dir (or the workdir
# root) despite that. migrate_root_gate_files() only runs once at startup, so a stray
# copy written mid-run just lingers and confuses anyone reading the tree. Sweep it
# back to the canonical path at each phase boundary. Newest content wins so a stray
# copy holding later notes is not silently discarded. Read-only-safe: no-op when clean.
sweep_stray_progress() {
  local canon="$FEATURE_DIR/PROGRESS.md" f
  for f in "$GATES_DIR/PROGRESS.md" "$WORKDIR/PROGRESS.md"; do
    [[ -e "$f" && "$f" != "$canon" ]] || continue
    if [[ -e "$canon" && "$canon" -nt "$f" ]]; then
      rm -f "$f"                       # canonical is newer → stray is stale, drop it
    else
      mv -f "$f" "$canon"              # stray is newer (or canon absent) → promote it
    fi
    log "----- swept stray PROGRESS.md ($f) into $canon -----"
    specstride_emit progress_swept from "$f" to "$canon"
  done
}

LOG="$RUN_DIR/run.log"
SPECSTRIDE_EVENTS="$RUN_DIR/events.jsonl"
: > "$LOG"; : > "$SPECSTRIDE_EVENTS"
# Root symlinks point INTO the active feature's newest run, so `specstride tail`/`watch`/
# `events` and present.py keep working with no --feature. Targets are relative to
# .specstride/ (where the symlink lives), hence the features/<slug>/ prefix.
ln -sfn "features/$SLUG/runs/$SPECSTRIDE_RUN_ID/run.log"      "$STATE_DIR/run.log"
ln -sfn "features/$SLUG/runs/$SPECSTRIDE_RUN_ID/events.jsonl" "$STATE_DIR/events.jsonl"

# Persist the RESOLVED config so a stopped/halted run can be brought back with
# plain `specstride resume` — no retyping flags. Sourceable KEY=VALUE (%q-escaped).
# Written to BOTH the feature dir (so `specstride resume --feature X` finds X's config)
# and the .specstride/ root (the "active feature" pointer bare `specstride resume` uses).
write_last_run_conf() {
  local dest="$1"
  {
    echo "# specstride last-run config — resolved values ($(date -Is), run $SPECSTRIDE_RUN_ID)"
    echo "# consumed by: specstride resume  (flags passed to resume override these)"
    printf 'WORKDIR=%q\n'          "$WORKDIR"
    printf 'SPECS=%q\n'            "$SPECS"
    printf 'SPEC_FORMAT=%q\n'      "$SPEC_FORMAT"
    printf 'FEATURE=%q\n'          "$SLUG"
    printf 'PROPOSER_BACKEND=%q\n' "$PROPOSER_BACKEND"
    printf 'CRITIC_BACKEND=%q\n'   "$CRITIC_BACKEND"
    printf 'MAX_REJECTS=%q\n'      "$MAX_REJECTS"
    printf 'MAX_ITER=%q\n'         "$MAX_ITER"
    # The pass ceiling and its per-phase overrides are part of a phase's contract
    # in exactly the way the long job is: a resume that drops them silently runs
    # the phase under a different budget than the one it was planned for, with
    # nothing in the log saying so. `PROPOSER_TIMEOUT` was never persisted at all
    # until now — a resume quietly reverted to 1800s. The per-phase map is
    # serialised as sorted `N=SECONDS N=SECONDS`, so the file stays diffable.
    printf 'PROPOSER_TIMEOUT=%q\n' "$PROPOSER_TIMEOUT"
    printf 'PROPOSER_TIMEOUT_PHASES=%q\n' "$(_phase_timeout_overrides_line)"
    printf 'PROPOSER_INHERIT_PLUGINS=%q\n' "$PROPOSER_INHERIT_PLUGINS"
    printf 'TELEMETRY=%q\n'        "$TELEMETRY"
    printf 'LOKI_URL=%q\n'         "$LOKI_URL"
    printf 'OTEL=%q\n'             "$OTEL"
    printf 'OTEL_URL=%q\n'         "$OTEL_URL"
    printf 'VERIFICATION=%q\n'     "$VERIFICATION"
    printf 'TEST_PLAN=%q\n'        "$TEST_PLAN"
    printf 'GENERATE_TESTS=%q\n'    "$GENERATE_TESTS"
    printf 'VERIFICATION_PLAN=%q\n' "$VERIFICATION_JSON"
    # A resume that drops the declared commands re-plans with the discovered
    # heuristic alone and every later gate silently narrows to it.
    printf 'VERIFICATION_COMMANDS=%q\n' "$VERIFICATION_COMMANDS"
    # A resume that drops the health check runs blind again — the failure it exists for.
    printf 'HEALTH_CMD=%q\n' "$HEALTH_CMD"
    # The long job is part of a phase's contract, not a launch-time nicety: a
    # resume that drops it silently starves the phase of the very evidence it
    # gates on, with nothing in the log saying so.
    printf 'LONG_JOB_PHASE=%q\n'   "$LONG_JOB_PHASE"
    printf 'LONG_JOB_CMD=%q\n'     "$LONG_JOB_CMD"
    # Env-only (no flag), so nothing else carries it across a resume: a run
    # launched with checkpoints off (a reverse run reads a repo it must never
    # commit into) would silently get them back.
    printf 'GIT_COMMITS=%q\n'      "$GIT_COMMITS"
    printf 'ORCHESTRATOR=%q\n'     "$SCRIPT_DIR/orchestrator.sh"
  } > "$dest" 2>/dev/null || true
}
write_last_run_conf "$FEATURE_DIR/last-run.conf"
write_last_run_conf "$STATE_DIR/last-run.conf"

STOP_FLAG="$STATE_DIR/stop.flag"
SPECSTRIDE_TASK="$(basename "$WORKDIR")"
SPECSTRIDE_BACKEND_LABEL="prop:${PROPOSER_BACKEND}/crit:${CRITIC_BACKEND}"
SPECSTRIDE_SHIP="$LIB_DIR/ralph_loki_ship.py"
SPECSTRIDE_TELEMETRY="$TELEMETRY"
SPECSTRIDE_LOKI_URL="$LOKI_URL"
SPECSTRIDE_OTEL_SHIP="$LIB_DIR/ralph_otel_ship.py"
SPECSTRIDE_OTEL_ENABLED="$OTEL"
SPECSTRIDE_OTEL_URL="$OTEL_URL"
# Ambient correlation for lifecycle events (specstride_emit): the resolved feature
# slug so remote copies are queryable per Prime run (FR-032), and any inbound
# distributed-trace id so lifecycle and agent activity share trace context when
# one exists (FR-033). SPECSTRIDE_TRACE_ID is passed through untouched — never
# synthesized — so local capture never depends on trace creation.
SPECSTRIDE_FEATURE="$SLUG"
SPECSTRIDE_TRACE_ID="${SPECSTRIDE_TRACE_ID:-}"
export SPECSTRIDE_EVENTS SPECSTRIDE_RUN_ID SPECSTRIDE_TASK SPECSTRIDE_BACKEND_LABEL SPECSTRIDE_SHIP \
       SPECSTRIDE_TELEMETRY SPECSTRIDE_LOKI_URL SPECSTRIDE_OTEL_SHIP SPECSTRIDE_OTEL_ENABLED \
       SPECSTRIDE_OTEL_URL SPECSTRIDE_FEATURE SPECSTRIDE_TRACE_ID SPECSTRIDE_MAX_REJECTS="$MAX_REJECTS"

# In live mode the scrolling presenter owns the terminal, so log() writes to the
# run.log only (no duplicated banners); otherwise it tees to the terminal too.
# `term()` always reaches the terminal (used for the final one-line summary).
log()  { if [[ "${LIVE:-false}" == "true" ]]; then echo "$*" >> "$LOG"; else echo "$*" | tee -a "$LOG"; fi; }
term() { echo "$*"; }
# `print_banner()` — the startup splash from lib/banner.py: the Specstride mark
# (the track folded into an S) above a rail that shows this feature's real phase
# states, one gate per phase. Width, color depth, background, motion and ASCII
# fallback are all decided in lib/banner.py and lib/theme.py; the switches
# (SPECSTRIDE_BANNER, SPECSTRIDE_MOTION, SPECSTRIDE_COLOR, SPECSTRIDE_ASCII,
# SPECSTRIDE_BANNER_BG, NO_COLOR, FORCE_COLOR) are documented in
# wiki/CLI-Reference.md. Printed once to the terminal; a plain ASCII copy goes to
# run.log. Never fails the run.

# The rail states for banner.py --states, one per phase in PHASES order:
# A approved (GATE<n>-APPROVED), R rejected (GATE<n>-FEEDBACK.md, not yet
# approved), C the resume phase, P pending.
banner_states() {
  local n s out=""
  for n in "${PHASES[@]}"; do
    if [[ -f "$GATES_DIR/GATE${n}-APPROVED" ]]; then s=A
    elif [[ -f "$GATES_DIR/GATE${n}-FEEDBACK.md" ]]; then s=R
    elif [[ "$n" == "${CUR_PHASE:-}" ]]; then s=C
    else s=P; fi
    out+="${out:+,}$s"
  done
  printf '%s' "$out"
}

print_banner() {
  if [[ -f "$LIB_DIR/banner.py" ]]; then
    local states; states="$(banner_states)"
    if [[ -t 1 ]]; then
      python3 "$LIB_DIR/banner.py" --phases "${#PHASES[@]}" --states "$states" || true
    fi
    python3 "$LIB_DIR/banner.py" --plain --phases "${#PHASES[@]}" --states "$states" \
      >> "$LOG" 2>/dev/null || true
    return
  fi
  # Fallback if banner.py is missing: a minimal plain title (never fail the run).
  printf '\n%s\n\n' 'specstride: from specs to tested code'
  printf '\n%s\n\n' 'specstride: from specs to tested code' >> "$LOG" 2>/dev/null || true
}

# `log_rail [phase]` — the rail alone (no mark, no name), appended to run.log each
# time a gate opens or holds: an approved phase done, a rejection, a halt, the run
# complete. The live presenter re-stamps the same rail on the terminal, so this
# writes to the log only. `phase` is the gate in flight (C unless it has a
# verdict). Never fails the run.
log_rail() {
  [[ -f "$LIB_DIR/banner.py" ]] || return 0
  local CUR_PHASE="${1:-}"
  python3 "$LIB_DIR/banner.py" --rail-only --plain --phases "${#PHASES[@]}" \
    --states "$(banner_states)" >> "$LOG" 2>/dev/null || true
}

# `emit_run_stop <key value>...` — every orchestrator halt: the run_stop event,
# then the rail in run.log with the halted phase (its `phase` field) in flight.
emit_run_stop() {
  specstride_emit run_stop "$@"
  local args=("$@") i cur=""
  for (( i = 0; i + 1 < ${#args[@]}; i += 2 )); do
    [[ "${args[i]}" == phase ]] && cur="${args[i+1]}"
  done
  log_rail "$cur"
}

# ── inline live timeline (the "coding-agent working" view in THIS terminal) ──
# Resolve auto -> on iff stdout is a TTY and present.py exists. When on, a single
# background presenter tails the event stream and prints a clean scrolling
# timeline here; the noisy raw proposer/critic output is redirected to the log
# only (so the terminal stays legible). Killed on exit.
PRESENTER_PID=""
if [[ "$LIVE" == "auto" ]]; then
  if [[ -t 1 && -f "$LIB_DIR/present.py" ]]; then LIVE="true"; else LIVE="false"; fi
fi
stop_presenter() {
  [[ -n "$PRESENTER_PID" ]] || return 0
  # Give the follower a beat to narrate the final event (run_end/run_stop) it may
  # not have read yet, then stop it. Idempotent (EXIT may fire once).
  sleep 0.6
  kill "$PRESENTER_PID" 2>/dev/null || true
  PRESENTER_PID=""
}
start_presenter() {
  [[ "$LIVE" == "true" && -f "$LIB_DIR/present.py" ]] || return 0
  python3 "$LIB_DIR/present.py" --events "$SPECSTRIDE_EVENTS" --mode timeline --follow &
  PRESENTER_PID="$!"
  add_exit_hook stop_presenter
}
# In live mode, keep the raw command output OUT of the terminal — route it to the
# log file only. `emit_out` is where proposer/critic output goes.
if [[ "$LIVE" == "true" ]]; then
  emit_out() { cat >> "$LOG"; }        # swallow to log; presenter narrates instead
else
  emit_out() { tee -a "$LOG"; }        # legacy: raw output tee'd to the terminal
fi


# ── preflight spec validation (exit 3 on bad spec) ───────────────────────────
PHASE_COUNT="$(specstride_spec_validate "$SPECS")" || {
  echo "orchestrator.sh: invalid spec (see errors above): $SPECS" >&2
  exit "$E_SPEC"
}
mapfile -t PHASES < <(specstride_spec_phase_numbers "$SPECS")
LAST_PHASE="${PHASES[-1]}"

# ── pre-loop verification plan ───────────────────────────────────────────────
# The source specification remains authoritative. The canonical JSON plan is a
# hash-bound companion stored with this run; TEST_PLAN.md is its human projection.
# `required` fails closed when no safe test command is discoverable.
if [[ "$VERIFICATION" != "off" ]]; then
  _verification_args=(
    create
    --workdir "$WORKDIR"
    --specs "$SPECS"
    --format "$SPEC_FORMAT"
    --output "$TEST_PLAN"
    --json-output "$VERIFICATION_JSON"
  )
  [[ "$VERIFICATION" == "required" ]] && _verification_args+=( --required )
  [[ -n "$GENERATE_TESTS" ]] && _verification_args+=( --generate-tests "$GENERATE_TESTS" )
  # The declared command document is the caller's contract about what the gates
  # must execute. A relative path would resolve against whatever cwd the launcher
  # happened to have, so it is resolved here, once, and refused if absent —
  # discovering it is missing at the phase-3 gate is four hours too late.
  if [[ -n "$VERIFICATION_COMMANDS" ]]; then
    case "$VERIFICATION_COMMANDS" in /*) : ;; *) VERIFICATION_COMMANDS="$LAUNCH_DIR/$VERIFICATION_COMMANDS" ;; esac
    if [[ ! -s "$VERIFICATION_COMMANDS" ]]; then
      echo "orchestrator.sh: --verification-commands not found or empty: $VERIFICATION_COMMANDS" >&2
      exit "$E_SPEC"
    fi
    _verification_args+=( --verification-commands "$VERIFICATION_COMMANDS" )
  fi
  if ! python3 "$LIB_DIR/verification_plan.py" "${_verification_args[@]}" >> "$LOG" 2>&1; then
    echo "orchestrator.sh: verification preflight failed (see $LOG)" >&2
    exit "$E_SPEC"
  fi
fi

# ── infrastructure health check ──────────────────────────────────────────────
# Resolved and refused here, once, like the declared commands: a health check
# that silently does not exist is a loop that silently runs blind.
if [[ "$HEALTH_CMD" == auto ]]; then
  # The proposer writes and owns the check (proposer.sh resolve_health_check).
  export SPECSTRIDE_HEALTH_CMD=auto
  export SPECSTRIDE_HEALTH_AUTO_PATH="${SPECSTRIDE_HEALTH_AUTO_PATH:-$FEATURE_DIR/health-check}"
elif [[ -n "$HEALTH_CMD" ]]; then
  case "$HEALTH_CMD" in /*) : ;; *) HEALTH_CMD="$LAUNCH_DIR/$HEALTH_CMD" ;; esac
  if [[ ! -f "$HEALTH_CMD" || ! -x "$HEALTH_CMD" ]]; then
    echo "orchestrator.sh: --health-cmd is not an executable file: $HEALTH_CMD" >&2
    exit "$E_SPEC"
  fi
  export SPECSTRIDE_HEALTH_CMD="$HEALTH_CMD"
else
  unset SPECSTRIDE_HEALTH_CMD
fi

# ── per-phase pass ceilings: the declared document's own map ──────────────────
# Route 3 of §4.1. A phase's pass ceiling is a property of the work that phase
# has to do, and the verification-commands document is already where the operator
# writes what that work IS — so "phase 15 needs two hours because its command
# takes 93 minutes" belongs beside the command, not in a launcher's flags. An
# optional top-level {"phaseTimeouts": {"15": 7200}}; unknown top-level keys are
# ignored by the plan loader, but the document is hash-bound into the plan, so
# adding one re-plans (by design — the document is a contract).
declare -A PHASE_TIMEOUT_DECLARED=()
if [[ -n "$VERIFICATION_COMMANDS" && -s "$VERIFICATION_COMMANDS" ]]; then
  while IFS='=' read -r _n _secs; do
    [[ -n "$_n" ]] || continue
    if [[ ! "$_n" =~ ^[0-9]+$ || ! "$_secs" =~ ^[0-9]+$ || "$_secs" -le 0 ]]; then
      echo "orchestrator.sh: phaseTimeouts in $VERIFICATION_COMMANDS must map phase numbers to positive integer seconds (got '$_n' => '$_secs')" >&2
      exit "$E_SPEC"
    fi
    PHASE_TIMEOUT_DECLARED["$_n"]="$_secs"
  done < <(python3 - "$VERIFICATION_COMMANDS" <<'PY' 2>/dev/null
import json, sys
try:
    document = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
timeouts = document.get("phaseTimeouts") if isinstance(document, dict) else None
if isinstance(timeouts, dict):
    for phase, seconds in timeouts.items():
        print("%s=%s" % (phase, seconds))
PY
  )
fi

# ── IS_SANDBOX for root (headless skip-permissions) ──────────────────────────
if [[ "${EUID:-$(id -u)}" -eq 0 && -z "${IS_SANDBOX:-}" ]]; then
  export IS_SANDBOX=1
  SANDBOX_NOTE="root + IS_SANDBOX unset -> auto-set IS_SANDBOX=1"
fi

# ── wall-clock budget ────────────────────────────────────────────────────────
START_EPOCH="$(date +%s)"
# proposer.sh checks these itself inside a yield wait: the orchestrator only
# tests the budget at phase boundaries, and a yield can sit between two of them
# for hours while holding the workdir flock.
SPECSTRIDE_RUN_START_EPOCH="$START_EPOCH"
SPECSTRIDE_MAX_WALL_MIN="$MAX_WALL_MIN"
export SPECSTRIDE_RUN_START_EPOCH SPECSTRIDE_MAX_WALL_MIN
over_budget() {
  [[ "$MAX_WALL_MIN" =~ ^[0-9]+$ ]] || return 1
  (( MAX_WALL_MIN == 0 )) && return 1
  local now; now="$(date +%s)"
  (( (now - START_EPOCH) / 60 >= MAX_WALL_MIN ))
}

# ── derive the resume phase (first phase lacking GATE<N>-APPROVED) ───────────
derive_phase() {
  specstride_spec_first_unapproved "$SPECS" "$WORKDIR" "$GATES_DIR"
}

# Relocate any old root-level control files BEFORE deriving the resume phase, so
# a pre-existing GATE<N>-APPROVED is seen in its new home and we resume, not restart.
migrate_root_gate_files

CUR_PHASE=""
if [[ -n "$START_PHASE" ]]; then
  CUR_PHASE="$START_PHASE"
else
  CUR_PHASE="$(derive_phase)"
fi

# Detect the terminal background once, while this script still owns the terminal:
# banner.py and the backgrounded present.py both read SPECSTRIDE_BANNER_BG.
if [[ -t 1 && -z "${SPECSTRIDE_BANNER_BG:-}" && -f "$LIB_DIR/theme.py" ]]; then
  SPECSTRIDE_BANNER_BG="$(python3 "$LIB_DIR/theme.py" bg)" || SPECSTRIDE_BANNER_BG=""
  export SPECSTRIDE_BANNER_BG
fi
print_banner
log ""
log "specstride orchestrator start $(date -Is)"
log "  workdir  : $WORKDIR"
log "  specs    : $SPECS  ($PHASE_COUNT phases: ${PHASES[*]})"
log "  feature  : $SLUG   (state: $STATE_REL/)"
log "  proposer : $PROPOSER_BACKEND$([[ "$PROPOSER_INHERIT_PLUGINS" == 1 ]] && printf '  (inherits operator plugins/hooks/MCP)')"
# The model the critic will call and the window its prompts are sized for, from the
# one resolver both use (#110): a mismatch used to surface only as trim lines.
IFS=$'\t' read -r CRITIC_MODEL CRITIC_WINDOW < <(python3 "$LIB_DIR/critic.py" --describe "$CRITIC_BACKEND" 2>/dev/null)
log "  critic   : $CRITIC_BACKEND${CRITIC_MODEL:+  (model ${CRITIC_MODEL}, window ${CRITIC_WINDOW} tokens)}"
log "  max-rej  : $MAX_REJECTS   max-iter/phase: $MAX_ITER"
log "  timeouts : proposer ${PROPOSER_TIMEOUT}s  critic ${CRITIC_TIMEOUT}s   wall: ${MAX_WALL_MIN}min"
log "  git      : $GIT_COMMITS"
# Telemetry status must distinguish the four receiver states (FR-036), never a
# collapsed `telemetry: true`. At startup we can honestly claim only configured →
# reachable (a probe); acceptance/query-verification come later from the JSONL.
if [[ "$TELEMETRY" == "true" ]]; then
  log "  telemetry: $(specstride_telemetry_status_line loki "$LOKI_URL" "$SPECSTRIDE_EVENTS")"
else
  log "  telemetry: off (loki export not configured)"
fi
if [[ "$OTEL" == "true" ]]; then
  log "  otel     : $(specstride_telemetry_status_line otel "$OTEL_URL" "$SPECSTRIDE_EVENTS")"
fi
log "  verify   : $VERIFICATION$( [[ "$VERIFICATION" != "off" ]] && echo "  plan: $TEST_PLAN" )$( [[ -n "$GENERATE_TESTS" ]] && echo "  scaffolds: $GENERATE_TESTS" )"
if [[ "$HEALTH_CMD" == auto ]]; then
  log "  health   : auto — written by the proposer at ${SPECSTRIDE_HEALTH_AUTO_PATH#"$WORKDIR"/}$( [[ -x "$SPECSTRIDE_HEALTH_AUTO_PATH" ]] && echo " (present)" || echo " (not written yet)" )"
else
  log "  health   : ${HEALTH_CMD:-none — the loop cannot see its infrastructure (--health-cmd)}"
fi
log "  resume   : phase ${CUR_PHASE:-<all approved>}$( [[ -n "$START_PHASE" ]] && echo " (--start-phase)" )"
log "  run_id   : $SPECSTRIDE_RUN_ID"
log "  stop with: touch $STOP_FLAG"
[[ -n "${SANDBOX_NOTE:-}" ]] && log "  note     : $SANDBOX_NOTE"
log ""

# In live mode, give the terminal an immediate header (the presenter narrates the
# rest), then start the background presenter BEFORE the first event so nothing is
# missed. The full start-up record is in run.log; `specstride tail`/`--debug` show the raw feed.
if [[ "$LIVE" == "true" ]]; then
  # The splash already shows the name and the phases; say only what it doesn't.
  term ""
  term "  feature  $SLUG"
  term "  agents   proposer $PROPOSER_BACKEND, critic $CRITIC_BACKEND"
  term "  log      $LOG"
  term ""
fi
start_presenter

# Preflight warnings (#109) — never fatal: an enabled plugin leaving unignored
# files under the workdir's .claude/ (phase commits run `git add -A`), and another
# live Claude Code session with hooks/plugins in this workdir (the reverse guard
# cannot tell its writes from the proposer's). lib/preflight.py always exits 0.
_preflight_args=( --workdir "$WORKDIR" --self-pid "$$" )
[[ "$PROPOSER_INHERIT_PLUGINS" == "1" ]] && _preflight_args+=( --inherit-plugins )
while IFS=$'\t' read -r _pf_check _pf_detail; do
  [[ -n "$_pf_check" ]] || continue
  log "  WARN: preflight $_pf_check: $_pf_detail"
  specstride_emit preflight_warning check "$_pf_check" detail "$_pf_detail"
done < <(python3 "$LIB_DIR/preflight.py" "${_preflight_args[@]}" 2>/dev/null)
unset _preflight_args _pf_check _pf_detail

specstride_emit run_start workdir "$WORKDIR" phases "$PHASE_COUNT" feature "$SLUG" \
  proposer "$PROPOSER_BACKEND" critic "$CRITIC_BACKEND" resume "${CUR_PHASE:-done}" \
  states "$(banner_states)" \
  verification "$VERIFICATION" verification_plan "$VERIFICATION_JSON" \
  inherit_plugins "$PROPOSER_INHERIT_PLUGINS" \
  critic_model "${CRITIC_MODEL:-}" critic_window "${CRITIC_WINDOW:-}"

run_release_verification() {
  [[ "$VERIFICATION" == "required" ]] || return 0
  local release_evidence="$RUN_DIR/verification/release.json"
  local release_rc
  log "----- verification: release gate (fixed argv) -----"
  # One release gate on the host at a time (live 2026-10-05): two lanes' gates
  # overlap and their full root chains break each other's timing-sensitive
  # suites (148's time-limit characterizations die under load; whole chains
  # were truncated mid-suite). The lock is host-global, never per-workdir.
  (
    flock -x 9 || exit 1
    python3 "$LIB_DIR/verification_plan.py" run \
      --plan "$VERIFICATION_JSON" \
      --specs "$SPECS" \
      --phase release \
      --evidence-output "$release_evidence"
  ) 9>"/tmp/specstride-release-gate.lock" 2>&1 | emit_out
  release_rc="${PIPESTATUS[0]}"
  if [[ "$release_rc" -ne 0 ]]; then
    log "# HALT — release verification failed (exit $release_rc)."
    log "#   evidence: $release_evidence"
    emit_run_stop reason release_verification rc "$release_rc" \
      evidence "$release_evidence"
    exit "$E_REJECTS"
  fi
  specstride_emit verification_release_passed evidence "$release_evidence"
}

# Already fully done?
if [[ -z "$CUR_PHASE" ]]; then
  run_release_verification
  log "# All phases already approved. Nothing to do."
  specstride_emit run_end outcome all_approved
  log_rail
  exit "$E_OK"
fi

# ── git checkpoint after an approved phase ───────────────────────────────────
maybe_git_checkpoint() {
  local n="$1" title="$2"
  [[ "$GIT_COMMITS" == "auto" ]] || return 0
  git -C "$WORKDIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  # Only commit if there is something to commit.
  if [[ -z "$(git -C "$WORKDIR" status --porcelain 2>/dev/null)" ]]; then
    return 0
  fi
  git -C "$WORKDIR" add -A >/dev/null 2>&1 || true
  if git -C "$WORKDIR" commit -q -m "specstride: phase $n approved — ${title:-phase $n}" >/dev/null 2>&1; then
    log "----- git checkpoint: phase $n approved -----"
    specstride_emit git_checkpoint phase "$n"
  fi
}

# ── one-line gist of a critic feedback file (for digests / HALT trail) ───────
# Prefer a line that names an UNMET criterion (the actual rejection signal);
# fall back to the first substantive line, skipping headings, blockquotes, and the
# generic "The following must be addressed…" boilerplate the critic always emits.
feedback_gist() {
  local f="$1" g=""
  [[ -f "$f" ]] || return 0
  # Anchor on the critic's VERDICT tokens ("NOT MET", "NOT VERIFIED", "is not met",
  # "NOT SUBSTANTIATED") — these mark the actual rejection. Looser words like
  # "missing"/"does not" are NOT used: they also occur in prose describing a MET
  # criterion (e.g. "exit 2, missing palette") and would mis-anchor on it.
  g="$(grep -m1 -iE 'NOT (MET|VERIFIED|SUBSTANTIATED)|is not (met|verified|substantiated)' "$f" 2>/dev/null | sed 's/^[[:space:]*_-]*//' | cut -c1-160)"
  if [[ -z "$g" ]]; then
    # Deterministic-gate rejections carry no verdict token; their signal is the
    # failing-test roster the digest hoists. Without this the HALT trail and the
    # anti-fixation digest read "verification gate failed (exit 10)" N times, which
    # tells a human (and the proposer) nothing about WHICH check is red.
    g="$(grep -m1 -E '^- `(FAILED|ERROR) ' "$f" 2>/dev/null | sed 's/^- `//; s/`$//' | cut -c1-160)"
  fi
  if [[ -z "$g" ]]; then
    # No explicit verdict token: fall back to the first substantive line, skipping
    # headings, blockquotes, and the generic "The following must be addressed…".
    g="$(grep -m1 -E '^[^#>[:space:]]' "$f" 2>/dev/null \
         | grep -viE '^The following must be addressed' | cut -c1-160)"
  fi
  printf '%s' "$g"
}

# ── diagnostician (stuck-loop mitigation) ────────────────────────────────────
# A REJECT that names the SAME unmet-criteria signature the diagnostician already
# saw is not new information — the loop isn't converging, but re-asking the same
# question gets the same answer at the same cost. Fires the FIRST time each
# distinct signature appears (K=1, deliberately as early as possible — a
# diagnostician pass is one narrow critic-model call, not a full proposer+critic
# round trip, so the cost of firing on cases that might have self-resolved is
# small next to the cost of continuing to burn full passes blind). Never blocks
# or replaces the normal retry; it only ever adds GATE<N>-HINT.md for the next
# proposer prompt to read (see build_proposer_prompt).
# unmet_signature FEEDBACK_FILE — the stable identity of "what is still unmet".
# Keys the diagnostician (fire once per distinct signature) and the accelerator
# (which criteria to narrow to). Task IDs may carry a letter suffix (T044a,
# T049a, T077a in real Spec Kit plans); dropping it made a phase rejected ONLY on
# suffixed IDs look signature-less, so it fell to the prose hash and those
# criteria vanished from the accelerator's narrowed slice.
unmet_signature() {
  local fb="$1" sig
  sig="$(grep -o '\bT[0-9]\{2,\}[a-z]\?\b' "$fb" 2>/dev/null | sort -u | tr '\n' ',')"
  if [[ -z "$sig" ]]; then
    # Prose-only criteria (openspec-change / native prose phases) carry no stable
    # T### token to key on — fall back to a hash of the full feedback text so a
    # byte-identical re-rejection still dedups, but ANY change in what the critic
    # said (even reworded) is treated as new information worth another look.
    # The critic's terminal "VERDICT <nonce>: REJECTED" line carries a per-call
    # nonce, so hashing it would make every re-rejection look new. Strip it.
    sig="text:$(grep -vE '^VERDICT [0-9a-f]+:' "$fb" 2>/dev/null | sha256sum | cut -d' ' -f1)"
  fi
  printf '%s' "$sig"
}

SPECSTRIDE_DIAGNOSTICIAN="${SPECSTRIDE_DIAGNOSTICIAN:-true}"
maybe_run_diagnostician() {
  local n="$1" attempt="$2"
  [[ "$SPECSTRIDE_DIAGNOSTICIAN" == "true" ]] || return 0
  local fb="$GATES_DIR/GATE${n}-FEEDBACK.md"
  [[ -f "$fb" ]] || return 0
  local sig; sig="$(unmet_signature "$fb")"
  local marker="$GATES_DIR/.diagnosed-phase${n}"
  if [[ -f "$marker" && "$(cat "$marker" 2>/dev/null)" == "$sig" ]]; then
    return 0   # already diagnosed this exact unmet set; nothing new to say
  fi
  log "----- diagnostician: phase $n attempt $attempt (unmet set changed) -----"
  specstride_emit diagnostician_trigger phase "$n" attempt "$attempt"
  SPECSTRIDE_ROLE=diagnostician python3 "$LIB_DIR/critic.py" \
    --workdir "$WORKDIR" --specs "$SPECS" --phase "$n" --attempt "$attempt" \
    --provider "$CRITIC_BACKEND" --timeout "$CRITIC_TIMEOUT" \
    --format "$SPEC_FORMAT" --feature "$SLUG" --diagnose 2>&1 | emit_out
  printf '%s' "$sig" > "$marker"
}

# ── accelerator (acts on the diagnostician's hint) ────────────────────────────
# The diagnostician can say exactly what is wrong but cannot touch the tree (it is
# a tool-free critic call). Without an accelerator the next proposer pass re-reads
# the whole phase prompt to re-derive a fix the hint already spelled out. The
# accelerator IS that retry pass — proposer.sh with the same tools (and, by default,
# the same backend) but a NARROWED prompt: only the unmet criteria, the critic
# feedback, the hint as the primary instruction, and the previous evidence to
# splice. It replaces the wide proposer pass for exactly one attempt per
# diagnostician signature and never runs twice in a row: if the critic rejects
# the accelerated attempt, the full proposer pass runs next with a note of what
# the accelerator changed (GATE<N>-ACCELERATION.md). It counts toward MAX_REJECTS
# like any attempt. Disable with SPECSTRIDE_ACCELERATOR=false.
SPECSTRIDE_ACCELERATOR="${SPECSTRIDE_ACCELERATOR:-true}"
SPECSTRIDE_ACCELERATOR_BACKEND="${SPECSTRIDE_ACCELERATOR_BACKEND:-}"   # empty = the proposer's

# accelerator_due N PREV_ROLE — prints the diagnostician signature to act on and
# returns 0 when the next attempt should be an accelerator pass; 1 otherwise.
accelerator_due() {
  local n="$1" prev_role="${2:-}"
  [[ "$SPECSTRIDE_ACCELERATOR" == "true" ]] || return 1
  [[ "$prev_role" != "accelerator" ]] || return 1
  [[ -f "$GATES_DIR/GATE${n}-HINT.md" && -f "$GATES_DIR/GATE${n}-FEEDBACK.md" ]] || return 1
  local sig; sig="$(cat "$GATES_DIR/.diagnosed-phase${n}" 2>/dev/null)"
  [[ -n "$sig" ]] || return 1
  local done_sig; done_sig="$(cat "$GATES_DIR/.accelerated-phase${n}" 2>/dev/null)"
  [[ "$sig" != "$done_sig" ]] || return 1
  printf '%s' "$sig"
  return 0
}

# "T058,T066," → "T058|T066" (an ERE alternation); "" for a prose-only signature.
unmet_ids_re() {
  local sig="$1"
  [[ "$sig" == text:* ]] && return 0
  printf '%s' "$sig" | tr ',' '\n' | grep -E '^T[0-9]+[a-z]?$' | paste -sd'|' -
}

# What is modified in the workdir right now (git numstat vs HEAD + untracked
# files), one sorted line per path. Two snapshots bracket the accelerator pass so
# the acceleration note can name the files THAT pass touched, even though earlier
# attempts' changes are still uncommitted alongside them.
workdir_change_snapshot() {
  local out="$1"
  if git -C "$WORKDIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    {
      git -C "$WORKDIR" diff --numstat HEAD 2>/dev/null | awk -F'\t' '{print $3 "\t+" $1 "\t-" $2}'
      git -C "$WORKDIR" ls-files --others --exclude-standard 2>/dev/null | sed 's/$/\tnew/'
    } | sort > "$out"
  else
    : > "$out"
  fi
}

# The note the NEXT (wide) proposer pass reads so it does not redo the accelerator's
# work. Orchestrator-written (deterministic), plus the accelerator's own optional
# GATE<N>-ACCELERATOR-NOTE.md if it left one (blockers, a hint it judged wrong).
write_acceleration_note() {
  local n="$1" attempt="$2" sig="$3" before="$4" after="$5"
  local note="$GATES_DIR/GATE${n}-ACCELERATION.md"
  local what="${sig%,}"
  [[ "$sig" == text:* ]] && what="the criteria named in the critic feedback (prose, no IDs)"
  {
    echo "# Phase $n — accelerator pass (attempt $attempt)"
    echo
    echo "An accelerator pass (proposer tools, narrowed prompt) already acted on the"
    echo "diagnostician hint for: $what"
    echo "Its changes are in the tree. Do NOT redo them — verify they hold, then fix"
    echo "whatever the critic still rejects."
    echo
    echo "## Files this pass changed (vs HEAD; 'new' = untracked)"
    local changed=""
    [[ -s "$after" ]] && changed="$(comm -13 "$before" "$after" 2>/dev/null)"
    if [[ -n "$changed" ]]; then
      printf '%s\n' "$changed" | sed 's/^/- /'
    else
      echo "(none detected — not a git workdir, or the pass changed nothing)"
    fi
    if [[ -f "$GATES_DIR/GATE${n}-ACCELERATOR-NOTE.md" ]]; then
      echo
      echo "## The accelerator's own notes"
      cat "$GATES_DIR/GATE${n}-ACCELERATOR-NOTE.md"
    fi
  } > "$note"
  rm -f "$GATES_DIR/GATE${n}-ACCELERATOR-NOTE.md"
}

# ── build the accelerator prompt for phase N (attempt M) ──────────────────────
# Same evidence contract as the proposer, but scoped: the unmet criteria (by the
# diagnostician's T### signature), the feedback, the hint as the primary
# instruction, only THEIR verification obligations, and the archived evidence to
# splice. No constitution/spec/plan context block — the hint already did that
# reading; the proposer prompt still carries it for the wide pass.
build_accelerator_prompt() {
  local n="$1" attempt="$2" sig="$3" out="$4"
  local section title ids_re prev_ev
  section="$(specstride_spec_slice "$SPECS" "$n")"
  title="$(specstride_spec_phase_title "$SPECS" "$n")"
  ids_re="$(unmet_ids_re "$sig")"
  prev_ev="$(ls -t "$FEATURE_DIR/attempts/phase${n}"/*/GATE${n}-EVIDENCE.md 2>/dev/null | head -1)"
  {
    echo "You are the ACCELERATOR in an automated spec-driven loop. A previous attempt at"
    echo "this phase was REJECTED on a SMALL set of criteria, and a diagnostician (a"
    echo "second reviewer that saw the full, untruncated files) has already worked out"
    echo "why. Your job is NARROW: fix exactly those criteria, restage their proof,"
    echo "splice the previous evidence, then STOP. Do not re-verify or rework the rest."
    echo
    echo "## Working directory"
    echo "You are operating in: $WORKDIR"
    echo "Progress notes live in ${STATE_REL}/PROGRESS.md — read it FIRST, and append one"
    echo "short 'acceleration' entry when done. Keep the workdir ROOT clean — all your"
    echo "bookkeeping goes under ${STATE_REL}/, not here."
    echo
    echo "## Phase $n${title:+ — $title}: the criteria still UNMET"
    if [[ -n "$ids_re" ]]; then
      echo "Only these criteria were rejected. Everything else in the phase is already"
      echo "confirmed and pinned — its code and its evidence must be left exactly as is."
      echo
      printf '%s\n' "$section" | grep -E "^#|(^|[^A-Za-z0-9])(${ids_re})([^A-Za-z0-9]|$)"
    else
      echo "(the critic's feedback names no criterion IDs, so the whole phase spec follows;"
      echo "the feedback and hint below say which parts were rejected)"
      echo
      printf '%s\n' "$section"
    fi
    echo
    echo "## Critic feedback (${GATES_REL}/GATE${n}-FEEDBACK.md) — what must become true"
    cat "$GATES_DIR/GATE${n}-FEEDBACK.md"
    echo
    echo "## Diagnostician hint (${GATES_REL}/GATE${n}-HINT.md) — your PRIMARY instruction"
    echo "It was written with the full files in view and usually contains the exact fix."
    echo "Apply it unless the code proves it wrong; if it IS wrong, do the right fix and"
    echo "say why in ${GATES_REL}/GATE${n}-ACCELERATOR-NOTE.md (a short, optional note —"
    echo "also use it for anything you could not finish). A \`CASE: GROUNDING\` hint means"
    echo "the code is fine and only the proof slice / citation needs restaging."
    cat "$GATES_DIR/GATE${n}-HINT.md"
    echo
    echo "## Footprint rule — touch ONLY what the unmet criteria and the hint cite"
    echo "Confirmed criteria are pinned to a content hash of their backing files. Editing"
    echo "an unrelated file drops those pins and re-opens criteria that already passed —"
    echo "the exact non-convergence this pass exists to avoid. Run the tests that cover"
    echo "the files you change; do not reformat, rename, or tidy anything else."
    echo
    emit_foreign_files_rule
    emit_evidence_contract
    echo "## Evidence: splice, don't rewrite"
    if [[ -n "$prev_ev" ]]; then
      echo "The previous (rejected) evidence is archived at:"
      echo "  $prev_ev"
      echo "Read it. Produce the new ${GATES_REL}/GATE${n}-EVIDENCE.md by copying it and"
      echo "replacing ONLY the sections for the unmet criteria above (fresh, line-numbered"
      echo "proof slices under ${GATES_REL}/proofs/). Every other section stays byte-for-byte."
    else
      echo "No previous evidence is archived; write ${GATES_REL}/GATE${n}-EVIDENCE.md covering"
      echo "every criterion of the phase, with the unmet ones re-proven."
    fi
    echo "Write it ATOMICALLY: ${GATES_REL}/GATE${n}-EVIDENCE.md.tmp first, then \`mv\` it onto"
    echo "${GATES_REL}/GATE${n}-EVIDENCE.md. Its existence ends this pass, so write it LAST,"
    echo "after the code change and its tests are done."
    echo "This is attempt $attempt of $MAX_REJECTS for this phase."
    if [[ "$VERIFICATION" != "off" && -f "$VERIFICATION_JSON" ]]; then
      local vblock
      vblock="$(python3 "$LIB_DIR/verification_plan.py" slice \
        --plan "$VERIFICATION_JSON" --specs "$SPECS" --phase "$n" 2>/dev/null)"
      if [[ -n "$vblock" ]]; then
        echo
        # Keep the plan header, the "### VO-" blocks for the unmet IDs only (all
        # blocks for a prose signature), and drop the cumulative "- VO-" roster.
        printf '%s\n' "$vblock" | awk -v re="$ids_re" '
          /^### VO-/ { started = 1; keep = (re == "" || $0 ~ ("(^|[^A-Za-z0-9])(" re ")([^A-Za-z0-9]|$)")) }
          /^### /    { if ($0 !~ /^### VO-/) { started = 1; keep = 0 } }
          /^- VO-/   { next }
          { if (!started || keep) print }'
      fi
    fi
  } > "$out"
  append_budgeted_block "$out" yield_contract emit_yield_contract "$n" "$attempt"
}

# ── oscillation detector (W8) ────────────────────────────────────────────────
# A non-converging loop re-rejects a criterion that an EARLIER attempt had already
# cleared (a flip-flop) — the signature of the evidence lottery, not of real code
# gaps. We parse each attempt's GATE<N>-FEEDBACK.md for its unmet criterion IDs
# (T\d+ tokens) and, if any single criterion goes present→absent→present too many
# times, stop the run early with a pointer to this failure mode instead of silently
# burning to MAX_REJECTS. Threshold is env-overridable; default 2 reappearances.
# Prints "OSCILLATING <criterion> <count>" to stdout when tripped, else nothing.
# The kind of the newest critic verdict recorded for this phase+attempt —
# "APPROVED" | "REJECTED" | "MALFORMED", or empty when the critic never got far
# enough to record one. The event stream is the only place the kind survives:
# critic.py exits 10 for REJECTED and MALFORMED alike, so the exit code cannot
# tell "the critic read the evidence and said no" from "the critic never
# answered".
last_verdict_result() {
  local n="$1" attempt="$2"
  [[ -f "$SPECSTRIDE_EVENTS" ]] || return 0
  python3 - "$SPECSTRIDE_EVENTS" "$n" "$attempt" <<'PY'
import json, sys
path, phase, attempt = sys.argv[1], sys.argv[2], sys.argv[3]
found = ""
try:
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            if rec.get("event") != "verdict":
                continue
            if str(rec.get("phase")) == phase and str(rec.get("attempt")) == attempt:
                found = rec.get("result", "")
except OSError:
    pass
print(found)
PY
}

SPECSTRIDE_OSC_MAX="${SPECSTRIDE_OSC_MAX:-2}"
check_oscillation() {
  local n="$1"
  local -a fbs=()
  local d
  for d in "$FEATURE_DIR/attempts/phase${n}"/attempt*; do
    [[ -f "$d/GATE${n}-FEEDBACK.md" ]] && fbs+=( "$d/GATE${n}-FEEDBACK.md" )
  done
  # the current (not-yet-archived) attempt's feedback lives in the gates dir
  [[ -f "$GATES_DIR/GATE${n}-FEEDBACK.md" ]] && fbs+=( "$GATES_DIR/GATE${n}-FEEDBACK.md" )
  (( ${#fbs[@]} >= 4 )) || return 0   # a flip-flop needs several attempts to appear
  python3 - "$SPECSTRIDE_OSC_MAX" "$START_EPOCH" "${fbs[@]}" <<'PY'
import os, re, sys
thresh = int(sys.argv[1])
run_started = int(sys.argv[2])
# A resumed run is a new convergence window: feedback from earlier runs must not
# make its first rejection look like an immediate oscillation.
files = [f for f in sys.argv[3:] if os.path.getmtime(f) >= run_started]
# ordered list of unmet-criterion ID sets, one per attempt in this run
seqs = []
for f in files:
    try:
        txt = open(f, encoding="utf-8", errors="replace").read()
    except OSError:
        txt = ""
    seqs.append(set(re.findall(r'\bT\d{2,}[a-z]?\b', txt)))
ids = set().union(*seqs) if seqs else set()
worst_id, worst = None, 0
for cid in ids:
    seen_before = False
    prev = False
    reappears = 0
    for s in seqs:
        cur = cid in s
        if cur and not prev and seen_before:
            reappears += 1
        if cur:
            seen_before = True
        prev = cur
    if reappears > worst:
        worst, worst_id = reappears, cid
if worst_id is not None and worst > thresh:
    print("OSCILLATING %s %d" % (worst_id, worst))
PY
}

# ── archive a rejected attempt (stale-evidence rule) ─────────────────────────
# Moves GATE<N>-EVIDENCE.md + a snapshot of the feedback into the attempt dir so
# the proposer's next pass does real work (its gate isn't satisfied by stale
# evidence) and every attempt is auditable.
archive_attempt() {
  local n="$1" attempt="$2"
  local dir="$FEATURE_DIR/attempts/phase${n}/attempt${attempt}"
  # Attempts restart at 1 on resume. Never overwrite audit history from an older
  # run that used the same phase-local attempt number.
  if [[ -e "$dir" ]]; then
    dir="$FEATURE_DIR/attempts/phase${n}/attempt${attempt}-${SPECSTRIDE_RUN_ID}"
  fi
  mkdir -p "$dir"
  [[ -f "$GATES_DIR/GATE${n}-EVIDENCE.md" ]] && mv "$GATES_DIR/GATE${n}-EVIDENCE.md" "$dir/GATE${n}-EVIDENCE.md"
  [[ -f "$GATES_DIR/GATE${n}-FEEDBACK.md" ]] && cp "$GATES_DIR/GATE${n}-FEEDBACK.md" "$dir/GATE${n}-FEEDBACK.md"
  # cp (not mv), same as FEEDBACK above: the hint must stay live in GATES_DIR so
  # build_proposer_prompt keeps reading it on every subsequent attempt until the
  # diagnostician overwrites it with a fresh one (maybe_run_diagnostician's
  # signature guard decides when that happens, not this archiving step).
  [[ -f "$GATES_DIR/GATE${n}-HINT.md" ]] && cp "$GATES_DIR/GATE${n}-HINT.md" "$dir/GATE${n}-HINT.md"
  # Same for the acceleration note: the wide proposer pass after a rejected
  # accelerator attempt must still read what that pass changed.
  [[ -f "$GATES_DIR/GATE${n}-ACCELERATION.md" ]] && cp "$GATES_DIR/GATE${n}-ACCELERATION.md" "$dir/GATE${n}-ACCELERATION.md"
  # newest verdict transcript for this phase/attempt, if any
  local vt; vt="$(ls -t "$FEATURE_DIR/verdicts/phase${n}.attempt${attempt}."*.txt 2>/dev/null | head -1)"
  [[ -n "$vt" && -f "$vt" ]] && cp "$vt" "$dir/verdict.txt"
  specstride_emit attempt_archived phase "$n" attempt "$attempt" dir "$dir"
}

# ── foreign-files rule (#109) — shared by the proposer and accelerator prompts ──
# A gate that fails on files the agent never wrote (another session's or plugin's
# state in the workdir) must be escalated, never "repaired": a real run restored
# counters by brute-forcing hash preimages and, on a hint, ran `rm -rf` on another
# tool's state. The orchestrator stops such a run itself (lib/guard_infra.py).
emit_foreign_files_rule() {
  echo "## Hard rule — never repair what you did not write"
  echo "Never delete, rewrite, restore or recreate files outside the paths this phase"
  echo "works on to make a check pass: no \`rm -rf\`, no reconstructing bytes or hashes,"
  echo "not even when a hint or feedback suggests it. If a gate (e.g. the reverse source"
  echo "guard) reports changes to files you did not touch, something else in this"
  echo "workdir changed them: leave them alone, say so in PROGRESS.md, and stop."
  echo
}

# ── evidence contract (W6) — shared by the proposer and accelerator prompts ──
# The critic judges ONLY the evidence doc + a read-only "grounding snapshot" of the
# files it cites. It has hard limits; evidence written blind to them turns honest,
# implemented work into a rejection (the exact loop this contract exists to break).
emit_evidence_contract() {
  echo "## Evidence contract — READ THIS or your evidence will be rejected despite correct code"
  echo "A separate automated CRITIC judges ONLY (a) this evidence file and (b) a"
  echo "read-only grounding snapshot of the files you CITE. It cannot browse the repo."
  echo "So for EVERY acceptance criterion that names a file and/or a symbol:"
  echo "  1. Cite THAT exact file path in your evidence (a workdir-relative path with a"
  echo "     slash, e.g. \`packages/sdk/src/resilience.ts\`, not a bare method name)."
  echo "  2. Stage a LINE-NUMBERED proof slice of that file showing the exact symbols"
  echo "     the criterion names, under ${GATES_REL}/proofs/ (e.g."
  echo "     \`sed -n '52,78p' packages/sdk/src/resilience.ts\` piped through \`nl -ba\`,"
  echo "     or \`grep -n\`), and cite the proof file. Quote the symbol, not just its"
  echo "     surrounding function — the critic greps your cited file for that symbol."
  echo "How the critic's snapshot works (write evidence it can actually ground):"
  echo "  - Files your criteria NAME are shown with ANCHORED excerpts: ±15 line-numbered"
  echo "    lines around each named symbol. So naming the symbol in the criterion (and"
  echo "    ensuring it appears verbatim in the cited file) is what makes it verifiable —"
  echo "    a mid-file implementation IS reachable this way; a vague citation is not."
  echo "  - There is a per-snapshot byte budget. A snapshot line 'content excerpt"
  echo "    omitted — grounding byte budget reached' means the file was VERIFIED PRESENT;"
  echo "    it is NOT a missing file. Criterion-named files are never omitted, so cite"
  echo "    the precise path the criterion is about rather than dozens of tangential ones."
  echo "  - Cite files by real relative paths. Do NOT cite RPC method names (\`jobs.run\`,"
  echo "    \`events.subscribe@v1\`) as if they were files — they are not, and the critic"
  echo "    ignores them."
  echo
}

# ── prompt budget (risk 3) — budget the ASSEMBLED prompt, never each block ───
# The proposer prompt for one phase of the 002 run was already 174 KB, and the
# critic grew fit_to_window for exactly this reason: per-block budgets do not
# sum, so every block that is individually "small" can still overflow the
# window together. A new block is therefore appended only when the prompt it is
# joining still has room for it, and a block that does not fit is SAID OUT LOUD —
# an agent that silently never learned it could yield is the failure this guards.
#
# Saying it out loud was not enough. The yield contract is appended LAST, so once
# the unbudgeted parts of the prompt alone exceed the budget, it is the one block
# that is always dropped (project A 004, 2026-09-24/25: every phase from
# 5 on assembled 190-293 KB, so `yield_contract` was dropped every phase). The
# agent never learned it could yield. In phase 15 it spent passes 9-17 ending
# after ~30 s "to wait on the chain", 19 of 30 iterations. A protected block is
# about 2 KB and costs nothing next to what it prevents, so it is kept over budget
# (and said out loud) instead of dropped.
: "${SPECSTRIDE_PROMPT_MAX_BYTES:=180000}"
: "${SPECSTRIDE_PROMPT_PROTECTED_BLOCKS=yield_contract}"   # set it empty to protect nothing
append_budgeted_block() {
  local out="$1" name="$2"; shift 2
  local block have need
  block="$("$@")" || return 0
  [[ -n "$block" ]] || return 0
  have="$(wc -c < "$out" 2>/dev/null || echo 0)"
  need="$(printf '%s' "$block" | wc -c)"
  if (( SPECSTRIDE_PROMPT_MAX_BYTES > 0 && have + need > SPECSTRIDE_PROMPT_MAX_BYTES )) \
     && [[ " ${SPECSTRIDE_PROMPT_PROTECTED_BLOCKS//,/ } " == *" $name "* ]]; then
    log ">>> prompt block '$name' kept over budget (protected): ${have}B already assembled + ${need}B exceeds SPECSTRIDE_PROMPT_MAX_BYTES=${SPECSTRIDE_PROMPT_MAX_BYTES}"
    specstride_emit prompt_block_protected block "$name" assembled_bytes "$have" \
      block_bytes "$need" budget_bytes "$SPECSTRIDE_PROMPT_MAX_BYTES"
  elif (( SPECSTRIDE_PROMPT_MAX_BYTES > 0 && have + need > SPECSTRIDE_PROMPT_MAX_BYTES )); then
    log ">>> prompt block '$name' dropped: ${have}B already assembled + ${need}B exceeds SPECSTRIDE_PROMPT_MAX_BYTES=${SPECSTRIDE_PROMPT_MAX_BYTES}"
    specstride_emit prompt_block_dropped block "$name" assembled_bytes "$have" \
      block_bytes "$need" budget_bytes "$SPECSTRIDE_PROMPT_MAX_BYTES"
    return 0
  fi
  printf '\n%s\n' "$block" >> "$out"
}

# ── yield contract (§2) — shared by the proposer and accelerator prompts ─────
# Without this block no agent will ever use the protocol. The phase-15 incident
# proved the alternative: the agent invented its own, writing `setsid nohup`
# wrapper scripts (run4_chain.sh, finalise_p15.sh) so its work would outlive the
# pass being cut at the hard cap. It knew exactly what it needed; it just had no
# way to ask the harness for it.
emit_yield_contract() {
  local n="$1" attempt="$2"
  local artifact="$FEATURE_DIR/yield/phase${n}-attempt${attempt}-${SPECSTRIDE_RUN_ID}.json"
  echo "## If this phase depends on a job that cannot finish inside one pass: YIELD"
  echo "Do NOT sleep, poll, tail, or \`until ... done\` your way through a long job."
  echo "Waiting inside a pass costs a full context rebuild per pass and gets the pass"
  echo "killed at the ceiling — which also kills the job, because a job you start from"
  echo "your own Bash tool lives in the pass's process tree."
  echo "Instead, END THE PASS and let specstride do the waiting with no model session open."
  echo "Write this file ATOMICALLY (tmp then \`mv\`), then STOP without writing evidence:"
  echo "  $artifact"
  echo '```json'
  echo '{"contract": "specstride-pass-yield/v1",'
  echo ' "reason": "one line: what you are waiting on and why the evidence needs it",'
  echo ' "job": {"mode": "launch", "argv": ["/usr/bin/make", "live"], "cwd": "'"$WORKDIR"'"},'
  echo ' "resume_when": {"kind": "exit_code_file"},'
  echo ' "deadline_sec": 7200,'
  echo ' "on_resume": "exactly what the next pass should do with the result"}'
  echo '```'
  echo "- \`job.mode\`: \"launch\" (PREFERRED — specstride starts it in its own session, where no"
  echo "  pass kill can reach it) or \"adopt\" with \`"pid": N\` if you already started it"
  echo "  under \`setsid\`. An adopt naming a pid in this pass's own session is REFUSED."
  echo "- \`resume_when.kind\`: exit_code_file (defaults to the rc file specstride writes for a"
  echo "  job it launched) | pid (defaults to the job it launched) | file_exists |"
  echo "  file_stable (+ \`stable_sec\`) | grep (+ \`path\`, \`pattern\`)."
  echo "- \`deadline_sec\` is REQUIRED — the run holds this workdir for the whole wait."
  echo "- \`on_resume\` is handed back to you verbatim next pass, with the job's exit code"
  echo "  and a bounded slice of its log. Say what you will do with them."
  echo "- The wait also ends EARLY, and you are resumed with the reason, when the job dies"
  echo "  with its resume condition unmet, or when the operator's infrastructure health"
  echo "  check keeps failing while it runs. For a job that takes the infrastructure down"
  echo "  on purpose (a re-provision, a rebuild), add \`\"requires_healthy_infra\": false\`."
  if [[ "${SPECSTRIDE_HEALTH_CMD:-}" == auto ]]; then
    echo "- This run's infrastructure health check is YOURS: ${SPECSTRIDE_HEALTH_AUTO_PATH#"$WORKDIR"/}."
    echo "  Cite it by that path in GATE evidence whenever the phase touched live infrastructure."
  fi
  echo "A yield is not a failure: it does not count as an error, it is not a stall, and"
  echo "by default it does not even burn an iteration. Yielding on a 90-minute job is"
  echo "the CORRECT move; waiting for it inside the pass is the expensive one."
  echo
}

# ── build the proposer prompt for phase N (attempt M) ────────────────────────
build_proposer_prompt() {
  local n="$1" attempt="$2" out="$3"
  local section title
  section="$(specstride_spec_slice "$SPECS" "$n")"
  title="$(specstride_spec_phase_title "$SPECS" "$n")"
  {
    echo "You are the PROPOSER in an automated spec-driven loop. Do the work for"
    echo "ONE phase, then write its evidence and STOP."
    echo
    echo "## Working directory"
    echo "You are operating in: $WORKDIR"
    echo "Maintain your progress notes in ${STATE_REL}/PROGRESS.md (done / verified /"
    echo "blocked / next). Read it FIRST each pass; never redo verified work. Keep the"
    echo "workdir ROOT clean — all your bookkeeping goes under ${STATE_REL}/, not here"
    echo "(gate evidence/feedback files live in ${GATES_REL}/)."
    echo
    echo "## Your task: Phase $n${title:+ — $title}"
    echo "Implement everything the phase requires so that EVERY acceptance criterion"
    echo "below is genuinely satisfied. A separate automated critic will verify your"
    echo "evidence against these criteria and will reject unsupported claims."
    echo
    echo "## When (and only when) the phase is truly done"
    echo "Write your evidence to ${GATES_REL}/GATE${n}-EVIDENCE.md (path relative to the"
    echo "workdir; the ${GATES_REL}/ folder already exists). Write it ATOMICALLY: write"
    echo "${GATES_REL}/GATE${n}-EVIDENCE.md.tmp first, then \`mv\` it onto"
    echo "${GATES_REL}/GATE${n}-EVIDENCE.md (mv within the same folder is atomic, so the"
    echo "gate never sees a half file)."
    if [[ "$SPEC_FORMAT" != "native" ]]; then
      echo "The evidence must, for EACH checkbox task below, state concretely how it is"
      echo "completed and cite the exact files/paths it produced or changed. Do NOT write"
      echo "the evidence file until every task is actually done — its mere existence ends"
      echo "this phase."
    else
      echo "The evidence must, for EACH acceptance criterion, state concretely how it is"
      echo "met and cite the exact files/paths that prove it. Do NOT write the evidence"
      echo "file until the work is actually complete — its mere existence ends this phase."
    fi
    echo
    # ── evidence contract (W6) — make the critic able to ground your evidence ────
    # The critic judges ONLY the evidence doc + a read-only "grounding snapshot" of the
    # files you cite. It has hard limits; evidence written blind to them turns honest,
    # implemented work into a rejection (the exact loop this contract exists to break).
    emit_foreign_files_rule
    emit_evidence_contract
    # The criteria heading is adapter-specific: native calls them acceptance
    # criteria; a Spec Kit tasks.md phase is a checklist of deliverable tasks.
    if [[ "$SPEC_FORMAT" == "openspec-change" ]]; then
      echo "## OpenSpec tasks to complete (each \`- [ ]\` is required)"
    elif [[ "$SPEC_FORMAT" == "speckit-tasks" ]]; then
      echo "## Tasks to complete (each \`- [ ]\` is a required deliverable)"
    else
      echo "## Acceptance criteria (the phase spec)"
    fi
    echo "$section"
    # Document-set context (Spec Kit or OpenSpec) is read-only background. The
    # shared renderer owns discovery, priority, budgeting, and safe truncation.
    local ctx_block
    ctx_block="$(specstride_spec_render_context "$SPECS" 2>/dev/null)"
    if [[ -n "$ctx_block" ]]; then
      echo
      printf '%s\n' "$ctx_block"
    fi
    if [[ "$VERIFICATION" != "off" && -f "$VERIFICATION_JSON" ]]; then
      local verification_block
      verification_block="$(python3 "$LIB_DIR/verification_plan.py" slice \
        --plan "$VERIFICATION_JSON" --specs "$SPECS" --phase "$n" 2>/dev/null)"
      if [[ -n "$verification_block" ]]; then
        echo
        printf '%s\n' "$verification_block"
      fi
    fi
    if [[ -f "$GATES_DIR/GATE${n}-FEEDBACK.md" ]]; then
      echo
      echo "## A PRIOR ATTEMPT WAS REJECTED — this is attempt $attempt of $MAX_REJECTS"
      echo "The critic rejected your last evidence. Read the feedback below and address"
      echo "EVERY point before re-writing ${GATES_REL}/GATE${n}-EVIDENCE.md. Do not merely"
      echo "reassert; fix the actual gaps."
      echo
      echo "### Critic feedback (${GATES_REL}/GATE${n}-FEEDBACK.md)"
      cat "$GATES_DIR/GATE${n}-FEEDBACK.md"
      # Anti-fixation digest: one line per EARLIER attempt's rejection reason so the
      # proposer doesn't re-try a fix that was already rejected (the loop that HALTed
      # project D twice — it kept promoting copies each attempt). Cheap (~200
      # bytes/attempt); the full latest feedback above still carries the detail.
      local have_digest=""
      for d in "$FEATURE_DIR/attempts/phase${n}"/attempt*; do
        [[ -f "$d/GATE${n}-FEEDBACK.md" ]] || continue
        local gist
        gist="$(feedback_gist "$d/GATE${n}-FEEDBACK.md")"
        [[ -n "$gist" ]] || continue
        if [[ -z "$have_digest" ]]; then
          echo
          echo "### Earlier attempts were already rejected for THESE reasons — do NOT repeat those fixes"
          have_digest=1
        fi
        echo "- $(basename "$d"): ${gist}"
      done
      if [[ -f "$GATES_DIR/GATE${n}-HINT.md" ]]; then
        echo
        echo "### Diagnostician hint (${GATES_REL}/GATE${n}-HINT.md) — read this too"
        echo "A second pass with no grounding byte budget looked at why this phase"
        echo "keeps getting rejected. It is advisory, not authoritative — the critic"
        echo "feedback above still governs what must be true — but it may point"
        echo "straight at the fix (or explain that the critic itself couldn't see"
        echo "code that is already correct)."
        cat "$GATES_DIR/GATE${n}-HINT.md"
      fi
      if [[ -f "$GATES_DIR/GATE${n}-ACCELERATION.md" ]]; then
        echo
        echo "### An accelerator pass already acted on that hint (${GATES_REL}/GATE${n}-ACCELERATION.md)"
        echo "Its changes are in the tree. Do NOT redo them — verify they hold, then fix"
        echo "whatever the critic still rejects (the feedback above is the current verdict)."
        cat "$GATES_DIR/GATE${n}-ACCELERATION.md"
      fi
    fi
  } > "$out"
  append_budgeted_block "$out" yield_contract emit_yield_contract "$n" "$attempt"
}

# ── long-running phase jobs (survive across proposer passes) ────────────────
# ensure_long_job() now lives in specstride-lib.sh (already sourced above) so both
# this script AND proposer.sh's own per-pass loop can call it -- calling it
# only here, once per attempt before proposer.sh even starts, let a stale
# .done marker starve an entire multi-hour attempt with no further chance to
# launch (confirmed live 2026-08-30, project C phase 8: two full 3h passes
# ran with no long job ever launched). See specstride-lib.sh for the full history.

# ── resolve_proposer_timeout — this phase's pass ceiling, and where it came from
#
# `--proposer-timeout` is one number for a whole run, so it gets set for the
# worst phase: the phase whose work is a 93-minute live suite decides the ceiling
# for the phase that edits three files. A 90-minute cap on a pass that is stuck
# is 90 minutes of nothing, and with a long job or a declared verification
# command doing the waiting the ceiling should usually be derived DOWNWARD, not
# upward (design §4.1).
#
# Resolution order, first hit wins:
#   1. --proposer-timeout-phase N=SECONDS / SPECSTRIDE_PROPOSER_TIMEOUT_PHASE_<N>
#   2. "phaseTimeouts": {"N": SECONDS} in the --verification-commands document
#   3. the global --proposer-timeout
#   1.5 the learned value (step 5, `learn.py resolve`) — only under SPECSTRIDE_LEARNING=apply,
#       and only when an applied decision exists for this phase
#
# Prints "<seconds>\t<source>\t<arm>". The source is not decoration: an unsourced number
# is what makes budget archaeology expensive six hours into a run, so it is
# carried into the proposer_cap event beside the value.
#
# With nothing configured this returns $PROPOSER_TIMEOUT and the run behaves
# exactly as it did before this existed.
resolve_proposer_timeout() {
  local n="$1" shape="${2:-}"
  if [[ -n "${PHASE_TIMEOUT_OVERRIDE[$n]:-}" ]]; then
    printf '%s\t%s\t%s\n' "${PHASE_TIMEOUT_OVERRIDE[$n]}" "override" "baseline"
  else
    # Routes 2 and 3 first, as the fallback the learning layer is asked against.
    local fallback fallback_src
    if [[ -n "${PHASE_TIMEOUT_DECLARED[$n]:-}" ]]; then
      fallback="${PHASE_TIMEOUT_DECLARED[$n]}"; fallback_src="declared"
    else
      fallback="$PROPOSER_TIMEOUT"; fallback_src="global"
    fi
    # Route 1.5 (§4.1's learned value; step 5): ONLY when the operator has turned
    # application on, and only for a phase whose shape is known. `learn.py resolve`
    # prints the applied value for this (knob, phase, shape) or the fallback
    # unchanged, and beside it the arm: `applied` once a decision is in effect for
    # this (knob, phase, shape) — even one whose value equals the fallback, which
    # is why the value is not compared with the fallback — else `baseline`.
    # Anything unparseable falls through. Its notices go to the run log.
    if [[ "${SPECSTRIDE_LEARNING:-}" == "apply" && -n "$shape" ]]; then
      local learned="" arm=""
      IFS=$'\t' read -r learned arm < <(python3 "$LIB_DIR/learn.py" resolve --knob proposer_timeout \
                   --phase "$n" --default "$fallback" --feature-dir "$FEATURE_DIR" \
                   --phase-shape "$shape" 2>>"$LOG") || true
      if [[ "$learned" =~ ^[0-9]+$ && "$arm" == "applied" ]]; then
        printf '%s\t%s\t%s\n' "$learned" "learned" "applied"
        return 0
      fi
    fi
    printf '%s\t%s\t%s\n' "$fallback" "$fallback_src" "baseline"
  fi
}

# The yield predicate's poll interval (proposer.sh's SPECSTRIDE_YIELD_POLL) for
# phase N, resolved once per phase beside the pass ceiling and printed the same
# way, "<seconds>\t<source>":
#   override  the operator set SPECSTRIDE_YIELD_POLL (set-ness, not value: the
#             orchestrator never assigns it, only proposer.sh's `:=` default does)
#   learned   an applied `yield_poll_interval` decision, under SPECSTRIDE_LEARNING=apply
#   default   proposer.sh's own 30s
resolve_yield_poll() {
  local n="$1" shape="${2:-}" fallback=30
  if [[ -n "${SPECSTRIDE_YIELD_POLL+x}" ]]; then
    printf '%s\t%s\t%s\n' "$SPECSTRIDE_YIELD_POLL" "override" "baseline"
    return 0
  fi
  if [[ "${SPECSTRIDE_LEARNING:-}" == "apply" && -n "$shape" ]]; then
    local learned="" arm=""
    IFS=$'\t' read -r learned arm < <(python3 "$LIB_DIR/learn.py" resolve --knob yield_poll_interval \
                 --phase "$n" --default "$fallback" --feature-dir "$FEATURE_DIR" \
                 --phase-shape "$shape" 2>>"$LOG") || true
    if [[ "$learned" =~ ^[0-9]+$ && "$arm" == "applied" ]]; then
      printf '%s\t%s\t%s\n' "$learned" "learned" "applied"
      return 0
    fi
  fi
  printf '%s\t%s\t%s\n' "$fallback" "default" "baseline"
}

# One line per active learned decision — its latest evaluation, with the MDE
# beside the effect — on EVERY exit: run_end fires in a minority of real runs, and
# each run_stop path exits on its own, so this hangs on the EXIT trap. Read-only;
# only with the learning layer on and a learn.py that has `evaluate`.
learning_exit_summary() {
  [[ -n "${SPECSTRIDE_LEARNING:-}" && "${SPECSTRIDE_LEARNING}" != "off" ]] || return 0
  [[ -f "$FEATURE_DIR/learning/applied.json" ]] || return 0
  local line
  while IFS= read -r line; do
    printf '%s\n' "$line" | tee -a "$LOG"
  done < <(python3 "$LIB_DIR/learn.py" evaluate --report --feature-dir "$FEATURE_DIR" 2>/dev/null)
}
add_exit_hook learning_exit_summary

# "<size> <sha256 of those bytes>" of a file, or "absent".
prefix_digest() {
  local f="$1" size
  [[ -f "$f" ]] || { printf 'absent\n'; return 0; }
  size="$(stat -c %s "$f")"
  printf '%s %s\n' "$size" "$(head -c "$size" "$f" | sha256sum | cut -d' ' -f1)"
}
# True when the first <size> bytes recorded by prefix_digest are still there, unchanged.
# Growth is fine (appends); a shorter file or a different prefix is not.
prefix_intact() {
  local f="$1" before="$2" size sha
  [[ "$before" == "absent" ]] && return 0
  read -r size sha <<<"$before"
  [[ -f "$f" ]] || return 1
  (( $(stat -c %s "$f") >= size )) || return 1
  [[ "$(head -c "$size" "$f" | sha256sum | cut -d' ' -f1)" == "$sha" ]]
}

# ── the phase loop ───────────────────────────────────────────────────────────
run_phase() {
  local n="$1"
  local title; title="$(specstride_spec_phase_title "$SPECS" "$n")"
  # The phase's shape (number + title + criteria text): the key learned state is
  # filed under, so an edited phase stops inheriting what was learned about the old
  # one. Recorded on phase_start whatever the learning mode, so a run's samples can
  # be attributed later; empty only if the spec cannot be read.
  local shape; shape="$(specstride_spec_phase_shape "$SPECS" "$n" 2>/dev/null)" || shape=""
  local attempt=1
  specstride_emit phase_start phase "$n" title "$title" total "$PHASE_COUNT" shape "$shape"
  log ""
  log "===== PHASE $n${title:+ — $title}  ($(date -Is)) ====="
  sweep_stray_progress

  # A halted rejection can leave both feedback and its rejected evidence in the
  # live gates directory (notably the oscillation early-exit path in older runs).
  # Archive that evidence before invoking the proposer so resume cannot treat it
  # as newly completed work. Keep the feedback available for the repair prompt.
  if [[ -f "$GATES_DIR/GATE${n}-EVIDENCE.md" && -f "$GATES_DIR/GATE${n}-FEEDBACK.md" ]]; then
    archive_attempt "$n" "resume-${SPECSTRIDE_RUN_ID}"
  fi

  local prev_role=""
  local malformed_streak=0
  # This phase's pass ceiling, resolved once and named with its source.
  local phase_timeout phase_timeout_source phase_timeout_arm
  IFS=$'\t' read -r phase_timeout phase_timeout_source phase_timeout_arm \
    < <(resolve_proposer_timeout "$n" "$shape")
  local phase_yield_poll phase_yield_poll_source phase_yield_poll_arm
  IFS=$'\t' read -r phase_yield_poll phase_yield_poll_source phase_yield_poll_arm \
    < <(resolve_yield_poll "$n" "$shape")
  while (( attempt <= MAX_REJECTS + 1 )); do
    # stop.flag / budget checks at each phase-boundary step
    if [[ -f "$STOP_FLAG" ]]; then
      log ">>> stop.flag detected — halting cleanly (exit $E_STOP; rerun resumes)."
      emit_run_stop reason stop_flag phase "$n"
      rm -f "$STOP_FLAG"
      exit "$E_STOP"
    fi
    if over_budget; then
      log ">>> wall-clock budget (${MAX_WALL_MIN}min) exceeded — halting (exit $E_BUDGET)."
      emit_run_stop reason wall_budget phase "$n"
      exit "$E_BUDGET"
    fi

    ensure_long_job "$n" "$attempt"

    # step 4: prestage — declared commands marked `"stage": "prestage"` run ONCE
    # here, before the proposer, so the gate reuses the result instead of re-running
    # it (specstride-lib.sh:specstride_prestage_phase; no-op when none are declared).
    specstride_prestage_phase "$n" "$attempt"

    # Which agent takes this attempt: the wide proposer, or — right after a NEW
    # diagnostician hint — the narrowed accelerator (see accelerator_due).
    local role="proposer" backend="$PROPOSER_BACKEND" rem_sig=""
    if rem_sig="$(accelerator_due "$n" "$prev_role")"; then
      role="accelerator"
      backend="${SPECSTRIDE_ACCELERATOR_BACKEND:-$PROPOSER_BACKEND}"
    fi
    local prompt_file="$FEATURE_DIR/${role}-prompt.phase${n}.txt"
    local rem_before="" rem_after=""
    if [[ "$role" == "accelerator" ]]; then
      build_accelerator_prompt "$n" "$attempt" "$rem_sig" "$prompt_file"
      # Mark BEFORE the pass: one accelerator pass per diagnostician signature, even
      # if this pass is interrupted — the next attempt on the same signature is the
      # wide proposer pass, never a second acceleration of the same hint.
      printf '%s' "$rem_sig" > "$GATES_DIR/.accelerated-phase${n}"
      mkdir -p "$RUN_DIR/accelerator"
      rem_before="$RUN_DIR/accelerator/phase${n}-attempt${attempt}.before"
      rem_after="$RUN_DIR/accelerator/phase${n}-attempt${attempt}.after"
      workdir_change_snapshot "$rem_before"
      log "----- accelerator: phase $n attempt $attempt/$MAX_REJECTS ($backend) — acting on the hint for ${rem_sig%,} -----"
      specstride_prompt_fields "$prompt_file"
      specstride_emit accelerator_start phase "$n" attempt "$attempt" backend "$backend" criteria "${rem_sig%,}" \
        "${SPECSTRIDE_PROMPT_KV[@]}"
    else
      build_proposer_prompt "$n" "$attempt" "$prompt_file"
      log "----- proposer: phase $n attempt $attempt/$MAX_REJECTS ($PROPOSER_BACKEND) -----"
      specstride_prompt_fields "$prompt_file"
      specstride_emit proposer_start phase "$n" attempt "$attempt" backend "$PROPOSER_BACKEND" \
        "${SPECSTRIDE_PROMPT_KV[@]}"
    fi
    # The budget this pass runs under, and WHERE IT CAME FROM, recorded beside
    # the start of the pass it governs. Reconstructing that afterwards from a
    # halted run's flags, env and documents is the expensive part of budget
    # archaeology, so it is never left implicit.
    # `arm`/`yield_poll_arm` record which side of an evaluation this pass is on;
    # `tamper_bracket` that the prefix-immutability bracket below was taken for it.
    local bracket_on=""
    [[ -n "${SPECSTRIDE_LEARNING:-}" && "${SPECSTRIDE_LEARNING}" != "off" ]] && bracket_on="on"
    specstride_emit proposer_cap phase "$n" attempt "$attempt" role "$role" \
      seconds "$phase_timeout" source "$phase_timeout_source" arm "$phase_timeout_arm" \
      yield_poll "$phase_yield_poll" yield_poll_source "$phase_yield_poll_source" \
      yield_poll_arm "$phase_yield_poll_arm" tamper_bracket "$bracket_on"
    log "      pass ceiling: ${phase_timeout}s (${phase_timeout_source}); yield poll: ${phase_yield_poll}s (${phase_yield_poll_source})"
    prev_role="$role"

    local -a prop_args=(
      --workdir "$WORKDIR"
      --evidence "$GATES_DIR/GATE${n}-EVIDENCE.md"
      --prompt-file "$prompt_file"
      --backend "$backend"
      --max-iter "$MAX_ITER"
      --timeout "$phase_timeout"
      --yield-dir "$FEATURE_DIR/yield"
      --feature "$SLUG"
      --role "$role"
      --phase "$n"
      --attempt "$attempt"
      --invocation-id "${SPECSTRIDE_RUN_ID}-${role}-phase-${n}-attempt-${attempt}"
    )
    [[ "$TELEMETRY" == "true" ]] && prop_args+=( --stream-json --loki-url "$LOKI_URL" )
    # OTEL is independent of --telemetry; --stream-json is idempotent if both add it.
    [[ "$OTEL" == "true" ]] && prop_args+=( --stream-json --otel-url "$OTEL_URL" )
    [[ "$DEBUG" == "true" ]] && prop_args+=( --debug )
    [[ "$PROPOSER_INHERIT_PLUGINS" == "1" ]] && prop_args+=( --inherit-plugins )

    # The resolved poll interval rides on this one command, not an `export`: an
    # exported value would read as an operator override at the next phase's
    # set-ness test in resolve_yield_poll.
    # The tamper rule (05-evaluate-design.md §4), only with the learning layer on:
    # the proposer runs unsandboxed in this tree and appends to the same
    # events.jsonl, so appends are normal; rewriting any byte that existed before
    # the pass is not. The learning files are different (#111): only `specstride
    # learn` and the orchestrator between passes write them, so during a pass they
    # must stay byte-for-byte as they were — an appended or newly created `apply`
    # entry is a forged decision. The bracket is taken here, by the parent, per
    # invocation.
    local -a bracket_files=() bracket_before=() bracket_whole=()
    if [[ -n "$bracket_on" ]]; then
      bracket_files=( "$SPECSTRIDE_EVENTS" "$FEATURE_DIR/learning/applied.json"
                      "$FEATURE_DIR/learning/phase-$n.json" )
      bracket_whole=( "" 1 1 )
      local bf
      for bf in "${bracket_files[@]}"; do bracket_before+=( "$(prefix_digest "$bf")" ); done
    fi
    SPECSTRIDE_YIELD_POLL="$phase_yield_poll" \
      bash "$SCRIPT_DIR/proposer.sh" "${prop_args[@]}" 2>&1 | emit_out
    local prc="${PIPESTATUS[0]}"
    local bi
    for bi in "${!bracket_files[@]}"; do
      if [[ -n "${bracket_whole[$bi]}" ]]; then
        if [[ "$(prefix_digest "${bracket_files[$bi]}")" != "${bracket_before[$bi]}" ]]; then
          log "!!! learning: ${bracket_files[$bi]} changed during the proposer pass (only specstride learn writes it) — run excluded from every evaluation"
          specstride_emit events_tampered phase "$n" attempt "$attempt" file "${bracket_files[$bi]}"
        fi
      elif ! prefix_intact "${bracket_files[$bi]}" "${bracket_before[$bi]}"; then
        log "!!! learning: ${bracket_files[$bi]} lost or rewrote bytes that predate this pass — run excluded from every evaluation"
        specstride_emit events_tampered phase "$n" attempt "$attempt" file "${bracket_files[$bi]}"
      fi
    done

    if [[ "$role" == "accelerator" ]]; then
      workdir_change_snapshot "$rem_after"
      write_acceleration_note "$n" "$attempt" "$rem_sig" "$rem_before" "$rem_after"
      specstride_emit acceleration_note phase "$n" attempt "$attempt" note "$GATES_DIR/GATE${n}-ACCELERATION.md"
    fi

    # Proposer exits 6 when it saw stop.flag (graceful stop, or a `specstride stop
    # --now` kill followed by the flag check). That is a CLEAN stop: consume the
    # flag so the next rerun resumes instead of instantly stopping again.
    if [[ "$prc" -eq 6 ]]; then
      log ">>> stop.flag detected during proposer — halting cleanly (exit $E_STOP; rerun resumes)."
      emit_run_stop reason stop_flag phase "$n"
      rm -f "$STOP_FLAG"
      exit "$E_STOP"
    fi

    if [[ ! -f "$GATES_DIR/GATE${n}-EVIDENCE.md" ]]; then
      if [[ "$prc" -eq 4 ]]; then
        log ">>> proposer hit max-iter ($MAX_ITER) without evidence for phase $n — halting (exit $E_BUDGET)."
        emit_run_stop reason proposer_max_iter phase "$n"
        exit "$E_BUDGET"
      fi
      if [[ "$prc" -eq 8 ]]; then
        log ">>> proposer made no progress for phase $n — halting (exit $E_BUDGET)."
        log "#   Consecutive passes completed cleanly and changed NOTHING outside the"
        log "#   loop's own bookkeeping. That is what a phase blocked on a decision looks"
        log "#   like: the agent will not break a spec rule or weaken a criterion to get"
        log "#   past it, so it writes its reasoning and waits. This is NOT a timeout and"
        log "#   raising a budget will not clear it."
        log "#   Read, in this order:"
        log "#     - the newest agent note in $FEATURE_DIR/PROGRESS.md (it names the blocker)"
        log "#     - the phase's run note under the spec's runs/ directory (it usually lists"
        log "#       the options the operator has to choose between)"
        log "#   Record the decision where the note asks for it, then: specstride resume -w $WORKDIR"
        emit_run_stop reason proposer_no_progress phase "$n"
        exit "$E_BUDGET"
      fi
      if [[ "$prc" -eq 7 ]]; then
        log ">>> proposer aborted on consecutive agent errors for phase $n — halting (exit $E_BUDGET)."
        log "#   the agent pass repeatedly ended in error, or was repeatedly killed by the"
        log "#   watchdog (subtype watchdog_*: repeat_stall = same tool call over and over,"
        log "#   progress_stall = nothing written to disk, idle_timeout = the tree is dead)."
        log "#   A hard_cap kill is NOT counted here — it has its own breaker (exit 10)."
        log "#   Each killed pass left a checkpoint in $FEATURE_DIR/pass-checkpoints — read the"
        log "#   newest one first; it says what the agent was actually doing. Options:"
        log "#     - raise the per-pass timeout:  SPECSTRIDE_PROPOSER_TIMEOUT=3600 specstride resume -w $WORKDIR"
        log "#     - raise the error tolerance:    SPECSTRIDE_PROPOSER_MAX_ERRORS=5 specstride resume -w $WORKDIR"
        log "#     - loosen a futility detector:   SPECSTRIDE_PROPOSER_REPEAT_LIMIT=0 / SPECSTRIDE_PROPOSER_PROGRESS_TIMEOUT=0"
        log "#     - or fix the phase's live harness so a pass completes within the timeout."
        emit_run_stop reason proposer_consecutive_errors phase "$n"
        exit "$E_BUDGET"
      fi
      # A spent yield budget is not a failing agent either: the passes ended
      # cleanly and declared what they were waiting on. What ran out is the
      # WAIT, so the guidance is about the job, never about the model.
      if [[ "$prc" -eq 9 ]]; then
        log ">>> proposer's yield budget is spent for phase $n — halting (exit $E_BUDGET)."
        log "#   A pass ended cleanly while a job it depends on was still running, and"
        log "#   specstride waited for that job with no model session open — but the wait hit"
        log "#   the yield's own deadline_sec, or the run's wall-clock budget, or the"
        log "#   attempt yielded more than SPECSTRIDE_YIELD_MAX_PER_ATTEMPT (default 4) times."
        log "#   The job was LEFT ALONE, not killed: read its log first (named in the"
        log "#   yield_timeout event and in $FEATURE_DIR/yield-jobs/)."
        log "#     - if the job is simply slower than declared: raise that phase's"
        log "#       deadline_sec, or its pass ceiling (--proposer-timeout-phase $n=SECONDS)"
        log "#     - if the job is hung: fix the job; no budget here will help"
        log "#     - if the phase needs several long jobs in sequence, it is really several"
        log "#       phases — split it rather than raising SPECSTRIDE_YIELD_MAX_PER_ATTEMPT"
        log "#   Then: specstride resume -w $WORKDIR"
        emit_run_stop reason proposer_yield_budget phase "$n"
        exit "$E_BUDGET"
      fi
      # Cap exhaustion is a DIFFERENT cause from exit 7 and deserves different
      # guidance, so it gets its own arm before the catch-all below. Telling an
      # operator to "raise the cap" here is exactly how one project ended up with
      # SPECSTRIDE_PROPOSER_MAX_ERRORS=30 and no working breaker at all: the passes
      # were not failing, the work simply did not fit, and a bigger number buys
      # another full ceiling of nothing.
      if [[ "$prc" -eq 10 ]]; then
        log ">>> proposer hit the pass ceiling repeatedly for phase $n — halting (exit $E_BUDGET)."
        log "#   SPECSTRIDE_PROPOSER_MAX_CAPS (default 3) consecutive passes were killed at the"
        log "#   absolute pass ceiling (--proposer-timeout). That is a BUDGET signal, not an"
        log "#   agent error: the passes may have been productive the whole time. This phase's"
        log "#   work does not fit one pass."
        log "#   Read the newest checkpoint in $FEATURE_DIR/pass-checkpoints first. Then, in"
        log "#   order of preference:"
        log "#     - make the long step outlive the pass instead of filling it: declare it as"
        log "#       a long job (--long-job-phase $n --long-job-cmd '...') so the pass reads its"
        log "#       result rather than waiting for it"
        log "#     - split the phase so each pass has a finishable unit of work"
        log "#     - only if the work genuinely IS one indivisible pass, raise the ceiling:"
        log "#       SPECSTRIDE_PROPOSER_TIMEOUT=<seconds> specstride resume -w $WORKDIR"
        log "#   Note: those passes report no cost at all (a kill severs the provider stream),"
        log "#   so their pass_cost_unknown events — not a cost metric — are the honest record."
        emit_run_stop reason proposer_cap_exhausted phase "$n"
        exit "$E_BUDGET"
      fi
      log ">>> proposer exited ($prc) without writing evidence for phase $n — internal error."
      emit_run_stop reason proposer_no_evidence phase "$n" rc "$prc"
      exit "$E_INTERNAL"
    fi

    # ── deterministic verification + critic ────────────────────────────────
    # In required mode the fixed-argv test gate runs BEFORE the LLM critic. A
    # successful-looking evidence document cannot bypass a failing executable
    # witness. plan mode still gives both agents the obligations but is advisory.
    local verification_ok="true"
    local crc
    if [[ "$VERIFICATION" == "required" ]]; then
      local verification_evidence="$RUN_DIR/verification/phase-${n}-attempt-${attempt}.json"
      log "----- verification: phase $n attempt $attempt (fixed argv) -----"
      specstride_emit verification_start phase "$n" attempt "$attempt" plan "$VERIFICATION_JSON"
      python3 "$LIB_DIR/verification_plan.py" run \
        --plan "$VERIFICATION_JSON" \
        --specs "$SPECS" \
        --phase "$n" \
        --evidence-output "$verification_evidence" 2>&1 | emit_out
      local vrc="${PIPESTATUS[0]}"
      if [[ "$vrc" -ne 0 ]]; then
        verification_ok="false"
        crc=10
        {
          echo "# Phase $n deterministic verification gate rejected"
          echo
          echo "The fixed-argv verification gate failed (exit $vrc). The failing command"
          echo "below is the ONLY thing that can clear this gate. Fix the CODE it points"
          echo "at. Re-writing ${GATES_REL}/GATE${n}-EVIDENCE.md, regenerating proofs, or"
          echo "restating that the work is done will NOT change this result. If it names"
          echo "files outside this phase's paths that you did not touch, do NOT repair them"
          echo "(see the hard rule in your prompt): note it in PROGRESS.md and stop."
          echo
          echo "## What actually failed"
          echo
          # Without the failing argv, the failing-test roster, and the output tails the
          # proposer has nothing to act on: it re-asserts its evidence every attempt and
          # the loop burns to MAX_REJECTS on an unchanged failure. Best-effort by design.
          python3 "$LIB_DIR/verification_failure_digest.py" "$verification_evidence" 2>/dev/null \
            || echo "(failure digest unavailable — read the evidence document below)"
          echo
          echo "## References"
          echo
          echo "- Canonical verification plan: \`$VERIFICATION_JSON\`"
          echo "- Verification evidence: \`$verification_evidence\`"
          echo
          echo "The phase cannot be approved solely from the proposer or critic claim."
        } > "$GATES_DIR/GATE${n}-FEEDBACK.md"
        specstride_emit verification_failed phase "$n" attempt "$attempt" rc "$vrc" \
          evidence "$verification_evidence"
        # A reverse guard that failed only on paths no tool call of this attempt
        # named was changed by something else — an operator's concurrent Claude
        # Code session, a plugin's own state (#109). Rejecting would teach the
        # proposer to "repair" files it never wrote, so stop and hand it to the
        # operator instead. Anything undecidable stays the normal reject path.
        local infra_line
        infra_line="$(python3 "$LIB_DIR/guard_infra.py" classify --evidence "$verification_evidence" \
          --events "$SPECSTRIDE_EVENTS" --phase "$n" --attempt "$attempt" 2>/dev/null)"
        if [[ "${infra_line%%$'\t'*}" == "infra" ]]; then
          local infra_paths="${infra_line#*$'\t'}"
          specstride_emit verification_infra phase "$n" attempt "$attempt" paths "$infra_paths" \
            evidence "$verification_evidence"
          log ">>> phase $n: the source guard failed on paths this attempt never touched — halting (exit $E_BUDGET)."
          log "#   changed outside the output/state dirs by something other than the proposer:"
          log "#     ${infra_paths//,/ }"
          log "#   Usually another Claude Code session (or a plugin) writing in this workdir."
          log "#   Not counted as a reject. Close that session or move its state out of the"
          log "#   workdir, add the paths to the baseline inventory's \"excludes\" if they are"
          log "#   not source, restore them if they are, then: specstride resume -w $WORKDIR"
          emit_run_stop reason verification_infra phase "$n"
          exit "$E_BUDGET"
        fi
      else
        specstride_emit verification_passed phase "$n" attempt "$attempt" \
          evidence "$verification_evidence"
      fi
    fi

    if [[ "$verification_ok" == "true" ]]; then
      log "----- critic: phase $n attempt $attempt ($CRITIC_BACKEND) -----"
      local -a crit_args=(
        "$LIB_DIR/critic.py"
        --workdir "$WORKDIR"
        --specs "$SPECS"
        --phase "$n"
        --attempt "$attempt"
        --max-rejects "$MAX_REJECTS"
        --provider "$CRITIC_BACKEND"
        --timeout "$CRITIC_TIMEOUT"
        --format "$SPEC_FORMAT"
        --feature "$SLUG"
      )
      [[ "$VERIFICATION" != "off" ]] && crit_args+=( --verification-plan "$VERIFICATION_JSON" )
      [[ "$DEBUG" == "true" ]] && crit_args+=( --debug )

      # Attach this critic call's invocation identity + artifact path (invocation-v1).
      # A critic is a single, non-iterative turn, so its iteration is fixed at 0; the
      # invocation id is deterministic per (run, phase, attempt) so the artifact dir is
      # collision-free and matches the contract layout
      #   <feature-dir>/debug/invocations/<run>/critic/phase-<N>/attempt-<A>/iter-0/<id>/.
      # These are exported ONLY for this subprocess (env prefix), so role=critic never
      # leaks into the next proposer iteration; run/feature come from the exported globals.
      local crit_invocation_id crit_invocation_dir
      crit_invocation_id="${SPECSTRIDE_RUN_ID}-critic-phase-${n}-attempt-${attempt}"
      crit_invocation_dir="$FEATURE_DIR/debug/invocations/$SPECSTRIDE_RUN_ID/critic/phase-$n/attempt-$attempt/iter-0/$crit_invocation_id"

      SPECSTRIDE_ROLE=critic \
      SPECSTRIDE_ITERATION=0 \
      SPECSTRIDE_INVOCATION_ID="$crit_invocation_id" \
      SPECSTRIDE_INVOCATION_DIR="$crit_invocation_dir" \
        python3 "${crit_args[@]}" 2>&1 | emit_out
      crc="${PIPESTATUS[0]}"
    fi

    if [[ "$crc" -eq 0 && -f "$GATES_DIR/GATE${n}-APPROVED" ]]; then
      log "===== PHASE $n APPROVED (attempt $attempt) ====="
      # On APPROVED, archive any leftover feedback/hint so it can't leak forward,
      # and drop the diagnostician's signature marker so a future re-run of this
      # phase slug (a regression, a resumed feature) starts undiagnosed rather than
      # silently comparing against a stale signature from this approved run.
      if [[ -f "$GATES_DIR/GATE${n}-FEEDBACK.md" || -f "$GATES_DIR/GATE${n}-HINT.md" || -f "$GATES_DIR/GATE${n}-ACCELERATION.md" ]]; then
        local adir="$FEATURE_DIR/attempts/phase${n}/approved"
        mkdir -p "$adir"
        [[ -f "$GATES_DIR/GATE${n}-FEEDBACK.md" ]] && mv "$GATES_DIR/GATE${n}-FEEDBACK.md" "$adir/GATE${n}-FEEDBACK.md"
        [[ -f "$GATES_DIR/GATE${n}-HINT.md" ]] && mv "$GATES_DIR/GATE${n}-HINT.md" "$adir/GATE${n}-HINT.md"
        [[ -f "$GATES_DIR/GATE${n}-ACCELERATION.md" ]] && mv "$GATES_DIR/GATE${n}-ACCELERATION.md" "$adir/GATE${n}-ACCELERATION.md"
      fi
      rm -f "$GATES_DIR/.diagnosed-phase${n}" "$GATES_DIR/.accelerated-phase${n}"
      specstride_emit phase_done phase "$n" attempt "$attempt" title "$title"
      log_rail "$n"
      # ── tick the approved phase's task checkboxes ────────────────────────
      # The task list is the project's progress record, and until now nothing ever
      # ticked it: a fully approved feature still read "0 done". Ticked HERE — after
      # the critic's APPROVED, never before and never by the proposer — so a tick
      # can only mean "this phase passed its gate". Best-effort: a spec that cannot
      # be written is logged and the approval stands. SPECSTRIDE_TICK_TASKS=false
      # turns it off. Checkbox state is outside the plan hash, so nothing re-plans.
      if [[ "${SPECSTRIDE_TICK_TASKS:-true}" != "false" && "$SPEC_FORMAT" != "native" ]]; then
        local ticked=""
        if ticked="$(specstride_spec_tick_phase "$SPECS" "$n" 2>>"$LOG")"; then
          log "      ticked ${ticked:-0} task checkbox(es) of phase $n in $SPECS"
          specstride_emit tasks_ticked phase "$n" count "${ticked:-0}"
        else
          log "      WARN: could not tick phase $n task checkboxes in $SPECS (approval stands)"
        fi
      fi
      # ── learning: observe at phase_done ──────────────────────────────────
      # One per-phase observation written from every run of this feature (design §5.4;
      # the learn.py docstring explains why the runs directory, not this run's events:
      # observations are a by-product of the phase that just closed; decisions
      # live elsewhere, in applied.json). Best-effort by construction — it is
      # skipped unless the learning layer is on, skipped again when the
      # installed learn.py has no `observe` subcommand, and any failure is
      # logged to the run log and dropped. An approved phase is never undone by
      # a measurement of it.
      local -a shape_args=()
      [[ -n "$shape" ]] && shape_args=( --phase-shape "$shape" )
      if [[ -n "${SPECSTRIDE_LEARNING:-}" && "${SPECSTRIDE_LEARNING}" != "off" ]] \
         && python3 "$LIB_DIR/learn.py" observe --help >/dev/null 2>&1; then
        local observation="$FEATURE_DIR/learning/phase-$n.json"
        mkdir -p "$FEATURE_DIR/learning" 2>/dev/null || true
        if python3 "$LIB_DIR/learn.py" observe --events "$FEATURE_DIR/runs" \
             --phase "$n" "${shape_args[@]}" --out "$observation" >>"$LOG" 2>&1; then
          specstride_emit learning_observed phase "$n" path "$observation"
        else
          log "#   (learning: observing phase $n failed — continuing; the run is unaffected)"
        fi
      fi
      # ── end learning: observe at phase_done ──────────────────────────────
      # ── learning: evaluate at phase_done ─────────────────────────────────
      # Label every active decision for this phase against its recorded baseline
      # (roadmap/research/self-improvement-loops/05-evaluate-design.md). Same
      # discipline as observe: only with the layer on, skipped when the installed
      # learn.py has no `evaluate`, and a failure is logged and dropped — an
      # evaluation never costs an approved phase. It reads every run of the
      # feature and writes knob_evaluated into this run's stream.
      if [[ -n "${SPECSTRIDE_LEARNING:-}" && "${SPECSTRIDE_LEARNING}" != "off" ]] \
         && python3 "$LIB_DIR/learn.py" evaluate --help >/dev/null 2>&1; then
        if ! python3 "$LIB_DIR/learn.py" evaluate --events "$FEATURE_DIR/runs" --feature-dir "$FEATURE_DIR" \
               --phase "$n" "${shape_args[@]}" --events-file "$SPECSTRIDE_EVENTS" >>"$LOG" 2>&1; then
          log "#   (learning: evaluating phase $n failed — continuing; the run is unaffected)"
        fi
      fi
      # ── end learning: evaluate at phase_done ─────────────────────────────
      maybe_git_checkpoint "$n" "$title"
      return 0
    fi

    if [[ "$crc" -eq 3 ]]; then
      log ">>> critic config/usage error (exit 3) — halting."
      emit_run_stop reason critic_config phase "$n"
      exit "$E_SPEC"
    fi

    # REJECTED / MALFORMED (crc == 10 or other). Record and maybe retry.
    log "----- phase $n REJECTED on attempt $attempt/$MAX_REJECTS -----"
    specstride_emit reject phase "$n" attempt "$attempt"
    # a MALFORMED verdict is a critic parse failure, not a judgment: no rail
    if [[ "$(last_verdict_result "$n" "$attempt")" == "REJECTED" ]]; then log_rail "$n"; fi

    # Critic-outage breaker: MALFORMED means the critic produced no usable reply
    # at all — it timed out, was unreachable, or never emitted a verdict line —
    # so GATE<N>-FEEDBACK.md says "(no critic output)" and the attempt learned
    # nothing. Retrying the PROPOSER against that is a full agent pass (up to
    # MAX_ITER iterations) spent on zero information, and no other breaker can
    # see it: check_oscillation keys on criterion IDs, which a contentless
    # feedback has none of. Left alone the loop burns the entire MAX_REJECTS
    # budget on a critic that is simply down — observed live on another project
    # phase 8 (2026-08-30, "critic timed out after 300s", 30 attempts). Count
    # the consecutive ones and halt with a reason that names the real cause.
    if (( CRITIC_MALFORMED_LIMIT > 0 )); then
      if [[ "$(last_verdict_result "$n" "$attempt")" == "MALFORMED" ]]; then
        # Not (( x++ )): that returns status 1 on the 0→1 step, which would be
        # fatal if this script ever gains `set -e`.
        malformed_streak=$(( malformed_streak + 1 ))
        log ">>> critic returned no usable verdict (MALFORMED ${malformed_streak}/${CRITIC_MALFORMED_LIMIT})"
        specstride_emit critic_malformed phase "$n" attempt "$attempt" \
          streak "$malformed_streak" limit "$CRITIC_MALFORMED_LIMIT"
        if (( malformed_streak >= CRITIC_MALFORMED_LIMIT )); then
          archive_attempt "$n" "$attempt"
          log ""
          log "############################################################"
          log "# HALT — the critic is not answering (exit $E_INTERNAL)."
          log "#   $malformed_streak consecutive attempts on phase $n ended in a MALFORMED"
          log "#   verdict: the critic timed out, was unreachable, or returned no verdict"
          log "#   line. No feedback was produced, so every further proposer attempt would"
          log "#   run blind and the phase can never be approved. This is a CRITIC"
          log "#   AVAILABILITY problem, not a code gap — do not edit the spec."
          log "#   critic backend  : $CRITIC_BACKEND (timeout ${CRITIC_TIMEOUT}s)"
          log "#   latest verdicts : specstride verdicts -w $WORKDIR --feature $SLUG"
          log "#   Options:"
          log "#     - raise the critic timeout: SPECSTRIDE_CRITIC_TIMEOUT=900 specstride resume -w $WORKDIR"
          log "#     - point at a reachable critic: specstride resume -w $WORKDIR --critic <backend>"
          log "#     - raise the tolerance:      SPECSTRIDE_CRITIC_MALFORMED_LIMIT=5 specstride resume -w $WORKDIR"
          log "############################################################"
          emit_run_stop reason critic_unavailable phase "$n" \
            attempts "$attempt" streak "$malformed_streak"
          exit "$E_INTERNAL"
        fi
      else
        malformed_streak=0
      fi
    fi

    maybe_run_diagnostician "$n" "$attempt"

    # Oscillation breaker (W8): if a criterion the loop had already cleared is being
    # re-rejected (a flip-flop), the loop is not converging — stop now with a pointer to
    # the grounding/evidence-lottery failure mode rather than spending the rest of the
    # budget re-rolling the same dice.
    local osc; osc="$(check_oscillation "$n")"
    if [[ -n "$osc" ]]; then
      local osc_id osc_ct
      osc_id="$(awk '{print $2}' <<<"$osc")"
      osc_ct="$(awk '{print $3}' <<<"$osc")"
      # Preserve the stale-evidence invariant even on this early-exit path. Without
      # archiving, a later resume sees the rejected evidence, skips the proposer,
      # and sends the unchanged document straight back to the critic.
      archive_attempt "$n" "$attempt"
      log ""
      log "############################################################"
      log "# HALT — phase $n is OSCILLATING (exit $E_REJECTS). Not converging."
      log "#   criterion $osc_id was cleared and re-rejected $osc_ct time(s) across attempts."
      log "#   This is the signature of an EVIDENCE-GROUNDING problem (the critic sees a"
      log "#   different slice of the repo each attempt), NOT accumulating code gaps."
      log "#   Check the grounding snapshot for $osc_id's file (lib/critic.py W1/W2 anchored"
      log "#   excerpts) and the proposer's proof slices before treating it as a real gap."
      log "#   attempt history : $FEATURE_DIR/attempts/phase${n}/"
      log "############################################################"
      specstride_emit gate_oscillation phase "$n" attempt "$attempt" criterion "$osc_id" reappears "$osc_ct"
      emit_run_stop reason gate_oscillation phase "$n" attempts "$attempt"
      exit "$E_REJECTS"
    fi

    if (( attempt >= MAX_REJECTS )); then
      log ""
      log "############################################################"
      log "# HALT — phase $n exceeded MAX_REJECTS ($MAX_REJECTS). Human needed."
      log "#   latest evidence : $GATES_DIR/GATE${n}-EVIDENCE.md"
      log "#   latest feedback : $GATES_DIR/GATE${n}-FEEDBACK.md"
      [[ -f "$GATES_DIR/GATE${n}-HINT.md" ]] && \
        log "#   diagnostician hint : $GATES_DIR/GATE${n}-HINT.md (read this first)"
      [[ -f "$GATES_DIR/GATE${n}-ACCELERATION.md" ]] && \
        log "#   acceleration note   : $GATES_DIR/GATE${n}-ACCELERATION.md (what the accelerator changed)"
      log "#   attempt history : $FEATURE_DIR/attempts/phase${n}/"
      # Rejection trail: one line per attempt so a human sees at a glance whether the
      # loop was progressing or spinning on the same point.
      log "#   rejection trail:"
      for d in "$FEATURE_DIR/attempts/phase${n}"/attempt*; do
        [[ -f "$d/GATE${n}-FEEDBACK.md" ]] || continue
        log "#     $(basename "$d"): $(feedback_gist "$d/GATE${n}-FEEDBACK.md" | cut -c1-100)"
      done
      # Computed hypothesis: if the critic emitted a grounding_gap for this phase, the
      # cause is a TOOLING blind spot (a file exists but the critic couldn't ground
      # it) — point the human at the extractor, NOT the spec. Otherwise fall back to
      # the under-specified-criterion guess.
      if grep -q "\"event\":\"grounding_gap\"" "$SPECSTRIDE_EVENTS" 2>/dev/null; then
        gp="$(grep -o '"event":"grounding_gap"[^}]*"paths":"[^"]*"' "$SPECSTRIDE_EVENTS" 2>/dev/null | tail -1 | sed 's/.*"paths":"//;s/"$//')"
        log "#   HYPOTHESIS: TOOLING BLIND SPOT — the critic could not ground [$gp]"
        log "#   though it exists on disk. This is NOT an under-specified spec. Fix the"
        log "#   critic's path extractor (lib/critic.py extract_paths / grounding_gap),"
        log "#   then rerun to resume — do not edit SPECS.md."
      else
        log "#   HYPOTHESIS: likely an under-specified acceptance criterion. Arbitrate"
        log "#   (often by editing SPECS.md), then rerun to resume."
      fi
      log "############################################################"
      emit_run_stop reason max_rejects phase "$n" attempts "$attempt"
      exit "$E_REJECTS"
    fi

    # Archive the rejected attempt (stale-evidence rule) BEFORE the retry, so the
    # proposer's file-existence gate isn't instantly satisfied by the old file.
    archive_attempt "$n" "$attempt"
    (( attempt++ ))
  done
  # Unreachable in practice (the MAX_REJECTS branch exits), but be safe.
  return 1
}

# ── drive phases from CUR_PHASE to the last ──────────────────────────────────
for phase in "${PHASES[@]}"; do
  (( phase < CUR_PHASE )) && continue
  run_phase "$phase"
done

run_release_verification

log ""
log "# DONE — all $PHASE_COUNT phase(s) approved. $(date -Is)"
specstride_emit run_end outcome all_approved phases "$PHASE_COUNT"
log_rail
exit "$E_OK"
