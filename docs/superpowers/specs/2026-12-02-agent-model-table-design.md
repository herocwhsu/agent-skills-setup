---
title: per-agent model table
date: 2026-12-02
status: approved by owner 2026-12-02
---

# Per-agent model table

## Intent

Stop hardcoding models. Today one pin (`AGY_REVIEW_MODEL`, `scripts/outside_agent.py:296`) and the
alias strings in `skills/infra/kiro-gateway/lib/kiro-gateway.sh` decide which model runs. The owner
wants one table that says, per agent and per purpose, which model runs, with cost in view:

- plan: several subagents on the better model
- implement: one agent on the normal model
- review: several subagents on the better model

In `outside-agent.sh` terms: plan is `--purpose investigate`, implement is `--purpose delegate`,
review is `--purpose review`.

## Scope

In: `claude-kiro`, `claude`, `codex-kiro`, `codex`, `agy`.

Out (owner, 2026-12-02): Grok, in any form (`grok-kiro`, plain `grok`, a `grok` family). Only
`kiro-cli` supports Grok and the owner skipped that item. Facts found while looking, for a later
decision: `grok-4.7` (2.70x) answers through kiro-gateway on all three endpoints, the real `claude`
CLI can call tools with it, and `kiro-cli chat --no-interactive --model grok-4.7
--trust-tools=fs_read` runs it directly. None of that is built.

## Verified facts (2026-12-02)

- `kiro-cli chat --list-models`: auto 1.00x, claude-opus-5.5 2.00x, claude-sonnet-5.5 1.30x,
  claude-haiku-5.5 0.06x, gpt-5.6-sol 4.40x, gpt-5.6-terra 2.20x, gpt-5.6-luna 0.60x,
  grok-4.7 2.70x (experimental), claude-fable-5.2 6.00x, claude-fable-5.1 6.00x.
- kiro-gateway passes unknown model names through (`kiro/model_resolver.py:306`); its `/v1/models`
  is only a fallback list (`kiro/config.py:278`). `gpt-5.6-terra` answered on `/v1/chat/completions`
  and `/v1/responses`. No gateway change.
- `agy models` lists gemini-4-neon, -carbon, -hydrogen (low to xhigh), three gemini-pro-orchestrator
  variants, and claude-opus-5-5 and claude-sonnet-5-5 (low to high). The pinned
  `gemini-3.8-flash-high` is gone: `agy --model gemini-3.8-flash-high --effort high` fails with
  "--effort is not supported". Every `agy` review without `--model` fails today.
- `agy` was rate-limited (429, about 20 minutes) during probing, so no new agy model was run.
- Today: `~/.zshrc` pins `claude-opus-5.5` in `claude-kiro` while `cmd_setup_alias` writes
  `claude-sonnet-5.5` (they disagree). `codex-kiro` pins `gpt-5.6-sol`. `~/.codex/config.toml` sets
  `gpt-5.6-luna` for plain `codex`.

## Goals

- GPT agents (`codex-kiro`, `codex`): better is `gpt-5.6-terra`, normal is `gpt-5.6-luna`
  (owner, 2026-12-02). `gpt-5.6-sol` (4.40x) is not used. `codex-kiro`'s alias moves off Sol.
- One tracked table gives each agent's better and normal model per purpose. `outside_agent.py` reads
  it. It replaces `AGY_REVIEW_MODEL`, which fixes the broken `agy` review default.
- A check flags a kiro table entry that `kiro-cli chat --list-models` does not list.

## Non-goals

- Grok (see Scope).
- Changing kiro-gateway.
- A third (cheap) tier. `claude-haiku-5.5` is left out. `gpt-5.6-sol` is left out.
- `claude-fable-*`: 6.00x and AWS retains inputs. Not in the table.

## Anti-goals

- A review that silently falls back to the caller's own model family.
- Any agent with write access during a review.

## Table (proposed; rows marked ? need the owner)

| Agent | Better (plan, review) | Normal (implement) | Cost note |
|---|---|---|---|
| `claude-kiro` | claude-opus-5.5 | claude-sonnet-5.5 | 2.0x / 1.3x |
| `codex-kiro` | gpt-5.6-terra | gpt-5.6-luna | 2.2x / 0.6x |
| `claude` | opus | sonnet | subscription |
| `codex` | gpt-5.6-terra | gpt-5.6-luna | subscription |
| `agy` | ? guess gemini-pro-orchestrator | ? guess gemini-4-hydrogen-medium | subscription, tiers unknown, untested |

## Decisions

Owner decided: the `agy` row is filled by probing the listed models once the quota resets, not by
the guess below (the guess is only the starting candidate); GPT better is Terra and GPT normal is Luna, for both `codex-kiro` and `codex`; the
table covers the three purposes; Grok is out.

My calls, for the owner to check:

- The table is a tracked data file read by `outside_agent.py`; the README table links to it.
- Orchestrator as `agy` better is a guess: agy marks it current, and Hydrogen Medium is the
  configured default. Neither is evidence of tier.
- **Effort:** the table has no effort field. agy model names already end in a level, and agy rejects
  `--effort` next to them, so `build_argv` passes `--model` alone for agy.
- **Missing or unlisted entry:** the agent is skipped with a stated reason ("no model in table for
  <agent>/<purpose>"), like a failed `precheck`. It never falls back to the caller's family or the
  CLI's own default.
- **Where the listing check runs:** `outside-agent.sh status`, not a `harness-verify.sh` gate. It
  needs `kiro-cli` and a login, so it reports SKIP when `kiro-cli` is missing, never a pass.
- **Aliases:** they keep their own model pins for interactive use. A test compares each alias's
  model with the table's normal model, so the two cannot drift silently.
- **Fan-out:** the table is a lookup only. "Several subagents for plan and review, one for
  implement" stays host guidance in `agents/engineering-rules.md`; `outside_agent.py` does not fan
  out. Purposes stay `investigate`, `delegate`, `review`.

## Left to the builder

- Table file format and name, and how `build_argv` passes the model (`--model` for claude, `-m` for
  codex; test that `-m` overrides the alias's `-c model=`).
- Reconciling the `claude-kiro` disagreement (`~/.zshrc` opus vs `cmd_setup_alias` sonnet) with the
  table.
- Updating `codex-kiro`'s alias in `cmd_setup_codex` from Sol to the table's model, and its tests in
  `skills/infra/kiro-gateway/tests/test_kiro_gateway.sh` (re-running `setup-codex` rewrites
  `~/.zshrc`: ask first).
- README updates (outside-agents table, `--model` paragraph that recommends `gemini-4-argon-high`).

## Review plan

One review on the cumulative branch diff by two fresh-context subagents in parallel: one on
correctness, one on security and permissions (this changes shipped scripts, a model-routing contract,
and review permissions). Each gets the diff, the test and gate output, and the owner's request. No
outside review while `agy` is down.
