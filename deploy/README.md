# Always-on Slack agent deployment

This directory turns exo into a cloud-hosted, self-evolving Slack agent:
mention the bot in a channel, it does the work and replies in the thread with
a live progress checklist — and it improves its own harness by opening pull
requests against this repository, which only reach the running instance after
a human merges them.

## Architecture

```
Slack ──HTTPS──> Caddy (:443, TLS) ──> Slack adapter worker (:3939, loopback)
                                            │ JSONL
                              Rust adapter runner ── wakes ──> agent turn
                                            │                    │
                              Rust scheduler runner        Docker sandbox
                                            │                    ├── /workspace/exo  (running repo, READ-ONLY)
                              .exo/ event log + state           └── /workspace/dev  (agent's clone, read-write)
```

- **systemd** keeps the guardian's scheduler + adapter runners up
  (`exo-guardian.service` at boot, `exo-guardian-watchdog.timer` every 2 min).
- **Self-evolution gate**: the running checkout is mounted read-only in the
  sandbox and only advances via `git merge --ff-only` of the deploy branch
  (guardian `PULL_BEFORE_BUILD`). The agent develops in `/workspace/dev`,
  pushes branches with a fork-scoped token, and opens PRs. Merged PR →
  `rebuild_and_restart_exo` → guardian pulls, rebuilds, restarts.
- **Backups**: `exo-backup.timer` archives `.exo/`, `.env`, and the
  secret-store master key nightly, keeps 7 locally, and optionally uploads via
  rclone. The archive is everything needed to restore the agent on a new box.

## Prerequisites

- A Hetzner Cloud account and the `hcloud` CLI with an active context
  (any Ubuntu 24.04 VM from another provider also works — skip provision.sh
  and run cloud-init's steps by hand).
- A DNS name you control for `EXO_DOMAIN` (A record → VM IP).
- A model API key. Default provider is [Sail Research](https://sailresearch.com)
  (OpenAI-compatible, open-weights models; `SAIL_API_KEY` from
  app.sailresearch.com goes in `MODEL_API_KEY`). Any OpenAI-compatible
  endpoint works via `MODEL_BASE_URL`, and Anthropic works natively with a
  `claude*` model id and an empty base URL.
- A GitHub fork of this repo the agent will evolve, plus a **fine-grained PAT
  scoped to that fork only** (Contents: read/write, Pull requests:
  read/write). Enable branch protection on the deploy branch so the token
  cannot push to it directly — the PR-only gate depends on this.
- A Slack workspace where you can create apps.

## 1. Create the Slack app

At <https://api.slack.com/apps> → Create New App → From an app manifest:

```yaml
display_information:
  name: Exo
features:
  app_home:
    home_tab_enabled: false
    messages_tab_enabled: true
    messages_tab_read_only_enabled: false
  bot_user:
    display_name: Exo
    always_online: true
oauth_config:
  scopes:
    bot:
      - app_mentions:read
      - channels:history
      - chat:write
      - im:history
      - im:write
settings:
  org_deploy_enabled: false
  socket_mode_enabled: false
  token_rotation_enabled: false
```

This is the "public active threads" coverage profile: the bot wakes on
mentions and DMs, and on follow-ups in public-channel threads it has already
participated in — no re-mention needed (Claude Tag behavior).

Then: **Basic Information → Signing Secret** and **OAuth & Permissions →
Install to Workspace → Bot User OAuth Token** go into `.env`.

Leave **Event Subscriptions** for step 4 (Slack validates the Request URL
against the live endpoint).

## 2. Provision the VM

```bash
hcloud context create exo          # once, with your Hetzner API token
deploy/provision.sh --ssh-key-file ~/.ssh/id_ed25519.pub
```

Point your `EXO_DOMAIN` A record at the printed IP. `cpx31` (4 vCPU / 8 GB,
~€13/mo) is comfortable; the Rust build is the peak load.

## 3. Configure and install

```bash
cp deploy/exo.env.example .env     # fill in every value
scp .env exo@<ip>:/home/exo/exo/.env
ssh exo@<ip> '/home/exo/exo/deploy/setup-headless.sh'
```

The setup script is idempotent: toolchain → build → model binding → secrets →
agent with read-only self mount → spend caps → dev clone mount → profile →
guardian (pull-before-build) → Caddy → systemd → creates the Slack adapter in
one headless agent turn → verifies.

## 4. Connect Slack

In the Slack app: **Event Subscriptions → Enable**, Request URL
`https://<EXO_DOMAIN>/slack/events` (Slack's challenge must pass), subscribe
to bot events `app_mention`, `message.channels`, `message.im`, save, reinstall
if asked. Then `/invite @Exo` in a channel and mention it.

## Operations

| Task | Command (on the VM, in /home/exo/exo) |
|---|---|
| Service status | `exo/scripts/exo-service-guardian status` |
| Logs | `exo/scripts/exo-service-guardian logs` |
| Restart | `sudo systemctl restart exo-guardian` |
| Manual rebuild from merged main | `exo/scripts/exo-service-guardian restart-all --build` |
| Talk to the agent from a shell | `target/debug/exo --env-file-if-exists .env conversation send exo-agent ops "<msg>"` |
| Backup now | `deploy/backup.sh` |
| List adapters | `target/debug/exo --env-file-if-exists .env --harness exo adapters list` |

**Restore**: new VM through step 2, extract the backup archive over
`/home/exo/exo/.exo`, `/home/exo/exo/.env`, and `~/.config/exo/master.key`,
check out the commit recorded in `.exo/backup-git-head`, then run
`deploy/setup-headless.sh` (it will skip what exists) and re-point DNS.

## Security model

- The agent's Slack input is untrusted; the identity profile forbids acting on
  policy/self-modification requests from Slack. The *enforced* boundary is the
  read-only self mount + ff-only pulls + branch protection: nothing the model
  is told can change running code without a human-merged PR.
- The adapter port is loopback-only; Slack requests are HMAC-verified with the
  signing secret; the firewall exposes SSH/80/443 only.
- The agent's GitHub token is scoped to its fork; the VM holds no other
  credentials of yours. Blast radius = the box + the fork.
- Backups contain key material — keep the destination private.

## Where compute runs

- **Model inference**: the provider behind `MODEL_BASE_URL` (default Sail).
- **Harness + task execution**: this VM — the Rust runners and TS harness on
  the host, the agent's actual work inside Docker sandboxes.
- **Code**: the GitHub fork; the running checkout only advances via merged
  PRs, the agent's writable clone lives at `/workspace/dev`.
- **Tasks/state**: the `.exo/` event log and stores on the VM disk, backed up
  nightly.

The harness host must be a Docker-capable VM: Sailboxes explicitly do not
support running containers inside them, so exo's Docker sandbox provider
cannot run there today.

**Roadmap — Sail-native sandboxes**: exo's sandbox providers were recently
generalized (exoharness/exo#195, `daytona` is an existing remote provider).
A `sail` provider that backs each exo sandbox with a Sailbox (created via the
Sail SDK, checkpoint/sleep when idle, woken on demand) would move task
execution off this VM onto pay-per-use compute — a well-scoped first
self-evolution PR for the agent.

## Cost

The VM is ~€13/mo. Model spend is the real variable: per-turn caps are set via
`EXO_MAX_TOOL_ROUND_TRIPS` / `EXO_MAX_OUTPUT_TOKENS`, but there is no
org-level monthly cap in exo — set a spend alert on your model provider's
console.
