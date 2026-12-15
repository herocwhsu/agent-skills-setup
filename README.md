# agent-skills-setup

> **Archived / Superseded (2026-12):** This repository has been retired and replaced by [`herocwhsu/pi-workflow`](https://github.com/herocwhsu/pi-workflow), which now serves as the unified control plane for Pi, Claude Code, Codex CLI, and Antigravity CLI (`catalog.json`, declarative host auto-sync, profile-scoped skills, hooks, `outside-agent.sh`, `polish-input`, and `kiro-gateway` management). Kept read-only for historical reference.

One-command setup for [Agent Skills](https://agentskills.io) across multiple AI agents and platforms.

Installs:
- **[superpowers](https://github.com/obra/superpowers)** — brainstorming, TDD, systematic debugging, code review, and more
- **[OpenSpec](https://github.com/Fission-AI/OpenSpec)** — spec governance via `/opsx:propose`, `/opsx:apply`, `/opsx:archive` (npm package, auto-installed)
- **Custom group skills** — 16 groups ([index](skills/README.md)): eleven for the [Spec-Gated Workflow](#spec-gated-workflow) (`spec-workflow` `intake` `audit` `repo` `external` `apidog` `testing` `jira` `review` `release` `progress`) and five standalone (`infra` `utils` `sre-migration` `ai-stack` `experiment-iteration`)
- **External skills** — [webapp-testing](https://github.com/anthropics/skills) (Playwright-driven frontend verification), [kanban-ai](https://github.com/mattjoyce/kanban-skill) (file-based markdown kanban), [linear](https://github.com/wrsmith108/linear-claude-skill) (Linear issues/projects via MCP/SDK/GraphQL), [obsidian-skills](https://github.com/obsidianmd/obsidian-skills) (Obsidian Markdown, Bases, JSON Canvas, CLI, Headless, Defuddle, Knap)
- **Claude Code plugins** (claude agent only) — [claude-hud](https://github.com/jarrodwatts/claude-hud) (statusline HUD), [trailofbits](https://github.com/trailofbits/skills) `differential-review` / `property-based-testing` / `static-analysis` (browse the other ~37 via `/plugin menu`)
- **Optional Claude Code plugins** (not installed by default — see below) — [productivity + product-management](https://github.com/anthropics/knowledge-work-plugins), which each add several MCP servers (Jira/Confluence/Slack/Asana/Linear/Notion/ClickUp/Monday, or Amplitude/Figma/Fireflies/Intercom/Pendo/Similarweb) that require their own OAuth login

The story flow these skills implement is documented in [Spec-Gated Workflow](#spec-gated-workflow) below.
For system design and operational boundaries, see [docs/architecture.md](docs/architecture.md). Current development status is tracked in [PROGRESS.md](PROGRESS.md).

Supports: Kiro, Claude Code, Antigravity CLI, Codex CLI · macOS and Linux, x86_64 and arm64

---

## Requirements

Python 3 is required at install time (used by `install-agents-md.sh` for block rewriting and by `install_kiro_agent_config` for JSON validation). It is also required at runtime for fetch/confluence/polish skills.

The install script needs `bash` + one of `curl`/`wget` for downloading GitHub-sourced skills.

`pip` is used to install superpowers if available; otherwise the script falls back to downloading directly from GitHub — no pip required.

All scripts are bash; there is no PowerShell path. See [Platform Support](#platform-support).

---

## Quick Start

**macOS / Linux / Git Bash:**
```bash
git clone https://github.com/herocwhsu/agent-skills-setup
cd agent-skills-setup
bash scripts/install.sh
bash scripts/setup-credentials.sh

# Optional: configure Claude Code host environment
# (statusline, push notifications, Playwright MCP, remote control, tmux)
bash scripts/setup-host.sh
```

**Windows:** not supported — see [Platform Support](#platform-support).

Restart your shell after setup.

### Host setup (Claude Code environment)

`scripts/setup-host.sh` configures the Claude Code environment on any Linux/macOS host:

| What | Result |
|---|---|
| Statusline | [claude-hud](https://github.com/jarrodwatts/claude-hud) (token counts & context bar, active tools/agents, todos) when the plugin + Node/Bun are present; `--legacy-statusline` forces the PS1-style `user@host:cwd [ctx: Xk/Yk]` script (configured for both Claude Code and Antigravity CLI) |
| Push notifications | ntfy push on every Claude Code notification (needs ntfy server + token) |
| Playwright MCP | Live browser debugging — read console errors, inspect DOM, capture screenshots |
| Remote control | `remoteControlAtStartup: true` — control sessions from Claude mobile app |
| tmux | Mouse mode, smooth scroll (`WheelUpPane`, `history-limit`), vi-copy yank to clipboard, Claude `tui: default`, Antigravity `clearScrollbackOnResize: false` |

Run non-interactively on a new host:
```bash
NTFY_URL=https://ntfy.yourserver.com/claude-code \
NTFY_TOKEN=tk_xxx \
  bash scripts/setup-host.sh
```

Or run interactively and it will prompt for ntfy credentials (leave blank to skip notifications).

**Contributing to this repo:** the steps above install the skills for your own use. To work on the repo itself, read [AGENTS.md](AGENTS.md) and run `./init.sh`. On a fresh clone it builds `.venv` from `requirements-dev.txt`, then runs every gate (about 5 minutes).

---

## Post-install: OpenSpec setup

Two additional steps are required before `/opsx:propose` and other OpenSpec slash commands will work.

**Step 1 — Initialize OpenSpec in each project:**
```bash
cd <your-project>
openspec init
```
Creates a `.openspec/` directory and installs `/opsx:*` slash-command skills into `.claude/` (or equivalent for other agents). Run once per project.

**Step 2 — Keep skills up to date:**
```bash
openspec update
```
Re-run after upgrading openspec to refresh the installed skills.

> **Note:** Skills are installed per-project into `.claude/skills/` — not globally. Run `openspec init` in every project where you want `/opsx:*` commands. Restart your IDE after running either command.

---

## Uninstall

```bash
bash scripts/uninstall.sh                       # prompts for agents
bash scripts/uninstall.sh --agent claude        # one agent
bash scripts/uninstall.sh --agent claude,codex  # several
bash scripts/uninstall.sh --agent all
```

Removes the skills this repo installed, driven from `registry.txt` — the
same source `installed.txt` is built from. This also un-wires the
`polish-input` hook automatically (it is wired automatically on install too —
see below).

The engineering-rules block is opt-in, and is left in place unless asked for:

```bash
bash scripts/uninstall.sh --with-agents-md
```

`--with-agents-md` strips the rules block via `install-agents-md.sh --uninstall`.

A symlink is removed only when it points into **this** repo's `skills/`. Links
installed from a sibling skills repo are left alone and reported, so uninstalling
one repo cannot delete another's live links.

---

## Platform Support

| Platform | Architecture | Status |
|---|---|---|
| Linux | x86_64, arm64 | Supported |
| macOS | arm64 (Apple Silicon), x86_64 (Intel) | Supported |
| Windows | — | **Not supported** (removed 2026-08-20) |

Both architectures work without special handling: nothing here downloads an
arch-specific binary (GitHub source archives and npm packages only), and every
external tool is located with `command -v` rather than a hardcoded prefix, so
Apple Silicon's `/opt/homebrew` and Intel's `/usr/local` both resolve normally.

**Why Windows was removed.** It was carried as a parallel PowerShell
implementation — `install.ps1`, `setup-credentials.ps1`, `credentials/_store.ps1`
— that no test and no CI job ever executed on any machine. It had already
diverged from the bash side: it never wrote `agent-selection.txt`, could not
accept more than one agent, defaulted to a different agent on an invalid menu
choice, and installed skills as **copies** rather than symlinks, so a skill
dropped from `registry.txt` stayed behind as a working, unversioned duplicate
that the agent would still load. Untested support that quietly does the wrong
thing is worse than no support, so the scripts were deleted rather than left as
a claim. `install.sh` and `uninstall.sh` now abort with a clear message on an
unsupported OS instead of half-installing.

To bring Windows back, the prerequisite is a `windows-latest` job in
`.github/workflows/test.yml` that actually runs the installer.

---

## Supported Agents

When prompted, choose one or more:

| # | Agent | Skills directory | Custom skills | Notes |
|---|---|---|---|---|
| 1 | Kiro | `~/.kiro/skills/` | ✓ | Also installs prompts to `~/.kiro/prompts/` |
| 2 | Claude Code | `~/.claude/skills/` | ✓ | |
| 3 | Antigravity CLI | `~/.gemini/antigravity-cli/skills/` | ✓ | |
| 4 | Codex CLI | `~/.codex/skills/` | ✓ | Also wires hooks to `~/.codex/hooks.json` |
| 5 | All | all of the above | — | |

### Choosing agents

`--agent` takes one agent, a comma-separated list, or `all`:

```bash
bash scripts/install.sh --agent claude
bash scripts/install.sh --agent claude,codex   # one host, several agents
bash scripts/install.sh --agent all
```

The choice is written to `~/.agent-skills-setup/agent-selection.txt` and replayed
by `update.sh`, so **it decides what future updates refresh** — the value is
echoed at install time for that reason. It *replaces* the previous selection
rather than adding to it, so a narrow re-run narrows all later updates.
A bare `bash scripts/install.sh` replays the saved selection instead of prompting;
the prompt only appears on a first install.

This mattered: the field previously held a single agent, so a claude+codex host
refreshed only whichever was installed last and let the other go stale — 11
weeks, in one case. A sibling bug compared the selection count against a literal
`3`, so adding a fourth agent made `--agent all` record `kiro` instead.

### Install source guard

Local skills are symlinked to the checkout `install.sh` runs from, so it refuses to
run from a linked git worktree or from any branch other than the default (`main`):
either would point every agent on the host at unmerged skill code, and deleting the
worktree would dangle every link. Pass `--allow-non-main` to override (CI does,
since a PR checkout is a detached merge ref). A copy with no `.git` is not checked.

---

## Scripts

| Script | Platform | What it does |
|---|---|---|
| `scripts/install.sh` | macOS / Linux | Install superpowers + custom skills |
| `scripts/uninstall.sh` | macOS / Linux | Remove installed skills |
| `scripts/update.sh` | macOS / Linux | `git pull` + re-install |
| `init.sh` | macOS / Linux | One-command harness startup & verification entrypoint (builds `.venv` on a fresh clone) |
| `scripts/harness-verify.sh` | macOS / Linux | Run every verification gate (registry, types, tests, hooks, runtime drift, secrets) |
| `scripts/outside-agent.sh` | macOS / Linux | Pick a working outside agent for delegation or cross-family review (see [Outside Agents](#outside-agents)) |
| `scripts/session-clean.sh` | macOS / Linux | End-of-session cleanup: purge caches, sync runtime copies, record a telemetry snapshot, verify clean-state invariants |
| `scripts/trace-evaluation.sh` | macOS / Linux | Evaluation trace: `--trend` history, `--check-thresholds` state-layer limits |
| `scripts/weekly-review.sh` | macOS / Linux | Generate the weekly review facts into `docs/weekly/YYYY-Www.md` |
| `scripts/repo_audit.py` | macOS / Linux | Measure a target repo: always-loaded tokens, state files, hook drift vs `templates/hooks`, agents with hooks (`--save` writes `docs/telemetry/repos/`) |
| `scripts/repo_trend.py` | macOS / Linux | One trend over all target repos (audits + verify-gate runs, `--days N`); the weekly review includes it |
| `scripts/harness_weekly.py` | macOS / Linux | Weekly evaluation of every target repo after `update.sh`; exit 1 on regressions (run by hangar's harness-weekly LaunchAgent) |
| `scripts/harness_adapter.py` | macOS / Linux | `check`, `drift`, `sync`, `register`, `sync-all`: a target repo's `agent-harness.json`, hook drift against the templates, and syncing hooks and agent wiring (`sync --dry-run` lists; `update.sh` runs `sync-all`, which only links packs and reports what is behind) |
| `scripts/run-tests.sh` | macOS / Linux | Run all skill + script tests (`--fast` skips integration tests) |
| `scripts/setup-host.sh` | macOS / Linux | Configure host environment (statusline HUD, push notifications, Playwright MCP, tmux) |
| `scripts/setup-credentials.sh` | macOS / Linux | Store service credentials in keychain |
| `scripts/install-agents-md.sh` | macOS / Linux | Inject canonical engineering rules into host agent configurations |
| `scripts/init-repo.sh` | macOS / Linux | Scaffold `.claude/hooks/` in another repo from the hook templates |

**Pruning.** Installing is otherwise purely additive, and both `uninstall.sh` and
`installed.txt` are driven from `registry.txt` — so a skill *dropped* from the
registry was invisible to every code path and its symlink stayed behind forever.
`install.sh` now removes broken links pointing into this repo before installing,
reporting each one. It is deliberately narrow: only broken links whose target is
inside the repo, never a real directory or a link of your own.

**CI:** `.github/workflows/test.yml` runs on every push/PR to `main` — installs
(`scripts/install.sh --agent claude --allow-non-main`, non-interactive) then runs
`scripts/run-tests.sh --fast` on a clean `ubuntu-latest` runner. No Renovate on this
repo (no `renovate.json`); dependency-free bash scripts, nothing to bump.

---

## Credential Setup

`setup-credentials.sh` manages credentials for multiple services. Passwords are stored in the platform keychain only — **never exported to env vars**.

**Required Credentials by Skill:**

| Group / Subcommand | Service | Required Key/Auth |
|---|---|---|
| `utils/polish-input` | **Gemini** / Anthropic | `GEMINI_API_KEY` (or Google ADC) / `ANTHROPIC_API_KEY` |
| `linear` skill | **Linear** | Personal API key (Linear Settings → Security & access) |
| `apidog` group | **Apidog** | `APIDOG_ACCESS_TOKEN` (`adgp_...`, Apidog Settings) + `APIDOG_PROJECT_ID` in `config.sh` |
| `intake/web-page` | **Confluence** | REST API Token + User |
| `intake/jira-story` | **Jira** | REST API Token + User |
| `jira/subtasks` | **Jira** | (Uses same Jira credentials as above) |
| `utils/confluence-tree` | **Confluence** | (Uses same Confluence credentials as above) |

**Actions:** `add` · `update` · `delete` · `list` · `verify`

**Example: Add Gemini key for polish-input:**
```bash
bash scripts/setup-credentials.sh gemini add
```

**Example: Add Anthropic key (alternative):**
```bash
bash scripts/setup-credentials.sh anthropic add
```

**Verify a credential is stored (safe — value never printed):**
```bash
bash scripts/setup-credentials.sh confluence verify
```

**Platform storage:**

| Platform | Storage | Script |
|---|---|---|
| macOS | Keychain (`security`) | `setup-credentials.sh` |
| Linux (GUI) | GNOME Keyring (`secret-tool`) | `setup-credentials.sh` |
| Linux (headless/CI) | Inject via pipeline secret at use-time | — |

All entries are namespaced `agent-skills-setup:<service>` to avoid collisions with system or browser keychain entries.

---

## Spec-Gated Workflow

Every feature follows this gate sequence. No gate can be skipped silently — see the `spec-workflow` skill, which the global rules (Part IV) route production work to. The default flow keeps every artifact under `./docs/stories/<JIRA-ID>-<slug>/` and needs no OpenSpec; the OpenSpec gates (`/opsx:propose`, review guardrails, `/opsx:archive`) are a nested addendum that applies only in repos that have an `openspec/` directory.

```mermaid
flowchart TD
    A([New Jira Story]) --> G1

    subgraph G1["Gate 1 — Intake"]
        B["/intake-jira-story &lt;STORY-ID&gt;"]
        C["/intake-spec-summary &lt;STORY-ID&gt;"]
        B --> C
    end

    G1 --> G2

    subgraph G2["Gate 2 — Audit"]
        D["/audit-spec &lt;STORY-ID&gt;"]
        E["/audit-domain-risk &lt;STORY-ID&gt;"]
        F["/audit-handoff &lt;STORY-ID&gt;"]
        D --> E --> F
    end

    G2 --> G3

    subgraph G3["Gate 3 — Repo Context"]
        H["/repo-context-scan &lt;STORY-ID&gt;"]
    end

    G3 --> G4

    subgraph G4["Gate 4 — OpenSpec Proposal (openspec/ repos only)"]
        I["/opsx:propose"]
    end

    G4 --> API_CHECK{API feature?}
    API_CHECK -- yes --> G5
    API_CHECK -- no --> G6

    subgraph G5["Gate 5 — Apidog Contract (needs an openspec proposal)"]
        J["/apidog-contract &lt;STORY-ID&gt;"]
        K["/apidog-mocks &lt;STORY-ID&gt;"]
        L["/apidog-testcases &lt;STORY-ID&gt;"]
        J --> K --> L
    end

    G5 --> G6

    subgraph G6["Gate 6 — Test Plan"]
        M["/testing-plan &lt;STORY-ID&gt;"]
    end

    G6 --> G65

    subgraph G65["Gate 6.5 — Design + Plan + Jira"]
        N["/brainstorming &lt;topic&gt;"]
        O["/writing-plans &lt;STORY-ID&gt;"]
        P["/jira-subtasks &lt;STORY-ID&gt;"]
        N --> O --> P
    end

    G65 --> G7

    subgraph G7["Gate 7 — Implementation"]
        Q["TDD · /superpowers:test-driven-development"]
        R{Spec change?}
        S["/review-amend (small)<br>/review-change-request (major)"]
        Q --> R
        R -- yes --> S --> Q
        R -- no --> DONE_IMPL([Code complete])
    end

    G7 --> G8

    subgraph G8["Gate 8 — Release"]
        T["/release-readiness &lt;STORY-ID&gt;"]
        U["/review-pr &lt;pr-number&gt;"]
        V["/review-guardrails &lt;STORY-ID&gt; &lt;pr-number&gt;"]
        W["/jira-evidence &lt;STORY-ID&gt;"]
        X["/release-archive-check &lt;STORY-ID&gt;"]
        T --> U --> V --> W --> X
    end

    G8 --> Z([Shipped ✓])
```

---

## Adding a New Skill

The repo follows a **group-skill** layout: each group is one entry in
`registry.txt` and one folder under `skills/`. Subcommands live as peer
folders inside the group, each with its own `IMPL.md` (the long-form recipe)
plus any `lib/` and `tests/`.

```
skills/<group>/
  SKILL.md             # router: subcommand table, slash-command list
  <subcommand-a>/
    IMPL.md            # full bash recipe for /<group>-<subcommand-a>
    lib/...
    tests/...
  <subcommand-b>/
    IMPL.md
    lib/...
    tests/...
```

### Add a subcommand to an existing group

1. Create `skills/<group>/<new-subcommand>/IMPL.md` with the recipe.
2. Add a row to the subcommand table in `skills/<group>/SKILL.md`.
3. Run `bash scripts/install.sh` to redeploy. No registry change needed.

### Add a brand-new group

1. Create `skills/<group>/SKILL.md` (frontmatter `name: <group>` + subcommand
   table) plus at least one `<subcommand>/IMPL.md`.
2. Add `local <group>` to `registry.txt`.
3. Run `bash scripts/install.sh`.

### Add an external skill or Claude Code plugin

External sources go in `registry.txt` too:

```
# every dir under the subpath becomes a skill — pinned to a commit SHA
github        obra/superpowers@8ca22dba9a94f28898bbce59f2537ff4d87c747d  skills

# exactly one skill out of a multi-skill repo — also pinnable
github-skill  anthropics/skills@34040c9c568585f6929bedeaad110ad08f079624  skills/webapp-testing

# repo root IS the skill — optional last field renames it
github-skill  wrsmith108/linear-claude-skill@d61cd9ad05f1863a421d891d9319ec2405904488  .  linear

# Claude Code plugin — installed via the claude CLI, skipped for Kiro/Gemini/Codex
plugin        anthropics/knowledge-work-plugins  productivity

# when the repo's marketplace.json declares a name different from the repo name
plugin        anthropics/skills  webapp-testing  anthropic-agent-skills

# optional plugin — only installed when passed via --with-plugin <name>
plugin-optional  anthropics/knowledge-work-plugins  product-management
```

`github` installs **every** directory under the subpath as a skill;
`github-skill` installs exactly one (use it when the repo bundles skills you
don't want). `plugin` entries run `claude plugin marketplace add` +
`claude plugin install` and require the `claude` CLI — they are skipped with
a notice for other agents or when the CLI is absent.

**Pinning (`@ref`)** — `github` and `github-skill` entries fetch
`archive/HEAD.zip` by default, so a plain `owner/repo` always tracks the
upstream default branch and re-installing (`install.sh`/`update.sh`) silently
picks up whatever landed there since. Append `@<ref>` to the repo
(`owner/repo@<sha-or-tag-or-branch>`) to pin instead — the installer fetches
`archive/<ref>.zip`. A commit SHA is the most reproducible choice. Bumping a
pin is a deliberate `registry.txt` edit (check `git ls-remote <repo> HEAD`,
review what changed, update the SHA) rather than something that happens on
its own. Every external entry here ships pinned; omit `@ref` only if you
want a repo to always track its default branch.

**`plugin-optional`** is the same as `plugin`, but skipped by default —
useful for plugins that add MCP servers with their own OAuth login (Jira,
Slack, Figma, Amplitude, etc.) that not everyone wants enabled. Opt in per
plugin at install time:

```bash
bash scripts/install.sh --with-plugin productivity --with-plugin product-management
```

`uninstall.sh` always attempts to remove `plugin-optional` entries (a no-op
if never installed), so cleanup doesn't need the flag repeated.

The install script only manages skills listed in `registry.txt` — all other
skills in your agent's skills directory are left untouched.

For a full migration map between the previous flat layout and these groups,
see [`docs/migration.md`](docs/migration.md).

---

## Hook Templates

[`templates/hooks/`](templates/hooks/README.md) is a library of Claude Code hook templates — local
quality gates that run on your machine as you work, not in CI. Scaffold them into
any repo:

```bash
bash scripts/init-repo.sh <profile> [/path/to/repo]
```

Profiles are `python-api`, `react`, `go-api`, `k8s`, and `full`. Each copies a
matching set of hooks into the target's `.claude/hooks/`, plus the common ones
(secret scan, SAST, CVE scan, shell check) and a `settings.json` with deny rules for
force-push and secret files. Existing files are preserved unless `FORCE=1` is passed.

Hooks fire at two points: `PostToolUse` after each edit (fast syntax and format
checks) and `Stop` when the agent believes it is done (tests, SAST, dependency
scans). A hook blocks by exiting 2 — the only exit code Claude Code feeds back to the
agent so it can self-correct. Missing tools are skipped rather than fatal, so a host
without `semgrep` or `grype` still works.

This repo runs its own gates from [`.claude/`](.claude/settings.json): shell and
Python syntax on every edit, plus registry validation, the test suite, and a secret
scan on Stop. See [`templates/hooks/README.md`](templates/hooks/README.md) for the full template list and
the tool inventory script.

---

## Always-On Engineering Rules (AGENTS.md style)

For cross-cutting rules that should be loaded **on every session** (not invoked on demand like a skill), use `agents/engineering-rules.md` and the `install-agents-md.sh` deploy script. The script writes the rules into a marked block inside each host file:

| Tool | Host file |
|---|---|
| Claude Code | `~/.claude/CLAUDE.md` |
| Antigravity CLI (`agy`) | `~/.gemini/GEMINI.md` |
| Codex CLI | `~/.codex/AGENTS.md` (or `$CODEX_HOME/AGENTS.md`) |
| Kiro | `~/.kiro/steering/engineering-rules.md` |

Antigravity also gets `agents/antigravity-rules.md` appended to its block. That file holds the prompt polish rule (print a `[polish]` line for broken English). The other agents polish through the `polish-input` hook, so they never get this rule.

```bash
bash scripts/install-agents-md.sh             # Claude + Antigravity + Codex + Kiro
bash scripts/install-agents-md.sh --claude    # Claude only
bash scripts/install-agents-md.sh --antigravity  # Antigravity only (--gemini is an alias)
bash scripts/install-agents-md.sh --kiro      # Kiro only
bash scripts/install-agents-md.sh --codex     # Codex only
bash scripts/install-agents-md.sh --uninstall # strip from all
```

Or chain it onto the main installer with `--with-agents-md`:

```bash
bash scripts/install.sh --with-agents-md
bash scripts/uninstall.sh --with-agents-md
```

The `--with-agents-md` flag deploys to Claude, Antigravity, Codex, and Kiro simultaneously. The script is **idempotent**: re-running replaces the block in place, leaving other content in the host file untouched. Edit `agents/engineering-rules.md` (or `agents/antigravity-rules.md` for Antigravity only), re-run, and every agent picks up the change in its next session. `update.sh` does not redeploy these rules, so re-run this after pulling a rules change.

---

## Outside Agents

`~/.agent-skills-setup/outside-agent.sh` runs a prompt through the first working
outside CLI agent on this machine. Agents use it to delegate work or to get a second
fresh-context review. `install.sh` copies it into the runtime dir and runs
`init`, which probes each known agent and writes `~/.agent-skills-setup/outside-agents.conf`.
Edit that file to reorder or drop agents; install and update never rewrite it, they
only print what changed.

| Agent | Family | Needs |
|---|---|---|
| `claude-kiro` | claude | zsh alias + kiro-gateway on `localhost:7788` |
| `codex-kiro` | openai | zsh alias + kiro-gateway (shares the `kiro` quota) |
| `agy` | gemini | Antigravity CLI login |
| `claude` | claude | Claude Code subscription login |
| `codex` | openai | `~/.codex/auth.json` |

```bash
outside-agent.sh run --purpose review --from claude -- "Review this diff: ..."
outside-agent.sh run --purpose delegate --from claude --allow-edits --cwd ~/repo -- "..."
outside-agent.sh run --purpose review --from gemini --model claude-opus-5-5 --effort high -- "..."
outside-agent.sh status          # conf, penalties, and a models: check of the kiro table entries
outside-agent.sh reset kiro      # clear a penalty early (kind, group, or all)
outside-agent.sh init --force    # re-detect and rewrite the conf
```

Each call walks the conf in order. A failure is classified and handled:

```mermaid
flowchart TD
    A[next agent in conf] --> B{quota group<br/>rate-limited?}
    B -- yes --> A
    B -- no --> C{pre-check<br/>gateway, alias, login}
    C -- fails --> A
    C -- passes --> D[run prompt<br/>read-only unless --allow-edits]
    D --> E{classify}
    E -- ok --> F([print answer, exit 0])
    E -- auth --> G[demote 7 days] --> A
    E -- usage limit --> H[skip quota group<br/>5h, or kiro until the 1st] --> A
    E -- timeout --> A
    E -- unknown error --> X([stop, exit 2])
    A -- none left --> X
```

On exit 0, a successful answer counts only when the output is not itself a short
status message such as `Not logged in` or `Usage limit reached`. An answer that just
mentions "quota" or "401" is still an answer.

### Models per agent

Each agent runs on the model its tier names in
[`scripts/agent-models.json`](scripts/agent-models.json). `investigate` and `review`
use the better model (plan and review), `delegate` uses the normal model (implement).
An agent with no entry in the table is skipped, and the skip reason is printed.

| Agent | Better (plan, review) | Normal (implement) | Cost |
|---|---|---|---|
| `claude-kiro` | `claude-opus-5.5` | `claude-sonnet-5.5` | kiro credits, 2.00x and 1.30x |
| `codex-kiro` | `gpt-5.6-terra` | `gpt-6-luna` | kiro credits, 2.20x and 0.20x |
| `claude` | `opus` | `sonnet` | subscription |
| `codex` | `gpt-5.6-terra` | `gpt-5.6-luna` | subscription |
| `agy` | `gemini-4-neon-medium` | `gemini-4-hydrogen-medium` | subscription |

Credit multipliers come from `kiro-cli chat --list-models`. `outside-agent.sh status`
prints a `models:` line that checks the kiro entries against that list: `models: ok`,
one line per problem, or `models: SKIP (...)` when kiro-cli is missing or fails.

`--model` takes a model name from `agy models`, overrides the table, and tries agy only;
with no agy in the conf it exits 2. `--effort` (low, medium, high) needs `--model` and
must match a level the name already ends in, or agy refuses it. The run log records the
model and the family its name implies (`claude-`, `gpt-`, `gemini-`), not agy's own gemini.

### Review flow

The shipped rule (`agents/engineering-rules.md`, "Outside agents") scales reviewers to
risk, once per branch on the cumulative diff: none for docs and state files, one subagent
for ordinary code, and two subagents in parallel (one on correctness, one on security and
permissions) for hooks, gates, shipped rules, install scripts, and permission, security,
data or contract changes. An outside agent is optional and never holds the commit:

```mermaid
flowchart LR
    W[change ready] --> S1[subagent: correctness<br/>diff + requirements only]
    W --> S2[subagent: security and permissions]
    W -. optional, background .-> O["outside-agent.sh run --purpose review --from &lt;own family&gt;"]
    O --> R{exit}
    R -- 0 --> I[outside review]
    R -- 2 --> E[no outside agent worked:<br/>report stderr, do not work around]
    S1 --> M[merge findings, commit]
    S2 --> M
    I -. if it finishes .-> M
```

A fresh context makes a reviewer independent, whatever its model family (owner decision,
2026-10-20). For an outside review, another family is still tried first.
`--from` is the caller's model family, so a `claude-kiro` session passes `--from claude`
and is reviewed by `codex-kiro`, or by `agy` when kiro is down or out of quota.

Exit codes: `0` answered, `2` nothing worked or an unknown error (stderr says why).
The default `--timeout` is 110s;
give the calling shell a longer timeout so it does not kill the run first.

---

## Custom Skills

The 16 group skills cover intake, spec audit, API contracts, testing, code
review, release, and local infrastructure. Each group's
`skills/<group>/SKILL.md` is the entry point; per-subcommand recipes live in
`skills/<group>/<subcommand>/IMPL.md`. [`skills/README.md`](skills/README.md)
indexes every group and subcommand.

For example:

- `intake/web-page` — fetch any URL (Confluence-aware) as a dated markdown reference
- `intake/jira-story` — fetch a Jira issue + every embedded link into `./docs/stories/<JIRA-ID>-<slug>/`
- `review/pr` — review one PR using a mined `.code-review/playbook.md`
- `utils/polish-input` — install a UserPromptSubmit hook for English prompt polishing

See [`docs/migration.md`](docs/migration.md) for the full mapping from the
previous flat-skill layout.

> **Claude Code users:** Sub-skill invocations use the `Skill` tool (e.g.
> `Skill("superpowers:brainstorming")`). The `html2md.py` converter is
> auto-detected from whichever agent skills directory is present
> (`~/.kiro/skills/intake/web-page/`, `~/.claude/skills/intake/web-page/`,
> etc.), with a fallback to the legacy `fetch-page-to-markdown/` path for
> previously installed agents.
