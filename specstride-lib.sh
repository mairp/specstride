#!/usr/bin/env bash
# specstride-lib.sh — shared helpers sourced by orchestrator.sh, proposer.sh, specstride.
#
# Pure functions only, with ONE deliberate exception: sourcing this file runs the
# legacy-name compatibility mapping below (specstride_env_compat), so every script
# that sources it sees SPECSTRIDE_* names regardless of what the caller exported.
# Provides:
#   * the state-dir name (STATE_DIRNAME) and its legacy fallback
#     (specstride_state_dirname), plus the legacy env-var mapping
#     (specstride_env_compat) — the single bash home of both compatibility rules;
#     lib/specstride_env.py mirrors them for the python side.
#   * spec phase parsing / validation / slicing — thin shims that delegate to
#     lib/specstride_spec.py, the SINGLE source of truth for every supported spec
#     format (native SPECS.md + GitHub Spec Kit tasks.md). The grammar used to be
#     duplicated here in awk and again in lib/critic.py; both now call one parser.
#   * one structured event stream  (.specstride/events.jsonl + run.log), the single
#     source both the presenter and Loki consume
#   * small string/JSON helpers
#
# Deliberately dependency-light (bash + coreutils + python3 stdlib) so the public
# repo stays clone-and-run. No pip, no jq. python3 is already required by the
# critic/presenter, so the spec shims add no new dependency class.

# ─────────────────────────────────────────────────────────────────────────────
#  Names and legacy compatibility (Specstride was formerly Wiggum)
# ─────────────────────────────────────────────────────────────────────────────
# The per-workdir state directory. A fresh workdir gets STATE_DIRNAME; a workdir
# that only has the legacy directory keeps using it (never moved: live runs commit
# into it). lib/specstride_env.py holds the python mirror of these constants.
STATE_DIRNAME=".specstride"
LEGACY_STATE_DIRNAME=".wiggum"
# Environment variables: SPECSTRIDE_<X> set wins; else the legacy <prefix><X>;
# else the script's built-in default.
LEGACY_ENV_PREFIX="WIGGUM_"

# Set STATE_BASENAME to the state-dir NAME (not path) to use under workdir $1: the
# legacy name only when .specstride/ is absent and the legacy dir exists. Logs a
# one-line notice to stderr once per process tree: call it directly (not in $(…))
# so the exported "shown" flag reaches the child scripts and they stay quiet.
specstride_resolve_state_dir() {
  local wd="${1:-$PWD}"
  if [[ ! -d "$wd/$STATE_DIRNAME" && -d "$wd/$LEGACY_STATE_DIRNAME" ]]; then
    if [[ -z "${SPECSTRIDE_STATE_NOTICE_SHOWN:-}" ]]; then
      echo "specstride: using legacy state dir $wd/$LEGACY_STATE_DIRNAME (no $STATE_DIRNAME/ there; it is not moved)" >&2
      export SPECSTRIDE_STATE_NOTICE_SHOWN=1
    fi
    STATE_BASENAME="$LEGACY_STATE_DIRNAME"
  else
    STATE_BASENAME="$STATE_DIRNAME"
  fi
}

# Echo form of specstride_resolve_state_dir, for one-off use in $(…).
specstride_state_dirname() {
  specstride_resolve_state_dir "$@"
  printf '%s' "$STATE_BASENAME"
}

# Map every legacy <prefix><X> shell variable to SPECSTRIDE_<X> when the new name
# is unset, exporting the result. Idempotent: run once at source time and again
# after a .env is sourced. Prints ONE deprecation line per process when any legacy
# name was actually used (a set SPECSTRIDE_<X> means the legacy one was ignored).
specstride_env_compat() {
  local old suffix new used=()
  while IFS= read -r old; do
    suffix="${old#"$LEGACY_ENV_PREFIX"}"
    new="SPECSTRIDE_$suffix"
    [[ -n "${!new+x}" ]] && continue
    export "$new=${!old}"
    used+=("$old")
  done < <(compgen -v "$LEGACY_ENV_PREFIX" 2>/dev/null)
  if (( ${#used[@]} )) && [[ -z "${_SPECSTRIDE_ENV_NOTICE_SHOWN:-}" ]]; then
    echo "specstride: deprecated ${LEGACY_ENV_PREFIX}* variables read as SPECSTRIDE_*: ${used[*]} (rename them)" >&2
    _SPECSTRIDE_ENV_NOTICE_SHOWN=1
  fi
}
specstride_env_compat

# ─────────────────────────────────────────────────────────────────────────────
#  JSON helpers (no jq)
# ─────────────────────────────────────────────────────────────────────────────
# Escape a string for embedding inside a JSON double-quoted value.
specstride_json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"     # backslash first
  s="${s//\"/\\\"}"     # double quote
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/}"      # drop CR
  s="${s//$'\n'/\\n}"   # newline -> \n
  printf '%s' "$s"
}

# ─────────────────────────────────────────────────────────────────────────────
#  Run lock owner record (.specstride/lock)
#
#  The orchestrator flocks .specstride/lock for the whole run and writes ONE
#  JSON line into it:
#    {"pid":N,"starttime":T,"run_id":"…","host":"…","started":"<ISO-8601>"}
#  starttime is /proc/<pid>/stat field 22 (clock ticks since boot), so a reader
#  can tell the owner from an unrelated process that reused the pid. The file is
#  removed on exit (EXIT trap; bash also runs it on an untrapped INT/TERM) after
#  run_end/run_stop is written, so a lock file left behind means the run died
#  without its trap (SIGKILL, OOM, power loss). Files written before this format
#  hold "<run_id> <date>" (legacy) and say nothing about liveness.
# ─────────────────────────────────────────────────────────────────────────────
# Field 22 of /proc/<pid>/stat; empty + status 1 when unknown. comm (field 2) may
# hold spaces and parentheses, so split after the LAST ") ".
specstride_proc_starttime() {
  local stat rest fields
  stat="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
  [[ -n "$stat" ]] || return 1
  rest="${stat##*) }"
  read -r -a fields <<<"$rest"   # fields[0] is field 3
  [[ -n "${fields[19]:-}" ]] || return 1
  printf '%s\n' "${fields[19]}"
}

# The owner record for run id $1, held by pid $2 (default: this shell, $$).
specstride_lock_owner_json() {
  local run_id="$1" pid="${2:-$$}" st host
  st="$(specstride_proc_starttime "$pid" 2>/dev/null)" || st=""
  host="${HOSTNAME:-$(hostname 2>/dev/null || echo unknown)}"
  printf '{"pid":%s,"starttime":%s,"run_id":"%s","host":"%s","started":"%s"}\n' \
    "$pid" "${st:-null}" "$(specstride_json_escape "$run_id")" \
    "$(specstride_json_escape "$host")" "$(date -Is 2>/dev/null || date)"
}

# Classify a lock file: prints one of
#   absent  — no file
#   live    — JSON record whose pid is alive with the recorded starttime
#   dead    — JSON record whose pid is gone or was reused (starttime differs)
#   foreign — JSON record written on another host (liveness unknowable here)
#   legacy  — pre-JSON "<run_id> <date>" content (or unreadable JSON)
specstride_lock_state() {
  local f="$1"
  [[ -f "$f" ]] || { echo absent; return 0; }
  python3 - "$f" <<'PY'
import json, os, socket, sys
try:
    o = json.loads(open(sys.argv[1]).read().strip() or "x")
    pid = int(o["pid"])
except Exception:
    print("legacy"); sys.exit(0)
host = o.get("host")
if host and host not in (socket.gethostname(), os.environ.get("HOSTNAME")):
    print("foreign"); sys.exit(0)
try:
    raw = open(f"/proc/{pid}/stat").read()
except OSError:
    print("dead"); sys.exit(0)
fields = raw.rsplit(") ", 1)[-1].split()
st = o.get("starttime")
print("live" if st is None or (len(fields) > 19 and fields[19] == str(st)) else "dead")
PY
}

# ─────────────────────────────────────────────────────────────────────────────
#  Event stream — ONE structured event, two sinks (presenter + optional Loki).
#
#  Requires the caller to have set:  SPECSTRIDE_EVENTS (path to events.jsonl),
#  SPECSTRIDE_RUN_ID, SPECSTRIDE_TASK, SPECSTRIDE_BACKEND_LABEL.  All optional; missing ones
#  are simply omitted. Emitting is best-effort and never fails the loop.
#
#  Usage:  specstride_emit <event-name> [key value] [key value] ...
#    e.g.  specstride_emit verdict phase 2 result REJECTED attempt 1 reason "no test"
# ─────────────────────────────────────────────────────────────────────────────
specstride_emit() {
  local ev="$1"; shift || true
  local ts; ts="$(date +%s.%N 2>/dev/null || date +%s)"
  local iso; iso="$(date -Is 2>/dev/null || date)"
  local line="{"
  line+="\"ts\":\"$(specstride_json_escape "$ts")\""
  line+=",\"time\":\"$(specstride_json_escape "$iso")\""
  line+=",\"event\":\"$(specstride_json_escape "$ev")\""
  [[ -n "${SPECSTRIDE_RUN_ID:-}" ]]        && line+=",\"run_id\":\"$(specstride_json_escape "$SPECSTRIDE_RUN_ID")\""
  [[ -n "${SPECSTRIDE_TASK:-}" ]]          && line+=",\"task\":\"$(specstride_json_escape "$SPECSTRIDE_TASK")\""
  [[ -n "${SPECSTRIDE_BACKEND_LABEL:-}" ]] && line+=",\"backend\":\"$(specstride_json_escape "$SPECSTRIDE_BACKEND_LABEL")\""
  # Ambient correlation the orchestrator exports once per run so every lifecycle
  # event carries it without each call site repeating it. `feature` lets remote
  # copies be queried per Prime run (FR-032). `trace_id` is OPTIONAL distributed-
  # trace context (FR-033): emitted only when a trace already exists upstream —
  # never synthesized here, so local recording never depends on trace creation.
  [[ -n "${SPECSTRIDE_FEATURE:-}" ]]       && line+=",\"feature\":\"$(specstride_json_escape "$SPECSTRIDE_FEATURE")\""
  [[ -n "${SPECSTRIDE_TRACE_ID:-}" ]]      && line+=",\"trace_id\":\"$(specstride_json_escape "$SPECSTRIDE_TRACE_ID")\""
  # remaining args are key/value pairs
  while [[ $# -gt 1 ]]; do
    local k="$1" v="$2"; shift 2
    line+=",\"$(specstride_json_escape "$k")\":\"$(specstride_json_escape "$v")\""
  done
  line+="}"
  if [[ -n "${SPECSTRIDE_EVENTS:-}" ]]; then
    printf '%s\n' "$line" >> "$SPECSTRIDE_EVENTS" 2>/dev/null || true
  fi
  # Also emit to the optional Loki shipper when telemetry is on. Best-effort.
  if [[ "${SPECSTRIDE_TELEMETRY:-false}" == "true" && -n "${SPECSTRIDE_SHIP:-}" && -n "${SPECSTRIDE_LOKI_URL:-}" ]]; then
    printf '%s\n' "$line" | python3 "$SPECSTRIDE_SHIP" event \
      --loki "$SPECSTRIDE_LOKI_URL" --task "${SPECSTRIDE_TASK:-specstride}" \
      --backend "${SPECSTRIDE_BACKEND_LABEL:-specstride}" --run-id "${SPECSTRIDE_RUN_ID:-}" \
      --event "$ev" --json-stdin >/dev/null 2>&1 || true
  fi
  # Parallel, independent OTEL sink (dual-ship). Best-effort; gated separately so
  # either backend can run alone or together. Reuses the same events.jsonl line.
  if [[ "${SPECSTRIDE_OTEL_ENABLED:-false}" == "true" && -n "${SPECSTRIDE_OTEL_SHIP:-}" && -n "${SPECSTRIDE_OTEL_URL:-}" ]]; then
    printf '%s\n' "$line" | python3 "$SPECSTRIDE_OTEL_SHIP" event \
      --otel "$SPECSTRIDE_OTEL_URL" --task "${SPECSTRIDE_TASK:-specstride}" \
      --backend "${SPECSTRIDE_BACKEND_LABEL:-specstride}" --run-id "${SPECSTRIDE_RUN_ID:-}" \
      --event "$ev" --json-stdin >/dev/null 2>&1 || true
  fi
}

# Locate a prompt for the trace: fills SPECSTRIDE_PROMPT_KV with the specstride_emit
# key/value words `prompt_path <abs> prompt_sha256 <hex> prompt_bytes <n>` (the event,
# and so Loki, never carries the text; ralph_otel_spans reads the file onto the
# span's input.value). Empty when the file is unreadable.
specstride_prompt_fields() {
  local f="$1" sha bytes
  SPECSTRIDE_PROMPT_KV=()
  [[ -r "$f" ]] || return 0
  sha="$(sha256sum "$f" 2>/dev/null)"; sha="${sha%% *}"
  bytes="$(wc -c < "$f" 2>/dev/null)"; bytes="${bytes//[[:space:]]/}"
  [[ "$f" = /* ]] || f="$PWD/$f"
  SPECSTRIDE_PROMPT_KV=( prompt_path "$f" prompt_sha256 "$sha" prompt_bytes "$bytes" )
}

# W3C traceparent of the run's innermost open scope among $1 (comma list, e.g.
# "iter,attempt"), so a child agent nests its spans under it. Empty when traces are
# off or nothing is open. Best-effort, never fails.
specstride_traceparent() {
  [[ "${SPECSTRIDE_OTEL_ENABLED:-false}" == "true" && -n "${SPECSTRIDE_RUN_ID:-}" ]] || return 0
  python3 "$_SPECSTRIDE_LIB_DIR/lib/ralph_otel_spans.py" traceparent \
    --run-id "$SPECSTRIDE_RUN_ID" --scope "${1:-}" 2>/dev/null || true
}

# ─────────────────────────────────────────────────────────────────────────────
#  Spec parsing — thin shims over lib/specstride_spec.py (the single source of truth).
#
#  A "phase" is the unit the loop gates on. The concrete grammar depends on the
#  spec format, chosen automatically by the parser (or forced with
#  SPECSTRIDE_SPEC_FORMAT / the orchestrator's --spec-format):
#    * native        — "## Phase <N>" + "### Acceptance criteria" (the original).
#    * speckit-tasks — a GitHub Spec Kit tasks.md ("## Phase N:" + "- [ ] T###").
#    * openspec-change — an OpenSpec change tasks.md ("## N. Title" + "- [ ] N.N").
#
#  These shims keep the exact names, arguments, stdout and exit codes the awk had,
#  so every call site in orchestrator.sh and the specstride CLI is unchanged. The
#  parser lives next to this file at lib/specstride_spec.py; resolve it relative to
#  this script so a shim works no matter the caller's CWD.
# ─────────────────────────────────────────────────────────────────────────────
_SPECSTRIDE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_SPECSTRIDE_SPEC_PY="$_SPECSTRIDE_LIB_DIR/lib/specstride_spec.py"
_SPECSTRIDE_TELEMETRY_PY="$_SPECSTRIDE_LIB_DIR/lib/telemetry_delivery.py"

# ─────────────────────────────────────────────────────────────────────────────
#  Backend names — thin shim over lib/backends.py, the SINGLE source of every
#  backend name and spelling for both roles. Bash must never keep its own copy
#  of that list: no fallback copy of the list may live in bash. When the module
#  cannot be run (python3 missing, non-zero exit, empty output), print the
#  registry-unavailable fallback note instead and return 0 either way, so help
#  and error paths keep their existing exit status.
# ─────────────────────────────────────────────────────────────────────────────
_SPECSTRIDE_BACKENDS_PY="$_SPECSTRIDE_LIB_DIR/lib/backends.py"
specstride_backend_display() {
  local out
  out="$(python3 "$_SPECSTRIDE_BACKENDS_PY" display --role "$1" 2>/dev/null)"
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' '(backend list unavailable: could not run lib/backends.py; see README "Configuration")'
  fi
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
#  Stream-routing shims (SH-3). A backend's stream format comes ONLY from its
#  registry entry in lib/backends.py, read through these shims — there is
#  deliberately no bash copy of the format, the invocation-model table or the
#  registered-format list anywhere in the shell. All three print nothing and
#  return 0 on ANY failure (python3 missing, module missing, non-zero exit):
#  a routing read must degrade, never break a pass.
# ─────────────────────────────────────────────────────────────────────────────
specstride_invocation_model() {
  local out
  if [[ -n "${2:-}" ]]; then
    out="$(python3 "$_SPECSTRIDE_BACKENDS_PY" invocation-model --backend "$1" --model "$2" 2>/dev/null)"
  else
    out="$(python3 "$_SPECSTRIDE_BACKENDS_PY" invocation-model --backend "$1" 2>/dev/null)"
  fi
  [[ -n "$out" ]] && printf '%s\n' "$out"
  return 0
}
specstride_backend_stream() {
  local out
  out="$(python3 "$_SPECSTRIDE_BACKENDS_PY" stream --backend "$1" 2>/dev/null)"
  [[ -n "$out" ]] && printf '%s\n' "$out"
  return 0
}
specstride_stream_formats() {
  local out
  out="$(python3 "$_SPECSTRIDE_LIB_DIR/lib/agent_stream.py" --list-formats 2>/dev/null)"
  [[ -n "$out" ]] && printf '%s\n' "$out"
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
#  Telemetry receiver state — thin shim over lib/telemetry_delivery.py, the SINGLE
#  source of truth for the four escalating, user-visible states (FR-036). Startup
#  and `specstride status` MUST distinguish configured / reachable / request-accepted /
#  query-verified and never collapse them into a generic `telemetry: true`.
#
#  Prints one `<sink>: <phrase> (<url>)` line, choosing the highest state honestly
#  provable: `configured` by default, `reachable` if a TCP probe connects, and up
#  to `request accepted` / `query verified` when an events.jsonl carries delivery
#  evidence. Pass the events file (optional) so a live run's status can elevate.
# ─────────────────────────────────────────────────────────────────────────────
specstride_telemetry_status_line() {
  local name="$1" url="$2" events="${3:-}"
  local args=(probe "$name" "$url")
  [[ -n "$events" && -f "$events" ]] && args+=(--events "$events")
  python3 "$_SPECSTRIDE_TELEMETRY_PY" "${args[@]}" 2>/dev/null \
    || printf '%s: export configured (%s)\n' "$name" "$url"
}

# SPECSTRIDE_SPEC_FORMAT (optional) forces an adapter; empty = auto-detect. Passed
# through as --format so an explicit orchestrator choice always wins.
_specstride_spec_py() {
  local fmt_args=()
  [[ -n "${SPECSTRIDE_SPEC_FORMAT:-}" ]] && fmt_args=(--format "$SPECSTRIDE_SPEC_FORMAT")
  python3 "$_SPECSTRIDE_SPEC_PY" "$@" "${fmt_args[@]}"
}

# Print phase numbers in file order, one per line.
specstride_spec_phase_numbers() {
  _specstride_spec_py numbers --specs "$1"
}

# Print the title of phase N (heading text after the number/separator).
specstride_spec_phase_title() {
  _specstride_spec_py title "$2" --specs "$1"
}

# Print phase N's shape digest (number + title + criteria text, tick-invariant):
# the key the learning layer files its samples and decisions under.
specstride_spec_phase_shape() {
  _specstride_spec_py shape "$2" --specs "$1"
}

# Print the full section text for phase N (heading → next "## " heading or EOF).
# This whole slice is handed to the critic as the requirements for that phase.
specstride_spec_slice() {
  _specstride_spec_py slice "$2" --specs "$1"
}

# Validate the spec. Prints errors to stderr and returns non-zero on: zero phases,
# duplicate/non-contiguous phase numbers, or a phase missing its criteria block
# (native acceptance criteria, Spec Kit T### tasks, or OpenSpec N.N tasks).
# On success prints the phase count to stdout and returns 0.
specstride_spec_validate() {
  local specs="$1"
  [[ -f "$specs" ]] || { echo "spec not found: $specs" >&2; return 1; }
  _specstride_spec_py validate --specs "$specs"
}

# Tick phase N's task checkboxes in the spec file (`- [ ]` → `- [x]`), atomically.
# Prints how many lines were ticked. Called by the orchestrator only after the critic
# APPROVED the phase, so a tick always means "approved by the gate". A native spec and
# the Spec Kit `## P<N>` priority form are left untouched (prints 0).
specstride_spec_tick_phase() {
  _specstride_spec_py tick "$2" --specs "$1"
}

# Print the first phase number lacking a GATE<N>-APPROVED marker. This is the
# resume point (crash-safe derivation); prints nothing if all approved. Resume-truth
# for both the orchestrator and the `specstride` CLI.
#   $1 specs   $2 workdir   $3 gates dir (optional; feature-scoped state passes an
#   explicit .specstride/features/<slug>/gates. Omitted → legacy <workdir>/.specstride/gates).
specstride_spec_first_unapproved() {
  if [[ -n "${3:-}" ]]; then
    _specstride_spec_py first-unapproved --specs "$1" --workdir "$2" --gates-dir "$3"
  else
    _specstride_spec_py first-unapproved --specs "$1" --workdir "$2"
  fi
}

# Print the feature slug for a spec — the durable-state namespace under
# .specstride/features/<slug>/. A spec inside a .specify feature dir yields that dir's
# sanitized basename; everything else (native SPECS.md, root-level spec) → "default".
specstride_spec_feature_slug() {
  _specstride_spec_py feature-slug --specs "$1"
}

# Print the adapter that would be used for a spec.
specstride_spec_detect() {
  _specstride_spec_py detect --specs "$1"
}

# Print "name<TAB>path" for context docs owned by a document-set adapter.
specstride_spec_context() {
  _specstride_spec_py context --specs "$1"
}

# Print the fully-rendered document-set context block for a spec — every context doc,
# budget-allocated in descending gating order, line-clean + fence-safe truncated
# under SPECSTRIDE_CONTEXT_BUDGET. Empty for formats without document context. This is
# the ready-to-inject block both proposer and critic use (one truncation impl).
specstride_spec_render_context() {
  _specstride_spec_py render-context --specs "$1"
}

# ─────────────────────────────────────────────────────────────────────────────
#  ensure_long_job — long-running phase jobs that survive across proposer passes
#
#  A phase can require a setup/verification job (e.g. an integration test
#  runner) that takes longer than one proposer PASS, or even longer than one
#  proposer.sh INVOCATION (which itself loops up to --max-iter passes inside a
#  single call from the orchestrator). If the job is started as a child of
#  either, it dies the moment that process tree ends: --timeout SIGTERMs the
#  whole tree, and even a pass/invocation that ends on its own kills any child
#  job when the agent process exits (confirmed 2026-08-30: an in-flight job's
#  log stopped writing within seconds of iter_done, on a pass that ended long
#  before its --timeout). Confirmed again the same day at the coarser
#  granularity: proposer.sh's OWN internal pass loop can run for hours (up to
#  max-iter full-timeout passes) inside a single orchestrator-invoked attempt,
#  and the orchestrator only calls this ONCE per attempt, before proposer.sh
#  even starts — so a stale `.done` marker seen at that single check silently
#  starves every pass of that entire (potentially many-hour) attempt, with no
#  further chance to launch. Fix: call this from BOTH the orchestrator (once,
#  before the attempt starts, as an early head start) AND from inside
#  proposer.sh's own per-pass loop (idempotent, so calling it many times over
#  one attempt is a no-op once the job is running or done) — whichever caller
#  runs it, the job is launched fully detached (setsid, its own session,
#  reparented to init) so its lifetime is tied to the phase, not to any single
#  pass or invocation.
#
#  Requires from the caller's scope: LONG_JOB_PHASE, LONG_JOB_CMD, FEATURE_DIR,
#  WORKDIR, SPECSTRIDE_RUN_ID (exported by the orchestrator; proposer.sh reads it
#  from the same env var), a `log` function, and `specstride_emit` (this file).
#  LOCK_FD is optional — set only in a caller that itself holds the workdir
#  flock by that name; harmless/no-op when absent (e.g. in proposer.sh, which
#  still inherits the SAME open fd number from the orchestrator that spawned
#  it, so exporting LOCK_FD from the orchestrator lets proposer.sh close its
#  own inherited copy too, for the same reason described below).
ensure_long_job() {
  local n="$1" attempt="$2"
  # Defaulted, not bare: proposer.sh runs under `set -u` and is supported
  # standalone, where no orchestrator has exported these — a bare expansion
  # aborts pass 1 with "LONG_JOB_PHASE: unbound variable".
  [[ "${LONG_JOB_PHASE:-}" == "$n" && -n "${LONG_JOB_CMD:-}" ]] || return 0

  local dir="$FEATURE_DIR/long-jobs"
  # Scoped per ATTEMPT *and* per RUN_ID, not just per attempt: attempt numbers
  # reset to 1 on every fresh orchestrator process (`local attempt=1` in
  # run_phase), so attempt-only scoping lets a `.done` marker from a wholly
  # unrelated, long-past run silently satisfy a brand-new run's same-numbered
  # attempt — the new run then reasons over that OLD run's stale/incomplete
  # evidence and never launches its own job at all. Confirmed live
  # (2026-08-30, project C): a `.done` marker written for one run's
  # phase8-attempt1 silently suppressed a wholly different, later run's
  # phase8-attempt1 from ever launching, so the proposer worked from a stale,
  # mid-idempotence-check cycles.run.log left over from a run stopped hours
  # earlier.
  local base="phase${n}-attempt${attempt}-${SPECSTRIDE_RUN_ID}"
  local pidfile="$dir/${base}.pid"
  local logfile="$dir/${base}.log"
  local donefile="$dir/${base}.done"
  mkdir -p "$dir"
  export SPECSTRIDE_LONG_JOB_LOG="$logfile"

  if [[ -f "$donefile" ]]; then
    return 0   # already ran to completion (or was marked ended) THIS run's attempt — never touch it again
  fi

  # Before concluding "nothing for this run — launch fresh", check whether some
  # OTHER run's pidfile for the SAME phase+attempt is still alive (e.g. the
  # orchestrator crashed and was resumed within seconds, while its detached job
  # is still genuinely running) — never launch a second concurrent instance of
  # the same job.
  local other
  for other in "$dir/phase${n}-attempt${attempt}-"*.pid; do
    [[ -e "$other" ]] || continue
    [[ "$other" == "$pidfile" ]] && continue
    local other_pid; other_pid="$(cat "$other" 2>/dev/null)"
    if [[ -n "$other_pid" ]] && kill -0 "$other_pid" 2>/dev/null; then
      export SPECSTRIDE_LONG_JOB_LOG="${other%.pid}.log"
      return 0   # a prior run's instance is still alive — leave it alone
    fi
  done

  if [[ -f "$pidfile" ]]; then
    local existing_pid; existing_pid="$(cat "$pidfile" 2>/dev/null)"
    if [[ -n "$existing_pid" ]] && kill -0 "$existing_pid" 2>/dev/null; then
      return 0   # still running — leave it alone
    fi
    # PID file exists but the process is gone: it finished (success or crash)
    # since the last pass. Relaunching here would silently re-run — and for
    # any job that truncates its own log on start, silently DESTROY — a
    # completed result. Never auto-restart a job that has already run; record
    # that it ended and let the proposer's own prompt (pointed at the log via
    # SPECSTRIDE_LONG_JOB_LOG) read the outcome instead of guessing.
    log ">>> long-job(phase $n attempt $attempt): process $existing_pid no longer running — treating as ended, NOT auto-restarting. See $logfile"
    specstride_emit long_job_ended phase "$n" attempt "$attempt" log "$logfile"
    : > "$donefile"
    return 0
  fi

  log ">>> long-job(phase $n attempt $attempt): launching detached — $LONG_JOB_CMD"
  specstride_launch_owned_job "$pidfile" "$logfile" "$WORKDIR" -- bash -c "$LONG_JOB_CMD"
  specstride_emit long_job_start phase "$n" attempt "$attempt" cmd "$LONG_JOB_CMD" log "$logfile"
}

# ─────────────────────────────────────────────────────────────────────────────
#  specstride_launch_owned_job — start a job that belongs to SPECSTRIDE, not to a pass
#
#  The body ensure_long_job used to carry inline, lifted out so the yield
#  protocol (proposer.sh) can launch a job on exactly the same terms. That
#  sameness is the point: a job created here is in its OWN session, so the
#  proposer's watchdog kill path (which TERMs then KILLs the pass's process
#  tree) cannot reach it even in principle. A job the agent starts from its own
#  Bash tool lives in that tree and dies with it — which is how one run's first
#  hard-cap kill also killed the 93-minute measurement it was waiting for.
#
#  Usage: specstride_launch_owned_job <pidfile> <logfile> <cwd> -- <argv...>
#  Writes the detached pid to <pidfile>; stdout+stderr to <logfile>. The CALLER
#  owns the marker layout and MUST scope it per run (see ensure_long_job's
#  base name and the comment above it for why attempt-only scoping is unsafe).
#
#  setsid+nohup fully detaches the job into its own session, immune to SIGHUP
#  and to signals aimed at the caller's or any proposer pass's process group.
#  The subshell backgrounds it and captures $! before exiting; nothing here
#  blocks the caller.
#
#  A plain fork (this subshell) inherits ALL open file descriptors, including
#  the orchestrator's flock on the workdir lock (LOCK_FD, when set) — setsid
#  detaches the SESSION, not the FD table. Left open, the detached job (which
#  deliberately outlives this process) holds that flock forever, so killing
#  the orchestrator does not release the lock while the job is still running:
#  a relaunch then fails with "another run holds the lock" even though no
#  orchestrator is alive. Confirmed live (2026-08-30, project C). Close
#  ONLY this subshell's copy of the fd (a subshell's fd table is independent
#  after fork, so this cannot affect the holder's own open lock) before
#  backgrounding the job. `eval` is required: `exec $LOCK_FD>&-` is a single
#  unparsed argument to `exec` without it (verified) — bash only accepts a
#  literal fd number there.
specstride_launch_owned_job() {
  local pidfile="$1" logfile="$2" jobcwd="$3"; shift 3
  [[ "${1:-}" == "--" ]] && shift
  mkdir -p "$(dirname "$pidfile")" "$(dirname "$logfile")" 2>/dev/null || true
  (
    [[ -n "${LOCK_FD:-}" ]] && eval "exec ${LOCK_FD}>&-" 2>/dev/null
    # The redirection below applies to `setsid`, not to the async shell bash
    # forks to run the `cd && setsid` list — and that shell WAITS for the job,
    # so it keeps the CALLER's stdout/stderr open for the job's whole lifetime.
    # A caller whose output is a pipe (the orchestrator pipes proposer.sh
    # through emit_out; a test harness captures it) then sees no EOF until the
    # job ends, however long ago the caller itself exited. Point this shell's
    # own descriptors at the job log instead: the job is detached from the
    # caller's LIFETIME already, and this detaches it from the caller's OUTPUT.
    exec >> "$logfile" 2>&1
    cd "$jobcwd" && setsid nohup "$@" > "$logfile" 2>&1 < /dev/null &
    echo $! > "$pidfile"
  )
}

# ─────────────────────────────────────────────────────────────────────────────
#  long_job_status_line — tell the agent the truth about its long job so it
#  never has to burn a whole pass discovering it
#
#  Confirmed live (2026-08-31, project C phase 8): once a long job is
#  correctly launched detached, it no longer NEEDS a giant per-pass timeout —
#  the job keeps running whether the pass is 20 minutes or 3 hours. But the
#  proposer had no way to KNOW that, so it kept treating "the job isn't done
#  yet" as something to wait out inside the pass, burning the full --timeout
#  three times in a row (9 hours) with no evidence. --timeout was never the
#  right knob: the fix is telling the agent the job's real state up front, so
#  it can act on the phase's own PROGRESS.md convention ("if it is still
#  running when the pass ends, END THE PASS without writing evidence") instead
#  of discovering that the slow way. This makes the per-pass timeout a
#  constant sized for normal agent turnaround, not a per-project guess sized
#  to match however long someone's verification job happens to take.
#
#  Requires the same scope as ensure_long_job (LONG_JOB_PHASE, LONG_JOB_CMD,
#  FEATURE_DIR, SPECSTRIDE_RUN_ID). Prints one prompt-ready block to stdout, or
#  nothing when no long job is configured for this phase.
long_job_status_line() {
  local n="$1" attempt="$2"
  [[ "${LONG_JOB_PHASE:-}" == "$n" && -n "${LONG_JOB_CMD:-}" ]] || return 0

  local dir="$FEATURE_DIR/long-jobs"
  local base="phase${n}-attempt${attempt}-${SPECSTRIDE_RUN_ID}"
  local pidfile="$dir/${base}.pid"
  local logfile="$dir/${base}.log"
  local donefile="$dir/${base}.done"

  if [[ -f "$donefile" ]]; then
    cat <<EOF2
## Long-running verification job: DONE
$LONG_JOB_CMD has already ENDED (success or crash — check its own exit/output).
Log: $logfile
Do NOT re-run it. Read its output and cite the files it produced directly.

### Your only task now is the gate evidence
The job you were waiting on is finished, and the gate evidence is still unwritten.
Writing it — from the output that already exists on disk — is the whole job of
this pass. Do NOT start any new open-ended work (building a tool, compiling a
dependency, installing software, refactoring) before the evidence file exists:
that work is unbounded, this pass is not, and a pass that ends without evidence
throws all of it away. If something the phase needs is genuinely missing from
this environment, that is a FINDING: record it in PROGRESS.md with the exact
command and error that proves it, and write the evidence you can support —
including the criteria you cannot meet and why. An honest blocked report is a
result; another hour of side work is not.
EOF2
    return 0
  fi

  if [[ -f "$pidfile" ]]; then
    local pid; pid="$(cat "$pidfile" 2>/dev/null)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      local started elapsed
      started="$(stat -c %Y "$pidfile" 2>/dev/null || echo "$(date +%s)")"
      elapsed=$(( $(date +%s) - started ))
      cat <<EOF2
## Long-running verification job: STILL RUNNING (~${elapsed}s so far)
$LONG_JOB_CMD is running INDEPENDENTLY in the background (log: $logfile) and
keeps running after this pass ends, whether this pass is short or long — it
does NOT need you to wait for it, babysit it, or re-run it.
If its output is not yet complete enough to write full evidence: do NOT poll
or sleep waiting on it, and do NOT redo verification work it will produce.
Update PROGRESS.md with whatever you've confirmed independently, then STOP
this pass without writing evidence — a fresh pass follows immediately, and by
then the job may have advanced or finished. Burning this whole pass waiting
for it is the single most expensive mistake available to you right now.
EOF2
      return 0
    fi
  fi

  cat <<EOF2
## Long-running verification job: launching now
$LONG_JOB_CMD is configured for this phase and is being launched automatically,
detached, in the background as this pass starts. Do not launch it yourself.
It will not be done by the time you read this; treat it as STILL RUNNING.
EOF2
}

# ── step 4: gate-owned pre-staged long measurements ──────────────────────────
# A declared verification command may carry `"stage": "prestage"`. Specstride then
# runs it ONCE per attempt — here, before the proposer pass — and the phase gate
# reuses the passing result instead of re-executing a measurement the pass has
# already paid for (design 02-wiggum-loop-design.md §3; the 002 telemetry counted
# 159 launches of one live suite across a feature). A document that declares no
# `stage` never reaches this path: verification_plan.py prints "No pre-stage
# commands …" and nothing is logged or emitted.
#
# The report the proposer reads rides on the verification slice the prompt
# already embeds, so this is the only orchestrator call site the step adds.
specstride_prestage_phase() {
  local n="$1" attempt="$2"
  [[ "${VERIFICATION:-off}" != "off" ]] || return 0
  [[ -n "${VERIFICATION_JSON:-}" && -f "${VERIFICATION_JSON:-}" ]] || return 0
  local lib="${LIB_DIR:-$_SPECSTRIDE_LIB_DIR/lib}"
  [[ -f "$lib/verification_plan.py" ]] || return 0

  # An array, not a ${VAR:+...} expansion: a spec path with a space in it would
  # word-split out of an unquoted conditional expansion.
  local -a spec_args=()
  [[ -n "${SPECS:-}" ]] && spec_args=( --specs "$SPECS" )

  local out rc
  out="$(python3 "$lib/verification_plan.py" prestage \
      --plan "$VERIFICATION_JSON" \
      ${spec_args[@]+"${spec_args[@]}"} \
      --phase "$n" --attempt "$attempt" 2>>"${LOG:-/dev/null}")"
  rc=$?
  out="${out##*$'\n'}"
  [[ -z "$out" || "$out" == No\ pre-stage\ commands* ]] && return 0
  # A failing pre-stage is information for the pass, never a halt: the phase gate
  # is still the authority on whether the phase passes.
  log "----- prestage: phase $n attempt $attempt (rc $rc) — $out -----"
  specstride_emit prestage_done phase "$n" attempt "$attempt" rc "$rc" summary "$out"
  return 0
}
