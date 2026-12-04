#!/bin/bash
# Tests for `ceo playbook scan` (cmd_playbook_scan):
#   - the generated registry.json is written HOST-LOCAL ($HOME/.ceo/registry.json),
#     NOT into the synced vault ($CEO_VAULT/CEO/registry.json)
#   - per-playbook `scope` frontmatter: passthrough, safe default (single),
#     and rejection of an unknown value through the existing skip/fail path
#
# Drives cmd_playbook_scan end-to-end against a temp vault + temp HOME, with a
# stub crontab so no real crontab is touched.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CEO_CLI="$SCRIPT_DIR/ceo"

source "$SCRIPT_DIR/test-harness.sh"

_load_ceo_helpers() {
  export CEO_LIB_ONLY=1
  set +u
  # shellcheck disable=SC1090,SC1091
  source "$CEO_CLI"
  set +e +u
  unset CEO_LIB_ONLY
}

# A crontab stub: `-l` prints nothing (empty existing crontab), a write
# invocation (file arg or stdin) succeeds. Any other argv shape fails non-zero
# per stub-cli-argv-validation. Every invocation is recorded (argv + stdin) to
# $CRONTAB_LOG so a test can assert whether scan ever tried to install a block.
_write_crontab_stub() {
  export CEO_CRONTAB_BIN="$TMP/stub-crontab"
  export CRONTAB_LOG="$TMP/crontab-invocations.log"
  : > "$CRONTAB_LOG"
  cat > "$CEO_CRONTAB_BIN" <<'STUB'
#!/bin/bash
{
  printf 'argv:%s\n' "$*"
  case "$1" in
    -|"") sed 's/^/stdin:/' ;;
    *) [ -f "$1" ] && sed 's/^/file:/' < "$1" ;;
  esac
} >> "$CRONTAB_LOG"
case "$1" in
  -l) exit 0 ;;
  -r) exit 0 ;;
  -|"") exit 0 ;;
  *)
    if [ -f "$1" ]; then exit 0; fi
    echo "stub-crontab: unexpected argv: $*" >&2; exit 99 ;;
esac
STUB
  chmod +x "$CEO_CRONTAB_BIN"
}

# A cron-triggered playbook with a concrete schedule. Under the retired Phase-1
# behavior, scan would emit a `# CEO Agent` block containing this line and write
# it to the crontab. The daemon now owns scheduling, so scan must NOT install.
_write_cron_playbook() {
  local file="$1" name="$2" schedule="$3"
  {
    echo "---"
    echo "name: $name"
    echo "description: $name desc"
    echo "trigger: cron"
    echo "schedule: \"$schedule\""
    echo "status: active"
    echo "runner: claude"
    echo "---"
    echo ""
    echo "# $name"
  } > "$file"
}

# Minimal valid frontmatter the scanner accepts. chat trigger + empty schedule
# keeps the crontab path a no-op (no collision detection on these entries).
_write_playbook() {
  local file="$1" name="$2" scope_line="$3"
  {
    echo "---"
    echo "name: $name"
    echo "description: $name desc"
    echo "trigger: chat"
    echo "schedule: \"\""
    echo "status: active"
    echo "runner: claude"
    [ -n "$scope_line" ] && echo "$scope_line"
    echo "---"
    echo ""
    echo "# $name"
  } > "$file"
}

setup() {
  TMP=$(mktemp -d)
  export HOME="$TMP/home"
  mkdir -p "$HOME"

  export CEO_VAULT="$TMP/vault"
  export CEO_DIR="$CEO_VAULT/CEO"
  mkdir -p "$CEO_DIR/playbooks"
  # ceo_validate_vault requires CEO/inbox.md to exist.
  : > "$CEO_DIR/inbox.md"

  # No repo playbooks should leak in.
  export CEO_REPO_PLAYBOOK_DIR="$TMP/empty-repo-playbooks"
  mkdir -p "$CEO_REPO_PLAYBOOK_DIR"

  # Resolve hostname deterministically so the primary-host gate (absent
  # settings.json → pass) and any host lookups don't depend on the runner.
  export CEO_HOSTNAME="testhost"

  _write_crontab_stub
  _write_playbook "$CEO_DIR/playbooks/scope-each.md"   "scope-each"   "scope: each"
  _write_playbook "$CEO_DIR/playbooks/scope-absent.md" "scope-absent" ""
  _write_playbook "$CEO_DIR/playbooks/scope-bogus.md"  "scope-bogus"  "scope: bogus"
  _write_cron_playbook "$CEO_DIR/playbooks/cron-job.md" "cron-job" "0 9 * * *"
}

teardown() {
  rm -rf "$TMP"
  unset HOME CEO_VAULT CEO_DIR CEO_REPO_PLAYBOOK_DIR CEO_HOSTNAME CEO_CRONTAB_BIN
}

_run_scan() {
  # Capture combined output; cmd_playbook_scan returns non-zero when an entry
  # is skipped for an invalid enum (same path as unknown status).
  SCAN_OUT=$(cmd_playbook_scan 2>&1)
  SCAN_RC=$?
}

# Same run, streams kept apart. _run_scan merges them, so any assertion about
# *which* stream a diagnostic went to passes there whether or not the routing is
# right; a test that names stderr has to read stderr.
_run_scan_split() {
  local err; err="$TMP/scan-stderr.$$"
  SCAN_STDOUT=$(cmd_playbook_scan 2>"$err")
  SCAN_RC=$?
  SCAN_STDERR=$(cat "$err")
  rm -f "$err"
}

test_registry_written_host_local_not_vault() {
  _run_scan
  assert_file_exists "$HOME/.ceo/registry.json" "registry must be written host-local under \$HOME/.ceo"
  assert_no_match "$(ls "$CEO_DIR" 2>/dev/null)" "registry.json" \
    "registry.json must NOT be written into the synced vault CEO dir"
}

test_scope_each_passthrough() {
  _run_scan
  local scope
  scope=$(jq -r '.playbooks[] | select(.name=="scope-each") | .scope' "$HOME/.ceo/registry.json")
  assert_eq "$scope" "each" "scope: each must pass through to the registry"
}

test_scope_absent_defaults_to_single() {
  _run_scan
  local scope
  scope=$(jq -r '.playbooks[] | select(.name=="scope-absent") | .scope' "$HOME/.ceo/registry.json")
  assert_eq "$scope" "single" "absent scope must default to the safe value 'single'"
}

test_unknown_scope_skipped_diagnostic_and_failure_exit() {
  _run_scan
  # Absent from the registry.
  local present
  present=$(jq -r '[.playbooks[] | select(.name=="scope-bogus")] | length' "$HOME/.ceo/registry.json")
  assert_eq "$present" "0" "playbook with unknown scope must be absent from the registry"
  # Diagnostic mentions scope.
  assert_contains "$SCAN_OUT" "scope" "skip diagnostic must mention scope"
  assert_contains "$SCAN_OUT" "scope-bogus" "skip diagnostic must name the offending playbook"
  # Counts toward the failure exit, same observable signal as unknown status.
  assert_eq "$SCAN_RC" "1" "unknown scope must produce a non-zero scan exit (failure observability)"
}

test_scan_does_not_install_crontab_block() {
  _run_scan
  # The cron playbook is in the registry — scan parsed it.
  local present
  present=$(jq -r '[.playbooks[] | select(.name=="cron-job")] | length' "$HOME/.ceo/registry.json")
  assert_eq "$present" "1" "precondition: cron playbook must be parsed into the registry"
  # …but scan must NOT have written a `# CEO Agent` block to the crontab. The
  # ceo-schedulerd daemon owns scheduling now; scan only writes the registry.
  local log
  log=$(cat "$CRONTAB_LOG" 2>/dev/null || true)
  assert_not_contains "$log" "# CEO Agent" \
    "scan must NOT install a # CEO Agent crontab block (daemon is the sole scheduler)"
  assert_not_contains "$log" "ceo:cron-job" \
    "scan must NOT write any playbook cron line to the crontab"
}

test_scan_output_omits_crontab_install_message() {
  _run_scan
  assert_not_contains "$SCAN_OUT" "entries installed" \
    "scan must not claim to install crontab entries"
}

_load_ceo_helpers

test_scan_registers_real_cron_failure_digest_with_inline_registry() {
  # Guards fixture drift (test-reproduces-production-conditions): the synthetic
  # agent fixtures in ceo-cron.test.sh use a path-string `registry` with no
  # model/task/artifact, whereas the SHIPPED cron-failure-digest playbook uses an
  # inline-JSON `registry` object. Scan the real file and assert it registers as
  # runner:ollama-agent and the inline JSON survives scan as a string that
  # re-parses to the bridge task spec.
  local real="$SCRIPT_DIR/../docs/playbooks/cron-failure-digest.md"
  assert_file_exists "$real" "the shipped cron-failure-digest playbook must exist"
  cp "$real" "$CEO_DIR/playbooks/cron-failure-digest.md"
  export CEO_OLLAMA_SKIP_PROBE=1
  _run_scan
  unset CEO_OLLAMA_SKIP_PROBE
  local reg="$HOME/.ceo/registry.json"
  assert_eq "$(jq -r '.playbooks[]|select(.name=="cron-failure-digest").runner' "$reg")" \
    "ollama-agent" "real playbook must register with runner=ollama-agent"
  assert_eq "$(jq -r '.playbooks[]|select(.name=="cron-failure-digest").task' "$reg")" \
    "cron-failure-digest" "task field must round-trip through scan"
  local inline tier
  inline=$(jq -r '.playbooks[]|select(.name=="cron-failure-digest").registry' "$reg")
  tier=$(printf '%s' "$inline" | jq -r '.tasks["cron-failure-digest"].tier' 2>/dev/null)
  assert_eq "$tier" "low-stakes-write" \
    "inline-JSON registry must survive scan and re-parse to the bridge task tier"
  # The bridge refuses an ungated low-stakes-write task (#486), so the shipped
  # playbook must carry its verify gate through scan intact.
  local verify
  verify=$(printf '%s' "$inline" | jq -r '.tasks["cron-failure-digest"].verify // empty' 2>/dev/null)
  assert_contains "$verify" "reports/cron-failures/" \
    "shipped low-stakes-write playbook must carry a verify gate through scan"
  assert_contains "$verify" "-newer" \
    "verify gate must require the digest to be newer than the run-start marker (#560)"
  assert_not_contains "$verify" "-mmin" \
    "verify gate must not rely on a wall-clock modification window (#560)"
}

# Scan the shipped cron-failure-digest playbook into the fixture registry and
# print its verify gate as the bridge receives it (test-expected-from-production-entry-point).
_scanned_verify_cmd() {
  cp "$SCRIPT_DIR/../docs/playbooks/cron-failure-digest.md" "$CEO_DIR/playbooks/cron-failure-digest.md"
  CEO_OLLAMA_SKIP_PROBE=1 _run_scan
  jq -r '.playbooks[]|select(.name=="cron-failure-digest").registry' "$HOME/.ceo/registry.json" \
    | jq -r '.tasks["cron-failure-digest"].verify // empty'
}

test_cron_failure_digest_verify_refuses_stale_same_day_file() {
  # #560: A manual rerun within 30 minutes of a prior run must NOT pass verify
  # if the model writes nothing this time.
  local verify
  verify=$(_scanned_verify_cmd)
  assert_contains "$verify" "reports/cron-failures/" "verify command must be present in registry"

  local marker target
  marker="reports/cron-failures/.run-start-testhost"
  target="reports/cron-failures/$(date +%F)-testhost.md"
  mkdir -p "$CEO_DIR/reports/cron-failures"

  # Run 1: clean run. Step 1 records marker and path; step 2 writes valid heading.
  printf '%s\n' "$target" > "$CEO_DIR/$marker"
  sleep 0.05
  printf '# Cron failures %s\n- [ ] failure line\n' "$(date +%F)" > "$CEO_DIR/$target"

  local rc1=0
  ( cd "$CEO_DIR" && sh -c "$verify" ) >/dev/null 2>&1 || rc1=$?
  assert_eq "$rc1" "0" "clean run with valid digest must verify"
  assert_eq "$([ -f "$CEO_DIR/$marker" ] && echo exists || echo absent)" "absent" \
    "verify must remove marker on success"

  # Run 2 (rerun within 30 min): step 1 runs and touches marker, but model writes nothing new.
  # Every failing arm also pins the #639 stderr diagnostic: the failing clause
  # must name itself on stderr, and stdout must stay empty (grep -q . reads it).
  _assert_digest_verify_diagnoses() {
    local want="$1"
    local out err
    out=$(sh -c "cd '$CEO_DIR' && $verify" 2>"$TMP/verify-err") || :
    err=$(cat "$TMP/verify-err")
    [ -n "$err" ] && [ -z "$out" ] || return 1
    grep -q "$want" "$TMP/verify-err" || return 1
  }
  printf '%s\n' "$target" > "$CEO_DIR/$marker"
  assert_fails "rerun with stale same-day file must fail verify" sh -c "cd '$CEO_DIR' && $verify"
  _assert_digest_verify_diagnoses "digest not newer than run-start marker" || {
    printf '  FAIL [%s] stale-file failure must name its clause on stderr\n' "$CURRENT_TEST"; FAILS=$((FAILS + 1)); }
  # The bridge gives the model another turn after a failed gate; that retry is
  # gated only while the marker is still there.
  assert_file_exists "$CEO_DIR/$marker" "a failed verify must leave the marker in place"

  # Run 3: rerun where model makes zero tool calls (marker not present).
  rm -f "$CEO_DIR/$marker"
  assert_fails "rerun where model makes zero tool calls must fail verify" sh -c "cd '$CEO_DIR' && $verify"
  _assert_digest_verify_diagnoses "run-start marker missing or empty" || {
    printf '  FAIL [%s] missing-marker failure must name its clause on stderr\n' "$CURRENT_TEST"; FAILS=$((FAILS + 1)); }

  printf '%s\n' "$target" > "$CEO_DIR/$marker"
  sleep 0.05
  : > "$CEO_DIR/$target"
  assert_fails "an empty digest must fail verify" sh -c "cd '$CEO_DIR' && $verify"
  _assert_digest_verify_diagnoses "digest empty or missing" || {
    printf '  FAIL [%s] empty-digest failure must name its clause on stderr\n' "$CURRENT_TEST"; FAILS=$((FAILS + 1)); }

  printf '%s\n' "$target" > "$CEO_DIR/$marker"
  sleep 0.05
  printf 'no heading here\n' > "$CEO_DIR/$target"
  assert_fails "a digest without the heading must fail verify" sh -c "cd '$CEO_DIR' && $verify"
  _assert_digest_verify_diagnoses "digest lacks '# Cron failures' heading" || {
    printf '  FAIL [%s] missing-heading failure must name its clause on stderr\n' "$CURRENT_TEST"; FAILS=$((FAILS + 1)); }

  : > "$CEO_DIR/$marker"
  assert_fails "an empty marker must fail verify" sh -c "cd '$CEO_DIR' && $verify"
  _assert_digest_verify_diagnoses "run-start marker missing or empty" || {
    printf '  FAIL [%s] empty-marker failure must name its clause on stderr\n' "$CURRENT_TEST"; FAILS=$((FAILS + 1)); }

  printf 'reports/cron-failures/does-not-exist.md\n' > "$CEO_DIR/$marker"
  assert_fails "a marker naming a missing file must fail verify" sh -c "cd '$CEO_DIR' && $verify"
  _assert_digest_verify_diagnoses "digest empty or missing" || {
    printf '  FAIL [%s] missing-file failure must name its clause on stderr\n' "$CURRENT_TEST"; FAILS=$((FAILS + 1)); }
}

test_cron_failure_digest_verify_reads_target_from_marker_not_date() {
  # #560: A run crossing midnight computes a date in step 1 that differs from
  # the date when verify runs, so verify must take the path from the marker.
  # The clock does not move here; the marker simply names a non-today file.
  local verify
  verify=$(_scanned_verify_cmd)

  local marker yday yesterday
  marker="reports/cron-failures/.run-start-testhost"
  yday=$(date -v-1d +%F 2>/dev/null || date -d yesterday +%F)
  yesterday="reports/cron-failures/$yday-testhost.md"
  mkdir -p "$CEO_DIR/reports/cron-failures"
  printf '%s\n' "$yesterday" > "$CEO_DIR/$marker"
  sleep 0.05
  printf '# Cron failures %s\n- [ ] failure line\n' "$yday" > "$CEO_DIR/$yesterday"

  local rc=0
  ( cd "$CEO_DIR" && sh -c "$verify" ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "verify must succeed on step 1 recorded path across midnight"
  assert_eq "$([ -f "$CEO_DIR/$marker" ] && echo exists || echo absent)" "absent" \
    "verify must remove marker on success"
}

test_cron_failure_digest_verify_and_step1_agree_with_CEO_HOSTNAME() {
  # #640: on a host where CEO_HOSTNAME is set and differs from hostname -s, the
  # shipped verify gate and step 1 must key on CEO_HOSTNAME so the digest path,
  # the verify gate, cron's marker cleanup, and ceo doctor's {HOST} artifact
  # cross-check all name the same file.
  local verify
  verify=$(_scanned_verify_cmd)
  mkdir -p "$CEO_DIR/reports/cron-failures"
  local marker target
  marker="reports/cron-failures/.run-start-cohost"
  target="reports/cron-failures/$(date +%F)-cohost.md"
  printf '%s\n' "$target" > "$CEO_DIR/$marker"
  sleep 0.05
  printf '# Cron failures %s\n- [ ] failure line\n' "$(date +%F)" > "$CEO_DIR/$target"

  local rc=0
  ( cd "$CEO_DIR" && CEO_HOSTNAME=cohost sh -c "$verify" ) >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "verify must key its gate on CEO_HOSTNAME"
  assert_eq "$([ -f "$CEO_DIR/$marker" ] && echo exists || echo absent)" "absent" \
    "CEO_HOSTNAME-keyed verify must remove the CEO_HOSTNAME-keyed marker"

  local real="$SCRIPT_DIR/../docs/playbooks/cron-failure-digest.md"
  local step1_cmd
  step1_cmd=$(awk '/^[[:space:]]*mkdir -p reports\/cron-failures/{sub(/^[[:space:]]*/, ""); print}' "$real")
  local out
  out=$(cd "$CEO_DIR" && CEO_HOSTNAME=cohost sh -c "$step1_cmd")
  assert_eq "$(cat "$CEO_DIR/$marker" 2>/dev/null)" "$target" \
    "step 1 must record the CEO_HOSTNAME-keyed OUTPATH in the CEO_HOSTNAME-keyed marker"
  assert_contains "$out" "OUTPATH=$target" "step 1 must print the CEO_HOSTNAME-keyed OUTPATH"

  local artifact expanded
  artifact=$(jq -r '.playbooks[]|select(.name=="cron-failure-digest").artifact' "$HOME/.ceo/registry.json")
  expanded=$(
    # shellcheck source=scripts/ceo-config.sh
    source "$SCRIPT_DIR/ceo-config.sh"
    CEO_HOSTNAME=cohost ceo_artifact_expand "$artifact"
  )
  assert_eq "CEO/$target" "$expanded" "step 1's OUTPATH must be the declared {HOST} artifact path"
}

test_cron_failure_digest_step1_records_marker_and_outpath() {
  local real="$SCRIPT_DIR/../docs/playbooks/cron-failure-digest.md"
  local step1_cmd
  step1_cmd=$(awk '/^[[:space:]]*mkdir -p reports\/cron-failures/{sub(/^[[:space:]]*/, ""); print}' "$real")
  assert_contains "$step1_cmd" "mkdir -p reports/cron-failures" "step 1 shell command must exist in playbook"

  local out
  out=$(cd "$CEO_DIR" && eval "$step1_cmd")
  local marker
  marker="$CEO_DIR/reports/cron-failures/.run-start-testhost"
  assert_file_exists "$marker" "step 1 must create run-start marker"
  local recorded_path expected_path
  recorded_path=$(cat "$marker")
  expected_path="reports/cron-failures/$(date +%F)-testhost.md"
  assert_eq "$recorded_path" "$expected_path" "marker must contain expected OUTPATH"
  assert_contains "$out" "OUTPATH=$expected_path" "step 1 stdout must print OUTPATH"
}

test_discord_report_flags_carried_to_registry() {
  {
    echo "---"; echo "name: flagged"; echo "description: d"; echo "trigger: cron"
    echo "schedule: \"0 9 * * *\""; echo "status: active"; echo "runner: claude"
    echo "discord_report: true"; echo "discord_prior_day_report: true"
    echo "---"; echo ""; echo "# flagged"
  } > "$CEO_DIR/playbooks/flagged.md"
  _run_scan
  local reg="$HOME/.ceo/registry.json"
  assert_eq "$(jq -r '.playbooks[]|select(.name=="flagged").discord_report' "$reg")" "true" \
    "scan must carry discord_report:true from frontmatter into the registry entry"
  assert_eq "$(jq -r '.playbooks[]|select(.name=="flagged").discord_prior_day_report' "$reg")" "true" \
    "scan must carry discord_prior_day_report:true from frontmatter into the registry entry"
}

test_discord_report_flag_null_when_frontmatter_omits() {
  _run_scan
  local reg="$HOME/.ceo/registry.json"
  assert_eq "$(jq -r '.playbooks[]|select(.name=="scope-absent").discord_report' "$reg")" "null" \
    "a playbook with no discord_report frontmatter must leave the registry flag null so delivery falls back to the settings allow-list (backward compat)"
}

test_scan_warns_on_stale_discord_report_trigger() {
  # scope-each is an active playbook this scan produces; no-such-playbook is stale.
  echo '{"discord_report_triggers":["scope-each","no-such-playbook"]}' > "$CEO_DIR/settings.json"
  _run_scan
  assert_contains "$SCAN_OUT" "no-such-playbook" \
    "scan must warn when a discord_report_triggers entry has no matching active playbook"
  assert_not_contains "$SCAN_OUT" "WARN: stale discord_report_trigger: scope-each" \
    "scan must not warn about an allow-list entry that IS an active playbook"
}

test_all_active_skill_runner_playbooks_declare_out_pattern() {
  # Invariant (ceo-cron.sh runner:skill branch, :1408): a runner:skill playbook
  # with an empty out_pattern fails at cron time with "runner:skill but no
  # 'out_pattern' field". weekly-synthesis shipped runner:skill without an
  # out_pattern and failed silently every Sunday 08:00 until the CEO->Discord
  # delivery fix surfaced it. Lint the real shipped docs so no skill-runner can
  # ship without one again (test-expected-from-production-entry-point: reads the
  # shipped files, does not rebuild the frontmatter).
  local pdir="$SCRIPT_DIR/../docs/playbooks"
  assert_file_exists "$pdir/weekly-synthesis.md" "shipped playbook docs must exist"
  local f fm op offenders=""
  for f in "$pdir"/*.md; do
    [ -f "$f" ] || continue
    fm=$(awk 'NR==1&&$0=="---"{f=1;next} f&&$0=="---"{exit} f{print}' "$f")
    printf '%s\n' "$fm" | grep -E '^runner:[[:space:]]*skill[[:space:]]*$' >/dev/null || continue
    printf '%s\n' "$fm" | grep -E '^status:[[:space:]]*(archived|disabled|retired)' >/dev/null && continue
    op=$(printf '%s\n' "$fm" | grep -E '^out_pattern:' | head -1 | sed 's/^out_pattern:[[:space:]]*//')
    [ -n "$op" ] || offenders="$offenders $(basename "$f")"
  done
  assert_eq "$offenders" "" \
    "every active runner:skill playbook must declare a non-empty out_pattern (ceo-cron.sh :1408 fails the run otherwise)"
}

test_all_runnable_playbooks_declare_a_resolvable_preflight() {
  # A playbook whose preflight_<name>() does not exist has no work gate, and
  # ceo-cron.sh now refuses to dispatch it (exit 78) rather than running
  # unconditionally in silence. That turns a typo into a dead playbook, so catch it
  # here instead of at 09:00. This was live: preflight_has_auto_review_prs() was
  # deleted while archive/auto-review.md still declared it (#307).
  #
  # Same non-recursive "$pdir"/*.md walk as the out_pattern lint above, so
  # docs/playbooks/archive/ is exempt for free — a retired playbook may name a
  # function that was deleted with it.
  #
  # `disabled` and `draft` are deliberately NOT skipped, unlike the out_pattern
  # lint. ceo-cron.sh:1316 allows manual:disabled and manual:draft, so a disabled
  # playbook run by hand hits the same fail-closed branch — and archive/README.md's
  # revive runbook says to check `preflight:` before flipping status, which is
  # exactly the moment an unlinted one bites. All four currently-disabled docs
  # resolve, so this costs nothing today and closes the hole.
  local pdir="$SCRIPT_DIR/../docs/playbooks"
  local cron="$SCRIPT_DIR/ceo-cron.sh"
  assert_file_exists "$cron" "ceo-cron.sh must exist — it defines the preflights"
  local f fm pf offenders=""
  for f in "$pdir"/*.md; do
    [ -f "$f" ] || continue
    fm=$(awk 'NR==1&&$0=="---"{f=1;next} f&&$0=="---"{exit} f{print}' "$f")
    # SCHEMA.md and friends live in this dir and are not playbooks.
    printf '%s\n' "$fm" | grep -E '^name:' >/dev/null || continue
    printf '%s\n' "$fm" | grep -E '^status:[[:space:]]*(archived|retired)' >/dev/null && continue
    pf=$(printf '%s\n' "$fm" | grep -E '^preflight:' | head -1 | sed 's/^preflight:[[:space:]]*//')
    [ -n "$pf" ] || continue
    # Digits are part of a legal name — preflight_has_log_entries_after_4pm is real,
    # and a [a-z_]-only pattern reports it as missing.
    grep -qE "^preflight_${pf}\(\)" "$cron" || offenders="$offenders $(basename "$f"):$pf"
  done
  assert_eq "$offenders" "" \
    "every runnable playbook's preflight: must name a preflight_<name>() defined in ceo-cron.sh"
}

# cmd_preflight re-defines every preflight inline, because it cannot source
# ceo-cron.sh mid-script (scripts/ceo:636). Two copies of the same list drift, and
# the drift is invisible: a preflight defined only in ceo-cron.sh makes `ceo
# preflight` — the command whose entire job is previewing what cron will do —
# report FAIL for a playbook that runs fine, and one defined only in ceo does the
# reverse. Names are compared, not bodies; the bodies legitimately differ (the
# preview's are read-only probes).
test_preflight_definitions_agree_between_ceo_and_ceo_cron() {
  local cron="$SCRIPT_DIR/ceo-cron.sh"
  local cli="$SCRIPT_DIR/ceo"
  local in_cron in_cli
  # Tolerates `function foo`, a space before the parens, and leading indentation —
  # ceo's copies are indented inside cmd_preflight and ceo-cron.sh's are not, and a
  # pattern that only matched one spelling would report a phantom mismatch on a
  # reformat.
  local _pat='^[[:space:]]*(function[[:space:]]+)?preflight_[a-z0-9_]+[[:space:]]*\(\)'
  in_cron=$(grep -oE "$_pat" "$cron" | grep -oE 'preflight_[a-z0-9_]+' | sort -u)
  in_cli=$(grep -oE "$_pat" "$cli" | grep -oE 'preflight_[a-z0-9_]+' | sort -u)
  assert_contains "$in_cron" "preflight_none" \
    "sanity: the extraction must find ceo-cron.sh's preflights at all"
  assert_contains "$in_cli" "preflight_none" \
    "sanity: and ceo's inline copies too"
  assert_eq "$(comm -23 <(printf '%s\n' "$in_cron") <(printf '%s\n' "$in_cli") | tr '\n' ' ')" "" \
    "every preflight ceo-cron.sh defines must also exist in cmd_preflight, or the preview reports FAIL for a playbook that runs"
  assert_eq "$(comm -13 <(printf '%s\n' "$in_cron") <(printf '%s\n' "$in_cli") | tr '\n' ' ')" "" \
    "and vice versa, or the preview reports RUN for a playbook cron refuses"
}

# docs/playbooks/archive/ is inert only because scan enumerates "$d"/*.md
# non-recursively (ceo:1406). Nothing asserted that, so a change to a find-based or
# **/*.md walk would silently re-register the three retired AwesomeMotive playbooks
# — against a board and repos Nathan can no longer reach — with the suite green.
#
# The fixture is deliberately status: active. #307 also set status: disabled on all
# three archived docs, which is a second gate; this test has to fail on the glob
# alone, or it passes for the wrong reason and stops guarding the thing it names.
test_scan_does_not_recurse_into_a_playbooks_subdirectory() {
  mkdir -p "$CEO_DIR/playbooks/archive"
  _write_playbook "$CEO_DIR/playbooks/archive/retired-thing.md" "retired-thing" ""
  _run_scan
  assert_not_contains "$SCAN_OUT" "retired-thing" \
    "scan must not descend into playbooks/archive/ (ceo:1406 is a non-recursive glob)"
  assert_no_match "$(jq -r '.playbooks[].name' "$HOME/.ceo/registry.json" 2>/dev/null)" \
    "retired-thing" "and must not register it"
}

# The positive control for the test above. If scan stopped registering *anything*,
# the non-recursion assertion would pass while meaning nothing.
test_scan_registers_a_playbook_in_the_top_level_dir() {
  _write_playbook "$CEO_DIR/playbooks/top-level-thing.md" "top-level-thing" ""
  _run_scan
  assert_contains "$(jq -r '.playbooks[].name' "$HOME/.ceo/registry.json" 2>/dev/null)" \
    "top-level-thing" "scan must register a playbook that sits directly in playbooks/"
}

test_scan_warns_when_vault_shadows_repo_with_differing_copy() {
  # The silent-stale foot-gun: a vault playbook shadows a repo playbook of the
  # same name AND the two differ, so scan used the (possibly stale) vault copy.
  # Scan must emit an actionable warning pointing at `ceo playbook sync`.
  local repo="$TMP/repo-playbooks"
  mkdir -p "$repo"
  export CEO_REPO_PLAYBOOK_DIR="$repo"
  # vault copy of 'scope-each' already exists (setup); write a DIFFERING repo copy.
  {
    echo "---"; echo "name: scope-each"; echo "description: scope-each desc"
    echo "trigger: chat"; echo "schedule: \"\""; echo "status: active"
    echo "runner: claude"; echo "scope: each"
    echo "---"; echo ""; echo "# scope-each"; echo "REPO-SIDE DIVERGENT BODY"
  } > "$repo/scope-each.md"
  _run_scan
  assert_contains "$SCAN_OUT" "ceo playbook sync" \
    "scan must tell the user to run 'ceo playbook sync' when a stale vault copy shadows a differing repo playbook"
  assert_contains "$SCAN_OUT" "DIFFERING vault copy" \
    "scan drift warning must name the differing-shadow condition"
}

test_scan_no_shadow_drift_warning_when_no_repo_dir() {
  # Default setup has no repo dir → no shadow possible → no drift warning noise.
  _run_scan
  assert_not_contains "$SCAN_OUT" "ceo playbook sync" \
    "scan must not emit the sync warning when there is no repo dir to shadow"
}

# --- #367: --help must be answered, not rejected as an unknown argument ---

test_scan_help_prints_usage_and_writes_no_registry() {
  local out rc
  out=$(bash "$CEO_CLI" playbook scan --help 2>&1); rc=$?
  assert_eq "$rc" "0" "scan --help → exit 0"
  assert_contains "$out" "Usage: ceo playbook scan" "scan --help → usage"
  assert_eq "$([ -f "$HOME/.ceo/registry.json" ] && echo yes || echo no)" "no" \
    "scan --help must not write a registry"
}

# The install default not existing is a configuration; an explicitly-set
# CEO_REPO_PLAYBOOK_DIR that does not exist is a typo. Only the first may warn
# and continue, because continuing rewrites the registry ceo-schedulerd reads --
# so a typo that merely warned would silently deregister every repo playbook on
# the host, at exit 0, with a stderr line in a cron job as the only signal.
test_scan_errors_when_explicit_repo_playbook_dir_missing() {
  # The shared fixture ships a deliberately-invalid scope, which fails the scan
  # on its own; drop it so this arm's return code is about the missing dir.
  rm -f "$CEO_DIR/playbooks/scope-bogus.md"
  export CEO_REPO_PLAYBOOK_DIR="$TMP/nonexistent-repo-playbooks"
  _run_scan_split
  assert_eq "$SCAN_RC" "1" \
    "an explicitly-set repo playbooks dir that is missing must fail the scan"
  assert_contains "$SCAN_STDERR" "ERROR: CEO_REPO_PLAYBOOK_DIR is set to a path that does not exist" \
    "scan must report the missing explicit path on stderr"
  assert_contains "$SCAN_STDERR" "$TMP/nonexistent-repo-playbooks" \
    "the error must name the missing path"
  assert_not_contains "$SCAN_STDOUT" "ERROR: CEO_REPO_PLAYBOOK_DIR" \
    "the diagnostic belongs on stderr, not stdout"
}

# The registry is the artifact worth protecting: a refused scan must leave the
# previous one intact rather than half-rewriting it from the vault dir alone.
test_scan_leaves_registry_intact_when_explicit_repo_dir_missing() {
  rm -f "$CEO_DIR/playbooks/scope-bogus.md"
  # The baseline registry has to contain something only the repo tree supplies,
  # or the assertion below cannot fail: with an empty repo dir the registry is
  # byte-identical whether or not that tree was scanned, and the arm passes
  # against a scan that dropped it.
  _write_playbook "$CEO_REPO_PLAYBOOK_DIR/repo-only.md" "repo-only" ""
  _run_scan
  assert_eq "$SCAN_RC" "0" "baseline scan must succeed"
  local before; before="$(cat "$HOME/.ceo/registry.json")"
  assert_contains "$before" "repo-only" \
    "the baseline registry must carry a playbook only the repo tree supplies"

  export CEO_REPO_PLAYBOOK_DIR="$TMP/nonexistent-repo-playbooks"
  _run_scan_split
  assert_eq "$SCAN_RC" "1" "the second scan must fail"
  assert_eq "$(cat "$HOME/.ceo/registry.json")" "$before" \
    "a refused scan must not rewrite the registry"
}

test_scan_refuses_active_script_missing_from_scheduler_runtime() {
  rm -f "$CEO_DIR/playbooks/scope-bogus.md"
  cat > "$CEO_DIR/playbooks/runtime-only.md" <<'PB'
---
name: runtime-only
description: script added after the scheduler checkout was deployed
trigger: cron
schedule: "*/5 * * * *"
status: active
runner: script
script: runtime-only.sh
scope: each
---
PB

  local scheduler_repo="$TMP/scheduler-runtime"
  mkdir -p "$scheduler_repo/lib/scheduler" "$scheduler_repo/scripts"
  export CEO_SYSTEMD_DIR="$TMP/systemd-user"
  mkdir -p "$CEO_SYSTEMD_DIR"
  cat > "$CEO_SYSTEMD_DIR/ceo-schedulerd.service" <<EOF
[Service]
WorkingDirectory=$scheduler_repo/lib/scheduler
EOF
  ceo_detect_os() { echo linux; }

  mkdir -p "$HOME/.ceo"
  printf '%s\n' '{"schema_version":3,"generated":"before","playbooks":[{"name":"known-good"}]}' \
    > "$HOME/.ceo/registry.json"
  local before; before=$(cat "$HOME/.ceo/registry.json")

  _run_scan_split

  assert_eq "$SCAN_RC" "1" \
    "scan must fail when the scheduler checkout lacks an active script-runner artifact"
  assert_contains "$SCAN_STDERR" "runtime-only" \
    "the refusal must name the playbook whose runtime artifact is missing"
  assert_contains "$SCAN_STDERR" "$scheduler_repo/scripts/runtime-only.sh" \
    "the refusal must name the exact missing path in the scheduler checkout"
  assert_eq "$(cat "$HOME/.ceo/registry.json")" "$before" \
    "a runtime validation failure must preserve the previous live registry"
}

test_scan_requires_scheduler_runtime_script_to_be_executable() {
  rm -f "$CEO_DIR/playbooks/scope-bogus.md"
  cat > "$CEO_DIR/playbooks/runtime-mode.md" <<'PB'
---
name: runtime-mode
description: script whose deployed mode controls schedulability
trigger: cron
schedule: "*/5 * * * *"
status: active
runner: script
script: runtime-mode.sh
scope: each
---
PB

  local scheduler_repo="$TMP/scheduler-runtime"
  mkdir -p "$scheduler_repo/lib/scheduler" "$scheduler_repo/scripts"
  : > "$scheduler_repo/scripts/runtime-mode.sh"
  chmod 0644 "$scheduler_repo/scripts/runtime-mode.sh"
  export CEO_SYSTEMD_DIR="$TMP/systemd-user"
  mkdir -p "$CEO_SYSTEMD_DIR"
  printf '[Service]\nWorkingDirectory=%s/lib/scheduler\n' "$scheduler_repo" \
    > "$CEO_SYSTEMD_DIR/ceo-schedulerd.service"
  ceo_detect_os() { echo linux; }

  _run_scan_split
  assert_eq "$SCAN_RC" "1" \
    "scan must fail when an active scheduler-runtime script is not executable"
  assert_contains "$SCAN_STDERR" "not executable" \
    "the refusal must distinguish a bad mode from a missing script"

  chmod 0755 "$scheduler_repo/scripts/runtime-mode.sh"
  _run_scan_split
  assert_eq "$SCAN_RC" "0" \
    "scan must succeed once the configured scheduler runtime can execute the script"
  assert_contains "$(cat "$HOME/.ceo/registry.json")" "runtime-mode" \
    "the runnable script playbook must be written to the registry"
}

test_scan_allows_script_registration_before_scheduler_is_installed() {
  rm -f "$CEO_DIR/playbooks/scope-bogus.md"
  cat > "$CEO_DIR/playbooks/setup-script.md" <<'PB'
---
name: setup-script
description: script registered during initial host setup
trigger: cron
schedule: "*/5 * * * *"
status: active
runner: script
script: setup-script.sh
scope: each
---
PB

  export CEO_SYSTEMD_DIR="$TMP/systemd-user-absent"
  ceo_detect_os() { echo linux; }
  _run_scan_split

  assert_eq "$SCAN_RC" "0" \
    "a host with no scheduler definition must still be able to build its initial registry"
  assert_contains "$(cat "$HOME/.ceo/registry.json")" "setup-script" \
    "initial setup must retain the active script playbook"
}

# --dry-run writes nothing, so there is no registry to protect: the preview a
# broken config most needs is the one it should still get. It must still report
# the error and still exit non-zero.
test_scan_dry_run_previews_and_fails_when_explicit_repo_dir_missing() {
  rm -f "$CEO_DIR/playbooks/scope-bogus.md"
  export CEO_REPO_PLAYBOOK_DIR="$TMP/nonexistent-repo-playbooks"
  local err; err="$TMP/dry-stderr.$$"
  local out rc=0
  out=$(cmd_playbook_scan --dry-run 2>"$err") || rc=$?
  local errtext; errtext="$(cat "$err")"; rm -f "$err"
  assert_eq "$rc" "1" "a dry run over a broken explicit path must still fail"
  assert_contains "$errtext" "CEO_REPO_PLAYBOOK_DIR is set to a path that does not exist" \
    "the dry run must still report the broken path"
  assert_contains "$out" "NOT written" \
    "the dry run must still print its preview instead of exiting early"
  assert_eq "$([ -f "$HOME/.ceo/registry.json" ] && echo yes || echo no)" "no" \
    "a dry run must not write a registry"
}

# The unset case keeps the old behavior: warn, skip the repo tree, carry on.
test_scan_warns_when_default_repo_playbook_dir_missing() {
  rm -f "$CEO_DIR/playbooks/scope-bogus.md"
  unset CEO_REPO_PLAYBOOK_DIR
  # shellcheck disable=SC2034  # read by the sourced lib's module-scope functions
  INSTALL_DIR="$TMP/no-such-install"
  _run_scan_split
  assert_eq "$SCAN_RC" "0" "a missing install default must not fail the scan"
  assert_contains "$SCAN_STDERR" "WARN  repo playbooks directory not found" \
    "scan must warn on stderr when the default repo playbooks directory is missing"
  assert_not_contains "$SCAN_STDOUT" "WARN  repo playbooks directory not found" \
    "the warning belongs on stderr, not stdout"
}

run_tests
