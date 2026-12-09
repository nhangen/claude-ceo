---
name: wire-local-ci-discord
description: Point Local CI's GitHub API usage warnings at the claude-ceo Discord operations webhook
trigger: manual
preflight: none
tier: low-stakes-write
status: active
scope: single
runner: script
script: ceo-wire-local-ci-discord.sh
artifact: CEO/log/wire-local-ci-discord/{MONTH}.md
---

# Wire Local CI Discord Warnings

Shell-only playbook. The dispatcher runs `scripts/ceo-wire-local-ci-discord.sh`
directly, with no LLM call.

Local CI's job relay forwards a `notification_api_threshold` warning to Discord
only when `LOCAL_CI_DISCORD_OPS_WEBHOOK` is set in the mode-0600
`~/.config/local-ci/job-relay.env`. This playbook keeps that value equal to the
claude-ceo `discord_webhook` secret, the same channel that carries status and
failure alerts.

Run it on the host that runs `local-ci-job-event.timer` (ML-1). Rerunning is
idempotent: an unchanged value rewrites nothing and posts nothing. When the value
changes — first wiring, or after the secret rotates — it writes the new line,
keeps the file at mode 0600, and posts one confirmation message to the channel so
the credential and the channel are both proven. A failed confirmation leaves the
wiring in place and exits non-zero; the relay still forwards warnings with the
saved value.

The webhook URL is a credential. The script compares and writes it but never
prints it; a delivery failure is logged by HTTP status or exception type only.

## Outputs

| File | Mode | When |
|---|---|---|
| `~/.config/local-ci/job-relay.env` | rewrite, mode 0600 | Only when the value differs from `discord_webhook`. |
| `CEO/log/wire-local-ci-discord/YYYY-MM.md` | append | Every run, one line: changed / unchanged / failed, host, key, test result. |

No inbox task and no alert file: the playbook never runs on a schedule, so it does
not need transition state.

## Install

On ML-1:

```bash
ceo playbook sync
ceo playbook scan
ceo playbook assign wire-local-ci-discord ML-1
ceo cron wire-local-ci-discord
```

`job-relay.env` must already exist (the relay is deployed). The script refuses
when it is missing rather than creating a file the job-event service never reads.
The job-event unit is a oneshot timer with `EnvironmentFile=`, so the next fire
picks up the new value; no service restart is needed.

Override the secret source with `CEO_CLAUDE_SECRETS` (a JSON file containing
`discord_webhook`), the target with `CEO_LOCAL_CI_RELAY_ENV`, or the value itself
with `CEO_LOCAL_CI_DISCORD_WEBHOOK`.

## Known gaps

- The confirmation message proves the webhook posts; it does not exercise Local
  CI's own threshold path. That path fires only when an hour's GitHub API usage
  crosses the consumer's `--requests-per-hour` alert threshold.
- It trusts `discord_webhook` as the operations channel. If claude-ceo moves
  status and failure alerts elsewhere, this follows the same secret.
- `local-ci-health` is read-only; this playbook writes host config, so run it
  deliberately, not from a schedule.

## Origin

Added after Local CI gained best-effort Discord forwarding of
`notification_api_threshold` warnings (#168) but left the webhook unset, so
forwarding stayed off. Reusing the claude-ceo operations channel avoids minting a
second destination for the same class of alert.
