#!/bin/bash

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WIRE="$SCRIPT_DIR/ceo-wire-local-ci-discord.sh"
source "$SCRIPT_DIR/test-harness.sh"

KEY="LOCAL_CI_DISCORD_OPS_WEBHOOK"
WEBHOOK="https://discord.com/api/webhooks/123456789/abcdef-token"
LOG_MONTH="$(date +%Y-%m)"

setup() {
  TEST_HOME=$(mktemp -d)
  export TEST_HOME
  export CEO_VAULT="$TEST_HOME/vault"
  export CEO_HOSTNAME="ml1-test"
  export CEO_CLAUDE_SECRETS="$TEST_HOME/secrets.json"
  export CEO_LOCAL_CI_RELAY_ENV="$TEST_HOME/job-relay.env"
  mkdir -p "$CEO_VAULT/CEO"
  touch "$CEO_VAULT/CEO/inbox.md"
  write_secrets "$WEBHOOK"
  write_env "LOCAL_CI_RELAY_URL=https://relay.test" "LOCAL_CI_RELAY_TOKEN=secret-token"
  chmod 600 "$CEO_LOCAL_CI_RELAY_ENV"
  unset CEO_LOCAL_CI_DISCORD_WEBHOOK
}

teardown() {
  rm -rf "$TEST_HOME"
  unset CEO_VAULT CEO_HOSTNAME CEO_CLAUDE_SECRETS CEO_LOCAL_CI_RELAY_ENV CEO_LOCAL_CI_DISCORD_WEBHOOK
  unset TEST_HOME
}

write_secrets() {
  python3 - "$CEO_CLAUDE_SECRETS" "$1" <<'PY'
import json
import sys

data = {"discord_report_webhook": "https://discord.com/api/webhooks/report/token"}
if sys.argv[2]:
    data["discord_webhook"] = sys.argv[2]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(data, handle)
PY
}

write_env() {
  printf '%s\n' "$@" > "$CEO_LOCAL_CI_RELAY_ENV"
}

log_file() {
  printf '%s\n' "$CEO_VAULT/CEO/log/wire-local-ci-discord/$LOG_MONTH.md"
}

run_wire() {
  local rc=0
  bash "$WIRE" "$@" >"$TEST_HOME/stdout" 2>"$TEST_HOME/stderr" || rc=$?
  printf '%s' "$rc"
}

env_value() {
  sed -n "s/^$KEY=//p" "$CEO_LOCAL_CI_RELAY_ENV"
}

env_key_count() {
  grep -c "^$KEY=" "$CEO_LOCAL_CI_RELAY_ENV" || true
}

test_unchanged_value_rewrites_nothing() {
  write_env "LOCAL_CI_RELAY_URL=https://relay.test" "$KEY=$WEBHOOK"
  local rc
  rc=$(run_wire)
  assert_eq "$rc" "0" "unchanged value should exit 0"
  assert_eq "$(env_value)" "$WEBHOOK" "value should stay the same"
  assert_eq "$(env_key_count)" "1" "key should appear once"
  assert_contains "$(cat "$(log_file)")" "status=unchanged" "unchanged run should be logged"
}

test_missing_value_is_written_atomically() {
  local rc
  rc=$(run_wire --no-test)
  assert_eq "$rc" "0" "writing the value should exit 0"
  assert_eq "$(env_value)" "$WEBHOOK" "new value should be written"
  assert_contains "$(cat "$CEO_LOCAL_CI_RELAY_ENV")" "LOCAL_CI_RELAY_URL=https://relay.test" "other lines must survive"
  local mode
  mode=$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$CEO_LOCAL_CI_RELAY_ENV")
  assert_eq "$mode" "600" "env file must stay mode 0600"
  assert_contains "$(cat "$(log_file)")" "status=wired_notested" "no-test run should be logged"
  assert_not_contains "$(cat "$(log_file)")" "$WEBHOOK" "the webhook must never reach the log"
}

test_duplicate_keys_collapse_to_one() {
  write_env "LOCAL_CI_RELAY_URL=https://relay.test" "$KEY=old-one" "$KEY=old-two"
  local rc
  rc=$(run_wire --no-test)
  assert_eq "$rc" "0" "dedupe run should exit 0"
  assert_eq "$(env_key_count)" "1" "only one key line should remain"
  assert_eq "$(env_value)" "$WEBHOOK" "the surviving line should carry the secret value"
}

test_unreachable_webhook_keeps_wiring() {
  write_secrets "https://127.0.0.1:1/hook"
  local rc
  rc=$(run_wire)
  assert_eq "$rc" "1" "a failed confirmation should exit non-zero"
  assert_eq "$(env_value)" "https://127.0.0.1:1/hook" "the value should still be written"
  assert_contains "$(cat "$(log_file)")" "status=wired_unverified" "the failure should be logged"
  assert_contains "$(cat "$TEST_HOME/stderr")" "test delivery failed" "the failure should be reported"
  assert_not_contains "$(cat "$(log_file)")" "127.0.0.1:1" "the webhook must never reach the log"
  assert_not_contains "$(cat "$TEST_HOME/stderr")" "127.0.0.1:1" "the webhook must never reach stderr"
}

test_missing_relay_env_fails_without_creating() {
  export CEO_LOCAL_CI_RELAY_ENV="$TEST_HOME/absent.env"
  local rc
  rc=$(run_wire)
  assert_eq "$rc" "1" "a missing relay env file should fail"
  if [ -e "$CEO_LOCAL_CI_RELAY_ENV" ]; then
    fail_test "the script must not create a relay env file"
  fi
  assert_contains "$(cat "$(log_file)")" "status=failed" "the refusal should be logged"
}

test_missing_secret_fails() {
  write_secrets ""
  local rc
  rc=$(run_wire --no-test)
  assert_eq "$rc" "1" "an empty discord_webhook should fail"
  assert_eq "$(env_key_count)" "0" "nothing should be written without a value"
}

test_non_https_webhook_is_refused() {
  write_secrets "http://discord.com/api/webhooks/x/y"
  local rc
  rc=$(run_wire --no-test)
  assert_eq "$rc" "1" "a non-HTTPS webhook should be refused"
  assert_eq "$(env_key_count)" "0" "an invalid webhook must not be written"
}

test_environment_override_wins() {
  write_secrets ""
  export CEO_LOCAL_CI_DISCORD_WEBHOOK="$WEBHOOK"
  local rc
  rc=$(run_wire --no-test)
  assert_eq "$rc" "0" "the environment override should be accepted"
  assert_eq "$(env_value)" "$WEBHOOK" "the override value should be written"
}

run_tests
