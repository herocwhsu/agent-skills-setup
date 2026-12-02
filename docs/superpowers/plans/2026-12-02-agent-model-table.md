# Per-agent model table Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One tracked table decides which model each outside agent runs for plan, implement and review, replacing the hardcoded `AGY_REVIEW_MODEL` and the `gpt-5.6-sol` alias pin.

**Architecture:** `scripts/agent-models.json` maps agent kind to `{better, normal}`. `outside_agent.py` loads it, maps purpose to tier (`investigate` and `review` use better, `delegate` uses normal), and passes the model through each CLI's own flag. An agent with no table entry is skipped with a reason, never run on the CLI's default. `status` checks kiro entries against `kiro-cli chat --list-models`.

**Tech Stack:** Python 3 (macOS 3.9 floor, `from __future__ import annotations`), bash 3.2, pytest, mypy, ruff format.

**Spec:** `docs/superpowers/specs/2026-12-02-agent-model-table-design.md`

## Global Constraints

- Agents in scope: `claude-kiro`, `codex-kiro`, `claude`, `codex`, `agy`. Grok is out of scope in any form.
- GPT agents (`codex-kiro`, `codex`): better `gpt-5.6-terra`, normal `gpt-5.6-luna`. `gpt-5.6-sol` is not used anywhere.
- `claude-kiro`: better `claude-opus-5.5`, normal `claude-sonnet-5.5`. `claude`: better `opus`, normal `sonnet`.
- `agy` starting candidates: better `gemini-pro-orchestrator`, normal `gemini-4-hydrogen-medium`; Task 5 replaces them with what a live probe answers.
- No effort field. `agy` gets `--model` alone (it rejects `--effort` next to a name ending in a level).
- A missing or unlisted entry skips the agent with a stated reason. No fallback to the caller's family or the CLI default.
- The listing check lives in `outside-agent.sh status` and reports SKIP, never a pass, when `kiro-cli` is missing or fails.
- The table does not fan out subagents. Purposes stay `investigate`, `delegate`, `review`.
- Shell edits portable to macOS `/bin/bash` 3.2. Python edits: run `.venv/bin/mypy .` over the whole repo. No comments unless the why is non-obvious. Never `git push`.
- Re-running `setup-codex` or `setup-alias` rewrites `~/.zshrc`: ask the owner first.

## Review Focus

- `agent-models.json` missing, unreadable or invalid JSON: `run` exits 2 with one stderr line, no traceback. (Task 1, 2)
- A table value that is empty, not a string, or fails `MODEL_RE`: rejected at load, so it never reaches a shell string. (Task 1)
- An agent in the conf with no entry, or an entry lacking the tier its purpose needs: skipped with "no model in table", the next agent still runs. (Task 2)
- Explicit `--model` still overrides the table and still runs agy only. (Task 2)
- `init` probes (`_probe`, `scripts/outside_agent.py:887`) still work with the table in place. (Task 2)
- `kiro-cli` absent, failing, or printing a different layout: `status` says SKIP, never "ok". (Task 3)

---

### Task 1: Table file and loader

**Files:**
- Create: `scripts/agent-models.json`
- Modify: `scripts/outside_agent.py` (new code after `model_family`, near line 404)
- Modify: `scripts/_lib.sh` (`runtime_files`, add one line)
- Test: `tests/test_outside_agent.py`

**Interfaces:**
- Produces: `class ModelsError(Exception)`; `models_path() -> Path` (env `OUTSIDE_AGENT_MODELS`, else `scripts/agent-models.json` beside the file); `load_models() -> dict[str, dict[str, str]]`; `model_for(name: str, purpose: str) -> str | None`; `TIER_BY_PURPOSE: dict[str, str]`.

- [ ] **Step 1: Write failing tests** in `tests/test_outside_agent.py`:
  - `test_model_for_follows_the_table`: `model_for("codex-kiro","review") == "gpt-5.6-terra"`, `("codex-kiro","investigate") == "gpt-5.6-terra"`, `("codex-kiro","delegate") == "gpt-5.6-luna"`, `("claude-kiro","delegate") == "claude-sonnet-5.5"`, `("claude-kiro","review") == "claude-opus-5.5"`.
  - `test_table_covers_every_kind_with_both_tiers`: every name in `oa.KINDS` has non-empty `better` and `normal`, and no value contains `sol` or `grok`.
  - `test_load_models_rejects_bad_files` (parametrized, `OUTSIDE_AGENT_MODELS` pointed at a tmp file): missing file, `{not json`, `[]`, `{"agy": {"better": "x y", "normal": "a"}}`, `{"agy": {"better": "", "normal": "a"}}`, `{"agy": {"better": 3, "normal": "a"}}`. Each raises `oa.ModelsError`.
  - `test_model_for_returns_none_for_unknown_agent_or_missing_tier` using a tmp table with `{"agy": {"better": "m1"}}`: `("agy","review") == "m1"`, `("agy","delegate") is None`, `("claude","review") is None`.
- [ ] **Step 2: Run** `.venv/bin/python -m pytest tests/test_outside_agent.py -k "model_for or table_covers or load_models" -q`. Expected: FAIL (names undefined).
- [ ] **Step 3: Create `scripts/agent-models.json`** with the five agents and the values in Global Constraints (two-space indent, one key per agent). Implement the Interfaces above in `outside_agent.py`; `load_models` validates every value with the existing `MODEL_RE` and raises `ModelsError` naming the file and the offending agent. Add `scripts/agent-models.json agent-models.json` to `runtime_files` in `scripts/_lib.sh`.
- [ ] **Step 4: Run** the same pytest command. Expected: PASS.
- [ ] **Step 5: Commit** `feat(outside-agent): add per-agent model table and loader`.

### Task 2: Use the table in `build_argv` and `cmd_run`

**Files:**
- Modify: `scripts/outside_agent.py` (`build_argv` near 407, delete `AGY_REVIEW_MODEL` near 296, `cmd_run` near 743)
- Test: `tests/test_outside_agent.py` (update `test_build_argv_agy_review_is_held_by_its_allowlist_not_skipped` and the tests around lines 175-225 that pin `gemini-3.8-flash-high` and `--effort high`)

**Interfaces:**
- Consumes: `model_for`, `load_models`, `ModelsError` (Task 1).
- Produces: `build_argv(name, prompt, purpose, allow_edits, model=None, effort=None)` keeps its signature. The effective model is `model or model_for(name, purpose)`. It raises `ValueError` if that is `None`.

- [ ] **Step 1: Write failing tests.**
  - `test_build_argv_passes_the_table_model`: `claude-kiro` review argv string contains `--model claude-opus-5.5` and the `--model` index is before `--allowedTools`; `claude-kiro` delegate contains `--model claude-sonnet-5.5`; `claude` review has `--model opus` before the prompt, `delegate` has `sonnet`; `codex-kiro` and `codex` review contain `-m gpt-5.6-terra` and delegate `-m gpt-5.6-luna`, in each case after `--skip-git-repo-check` and before `-s`.
  - `test_build_argv_agy_uses_the_table_without_effort`: agy review, investigate and delegate each carry `--model <table value>` and none carries `--effort`; review still has no `--dangerously-skip-permissions`.
  - `test_explicit_model_beats_the_table`: `build_argv("agy","p","review",False,model="claude-opus-5-5")` carries that model, not the table's.
  - `test_run_skips_an_agent_missing_from_the_table`: tmp table lacking `claude-kiro`, conf `claude-kiro` then `agy` with a stub that answers; stderr names `claude-kiro(no model in table for review)`, `agy` answers, exit 0.
  - `test_run_exits_2_on_a_broken_table`: `OUTSIDE_AGENT_MODELS` at invalid JSON; exit 2, stderr names the file, no `Traceback`.
  - `test_init_probe_still_works_with_the_table`: the existing init tests stay green unchanged.
  - Update the old agy tests to assert the table's agy value and no `--effort`.
- [ ] **Step 2: Run** `.venv/bin/python -m pytest tests/test_outside_agent.py -q`. Expected: the new tests FAIL, the updated old ones FAIL.
- [ ] **Step 3: Implement.** In `build_argv`, add the model flag per kind: immediately after the name for `claude-kiro` and `claude` (`--model m`); after `--skip-git-repo-check` for `codex-kiro` and `codex` (`-m m`); agy keeps `--model` and now drops the hardcoded review pin and the `--effort high`. In `cmd_run`, call `load_models()` once after `read_conf()` (on `ModelsError`: `_say` and return 2), and before `precheck` skip an agent whose `model_for` is `None` when no explicit `--model` was given: add `name(no model in table for <purpose>)` to the notes and `_log_attempt(..., "skipped", 0, reason, ...)`. The logged `family` stays `KINDS[name].family` unless `--model` was explicit.
- [ ] **Step 4: Verify the flags live** (stubs cannot prove the CLIs honor them):
  - `zsh -i -c "codex-kiro exec --skip-git-repo-check -m gpt-5.6-luna -s read-only 'Reply with exactly: OK'"`. Expected: output header shows `model: gpt-5.6-luna`, not `gpt-5.6-sol`.
  - `zsh -i -c "claude-kiro --model claude-haiku-5.5 -p 'Reply with exactly: OK' --output-format json"`. Expected: `modelUsage` keys name `claude-haiku-5.5`, not the alias's `ANTHROPIC_MODEL`.
  If either flag does not override the alias, stop and report; do not work around it.
- [ ] **Step 5: Run** `.venv/bin/python -m pytest tests/test_outside_agent.py -q`. Expected: PASS.
- [ ] **Step 6: Commit** `feat(outside-agent): run each agent on its table model, skip agents with none`.

### Task 3: `status` checks kiro entries against `kiro-cli`

**Files:**
- Modify: `scripts/outside_agent.py` (`cmd_status` near 934)
- Test: `tests/test_outside_agent.py`

**Interfaces:**
- Produces: `parse_kiro_models(text: str) -> set[str]` (a line is `optional "* "`, a model id, then `<n>x credits`); `kiro_table_problems(table: dict[str, dict[str, str]], listed: set[str]) -> list[str]` (one message per `claude-kiro` or `codex-kiro` value not in `listed`).

- [ ] **Step 1: Write failing tests.**
  - `test_parse_kiro_models` on the real layout (copy these lines from `kiro-cli chat --list-models`: the `Available models` header, `  auto  1.00x credits ...`, `* claude-sonnet-5.5    1.30x credits ...`, `  gpt-5.6-terra   2.20x credits ...`): returns exactly those ids and ignores the header.
  - `test_kiro_table_problems_flags_an_unlisted_model`: table with `codex-kiro.better = "gpt-9"` and listed lacking it returns one message naming `codex-kiro` and `gpt-9`; non-kiro agents are never reported.
  - `test_status_reports_ok`, `test_status_flags_unlisted_model`, `test_status_skips_without_kiro_cli`, `test_status_skips_when_kiro_cli_fails` using the `stubenv` fixture and `cli("status")`: stub `kiro-cli` prints the listing, prints a wrong layout (expects SKIP, not ok), or exits 1. The missing case expects the line `models: SKIP (kiro-cli not on PATH)`.
- [ ] **Step 2: Run** `.venv/bin/python -m pytest tests/test_outside_agent.py -k "kiro_models or table_problems or status" -q`. Expected: FAIL.
- [ ] **Step 3: Implement** the two functions and extend `cmd_status`: when `shutil.which("kiro-cli")` is missing print `models: SKIP (kiro-cli not on PATH)`; otherwise run `kiro-cli chat --list-models` (timeout 20 s, stdin closed); a nonzero exit or an empty parse prints `models: SKIP (kiro-cli list failed)`; otherwise print `models: ok` or one `models: <problem>` line each.
- [ ] **Step 4: Run** the same command. Expected: PASS. Then run `bash scripts/outside-agent.sh status` once and expect `models: ok` on this machine.
- [ ] **Step 5: Commit** `feat(outside-agent): status checks kiro table models against kiro-cli`.

### Task 4: Aliases agree with the table

**Files:**
- Modify: `skills/infra/kiro-gateway/lib/kiro-gateway.sh` (`cmd_setup_codex`, line ~561)
- Modify: `skills/infra/kiro-gateway/tests/test_kiro_gateway.sh` (line ~140)
- Test: `tests/test_outside_agent.py`

- [ ] **Step 1: Write the failing test** `test_kiro_aliases_use_the_table_normal_model`: read `skills/infra/kiro-gateway/lib/kiro-gateway.sh`; the first `ANTHROPIC_MODEL=([A-Za-z0-9.-]+)` equals `model_for("claude-kiro","delegate")`, and the first `-c model=([A-Za-z0-9.-]+)` equals `model_for("codex-kiro","delegate")`.
- [ ] **Step 2: Run** it. Expected: FAIL for codex (`gpt-5.6-sol`); the claude-kiro half already passes.
- [ ] **Step 3: Change** `-c model=gpt-5.6-sol` to `-c model=gpt-5.6-luna` in `cmd_setup_codex` and update the matching expectation in `test_kiro_gateway.sh`.
- [ ] **Step 4: Run** the new pytest and `bash skills/infra/kiro-gateway/tests/test_kiro_gateway.sh`. Expected: PASS, no failures.
- [ ] **Step 5: Commit** `fix(kiro-gateway): codex-kiro alias uses the table normal model`.
- [ ] **Step 6: Ask the owner** before running `setup-codex` and `setup-alias`. Tell them `~/.zshrc` currently pins `claude-opus-5.5` for `claude-kiro` and `gpt-5.6-sol` for `codex-kiro`, and that the repo now writes `claude-sonnet-5.5` and `gpt-5.6-luna`. Run them only on a yes, then `source ~/.zshrc` per pane.

### Task 5: Fill the agy row from a live probe

**Files:**
- Modify: `scripts/agent-models.json` (the `agy` entry only)

- [ ] **Step 1: Probe.** For each candidate run `agy --model <m> -p "Reply with exactly: OK"` and note the answer. Candidates in order: better `gemini-pro-orchestrator`, `gemini-4-carbon-high`, `gemini-4-neon-high`; normal `gemini-4-hydrogen-medium`, `gemini-4-carbon-medium`. A `429` prints `Resets in <time>`: wait that long and retry, and report it if still limited.
- [ ] **Step 2: Set** `agy.better` to the first better candidate that answers `OK` and `agy.normal` to the first normal candidate that answers. If none answers in a tier, leave the tier out of the table so agy is skipped for it, and report that.
- [ ] **Step 3: Verify a real review.** With `OUTSIDE_AGENT_DIR` pointing at a tmp dir whose conf lists only `agy`, run `bash scripts/outside-agent.sh run --purpose review --from claude -- "Reply with exactly: OK"`. Expected: exit 0, stdout `OK`, stderr `used=agy`. If the allowlist refuses a tool, report the stderr; do not widen the allowlist.
- [ ] **Step 4: Run** `.venv/bin/python -m pytest tests/test_outside_agent.py -q`. Expected: PASS.
- [ ] **Step 5: Commit** `fix(outside-agent): agy table models from a live probe`.

### Task 6: Docs, state and verification

**Files:**
- Modify: `README.md` (outside-agents table near line 534, the `--model` paragraph near 568-577, review flow text near 600)
- Modify: `feature_list.json`, `PROGRESS.md`

- [ ] **Step 1: README.** Add a "Models per agent" table copied from `scripts/agent-models.json` with the credit multipliers, link to the file, and remove the `gemini-3.8-flash-high` and `gemini-4-argon-high` sentences. Say that `--model` still runs agy only and overrides the table.
- [ ] **Step 2: Layer 1 and 2.** Run `.venv/bin/mypy .`, `.venv/bin/ruff format --check .`, `bash scripts/run-tests.sh --fast`. Expected: all clean and passing.
- [ ] **Step 3: Review once on the branch diff** (hooks, install-adjacent scripts and review permissions are touched): two fresh-context subagents in parallel, one on correctness, one on security and permissions. Give each `git diff e822c2f..HEAD`, the Layer 1 and 2 output, and the owner's request and spec. Fix confirmed defects with a failing test first.
- [ ] **Step 4: Layer 3.** Run `bash scripts/install.sh` (routine, no `--agent`), then `bash scripts/harness-verify.sh`. Expected: all 11 gates pass; a SKIP is reported as skipped.
- [ ] **Step 5: State.** Add `feat-121` to `feature_list.json` with acceptance criteria, `verification: bash scripts/harness-verify.sh` and evidence; update `PROGRESS.md` (Current state, Done). Commit with the feature in one commit, run `bash scripts/session-clean.sh`, then commit the telemetry files it writes.
