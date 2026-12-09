#!/usr/bin/env bash
# ceo-wire-local-ci-discord.sh — point Local CI's GitHub API usage warnings at
# the claude-ceo Discord operations webhook (#168).
#
# Local CI's job relay forwards a `notification_api_threshold` warning to Discord
# only when LOCAL_CI_DISCORD_OPS_WEBHOOK is set in its mode-0600
# ~/.config/local-ci/job-relay.env. This script reads the claude-ceo
# `discord_webhook` secret (the same channel that carries status and failure
# alerts), keeps the relay env line in sync with it, and posts one confirmation
# message the first time the value changes.
#
# Idempotent: an unchanged value rewrites nothing and posts nothing. The webhook
# URL is a credential — it is never printed, only compared and written.

set -uo pipefail

MODE="${1:-}"
case "$MODE" in
  ""|--no-test) ;;
  *)
    echo "usage: ceo-wire-local-ci-discord.sh [--no-test]" >&2
    exit 2
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")" && pwd)"
# shellcheck source=ceo-config.sh
source "$SCRIPT_DIR/ceo-config.sh"

ceo_load_config || { echo "ERROR: CEO config not found" >&2; exit 1; }
ceo_pin_home_or_warn || true
ceo_augment_path

CEO_DIR="$CEO_VAULT/CEO"
HOST="${CEO_HOSTNAME:-$(hostname -s 2>/dev/null)}"
: "${HOST:?HOST resolution failed; set CEO_HOSTNAME or fix hostname}"

KEY="LOCAL_CI_DISCORD_OPS_WEBHOOK"
SECRETS_FILE="${CEO_CLAUDE_SECRETS:-$HOME/.config/claude-ceo/secrets.json}"
ENV_FILE="${CEO_LOCAL_CI_RELAY_ENV:-$HOME/.config/local-ci/job-relay.env}"
LOG_DIR="$CEO_DIR/log/wire-local-ci-discord"
LOG_FILE="$LOG_DIR/$(date +%Y-%m).md"
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

mkdir -p "$LOG_DIR" || { echo "ERROR: cannot create $LOG_DIR" >&2; exit 1; }

log() { printf '%s %s\n' "$NOW" "$1" >> "$LOG_FILE" 2>/dev/null || true; }
fail() {
  printf 'ERROR: ceo-wire-local-ci-discord: %s\n' "$1" >&2
  log "status=failed host=$HOST reason=$1"
  exit 1
}

# The relay must already be deployed here; wiring a missing env file would only
# create a file the job-event service never reads.
if [ ! -f "$ENV_FILE" ]; then
  fail "no job relay env file at $ENV_FILE (deploy the Local CI relay on $HOST first)"
fi

WEBHOOK="${CEO_LOCAL_CI_DISCORD_WEBHOOK:-}"
if [ -z "$WEBHOOK" ]; then
  command -v python3 >/dev/null 2>&1 || fail "python3 is required to read $SECRETS_FILE"
  if ! WEBHOOK="$(python3 - "$SECRETS_FILE" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
except (OSError, ValueError):
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
value = data.get("discord_webhook") or ""
if not isinstance(value, str):
    sys.exit(2)
sys.stdout.write(value)
PY
)"; then
    fail "could not read discord_webhook from $SECRETS_FILE"
  fi
fi
[ -n "$WEBHOOK" ] || fail "discord_webhook is empty (set it in $SECRETS_FILE or export CEO_LOCAL_CI_DISCORD_WEBHOOK)"

# Validate without exposing the URL in argv.
if ! LOCAL_CI_WEBHOOK_VALUE="$WEBHOOK" python3 - <<'PY'
import os
import sys
from urllib.parse import urlsplit

parts = urlsplit(os.environ["LOCAL_CI_WEBHOOK_VALUE"])
ok = parts.scheme == "https" and bool(parts.hostname) and not parts.username and not parts.password
sys.exit(0 if ok else 1)
PY
then
  fail "discord_webhook is not a valid HTTPS URL"
fi

RESULT="$(LOCAL_CI_WEBHOOK_VALUE="$WEBHOOK" python3 - "$ENV_FILE" "$KEY" <<'PY'
import os
import sys
import tempfile

path, key = sys.argv[1], sys.argv[2]
value = os.environ["LOCAL_CI_WEBHOOK_VALUE"]
prefix = key + "="

try:
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().splitlines()
except OSError as exc:
    print(f"error:{type(exc).__name__}")
    sys.exit(1)

existing = [line[len(prefix):] for line in lines if line.startswith(prefix)]
kept = False
out = []
for line in lines:
    if line.startswith(prefix):
        if not kept:
            out.append(prefix + value)
            kept = True
        continue
    out.append(line)
if not kept:
    out.append(prefix + value)

if existing == [value]:
    print("unchanged")
    sys.exit(0)

directory = os.path.dirname(os.path.abspath(path))
fd, tmp = tempfile.mkstemp(dir=directory, prefix=".job-relay.env.")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write("\n".join(out) + "\n")
        handle.flush()
        os.fsync(handle.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)

with open(path, encoding="utf-8") as handle:
    check = handle.read().splitlines()
written = [line[len(prefix):] for line in check if line.startswith(prefix)]
mode = oct(os.stat(path).st_mode & 0o777)
if written != [value] or mode != "0o600":
    print(f"verify_failed:{mode}:{len(written)}")
    sys.exit(1)
print("changed")
PY
)" || fail "failed to update $ENV_FILE"

case "$RESULT" in
  unchanged)
    log "status=unchanged host=$HOST key=$KEY env=$ENV_FILE"
    exit 0
    ;;
  changed)
    log "status=changed host=$HOST key=$KEY env=$ENV_FILE"
    ;;
  *)
    fail "unexpected update result: $RESULT"
    ;;
esac

if [ "$MODE" = "--no-test" ]; then
  log "status=wired_notested host=$HOST key=$KEY"
  exit 0
fi

# One delivery proves the credential and the channel. It runs only when the
# value changed, so repeat runs stay silent.
TEST_RESULT="$(LOCAL_CI_WEBHOOK_VALUE="$WEBHOOK" HOST_LABEL="$HOST" python3 - <<'PY'
import json
import os
from urllib.error import HTTPError
from urllib.request import HTTPRedirectHandler, Request, build_opener

class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

url = os.environ["LOCAL_CI_WEBHOOK_VALUE"]
host = os.environ.get("HOST_LABEL", "unknown")
payload = json.dumps(
    {
        "content": (
            "Local CI GitHub API usage warnings are now routed to this channel "
            f"(wired on {host})."
        ),
        "allowed_mentions": {"parse": []},
    }
).encode()
request = Request(
    url,
    data=payload,
    method="POST",
    headers={"Content-Type": "application/json", "User-Agent": "Local-CI-Alerts/1"},
)
try:
    with build_opener(NoRedirect).open(request, timeout=10) as response:
        print(f"ok:{response.status}")
except HTTPError as exc:
    print(f"http:{exc.code}")
except Exception as exc:  # noqa: BLE001 - never surface the URL-bearing message
    print(f"error:{type(exc).__name__}")
PY
)"

case "$TEST_RESULT" in
  ok:*)
    log "status=wired host=$HOST key=$KEY test=$TEST_RESULT"
    exit 0
    ;;
  *)
    log "status=wired_unverified host=$HOST key=$KEY test=$TEST_RESULT"
    printf 'ERROR: ceo-wire-local-ci-discord: wiring saved, but the test delivery failed (%s)\n' "$TEST_RESULT" >&2
    exit 1
    ;;
esac
