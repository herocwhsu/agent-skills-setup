# kiro-gateway

Manages the kiro-gateway Docker container: builds a SHA-tagged image locally from a fork checkout, with rollback.

## Requirements

- Docker installed and running
- git, and SSH access to `git@github.com:herocwhsu/kiro-gateway.git` (the fork `init` clones)
- Kiro CLI run at least once (creates the data dir the container mounts)

## Install

```bash
bash scripts/install.sh
```

Adds `infra/kiro-gateway/` under the skills directory of each selected agent (`~/.claude/skills/`, `~/.kiro/skills/`, `~/.codex/skills/`, `~/.gemini/antigravity-cli/skills/`) as a symlink into this repo. The commands below find it with `find_skill_dir`, so they work whichever agent is installed.

After installing, set up the `claude-kiro` shell alias:

```bash
source ~/.agent-skills-setup/lib.sh
KG=$(find_skill_dir infra/kiro-gateway) || exit 1
bash "$KG/lib/kiro-gateway.sh" setup-alias
source ~/.zshrc  # or ~/.bash_profile / ~/.bashrc
```

This stores the proxy key in your system keychain and adds the `claude-kiro` alias to your shell rc file. The alias reads the key from keychain at runtime — no plaintext token is written to any file. Once sourced, launch Claude Code through the gateway with:

```bash
claude-kiro
```

## Usage

Tell your AI agent: "set up kiro-gateway" / "update kiro-gateway" / "rollback kiro-gateway" / "kiro-gateway status" / "set up claude-kiro alias".

Or run directly:

```bash
source ~/.agent-skills-setup/lib.sh
KG=$(find_skill_dir infra/kiro-gateway) || exit 1
bash "$KG/lib/kiro-gateway.sh" init
bash "$KG/lib/kiro-gateway.sh" update
bash "$KG/lib/kiro-gateway.sh" rollback
bash "$KG/lib/kiro-gateway.sh" status
bash "$KG/lib/kiro-gateway.sh" setup-alias
```

## The claude-kiro alias

`claude-kiro` is a shell alias that launches Claude Code with the gateway as its backend. The proxy key is read from keychain at runtime:

```bash
alias claude-kiro='ANTHROPIC_BASE_URL=http://localhost:7788 ANTHROPIC_MODEL=claude-sonnet-5.5 ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus-5.5 ANTHROPIC_DEFAULT_SONNET_MODEL=claude-sonnet-5.5 ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-sonnet-5.5 ANTHROPIC_API_KEY=$(security find-generic-password -s "agent-skills-setup:kiro-gateway" -a "proxy-key" -w 2>/dev/null) claude'
alias hermes-kiro='ANTHROPIC_BASE_URL=http://localhost:7788 ANTHROPIC_API_KEY=$(security find-generic-password -s "agent-skills-setup:kiro-gateway" -a "proxy-key" -w 2>/dev/null) hermes --provider anthropic --model claude-sonnet-5.5'
```

All model slots are pinned because the gateway lists ids that answer HTTP 400 for this subscription (`claude-haiku-4.5`, `claude-sonnet-5`, `auto-kiro`). The haiku slot uses `claude-sonnet-5.5`. `setup-alias` writes both aliases; re-run it instead of copying them by hand.

On Linux, `secret-tool` is used instead of `security`. On headless Linux, the key falls back to `$KIRO_PROXY_KEY` set in `~/.zshrc.local`.

**Workflow:**
1. `bash "$(find_skill_dir infra/kiro-gateway)/lib/kiro-gateway.sh" init` — start the container
2. `claude-kiro` — launch Claude Code through the gateway

## The codex-kiro alias

`codex-kiro` works like `claude-kiro`: it runs plain Codex on the normal
`~/.codex` home and sends every request to the gateway. The rules, hooks and
skills installed into `~/.codex` apply to it unchanged.

```bash
alias codex-kiro='KIRO_PROXY_KEY=$(security find-generic-password -s "agent-skills-setup:kiro-gateway" -a "proxy-key" -w 2>/dev/null) codex -c model_provider=kiro -c model_providers.kiro.name=Kiro -c model_providers.kiro.base_url=http://localhost:7788/v1 -c model_providers.kiro.env_key=KIRO_PROXY_KEY -c model_providers.kiro.wire_api=responses -c model=gpt-6-luna -c model_reasoning_effort=medium -c model_context_window=1000000 -c model_auto_compact_token_limit=700000'
```

Set it up with:

```bash
source ~/.agent-skills-setup/lib.sh
KG=$(find_skill_dir infra/kiro-gateway) || exit 1
bash "$KG/lib/kiro-gateway.sh" setup-codex
source ~/.zshrc
```

`setup-codex` writes only this alias. The provider lives in `-c` overrides, so
no Codex config file is touched and plain `codex` keeps its own settings.
The default is `gpt-6-luna` at medium reasoning, a Codex-native model.
Override it per run: `codex-kiro -m <model>`.

Earlier versions used a separate `CODEX_HOME` (`~/.codex-kiro`). That hid
everything installed into `~/.codex`, so it is gone. `setup-codex` notes a
leftover `~/.codex-kiro` but never deletes it, since it holds that setup's
session history.

`wire_api = "responses"` is required as of Feb 2026 — OpenAI removed
`chat/completions` support from the Codex CLI entirely (it now hard-errors with
"wire_api = \"chat\" is no longer supported"). The gateway added `/v1/responses`
support to match; verify with `curl -s $GATEWAY_URL/openapi.json | grep -o '"/v1/[^"]*"'`
if this ever flips again.

If `codex` isn't installed, `setup-codex` still writes the alias and prints
`npm i -g @openai/codex`. `remove-codex` removes the alias only; it never
deletes a Codex home, because `codex-kiro` shares `~/.codex` with plain `codex`.

Smoke test once installed:

```bash
codex-kiro exec "reply with OK"
```

## Container details

| Setting | Value |
|---|---|
| Image | `kiro-gateway:<sha>` — built locally from the fork, SHA-tagged |
| Host port | `127.0.0.1:7788` |
| Container port | `8000` |
| Volume | `<kiro-data-dir> → /home/kiro/.local/share/kiro-cli` (read-only) |
| Volume | `$HOME/kiro-gateway-logs → /app/debug_logs` |
| Env file | `$HOME/.env.kiro-gateway`, rendered by `init` and `update`: `PROXY_API_KEY`, `KIRO_CLI_DB_FILE`, `FIRST_TOKEN_TIMEOUT=240`, `STREAMING_READ_TIMEOUT=600`, `SQLITE_READONLY=true`, `FAKE_REASONING=false`. Docker binds it when the container is created, so a change needs stop, rm and `init` |
| Restart | `unless-stopped` |

Data dir by platform:
- macOS: `$HOME/Library/Application Support/kiro-cli`
- Linux: `$HOME/.local/share/kiro-cli`

## State file

`~/.agent-skills-setup/kiro-gateway.state`

Tracks current and previous image SHAs for rollback. Never delete this file manually — use `rollback` instead.

## Build path

`init` clones the fork (`git@github.com:herocwhsu/kiro-gateway.git`) into
`~/.agent-skills-setup/kiro-gateway` on first run. To reuse an existing local
checkout instead, set `KIRO_GATEWAY_DIR=/path/to/checkout` — it's symlinked in
rather than cloned. Before every build, `fix_guard` asserts **all three** tracked
fork-local fixes are present, applying the matching patch if one is missing:

| fix | marker | patch |
|---|---|---|
| `system` in the `role` Literal in `kiro/models_anthropic.py` | any system-role request 422s without it | `patches/kiro-gateway-system-role.patch` |
| `_flatten_tool_namespaces` in `kiro/responses_adapter.py` | Codex 0.149.1 sends tools as `namespace` containers inside `additional_tools`; unflattened they are dropped and the model reports having no terminal tool | `patches/kiro-gateway-namespace-tools.patch` |
| `assistant_tool_calls: Dict[int, ...]` in `kiro/responses_adapter.py` | streamed tool calls are read by the upstream `index`; as an append-ordered list, a first delta at index 1 raised IndexError and surfaced as `response.failed` | `patches/kiro-gateway-toolcall-index.patch` |

All are carried as patches rather than only commits because `update` runs
`git pull --ff-only`, which would silently revert a fork-local edit. Note the
namespace fix emits **bare** tool names (`exec`, not `functions.exec`): the Kiro
backend rejects a dot in a tool name with HTTP 400 `Invalid tool use format`.

`fix_guard` aborts if a patch
won't apply cleanly. After a successful `init`/`update`, an HTTP health probe
sends a system-role request and expects a 200 response. `status` reports the
build path (linked vs. cloned) and the current image tag.

## Troubleshooting

**"claude-kiro: command not found"** — Run `setup-alias` then `source` your rc file. Or start a new shell.

**"kiro data dir not found"** — Run Kiro IDE or CLI once to create it, then retry `init`.

**"docker: command not found"** — Install Docker Desktop (macOS) or `docker-ce` (Linux).

**"no previous version recorded"** — `rollback` requires at least one prior `update`. There is no version before the first SHA-tagged build.

**"previous image kiro-gateway:<sha> not present on this host"** — the state file names a previous SHA whose image was removed (for example by `docker image prune`). `status` still advertises that rollback. Rebuild the image from the fork at that commit, or edit `previous=` out of the state file; `rollback` cannot work until one of these is done.
