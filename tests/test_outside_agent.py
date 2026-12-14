"""Tests for scripts/outside_agent.py."""

import argparse
import json
import os
import pty
import re
import shlex
import signal
import stat
import subprocess
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import outside_agent as oa  # noqa: E402

TZ = datetime.now().astimezone().tzinfo
NOW = datetime(2026, 10, 5, 12, 0, tzinfo=TZ)


@pytest.mark.parametrize(
    "rc,out,expected",
    [
        (0, "OK", "ok"),
        (0, "Not logged in · Please run /login", "auth"),
        (1, "ERROR: unexpected status 401 Unauthorized", "auth"),
        (1, "You've hit your usage limit", "rate_limit"),
        (1, "Monthly QUOTA exceeded", "rate_limit"),
        (1, "limit reached, try later", "rate_limit"),
        (1, "HTTP 429 Too Many Requests", "error"),
        (1, "rate limit exceeded", "error"),
        (1, "segfault", "error"),
        (0, "LGTM. The quota check in billing.py looks right.", "ok"),
        (0, "No issues. /login redirect is correct.", "ok"),
        (0, "Fine; returns 401 when token missing.", "ok"),
        (1, "401 Unauthorized: usage limit hit", "rate_limit"),
        (0, "usage limit reached", "rate_limit"),
        (0, "Error path checks quota correctly.", "ok"),
        (0, "Usage limit check is fine.", "ok"),
        (0, "Quota exceeded path is handled.", "ok"),
        (0, "Error handling covers the /login redirect.", "ok"),
        (0, "401 is returned correctly.", "ok"),
        (0, "Unauthorized requests get 401.", "ok"),
        (0, "Error handling looks fine.", "ok"),
        (0, "You've hit your usage limit · resets 3pm", "rate_limit"),
        (0, "Monthly quota exceeded.", "rate_limit"),
        (0, "Please run /login", "auth"),
        (0, "Not logged in", "auth"),
        (0, "Not logged in is the status returned by that API.", "ok"),
        (0, "Usage limit reached is logged before the retry.", "ok"),
        (0, "Quota exceeded errors are mapped to 429.", "ok"),
    ],
)
def test_classify(rc, out, expected):
    assert oa.classify(rc, out) == expected


def test_long_successful_answer_quoting_401_is_ok():
    answer = "Review: the handler returns 401 Unauthorized when the token is absent. " * 5
    assert oa.classify(0, answer) == "ok"


def test_empty_success_is_error():
    assert oa.classify(0, "   ") == "error"


def test_reset_five_hours_for_subscription_groups():
    for g in ("agy", "claude", "codex"):
        assert oa.rate_limit_reset(g, NOW, "usage limit") == NOW + timedelta(hours=5)


def test_reset_kiro_first_of_next_month():
    assert oa.rate_limit_reset("kiro", NOW, "quota") == datetime(2026, 11, 1, tzinfo=TZ)


def test_reset_kiro_december_rolls_year():
    dec = datetime(2026, 12, 15, 9, 0, tzinfo=TZ)
    assert oa.rate_limit_reset("kiro", dec, "quota") == datetime(2027, 1, 1, tzinfo=TZ)


def test_reset_parses_explicit_time():
    out = "usage limit reached, resets at 2026-10-05T15:30:00"
    assert oa.rate_limit_reset("claude", NOW, out) == datetime(2026, 10, 5, 15, 30, tzinfo=TZ)


def test_reset_ignores_explicit_time_in_past():
    out = "usage limit, resets at 2026-10-01T00:00:00"
    assert oa.rate_limit_reset("claude", NOW, out) == NOW + timedelta(hours=5)


def _until(dt):
    return {"until": dt.isoformat()}


CONF = ["claude-kiro", "codex-kiro", "agy", "claude", "codex"]


def test_active_naive_timestamp_does_not_raise():
    naive = (NOW + timedelta(hours=1)).replace(tzinfo=None).isoformat()
    assert oa._active({"until": naive}, NOW) == NOW + timedelta(hours=1)
    past = (NOW - timedelta(hours=1)).replace(tzinfo=None).isoformat()
    assert oa._active({"until": past}, NOW) is None


def test_order_delegate_keeps_conf_order():
    to_try, skipped = oa.order_candidates(CONF, {}, NOW, "delegate", "claude")
    assert to_try == CONF and skipped == []


def test_kiro_group_skips_both_kinds():
    rec = {"groups": {"kiro": _until(NOW + timedelta(days=3))}}
    to_try, skipped = oa.order_candidates(CONF, rec, NOW, "delegate", "claude")
    assert to_try == ["agy", "claude", "codex"]
    assert [n for n, _ in skipped] == ["claude-kiro", "codex-kiro"]


def test_expired_rate_limit_not_skipped():
    rec = {"groups": {"kiro": _until(NOW - timedelta(seconds=1))}}
    to_try, _ = oa.order_candidates(CONF, rec, NOW, "delegate", "claude")
    assert to_try == CONF


def test_auth_demotes_to_end_not_skipped():
    rec = {"auth": {"claude-kiro": _until(NOW + timedelta(days=2))}}
    to_try, skipped = oa.order_candidates(CONF, rec, NOW, "delegate", "claude")
    assert to_try[-1] == "claude-kiro" and len(to_try) == 5 and skipped == []


def test_review_puts_own_family_last():
    to_try, _ = oa.order_candidates(CONF, {}, NOW, "review", "claude")
    assert to_try == ["codex-kiro", "agy", "codex", "claude-kiro", "claude"]


def test_review_from_gemini():
    to_try, _ = oa.order_candidates(CONF, {}, NOW, "review", "gemini")
    assert to_try[-1] == "agy"


def _stub(dir_: Path, name: str, body: str) -> None:
    p = dir_ / name
    p.write_text("#!/bin/sh\n" + body + "\n")
    p.chmod(p.stat().st_mode | stat.S_IEXEC)


@pytest.fixture
def stubenv(tmp_path, monkeypatch):
    bin_ = tmp_path / "bin"
    bin_.mkdir()
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.chdir(home)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("PATH", f"{bin_}:/usr/bin:/bin")
    monkeypatch.setenv("OUTSIDE_AGENT_GATEWAY", "http://127.0.0.1:9")
    monkeypatch.delenv("ZDOTDIR", raising=False)
    return bin_, home


def test_build_argv_review_is_read_only():
    argv = oa.build_argv("claude", "p", "review", True)
    assert argv[argv.index("--permission-mode") + 1] == "plan"
    assert argv[-1] == "p"
    codex = oa.build_argv("codex", "p", "review", True)
    assert "read-only" in codex and codex[-1] == "p"


def test_build_argv_agy_uses_the_table_without_effort(monkeypatch):
    monkeypatch.delenv("OUTSIDE_AGENT_MODELS", raising=False)
    table = oa.load_models()["agy"]
    for purpose, tier in (("review", "better"), ("investigate", "better"), ("delegate", "normal")):
        argv = oa.build_argv("agy", "p", purpose, False)
        assert argv[argv.index("--model") + 1] == table[tier]
        assert argv.index("--model") < argv.index("-p")
        assert "--effort" not in argv


def test_build_argv_agy_review_is_held_by_its_allowlist_not_skipped(monkeypatch):
    monkeypatch.delenv("OUTSIDE_AGENT_MODELS", raising=False)
    # --mode plan only asks agy to plan and --dangerously-skip-permissions approved every
    # tool, so a "read-only" review ran install.sh; headless agy denies what is not allowed.
    review = oa.build_argv("agy", "p", "review", False)
    assert "--dangerously-skip-permissions" not in review
    assert "--mode" not in review
    assert review[-2] == "-p" and review[-1].endswith("\n\np")
    assert "do not run tests" in review[-1]
    assert "inside this repository" in review[-1]
    assert "file viewing and search tools" in review[-1]
    delegate = oa.build_argv("agy", "p", "delegate", True)
    assert "--dangerously-skip-permissions" in delegate and delegate[-1] == "p"


def test_build_argv_passes_the_table_model(monkeypatch):
    monkeypatch.delenv("OUTSIDE_AGENT_MODELS", raising=False)

    def kiro(argv):
        assert argv[:3] == [oa._shell(), "-i", "-c"]
        return shlex.split(argv[3])

    review = kiro(oa.build_argv("claude-kiro", "p", "review", False))
    assert review[review.index("--model") + 1] == "claude-opus-5.5"
    assert review.index("--model") < review.index("--allowedTools")
    delegate = kiro(oa.build_argv("claude-kiro", "p", "delegate", False))
    assert delegate[delegate.index("--model") + 1] == "claude-sonnet-5.5"
    for purpose, model in (("review", "opus"), ("delegate", "sonnet")):
        argv = oa.build_argv("claude", "p", purpose, False)
        assert argv[argv.index("--model") + 1] == model
        assert argv.index("--model") < len(argv) - 1
        assert argv[-1] == "p"
    for name, delegate_model in (("codex-kiro", "gpt-6-luna"), ("codex", "gpt-5.6-luna")):
        for purpose, model in (("review", "gpt-5.6-terra"), ("delegate", delegate_model)):
            built = oa.build_argv(name, "p", purpose, False)
            argv = kiro(built) if name == "codex-kiro" else built
            assert argv[argv.index("-m") + 1] == model
            assert argv.index("--skip-git-repo-check") < argv.index("-m") < argv.index("-s")


def test_explicit_model_beats_the_table(monkeypatch):
    monkeypatch.delenv("OUTSIDE_AGENT_MODELS", raising=False)
    argv = oa.build_argv("agy", "p", "review", False, model="claude-opus-5-5")
    assert argv[argv.index("--model") + 1] == "claude-opus-5-5"
    assert argv.count("--model") == 1


def test_build_argv_raises_when_the_table_has_no_model(tmp_path, monkeypatch):
    path = tmp_path / "models.json"
    path.write_text('{"agy": {"better": "m1"}}')
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(path))
    with pytest.raises(ValueError):
        oa.build_argv("claude-kiro", "p", "review", False)


def test_build_argv_agy_review_takes_a_chosen_model_and_effort():
    review = oa.build_argv("agy", "p", "review", False, model="claude-opus-5-5", effort="high")
    assert review[review.index("--model") + 1] == "claude-opus-5-5"
    assert review[review.index("--effort") + 1] == "high"
    assert "--dangerously-skip-permissions" not in review
    assert review[-2] == "-p" and "do not run tests" in review[-1]


def test_build_argv_agy_model_without_effort_passes_no_effort():
    # agy rejects --effort high next to a name ending in another level (gemini-4-argon-low).
    review = oa.build_argv("agy", "p", "review", False, model="gemini-4-argon-low")
    assert "--effort" not in review
    assert review[review.index("--model") + 1] == "gemini-4-argon-low"


def test_build_argv_agy_delegate_takes_a_chosen_model():
    d = oa.build_argv("agy", "p", "delegate", True, model="gpt-oss-120b", effort="medium")
    assert "--dangerously-skip-permissions" in d and d[-2:] == ["-p", "p"]
    assert d[d.index("--model") + 1] == "gpt-oss-120b"
    assert d[d.index("--effort") + 1] == "medium"


def test_build_argv_agy_investigate_takes_a_chosen_model():
    i = oa.build_argv("agy", "p", "investigate", False, model="gemini-4-argon-high")
    assert i[i.index("--model") + 1] == "gemini-4-argon-high"
    assert "--effort" not in i and i[-2:] == ["-p", "p"]


@pytest.mark.parametrize(
    "model,family",
    [
        ("claude-opus-5-5-high", "claude"),
        ("claude-sonnet-5-5", "claude"),
        ("gpt-oss-120b-medium", "openai"),
        ("gemini-3.8-flash-low", "gemini"),
        ("gemini-4-argon", "gemini"),
        ("my-custom-model", "unknown"),
    ],
)
def test_model_family_follows_the_name(model, family):
    assert oa.model_family(model) == family


def test_run_one_agy_denial_reports_its_stderr(stubenv):
    bin_, _ = stubenv
    _stub(
        bin_,
        "agy",
        "echo 'jetski: no output produced, a tool required the \"command\" permission' >&2",
    )
    cls, out = oa.run_one("agy", "p", "review", False, 10, None)
    assert cls == "error" and '"command" permission' in out


def test_build_argv_delegate_allow_edits():
    argv = oa.build_argv("claude", "p", "delegate", True)
    assert argv[argv.index("--permission-mode") + 1] == "acceptEdits"
    assert "workspace-write" in oa.build_argv("codex", "p", "delegate", True)


def test_build_argv_kiro_uses_interactive_shell(monkeypatch):
    monkeypatch.setenv("OUTSIDE_AGENT_SHELL", "zsh")
    argv = oa.build_argv("codex-kiro", "say 'hi'", "review", False)
    assert argv[:3] == ["zsh", "-i", "-c"]
    assert argv[3].startswith("codex-kiro exec --skip-git-repo-check")
    assert "'\"'\"'" in argv[3] or "\\'" in argv[3]


def test_build_argv_kiro_permission_flags():
    ck_rev = oa.build_argv("claude-kiro", "p", "review", False)
    assert "--allowedTools" in ck_rev[3]
    # Bash(git *) passed git apply, git commit and git diff --output=f (2026-11-05).
    assert "Bash(git *)" not in ck_rev[3]
    for sub in ("status", "log", "diff", "show", "ls-files", "blame", "rev-parse", "merge-base"):
        assert f"Bash(git {sub} *)" in ck_rev[3], sub
    # Claude Code 2.1.322 ran `git diff --output=q1` under Bash(git diff *) and refused it
    # with this deny rule (live, 2026-11-12); git also takes --output on log, show, blame.
    assert "--disallowedTools 'Bash(git *--out*)'" in ck_rev[3]
    assert ck_rev[3].index("--disallowedTools") < ck_rev[3].index(" -p ")
    ck_inv = oa.build_argv("claude-kiro", "p", "investigate", False)
    assert "--allowedTools" in ck_inv[3] and "Bash,Read,Glob,Grep" in ck_inv[3]
    ck_del = oa.build_argv("claude-kiro", "p", "delegate", True)
    assert "--dangerously-skip-permissions" in ck_del[3]

    cxk_rev = oa.build_argv("codex-kiro", "p", "review", False)
    assert "-s read-only" in cxk_rev[3]
    cxk_inv = oa.build_argv("codex-kiro", "p", "investigate", False)
    assert "-s danger-full-access" in cxk_inv[3]
    cxk_del = oa.build_argv("codex-kiro", "p", "delegate", True)
    assert "-s workspace-write" in cxk_del[3]


def test_build_argv_investigate_profile():
    ck = oa.build_argv("claude-kiro", "p", "investigate", False)
    assert "Bash,Read,Glob,Grep" in ck[3]

    cxk = oa.build_argv("codex-kiro", "p", "investigate", False)
    assert "-s danger-full-access" in cxk[3]

    cl = oa.build_argv("claude", "p", "investigate", False)
    assert "--permission-mode" in cl and "plan" in cl

    cx = oa.build_argv("codex", "p", "investigate", False)
    assert "-s" in cx and "danger-full-access" in cx

    agy = oa.build_argv("agy", "p", "investigate", False)
    assert "--dangerously-skip-permissions" in agy and agy[-1] == "p"


def test_precheck_kiro_fails_when_gateway_down(stubenv):
    assert oa.precheck("claude-kiro", dict(os.environ)) == "kiro-gateway not answering"


def test_precheck_codex_needs_auth_json(stubenv):
    bin_, home = stubenv
    _stub(bin_, "codex", "echo OK")
    assert oa.precheck("codex", dict(os.environ)) == "no ~/.codex/auth.json"
    (home / ".codex").mkdir()
    (home / ".codex" / "auth.json").write_text("{}")
    assert oa.precheck("codex", dict(os.environ)) is None


def test_precheck_missing_command(stubenv):
    assert oa.precheck("agy", dict(os.environ)) == "agy not on PATH"


def test_run_one_strips_inherited_anthropic_env(stubenv, monkeypatch):
    bin_, _ = stubenv
    _stub(
        bin_,
        "claude",
        'if [ -n "$ANTHROPIC_API_KEY" ]; then echo LEAKED; else echo "Not logged in"; fi',
    )
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-inherited")
    assert oa.run_one("claude", "p", "review", False, 10, None) == ("auth", "Not logged in")


def test_run_one_strips_escape_sequences(stubenv):
    bin_, _ = stubenv
    _stub(bin_, "agy", r"printf '\033]1337;CurrentDir=/tmp\007OK\n'")
    assert oa.run_one("agy", "p", "review", False, 10, None) == ("ok", "OK")


def test_precheck_kiro_missing_shell_returns_reason(stubenv, monkeypatch):
    monkeypatch.setattr(oa, "_gateway_up", lambda: True)
    monkeypatch.setenv("OUTSIDE_AGENT_SHELL", "/nonexistent/zsh")
    assert oa.precheck("claude-kiro", dict(os.environ)) == "/nonexistent/zsh not available"


def test_precheck_kiro_alias_missing(stubenv, monkeypatch):
    monkeypatch.setattr(oa, "_gateway_up", lambda: True)
    assert oa.precheck("claude-kiro", dict(os.environ)) == "alias claude-kiro not defined"


def test_precheck_kiro_does_not_steal_controlling_tty(tmp_path):
    master, slave = pty.openpty()
    script = """
import fcntl, os, sys, termios

sys.path.insert(0, sys.argv[1])
import outside_agent as oa

fcntl.ioctl(0, termios.TIOCSCTTY, 0)
fg_pgrp = os.getpgrp()
assert os.tcgetpgrp(0) == fg_pgrp

p = os.fork()
if p == 0:
    os.setpgid(0, 0)
    oa._gateway_up = lambda: True
    env = dict(os.environ)
    env["HOME"] = sys.argv[2]
    env.pop("ZDOTDIR", None)
    res = oa.precheck("claude-kiro", env)
    os._exit(0 if res == "alias claude-kiro not defined" else 2)

_, st = os.waitpid(p, 0)
assert os.waitstatus_to_exitcode(st) == 0, st
after = os.tcgetpgrp(0)
print(f"fg={fg_pgrp} after={after}", flush=True)
sys.exit(0 if after == fg_pgrp else 1)
"""
    proc = subprocess.Popen(
        [sys.executable, "-c", script, str(REPO_ROOT / "scripts"), str(tmp_path)],
        stdin=slave,
        stdout=slave,
        stderr=slave,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave)
    out = b""
    try:
        while True:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
    finally:
        os.close(master)
    try:
        rc = proc.wait(timeout=15)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        raise
    assert rc == 0, out.decode(errors="replace")


def test_run_one_timeout_kills_grandchildren(stubenv, tmp_path):
    bin_, _ = stubenv
    pidfile = tmp_path / "grandchild.pid"
    _stub(bin_, "agy", f"sleep 30 &\necho $! > {pidfile}\nwait")
    start = time.monotonic()
    assert oa.run_one("agy", "p", "review", False, 2, None) == ("transient", "timed out after 2s")
    assert time.monotonic() - start < 7
    pid = int(pidfile.read_text())
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            break
        time.sleep(0.01)
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)


def test_read_conf_tolerates_comments_blank_crlf(stubenv):
    _, home = stubenv
    d = home / ".agent-skills-setup"
    d.mkdir()
    (d / "outside-agents.conf").write_bytes(
        b"# head\r\n\r\nagy  \r\n# claude  not logged in\r\ncodex-kiro\r\n"
    )
    assert oa.read_conf() == ["agy", "codex-kiro"]


def test_read_conf_unknown_name_fails(stubenv):
    _, home = stubenv
    d = home / ".agent-skills-setup"
    d.mkdir()
    (d / "outside-agents.conf").write_text("gpt-cli\n")
    with pytest.raises(oa.ConfError, match="unknown outside agent 'gpt-cli'"):
        oa.read_conf()


def test_read_conf_missing_fails(stubenv):
    with pytest.raises(oa.ConfError, match="outside-agent.sh init"):
        oa.read_conf()


def test_write_conf_lists_failed_as_comments(stubenv):
    oa.write_conf(["agy"], [("claude", "not logged in")], "2026-10-05")
    text = oa.conf_path().read_text()
    assert "\nagy\n" in "\n" + text
    assert "# claude    not logged in (2026-10-05)" in text
    assert oa.read_conf() == ["agy"]


def test_write_conf_no_live_agents(stubenv):
    oa.write_conf([], [("agy", "401")], "2026-10-05")
    assert oa.read_conf() == []
    assert "`outside-agent.sh run` will exit 2" in oa.conf_path().read_text()


@pytest.mark.parametrize(
    "content", [None, "", "{not json", "[]", '{"groups": null}', '{"groups": [], "auth": "x"}']
)
def test_load_state_bad_or_missing_is_empty(stubenv, content):
    if content is not None:
        oa.state_path().parent.mkdir(parents=True)
        oa.state_path().write_text(content)
    assert oa.load_state() == {"groups": {}, "auth": {}}


def test_record_rate_limit_group_shared_later_name_wins(stubenv):
    st = oa.load_state()
    oa.record(st, "claude-kiro", "rate_limit", NOW + timedelta(days=1))
    oa.record(st, "codex-kiro", "rate_limit", NOW + timedelta(days=2))
    oa.save_state(st)
    groups = oa.load_state()["groups"]
    assert list(groups) == ["kiro"]
    assert groups["kiro"]["by"] == "codex-kiro"


def test_record_auth_keyed_by_name(stubenv):
    st = oa.load_state()
    oa.record(st, "claude", "auth", NOW + oa.AUTH_DEMOTE)
    assert "claude" in st["auth"]


SCRIPT = REPO_ROOT / "scripts" / "outside-agent.sh"


def cli(*args, env=None):
    # sys.executable, not the wrapper: /usr/bin/python3 on stubenv's PATH is a slow xcrun shim.
    return subprocess.run(
        [sys.executable, str(REPO_ROOT / "scripts" / "outside_agent.py"), *args],
        capture_output=True,
        text=True,
        env=env or dict(os.environ),
    )


def test_wrapper_execs_the_python_cli(stubenv):
    r = subprocess.run(["bash", str(SCRIPT), "status"], capture_output=True, text=True)
    assert r.returncode == 0 and r.stdout.startswith("conf: ")


def _conf(home: Path, *names: str) -> None:
    oa.runtime_dir().mkdir(exist_ok=True)
    oa.conf_path().write_text("\n".join(names) + "\n")


def test_cli_requires_from(stubenv):
    r = cli("run", "--purpose", "review", "--", "p")
    assert r.returncode == 2 and "--from" in r.stderr


def test_cli_falls_through_auth_to_next(stubenv):
    bin_, home = stubenv
    (home / ".codex").mkdir()
    (home / ".codex" / "auth.json").write_text("{}")
    _stub(bin_, "codex", 'echo "401 Unauthorized" >&2; exit 1')
    _stub(bin_, "agy", "echo REVIEWED")
    _conf(home, "codex", "agy")
    r = cli("run", "--purpose", "delegate", "--from", "claude", "--", "p")
    assert r.returncode == 0 and r.stdout.strip() == "REVIEWED"
    assert "used=agy" in r.stderr and "codex(auth)" in r.stderr
    assert "codex" in oa.load_state()["auth"]


def test_cli_rate_limit_skips_next_call(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", 'echo "usage limit reached" >&2; exit 1')
    _conf(home, "agy")
    assert cli("run", "--purpose", "delegate", "--from", "claude", "--", "p").returncode == 2
    _stub(bin_, "agy", "touch " + str(home / "called") + "; echo OK")
    r = cli("run", "--purpose", "delegate", "--from", "claude", "--", "p")
    assert r.returncode == 2 and not (home / "called").exists()
    assert "earliest reset" in r.stderr


def test_cli_unknown_error_stops(stubenv):
    bin_, home = stubenv
    (home / ".codex").mkdir()
    (home / ".codex" / "auth.json").write_text("{}")
    _stub(bin_, "codex", 'echo "HTTP 429 Too Many Requests" >&2; exit 1')
    _stub(bin_, "agy", "touch " + str(home / "called") + "; echo OK")
    _conf(home, "codex", "agy")
    r = cli("run", "--purpose", "delegate", "--from", "claude", "--", "p")
    assert r.returncode == 2 and "429" in r.stderr and not (home / "called").exists()


def test_cli_review_by_the_callers_own_family_counts_as_independent(stubenv, monkeypatch):
    # Owner decision 2026-10-20: a fresh context makes a reviewer independent, whatever its model.
    bin_, home = stubenv
    monkeypatch.setenv("OUTSIDE_AGENT_SKIP_KEYCHAIN", "1")
    _stub(bin_, "claude", "echo LOOKS-FINE")
    _stub(bin_, "agy", 'echo "Not logged in"')
    _conf(home, "agy", "claude")
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "p")
    assert r.returncode == 0 and r.stdout.strip() == "LOOKS-FINE"
    lines = r.stderr.strip().splitlines()
    assert len(lines) == 1 and "used=claude" in lines[0] and "not independent" not in lines[0]
    rows = [
        json.loads(x)
        for x in (home / ".agent-skills-setup/state/outside-agent-runs.jsonl")
        .read_text()
        .splitlines()
    ]
    run = [x for x in rows if not x.get("attempt")][-1]
    assert run["independent"] is True and run["exit_code"] == 0


def test_cli_ok_clears_auth_demotion(stubenv):
    bin_, home = stubenv
    st = oa.load_state()
    oa.record(st, "agy", "auth", datetime(2099, 1, 1, tzinfo=TZ))
    oa.save_state(st)
    _stub(bin_, "agy", "echo ANSWER")
    _conf(home, "agy")
    r = cli("run", "--purpose", "delegate", "--from", "claude", "--", "p")
    assert r.returncode == 0 and r.stdout.strip() == "ANSWER"
    assert "agy" not in oa.load_state()["auth"]


def test_cli_sigterm_kills_agent_process_group(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", 'sleep 30 & echo $! > "$HOME/agent.pid"; wait')
    _conf(home, "agy")
    proc = subprocess.Popen(
        ["bash", str(SCRIPT), "run", "--purpose", "delegate", "--from", "claude", "--", "p"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=dict(os.environ),
    )
    pidfile = home / "agent.pid"
    deadline = time.monotonic() + 10
    while not (pidfile.exists() and pidfile.read_text().strip()):
        assert time.monotonic() < deadline, "agent never started"
        time.sleep(0.05)
    pid = int(pidfile.read_text())
    try:
        proc.send_signal(signal.SIGTERM)
        deadline = time.monotonic() + 5
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            assert time.monotonic() < deadline, f"agent grandchild {pid} still alive"
            time.sleep(0.05)
        assert proc.wait(timeout=5) == 128 + signal.SIGTERM
    finally:
        proc.kill()
        proc.communicate()
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def test_cli_bad_conf_exits_2(stubenv):
    _, home = stubenv
    _conf(home, "nope")
    assert cli("run", "--purpose", "delegate", "--from", "claude", "--", "p").returncode == 2


def test_init_generates_when_missing(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "echo OK")
    r = cli("init")
    assert r.returncode == 0
    text = oa.conf_path().read_text()
    assert oa.read_conf() == ["agy"]
    assert "# claude-kiro" in text and "# codex" in text


def test_init_keeps_existing_and_prints_diff(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "echo OK")
    _conf(home, "codex")
    before = oa.conf_path().read_text()
    r = cli("init")
    assert r.returncode == 0 and oa.conf_path().read_text() == before
    assert "detected but not listed: agy" in r.stdout
    assert "listed but not found: codex" in r.stdout


def test_status_and_reset(stubenv):
    _, home = stubenv
    _conf(home, "agy")
    st = oa.load_state()
    oa.record(st, "codex-kiro", "rate_limit", datetime(2099, 1, 1, tzinfo=TZ))
    oa.save_state(st)
    assert "kiro: rate_limit until 2099-01-01 00:00" in cli("status").stdout
    cli("reset", "kiro")
    assert oa.load_state()["groups"] == {}


def test_cli_missing_cwd_exits_2_without_traceback(stubenv, tmp_path):
    bin_, home = stubenv
    _stub(bin_, "agy", "echo OK")
    _conf(home, "agy")
    r = cli(
        "run",
        "--purpose",
        "delegate",
        "--from",
        "claude",
        "--cwd",
        str(tmp_path / "nope"),
        "--",
        "p",
    )
    assert r.returncode == 2 and "Traceback" not in r.stderr
    assert "is not a directory" in r.stderr


def test_run_one_start_failure_is_error(stubenv):
    cls, out = oa.run_one("agy", "p", "review", False, 5, None)
    assert cls == "error" and "failed to start agy" in out


def test_cli_timeout_zero_exits_2(stubenv):
    _, home = stubenv
    _conf(home, "agy")
    r = cli("run", "--purpose", "delegate", "--from", "claude", "--timeout", "0", "--", "p")
    assert r.returncode == 2 and "Traceback" not in r.stderr and "--timeout" in r.stderr


def test_reset_unknown_target_exits_2_and_keeps_state(stubenv):
    st = oa.load_state()
    oa.record(st, "codex-kiro", "rate_limit", datetime(2099, 1, 1, tzinfo=TZ))
    oa.save_state(st)
    r = cli("reset", "kirro")
    assert r.returncode == 2 and "unknown target" in r.stderr
    assert "kiro" in oa.load_state()["groups"]


def test_reset_kind_clears_its_group(stubenv):
    st = oa.load_state()
    oa.record(st, "codex-kiro", "rate_limit", datetime(2099, 1, 1, tzinfo=TZ))
    oa.record(st, "agy", "rate_limit", datetime(2099, 1, 1, tzinfo=TZ))
    oa.save_state(st)
    assert cli("reset", "codex-kiro").returncode == 0
    assert list(oa.load_state()["groups"]) == ["agy"]


def test_reset_all_clears_everything(stubenv):
    st = oa.load_state()
    oa.record(st, "agy", "rate_limit", datetime(2099, 1, 1, tzinfo=TZ))
    oa.record(st, "codex", "auth", datetime(2099, 1, 1, tzinfo=TZ))
    oa.save_state(st)
    assert cli("reset").returncode == 0
    assert oa.load_state() == {"groups": {}, "auth": {}}


def test_init_force_writes_failed_as_comments(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "echo OK")
    _conf(home, "codex")
    r = cli("init", "--force")
    assert r.returncode == 0
    text = oa.conf_path().read_text()
    assert oa.read_conf() == ["agy"]
    assert "# codex" in text and "not on PATH" in text and "# claude-kiro" in text


def test_init_probes_from_runtime_dir_not_caller_cwd(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", 'pwd > "$HOME/probe-cwd"; echo OK')
    assert cli("init").returncode == 0
    recorded = Path((home / "probe-cwd").read_text().strip()).resolve()
    assert recorded == oa.runtime_dir().resolve()
    assert recorded != Path.cwd().resolve()


def test_init_unwritable_dir_still_exits_0(stubenv, tmp_path, monkeypatch):
    blocker = tmp_path / "blocker"
    blocker.write_text("")
    monkeypatch.setenv("OUTSIDE_AGENT_DIR", str(blocker))
    r = cli("init")
    assert r.returncode == 0 and "Traceback" not in r.stderr
    assert "WARNING: could not write" in r.stdout


def test_apply_rubric_structure():
    base = "Review this pull request."
    formatted = oa.apply_rubric(base)
    assert formatted.startswith(base)
    assert "## Evaluator Rubric (Score each dimension 1-5):" in formatted
    assert "1. Rule Conformance (1-5)" in formatted
    assert "subagent concurrency caps (<= 3)" in formatted
    assert "2. Surgical Precision (1-5)" in formatted
    assert "3. Test Verifiability (1-5)" in formatted
    assert "4. Evidence Grounding (1-5)" in formatted
    assert "state layer (feature_list.json, PROGRESS.md)" in formatted
    assert "exact file:line anchors and command outputs" in formatted
    assert "Required Evaluation Output:" in formatted
    assert "Concrete Failure Scenarios" in formatted
    assert "required for REJECT or CONDITIONAL" in formatted
    assert "Final Verdict: PASS, CONDITIONAL, or REJECT" in formatted


def test_cli_rubric_rejected_for_non_review_purpose(stubenv):
    r = cli("run", "--purpose", "delegate", "--from", "claude", "--rubric", "--", "p")
    assert r.returncode == 2
    assert "--rubric is only supported when --purpose is review" in r.stderr


def test_cli_rubric_augments_prompt_to_agent(stubenv):
    bin_, home = stubenv
    argsfile = home / "args.txt"
    _stub(bin_, "agy", f'printf "%s\\n" "$@" > "{argsfile}"\necho OK')
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--rubric", "--", "Review feature X")
    assert r.returncode == 0
    passed_args = argsfile.read_text()
    assert "Review feature X" in passed_args
    assert "## Evaluator Rubric (Score each dimension 1-5):" in passed_args
    assert "Rule Conformance (1-5)" in passed_args
    assert "Surgical Precision (1-5)" in passed_args
    assert "Test Verifiability (1-5)" in passed_args
    assert "Evidence Grounding (1-5)" in passed_args
    assert "Concrete Failure Scenarios" in passed_args


def test_cli_review_without_rubric_leaves_prompt_unmodified(stubenv):
    bin_, home = stubenv
    argsfile = home / "args.txt"
    _stub(bin_, "agy", f'printf "%s\\n" "$@" > "{argsfile}"\necho OK')
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "Review feature X")
    assert r.returncode == 0
    passed_args = argsfile.read_text()
    assert "Review feature X" in passed_args
    assert "## Evaluator Rubric" not in passed_args


def test_outside_agent_logs_run_to_jsonl(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "echo OK")
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "p")
    assert r.returncode == 0
    rt_log = oa.runtime_dir() / "state" / "outside-agent-runs.jsonl"
    assert rt_log.is_file()
    lines = [json.loads(line) for line in rt_log.read_text().splitlines() if line]
    lines = [r for r in lines if r.get("attempt") is not True]
    assert len(lines) == 1
    rec = lines[0]
    assert rec["agent"] == "agy"
    assert rec["purpose"] == "review"
    assert rec["caller_family"] == "claude"
    assert rec["exit_code"] == 0
    assert rec["independent"] is True
    assert "repo" in rec


def test_timeout_is_named_in_the_final_message(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "sleep 30")
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--timeout", "1", "--", "p")
    assert r.returncode == 2
    assert "agy(timeout after 1s)" in r.stderr


def test_empty_reply_is_named_not_unclassified(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "exit 0")
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "p")
    assert r.returncode == 2
    assert "agy returned no output" in r.stderr
    assert "unclassified" not in r.stderr


@pytest.mark.skipif(
    os.environ.get("RUN_INTEGRATION") != "1", reason="live agents; RUN_INTEGRATION=1"
)
def test_outside_agent_live_review():
    r = subprocess.run(
        [
            "bash",
            str(SCRIPT),
            "run",
            "--purpose",
            "review",
            "--from",
            "claude",
            "--timeout",
            "120",
            "--",
            "Reply with exactly: OK",
        ],
        capture_output=True,
        text=True,
        timeout=600,
    )
    assert r.returncode == 0, r.stderr
    assert "used=" in r.stderr


def _attempts(home: Path) -> list[dict]:
    log = oa.runtime_dir() / "state" / "outside-agent-runs.jsonl"
    if not log.is_file():
        return []
    rows = [json.loads(line) for line in log.read_text().splitlines() if line]
    return [r for r in rows if r.get("attempt") is True]


def _run_agy(stubenv, body: str, *extra: str):
    bin_, home = stubenv
    _stub(bin_, "agy", body)
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", *extra, "--", "p")
    return r, _attempts(home)


def test_cli_model_runs_agy_only_with_that_model(stubenv, monkeypatch):
    bin_, home = stubenv
    monkeypatch.setenv("OUTSIDE_AGENT_SKIP_KEYCHAIN", "1")
    _stub(bin_, "claude", "touch " + str(home / "claude-called") + "; echo FROM-CLAUDE")
    _stub(bin_, "agy", 'printf "%s\\n" "$@" > ' + str(home / "agy-argv") + "; echo FROM-AGY")
    _conf(home, "claude", "agy")
    r = cli(
        "run", "--purpose", "delegate", "--from", "gemini",
        "--model", "claude-opus-5-5", "--effort", "high", "--", "p",
    )  # fmt: skip
    assert r.returncode == 0 and r.stdout.strip() == "FROM-AGY", r.stderr
    assert not (home / "claude-called").exists()
    argv = (home / "agy-argv").read_text().splitlines()
    assert argv[argv.index("--model") + 1] == "claude-opus-5-5"
    assert argv[argv.index("--effort") + 1] == "high"
    assert "used=agy" in r.stderr and "model=claude-opus-5-5" in r.stderr
    rows = [
        json.loads(x)
        for x in (oa.runtime_dir() / "state" / "outside-agent-runs.jsonl").read_text().splitlines()
    ]
    assert {(x["agent"], x["family"], x["model"]) for x in rows} == {
        ("agy", "claude", "claude-opus-5-5")
    }


def test_cli_model_without_agy_in_conf_exits_2(stubenv, monkeypatch):
    bin_, home = stubenv
    monkeypatch.setenv("OUTSIDE_AGENT_SKIP_KEYCHAIN", "1")
    _stub(bin_, "claude", "touch " + str(home / "called") + "; echo OK")
    _conf(home, "claude")
    r = cli(
        "run", "--purpose", "review", "--from", "gemini", "--model", "gemini-4-argon", "--", "p"
    )
    assert r.returncode == 2 and "--model needs agy" in r.stderr
    assert not (home / "called").exists()


@pytest.mark.parametrize(
    "extra,msg",
    [
        (["--effort", "high"], "--effort needs --model"),
        (["--model", "-x"], "--model"),
        (["--model", "a b"], "--model"),
        (["--model", "../x"], "--model"),
        (["--model", "Gemini"], "--model"),
        (["--model", "gemini-4-argon", "--effort", "huge"], "--effort"),
    ],
)
def test_cli_bad_model_or_effort_exits_2_without_running(stubenv, extra, msg):
    _, home = stubenv
    r, att = _run_agy(stubenv, "touch " + str(home / "called") + "; echo OK", *extra)
    assert r.returncode == 2 and msg in r.stderr
    assert not (home / "called").exists() and att == []


def test_run_skips_an_agent_missing_from_the_table(stubenv, tmp_path, monkeypatch):
    bin_, home = stubenv
    table = tmp_path / "models.json"
    table.write_text('{"agy": {"better": "m1", "normal": "m2"}}')
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(table))
    monkeypatch.setenv("OUTSIDE_AGENT_SKIP_KEYCHAIN", "1")
    _stub(bin_, "claude-kiro", "touch " + str(home / "kiro-called") + "; echo FROM-KIRO")
    _stub(bin_, "agy", "echo FROM-AGY")
    _conf(home, "claude-kiro", "agy")
    r = cli("run", "--purpose", "review", "--from", "openai", "--", "p")
    assert r.returncode == 0 and r.stdout.strip() == "FROM-AGY", r.stderr
    assert "claude-kiro(no model in table for review)" in r.stderr
    assert not (home / "kiro-called").exists()
    rows = [a for a in _attempts(home) if a["agent"] == "claude-kiro"]
    assert [(a["result"], a["reason"]) for a in rows] == [
        ("skipped", "no model in table for review")
    ]


def test_run_exits_2_on_a_broken_table(stubenv, tmp_path, monkeypatch):
    bin_, home = stubenv
    table = tmp_path / "models.json"
    table.write_text("{not json")
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(table))
    _stub(bin_, "agy", "touch " + str(home / "called") + "; echo OK")
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "p")
    assert r.returncode == 2 and str(table) in r.stderr and "Traceback" not in r.stderr
    assert not (home / "called").exists()


def test_run_with_explicit_model_ignores_the_table(stubenv, tmp_path, monkeypatch):
    bin_, home = stubenv
    table = tmp_path / "models.json"
    table.write_text("{}")
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(table))
    _stub(bin_, "agy", 'printf "%s\\n" "$@" > ' + str(home / "agy-argv") + "; echo FROM-AGY")
    _conf(home, "agy")
    r = cli(
        "run", "--purpose", "review", "--from", "claude", "--model", "gemini-4-argon", "--", "p"
    )
    assert r.returncode == 0 and r.stdout.strip() == "FROM-AGY", r.stderr
    argv = (home / "agy-argv").read_text().splitlines()
    assert argv[argv.index("--model") + 1] == "gemini-4-argon"


def test_probe_reports_a_missing_table_entry_instead_of_raising(stubenv, tmp_path, monkeypatch):
    bin_, home = stubenv
    table = tmp_path / "models.json"
    table.write_text('{"claude": {"better": "opus", "normal": "sonnet"}}')
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(table))
    _stub(bin_, "agy", "echo OK")
    assert oa._probe("agy", str(home)) == ("agy", "no model in table")
    table.write_text('{"agy": {"better": "m1", "normal": "m2"}}')
    assert oa._probe("agy", str(home)) == ("agy", "ok")
    table.write_text("{not json")
    name, why = oa._probe("agy", str(home))
    assert name == "agy" and str(table) in why and "\n" not in why


def test_cli_without_model_logs_no_model(stubenv):
    r, att = _run_agy(stubenv, "echo OK")
    assert r.returncode == 0 and "model" not in att[0] and att[0]["family"] == "gemini"
    assert "model=" not in r.stderr


def test_attempt_logged_for_success_with_duration(stubenv):
    r, att = _run_agy(stubenv, "echo OK")
    assert r.returncode == 0
    assert [(a["agent"], a["result"]) for a in att] == [("agy", "ok")]
    assert isinstance(att[0]["duration_ms"], int) and att[0]["duration_ms"] >= 0


def test_rows_name_the_session_and_attempts_name_the_repo(stubenv, monkeypatch):
    monkeypatch.setenv("CLAUDE_CODE_SESSION_ID", "5a0ad1e4-6613-4db6-a27f-8e54a547759f")
    r, att = _run_agy(stubenv, "echo OK", "--cwd", str(REPO_ROOT))
    assert r.returncode == 0
    rows = [
        json.loads(x)
        for x in (oa.runtime_dir() / "state" / "outside-agent-runs.jsonl").read_text().splitlines()
    ]
    assert {x["session_id"] for x in rows} == {"5a0ad1e4-6613-4db6-a27f-8e54a547759f"}
    assert att[0]["repo"] == str(REPO_ROOT.resolve())


def test_rows_without_a_session_say_null(stubenv, monkeypatch):
    monkeypatch.delenv("CLAUDE_CODE_SESSION_ID", raising=False)
    r, att = _run_agy(stubenv, "echo OK")
    assert r.returncode == 0
    assert att[0]["session_id"] is None


def test_attempt_logged_for_timeout(stubenv):
    r, att = _run_agy(stubenv, "sleep 30", "--timeout", "1")
    assert r.returncode == 2
    assert [(a["agent"], a["result"]) for a in att] == [("agy", "timeout")]
    assert att[0]["duration_ms"] >= 900


def test_attempt_logged_for_rate_limit_and_auth_and_empty_and_error(stubenv):
    cases = {
        'echo "usage limit reached" >&2; exit 1': "rate_limit",
        'echo "not logged in" >&2; exit 1': "auth",
        "exit 0": "empty",
        'echo "segfault" >&2; exit 1': "error",
    }
    for body, expected in cases.items():
        oa.state_path().unlink(missing_ok=True)
        (oa.runtime_dir() / "state" / "outside-agent-runs.jsonl").unlink(missing_ok=True)
        r, att = _run_agy(stubenv, body)
        assert r.returncode == 2, body
        assert [a["result"] for a in att] == [expected], body


def test_attempt_logged_for_precheck_skip_without_running_the_agent(stubenv):
    bin_, home = stubenv
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "p")
    assert r.returncode == 2
    att = _attempts(home)
    assert [(a["agent"], a["result"]) for a in att] == [("agy", "skipped")]
    assert att[0]["duration_ms"] == 0 and "agy not on PATH" in att[0]["reason"]


def test_attempt_logging_leaves_exit_codes_and_order_unchanged(stubenv):
    bin_, home = stubenv
    (home / ".codex").mkdir()
    (home / ".codex" / "auth.json").write_text("{}")
    _stub(bin_, "codex", 'echo "usage limit reached" >&2; exit 1')
    _stub(bin_, "agy", "echo second-ok")
    _conf(home, "codex", "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "p")
    assert r.returncode == 0 and "second-ok" in r.stdout
    assert [(a["agent"], a["result"]) for a in _attempts(home)] == [
        ("codex", "rate_limit"),
        ("agy", "ok"),
    ]


def test_attempt_logged_when_interrupted_by_sigterm(stubenv):
    import signal
    import time as _time

    bin_, home = stubenv
    _stub(bin_, "agy", "sleep 30")
    _conf(home, "agy")
    proc = subprocess.Popen(
        [
            sys.executable,
            str(REPO_ROOT / "scripts" / "outside_agent.py"),
            "run",
            "--purpose",
            "review",
            "--from",
            "claude",
            "--timeout",
            "60",
            "--",
            "p",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    _time.sleep(1.5)
    proc.send_signal(signal.SIGTERM)
    proc.communicate(timeout=15)
    assert proc.returncode == 128 + signal.SIGTERM
    att = _attempts(home)
    assert [(a["agent"], a["result"]) for a in att] == [("agy", "interrupted")]


def test_attempt_logging_failure_never_changes_the_result(stubenv, monkeypatch):
    bin_, home = stubenv
    _stub(bin_, "agy", "echo OK")
    _conf(home, "agy")
    (oa.runtime_dir() / "state").mkdir(parents=True, exist_ok=True)
    (oa.runtime_dir() / "state" / "outside-agent-runs.jsonl").mkdir()
    r = cli("run", "--purpose", "review", "--from", "claude", "--", "p")
    assert r.returncode == 0 and "OK" in r.stdout


def test_attempt_logged_for_shared_quota_skip(stubenv, monkeypatch):
    bin_, home = stubenv
    _conf(home, "claude-kiro", "codex-kiro")
    monkeypatch.setattr(oa, "precheck", lambda name, env: None)
    calls: list[str] = []

    def fake_run_one(name, prompt, purpose, allow_edits, timeout, cwd, model=None, effort=None):
        calls.append(name)
        return "rate_limit", "usage limit reached"

    monkeypatch.setattr(oa, "run_one", fake_run_one)
    args = argparse.Namespace(
        purpose="delegate",
        from_="gemini",
        prompt="p",
        timeout=5,
        cwd=None,
        allow_edits=False,
        rubric=False,
        model=None,
        effort=None,
    )
    assert oa.cmd_run(args) == 2
    assert calls == ["claude-kiro"]
    assert [(a["agent"], a["result"]) for a in _attempts(home)] == [
        ("claude-kiro", "rate_limit"),
        ("codex-kiro", "skipped"),
    ]


def test_candidate_error_cascades_to_next_candidate(stubenv, monkeypatch, capsys):
    bin_, home = stubenv
    _conf(home, "claude-kiro", "codex-kiro")
    monkeypatch.setattr(oa, "precheck", lambda name, env: None)
    calls: list[str] = []

    def fake_run_one(name, prompt, purpose, allow_edits, timeout, cwd, model=None, effort=None):
        calls.append(name)
        if name == "claude-kiro":
            return "error", "tool refused: permission auto-denied"
        return "ok", "success from codex-kiro"

    monkeypatch.setattr(oa, "run_one", fake_run_one)
    args = argparse.Namespace(
        purpose="investigate",
        from_="gemini",
        prompt="diagnose issue",
        timeout=5,
        cwd=None,
        allow_edits=False,
        rubric=False,
        model=None,
        effort=None,
    )
    rc = oa.cmd_run(args)
    assert rc == 0
    assert calls == ["claude-kiro", "codex-kiro"]
    captured = capsys.readouterr()
    assert "success from codex-kiro" in captured.out
    assert "used=codex-kiro skipped=claude-kiro(error)" in captured.err
    assert [(a["agent"], a["result"]) for a in _attempts(home)] == [
        ("claude-kiro", "error"),
        ("codex-kiro", "ok"),
    ]


def test_error_attempt_records_a_bounded_scrubbed_reason(stubenv):
    r, att = _run_agy(
        stubenv,
        "echo 'HTTP 429 Too Many Requests at /Users/bob/secret/x using sk-abcdefghijkl123' >&2; exit 1",
    )
    assert r.returncode == 2
    assert [a["result"] for a in att] == ["error"]
    reason = att[0]["reason"]
    assert "429" in reason
    assert "/Users/bob" not in reason and "sk-abcdefghijkl123" not in reason
    assert len(reason) <= 200


def test_empty_output_error_has_no_reason_but_keeps_its_result(stubenv):
    r, att = _run_agy(stubenv, "exit 1")
    assert [a["result"] for a in att] == ["empty"] and "reason" not in att[0]


def test_reason_does_not_change_return_code_or_stderr_message(stubenv):
    r, att = _run_agy(stubenv, "echo 'boom 429' >&2; exit 1")
    assert r.returncode == 2 and "unclassified error" in r.stderr and "boom 429" in r.stderr


@pytest.mark.parametrize(
    "junk", ["\x1b[31mred\x1b[0m 429", "a" * 5000, "line1\nline2\n429", "tab\t429"]
)
def test_reason_is_single_line_and_bounded(stubenv, junk):
    body = "printf '%s' " + json.dumps(junk) + " >&2; exit 1"
    r, att = _run_agy(stubenv, body)
    reason = att[0].get("reason", "")
    assert "\n" not in reason and "\x1b" not in reason and len(reason) <= 200


def test_review_default_timeout_is_longer_than_delegate(stubenv):
    assert oa.default_timeout("review") > oa.default_timeout("delegate") == 110
    assert oa.default_timeout("review") == 1200
    assert oa.default_timeout("investigate") == 1200


def test_explicit_timeout_wins_over_the_purpose_default(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "sleep 30")
    _conf(home, "agy")
    r = cli("run", "--purpose", "review", "--from", "claude", "--timeout", "1", "--", "p")
    assert "agy(timeout after 1s)" in r.stderr


def test_cli_accepts_investigate_purpose(stubenv):
    bin_, home = stubenv
    _stub(bin_, "agy", "echo OK")
    _conf(home, "agy")
    r = cli("run", "--purpose", "investigate", "--from", "claude", "--", "check status")
    assert r.returncode == 0
    assert "OK" in r.stdout


_REASON_SHAPE = re.compile(
    r"(?:http [45][0-9]{2}|[a-z][a-z ]*[a-z]|unrecognized, [0-9]+ chars)(?:; (?:http [45][0-9]{2}|[a-z][a-z ]*[a-z]))*"
)
_HOSTILE = [
    'password="hunter 2 xyz"',
    '{"password":"x y"}',
    "DB_PASS=hunter2",
    "api key: hunter2value",
    "Cookie: theme=dark; session=abc123; csrf=xyz789; id=44",
    "to" + "ken%3D" + "".join(["ab", "cd", "ef", "12", "34", "56"]),
    "/Users/bob/My Documents/secret project/x",
    "C:\\Users\\bob\\secret.txt",
    "user:pass@host",
    "-----begin private key----- QUJDREVGR0hJ",
    "failed at /home/bob/.ssh/id_rsa with sk-abcdefghijkl123456",
    "api_key-429-secret",
    "/build/503/output",
    "request-id=402-test",
    "connect localhost:500",
    "10.0.0.1:443 refused",
    "SyntaxError at line 404",
    "tokens used 450 of 500",
    "sk-ant-api03-AAAA_429_BBBB",
    "id=503",
    "Enjoy some time outdoors",
    "Filename too long",
    "request took too long",
    "line too long (E501)",
    "uptime out of range",
    "cannot find module 'timeout'",
    "method unavailable in this build",
]


@pytest.mark.parametrize("text", _HOSTILE, ids=lambda v: "case")
def test_error_reason_output_has_only_the_allowed_shape(text):
    out = oa.error_reason(text)
    assert _REASON_SHAPE.fullmatch(out), out
    assert len(out) <= oa.REASON_MAX and "\n" not in out


@pytest.mark.parametrize("text", _HOSTILE, ids=lambda v: "case")
def test_error_reason_never_reports_a_status_for_digits_that_are_not_a_status(text):
    if text in ("SyntaxError at line 404",):
        assert "http" not in oa.error_reason(text)
    for fragment in ("429", "503", "402", "500", "443", "404", "450"):
        if fragment in text and not re.search(
            r"(?i)\b(http|status|error|code|returned)\b[^0-9]{0,12}" + fragment, text
        ):
            assert "http " + fragment not in oa.error_reason(text), (text, oa.error_reason(text))


@pytest.mark.parametrize(
    "text,expected",
    [
        ("HTTP 429 Too Many Requests: slow down", ["http 429", "too many requests"]),
        ("Error: 429.", ["http 429"]),
        ("status code 503.\n", ["http 503"]),
        ("request failed with status 502", ["http 502"]),
        ("rate_limit_error: overloaded", ["rate limit"]),
        ("ratelimit hit", ["rate limit"]),
        ("TooManyRequestsException", ["too many requests"]),
        ("context_length_exceeded", ["context too long"]),
        ("Request too large for model", ["request too large"]),
        ("402 payment required", ["payment required"]),
        ("insufficient credits", ["insufficient credits"]),
        ("getaddrinfo ENOTFOUND api.example.com", ["host not found"]),
        ("socket hang up", ["connection reset"]),
        ("connection reset by peer", ["connection reset"]),
        ("Error: ECONNREFUSED 127.0.0.1:443", ["connection refused"]),
        ("certificate verify failed", ["certificate"]),
        ("Invalid API key", ["invalid api key"]),
        ("Internal Server Error", ["server error"]),
        ("the command timed out after 110s", ["timed out"]),
    ],
)
def test_error_reason_names_the_kinds_that_reach_it(text, expected):
    got = oa.error_reason(text)
    for part in expected:
        assert part in got, (text, got)


def test_a_status_at_the_end_of_a_very_long_output_is_still_found():
    out = oa.error_reason(("x" * 200_000) + "\nHTTP 429 Too Many Requests")
    assert "http 429" in out and "too many requests" in out


def test_unrecognized_output_is_logged_by_size_only():
    out = oa.error_reason("some completely unexpected failure text " * 10)
    assert out.startswith("unrecognized") and "chars" in out
    assert "unexpected" not in out


def test_error_reason_is_linear_on_huge_single_line_output():
    start = time.perf_counter()
    for text in (
        "a" * 10_000_000,
        "/" * 10_000_000,
        "token=" * 2_000_000,
        "429 " * 2_000_000,
        "HTTP 4" * 1_000_000,
    ):
        oa.error_reason(text)
    assert time.perf_counter() - start < 3.0


def test_error_reason_handles_empty_and_odd_input():
    assert oa.error_reason("") == ""
    assert oa.error_reason("   \n\t ") == ""
    assert oa.error_reason("\x00\x1b[0m") is not None
    assert oa.error_reason("\ud800" * 1000) is not None


@pytest.mark.parametrize(
    "result_body",
    [
        "echo 'HTTP 429 Too Many Requests' >&2; exit 1",
        "echo 'You have hit your usage limit' >&2; exit 1",
        "echo '401 Unauthorized' >&2; exit 1",
        "exit 1",
    ],
)
def test_reason_is_set_only_when_the_result_is_a_plain_error(stubenv, result_body):
    r, att = _run_agy(stubenv, result_body)
    has_reason = "reason" in att[0]
    assert has_reason == (att[0]["result"] == "error")


def test_error_attempt_records_a_kind_not_the_text(stubenv):
    r, att = _run_agy(
        stubenv, "echo 'HTTP 429 at /Users/bob/secret/x using sk-abcdefghijkl123' >&2; exit 1"
    )
    assert r.returncode == 2
    reason = att[0]["reason"]
    assert "429" in reason and "bob" not in reason and "sk-" not in reason and len(reason) <= 200


def test_logging_never_raises_when_the_working_directory_is_gone(stubenv, monkeypatch):
    def gone(*_a, **_k):
        raise FileNotFoundError("cwd removed")

    monkeypatch.setattr(oa.Path, "cwd", gone)
    oa._log_attempt("agy", "review", "claude", "skipped", 0, "precheck")
    oa._log_outside_run("agy", "gemini", "review", "claude", 0, True)
    rows = (oa.runtime_dir() / "state" / "outside-agent-runs.jsonl").read_text().splitlines()
    assert [json.loads(r)["repo"] for r in rows] == [None, None]


def _agy_settings(home):
    return home / ".gemini" / "antigravity-cli" / "settings.json"


def test_allow_agy_merges_the_review_allowlist_and_keeps_other_settings(stubenv):
    _, home = stubenv
    f = _agy_settings(home)
    f.parent.mkdir(parents=True)
    f.write_text(
        json.dumps(
            {"colorScheme": "dark", "permissions": {"allow": ["command(cat)", "command(mine)"]}}
        )
    )
    assert cli("allow-agy").returncode == 0
    assert cli("allow-agy").returncode == 0
    d = json.loads(f.read_text())
    allow = d["permissions"]["allow"]
    assert d["colorScheme"] == "dark" and "command(mine)" in allow
    assert set(oa.AGY_REVIEW_ALLOW) <= set(allow) and len(allow) == len(set(allow))


def test_allow_agy_keeps_the_settings_file_private(stubenv):
    _, home = stubenv
    f = _agy_settings(home)
    f.parent.mkdir(parents=True)
    f.write_text("{}")
    f.chmod(0o600)
    old = os.umask(0o022)
    try:
        assert cli("allow-agy").returncode == 0
    finally:
        os.umask(old)
    assert f.stat().st_mode & 0o777 == 0o600


def test_allow_agy_does_nothing_without_agy_settings_dir(stubenv):
    _, home = stubenv
    r = cli("allow-agy")
    assert r.returncode == 0 and not (home / ".gemini").exists()


def test_allow_agy_leaves_unreadable_settings_alone(stubenv):
    _, home = stubenv
    f = _agy_settings(home)
    f.parent.mkdir(parents=True)
    f.write_text("{not json")
    r = cli("allow-agy")
    assert r.returncode == 2 and f.read_text() == "{not json" and "settings.json" in r.stderr


def test_agy_git_rule_refuses_output_files_and_chained_commands():
    rule = next(x for x in oa.AGY_REVIEW_ALLOW if x.startswith("command(regex:"))
    pat = re.compile(rule[len("command(regex:") : -1])
    for ok in (
        "git log -1 --oneline",
        "git diff HEAD~1 --stat",
        "git show abc123 --name-only",
        "git diff HEAD -- scripts/x.py",
        "git log -p -- f",
        "git log --format=%H -3",
        "git log --pretty=oneline",
        "git diff --unified=5",
        "git ls-files scripts",
        "git blame -L 10,20 scripts/install.sh",
        "git ls-files | grep outside",
        "git log -1 --oneline | head -1",
        "git diff --stat | tail -n 3 | wc -l",
        "git ls-files | grep -E '^scripts/tests/'",
        'git ls-files "* *"',
        "git log --format='%h %s' -3",
        "git ls-files | grep -v 'a|b > c'",
    ):
        assert pat.match(ok), ok
    for bad in (
        "git diff --output=x",
        "git log -1 > x",
        "git diff; rm x",
        "git show $(rm x)",
        "git log --output x",
        'git ls-files "$(rm x)"',
        "git diff '--output=x'",
        'git diff "--output=x"',
        "git log -p '--output=x'",
        "git diff '--ext-diff'",
        "git diff '-Ox'",
        "git log '--output' x",
        "git blame '--contents=/etc/passwd' x",
        "git log --format='tformat:echo pwned' -1 '--output=x'",
        "git ls-files | grep `rm x`",
        "git log 'a' > x",
        "git grep -Ovim x",
        "git ls-files | sort -o x",
        "git log | grep x > y",
        "git log | tee x",
    ):
        assert not pat.match(bad), bad


def _agy_allows(cmd):
    # A regex rule matches the whole command; a plain rule is read as a prefix of it, the
    # loosest reading (agy 1.4.3 ran `git status | cat /etc/hosts` under the prefix rules, live
    # 2026-10-21).
    for rule in oa.AGY_REVIEW_ALLOW:
        body = rule[len("command(") : -1]
        if body.startswith("regex:"):
            if re.match(body[len("regex:") :], cmd):
                return True
        elif cmd == body or cmd.startswith(body + " "):
            return True
    return False


def test_agy_review_find_and_file_cannot_write_or_run_commands():
    # 2026-11-05: `find . -exec touch x ';'` created a file in a review, live; `file -C -m x`
    # writes x.mgc (macOS file 5.x).
    for ok in (
        "find scripts -type f",
        "find . -name '*.py' -maxdepth 2",
        "find . -name x -o -name y -print",
        "find tests -mtime -1 -type f",
        "find . -path './.venv' -prune -o -name '*.sh' -print",
        "find -L scripts -type l",
        "file scripts/install.sh",
        "file -b scripts/install.sh",
        "file -bi scripts/install.sh",
    ):
        assert _agy_allows(ok), ok
    for bad in (
        "find . -exec touch x ';'",
        "find . -execdir touch x +",
        "find . -ok rm x ';'",
        "find . -okdir rm x ';'",
        "find . -delete",
        "find . -name x -delete",
        "find . -fprint x",
        "find . -fprintf x '%p'",
        "find . -fls x",
        "file -C -m x",
        "file -C",
        "file -bC -m x",
    ):
        assert not _agy_allows(bad), bad


def test_agy_review_note_steers_alternation_to_a_form_the_allowlist_takes():
    # 2026-10-30: a Flash review ended with no answer on grep -rn "a\|b" (4 of 19 agy reviews
    # ended on a refused command); the note names the form that passes.
    assert "grep -e a -e b" in oa.AGY_REVIEW_NOTE
    assert _agy_allows("grep -rn -e caller_family -e family scripts/trace_evaluation.py")
    assert not _agy_allows('grep -rn "caller_family\\|family" scripts/trace_evaluation.py')


def test_agy_review_commands_stay_inside_the_repo():
    for ok in (
        "cat scripts/outside_agent.py",
        'grep -n "AGY_REVIEW" scripts/outside_agent.py',
        "grep -rn foo scripts/ tests/",
        "grep -c x .github/workflows/ci.yml",
        "head -50 README.md",
        "tail -n +3 PROGRESS.md",
        "ls scripts",
        "ls",
        "wc -l a b",
        "cat ./x",
        "grep -E '^/usr' x",
        "grep -n x scripts/outside_agent.py | head -5",
        "git status --short",
        "git rev-parse --show-toplevel",
        "git merge-base HEAD main",
        "git diff HEAD~1..HEAD -- scripts/",
        "git log main...HEAD --oneline",
        "git show HEAD:scripts/install.sh | head -20",
        "git diff --stat | tail -1",
        "find scripts -type f",
        "which python",
        "stat scripts/outside_agent.py",
        "file scripts/install.sh",
        "git log -n 5 2>&1",
        "cat scripts/outside_agent.py 2>&1",
        "find . -name '*.py' | grep outside",
    ):
        assert _agy_allows(ok), ok
    for bad in (
        "find /etc -name passwd",
        "find .. -type f",
        "stat /etc/hosts",
        "file /bin/sh",
        "cat /etc/hosts",
        "cat '/etc/hosts'",
        'cat "/etc/hosts"',
        "head -1 /etc/hosts",
        "grep -c x /etc/hosts",
        "grep -rn x ~",
        "grep x ~/.ssh/id_ed25519",
        "grep -f /etc/x y",
        "ls /etc",
        "ls ..",
        "cat ../x",
        "cat '../x'",
        "cat a/../../x",
        "wc -l x/..",
        "ls .*",
        "cat scripts/*",
        "grep --exclude-from=/etc/x y",
        "git diff -O /etc/hosts HEAD~1",
        "git log -- /etc",
        "git diff | grep x /etc/hosts",
        "git status | cat /etc/hosts",
        "git rev-parse HEAD | cat ../x",
        "cat x | cat /etc/hosts",
        "cat x; cat /etc/hosts",
        "cat x > y",
        "cat $(echo /etc/hosts)",
        # zsh expands a leading =name to that program's path on $PATH.
        "cat =ls",
        "git diff --stat =ls =cat",
        "git ls-files | grep x =ls",
    ):
        assert not _agy_allows(bad), bad


def test_agy_review_note_names_every_allowed_command():
    for rule in oa.AGY_REVIEW_ALLOW:
        m = re.match(r"command\(regex:\^(git )?\(([a-z|-]+)\)", rule)
        assert m, rule
        for name in m.group(2).split("|"):
            assert f"{m.group(1) or ''}{name}" in oa.AGY_REVIEW_NOTE, name


def test_allow_agy_removes_the_rules_it_retired(stubenv):
    _, home = stubenv
    f = _agy_settings(home)
    f.parent.mkdir(parents=True)
    old_git = "command(regex:^git (log|diff|show|ls-files|blame)( +x)*$)"
    own = "command(regex:^git (fetch|pull)$)"
    f.write_text(
        json.dumps({"permissions": {"allow": ["command(cat)", old_git, own, "command(mine)"]}})
    )
    r = cli("allow-agy")
    allow = json.loads(f.read_text())["permissions"]["allow"]
    assert r.returncode == 0 and "2 rule(s) removed" in r.stdout
    assert "command(cat)" not in allow and old_git not in allow
    assert own in allow and "command(mine)" in allow
    assert set(oa.AGY_REVIEW_ALLOW) <= set(allow)


def test_attempt_reason_names_a_refused_agy_tool(stubenv):
    # Real agy 1.4.3 stderr when headless mode refuses a tool, exit 0, empty stdout.
    notice = (
        'jetski: no output produced — a tool required the "command" permission that headless '
        "mode cannot prompt for, so it was auto-denied. Add an allow-rule under permissions.allow"
    )
    r, att = _run_agy(stubenv, f"printf '%s\\n' {shlex.quote(notice)} >&2")
    assert r.returncode == 2
    assert att[0]["result"] == "error" and att[0]["reason"] == "tool refused"


def test_run_one_marks_the_purpose_for_the_agents_hooks(stubenv, monkeypatch):
    bin_, _ = stubenv
    monkeypatch.delenv("OUTSIDE_AGENT_PURPOSE", raising=False)
    _stub(bin_, "agy", 'echo "purpose=$OUTSIDE_AGENT_PURPOSE"')
    assert oa.run_one("agy", "p", "review", False, 10, None) == ("ok", "purpose=review")
    assert oa.run_one("agy", "p", "delegate", False, 10, None) == ("ok", "purpose=delegate")


def test_model_for_follows_the_table(monkeypatch):
    monkeypatch.delenv("OUTSIDE_AGENT_MODELS", raising=False)
    assert oa.model_for("codex-kiro", "review") == "gpt-5.6-terra"
    assert oa.model_for("codex-kiro", "investigate") == "gpt-5.6-terra"
    assert oa.model_for("codex-kiro", "delegate") == "gpt-6-luna"
    assert oa.model_for("claude-kiro", "delegate") == "claude-sonnet-5.5"
    assert oa.model_for("claude-kiro", "review") == "claude-opus-5.5"


def test_table_covers_every_kind_with_both_tiers(monkeypatch):
    monkeypatch.delenv("OUTSIDE_AGENT_MODELS", raising=False)
    table = oa.load_models()
    for name in oa.KINDS:
        assert table[name]["better"] and table[name]["normal"]
        for value in table[name].values():
            assert "sol" not in value and "grok" not in value


@pytest.mark.parametrize(
    "content",
    [
        None,
        "{not json",
        "[]",
        '{"agy": {"better": "x y", "normal": "a"}}',
        '{"agy": {"better": "", "normal": "a"}}',
        '{"agy": {"better": 3, "normal": "a"}}',
    ],
)
def test_load_models_rejects_bad_files(tmp_path, monkeypatch, content):
    path = tmp_path / "models.json"
    if content is not None:
        path.write_text(content)
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(path))
    with pytest.raises(oa.ModelsError):
        oa.load_models()


def test_model_for_returns_none_for_unknown_agent_or_missing_tier(tmp_path, monkeypatch):
    path = tmp_path / "models.json"
    path.write_text('{"agy": {"better": "m1"}}')
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(path))
    assert oa.model_for("agy", "review") == "m1"
    assert oa.model_for("agy", "delegate") is None
    assert oa.model_for("claude", "review") is None


KIRO_LISTING = """Available models (* = default):

  auto                 1.00x credits      Models chosen by task for optimal usage and consistent quality
* claude-sonnet-5.5    1.30x credits      Claude Sonnet 5.5 model with 1M context window
  gpt-5.6-terra        2.20x credits      OpenAI GPT 5.6 Terra with 1M context window
  gpt-5.6-luna         0.60x credits      OpenAI GPT 5.6 Luna with 1M context window
  claude-opus-5.5      2.00x credits      Claude Opus 5.5 model with 1M context window
"""


def test_parse_kiro_models():
    assert oa.parse_kiro_models(KIRO_LISTING) == {
        "auto",
        "claude-sonnet-5.5",
        "gpt-5.6-terra",
        "gpt-5.6-luna",
        "claude-opus-5.5",
    }


def test_parse_kiro_models_ignores_a_description_that_looks_like_a_row():
    text = "  auto   1.00x credits   see also  fake-id  9.00x credits\nnot a model line\n"
    assert oa.parse_kiro_models(text) == {"auto"}


def test_kiro_table_problems_flags_an_unlisted_model():
    table = {
        "claude-kiro": {"better": "claude-opus-5.5", "normal": "claude-sonnet-5.5"},
        "codex-kiro": {"better": "gpt-9", "normal": "gpt-5.6-luna"},
        "agy": {"better": "not-a-kiro-model", "normal": "also-not"},
    }
    listed = {"claude-opus-5.5", "claude-sonnet-5.5", "gpt-5.6-luna"}
    problems = oa.kiro_table_problems(table, listed)
    assert len(problems) == 1
    assert "codex-kiro" in problems[0] and "gpt-9" in problems[0]


def _status_models(stubenv, monkeypatch, kiro_body, table):
    bin_, home = stubenv
    path = home / "models.json"
    path.write_text(json.dumps(table))
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(path))
    if kiro_body is not None:
        _stub(bin_, "kiro-cli", kiro_body)
    return cli("status")


KIRO_TABLE = {
    "claude-kiro": {"better": "claude-opus-5.5", "normal": "claude-sonnet-5.5"},
    "codex-kiro": {"better": "gpt-5.6-terra", "normal": "gpt-5.6-luna"},
    "agy": {"better": "anything", "normal": "anything"},
}


def test_status_reports_ok(stubenv, monkeypatch):
    body = "cat <<'EOF'\n" + KIRO_LISTING + "EOF"
    r = _status_models(stubenv, monkeypatch, body, KIRO_TABLE)
    assert r.returncode == 0
    lines = r.stdout.splitlines()
    assert lines[0].startswith("conf: ")
    assert lines[-1] == "models: ok"


def test_status_flags_unlisted_model(stubenv, monkeypatch):
    table = {**KIRO_TABLE, "codex-kiro": {"better": "gpt-9", "normal": "gpt-5.6-luna"}}
    body = "cat <<'EOF'\n" + KIRO_LISTING + "EOF"
    r = _status_models(stubenv, monkeypatch, body, table)
    assert "models: ok" not in r.stdout
    problem = [ln for ln in r.stdout.splitlines() if ln.startswith("models:")]
    assert len(problem) == 1 and "codex-kiro" in problem[0] and "gpt-9" in problem[0]


def test_status_skips_without_kiro_cli(stubenv, monkeypatch):
    r = _status_models(stubenv, monkeypatch, None, KIRO_TABLE)
    assert "models: SKIP (kiro-cli not on PATH)" in r.stdout.splitlines()


def test_status_skips_when_kiro_cli_fails(stubenv, monkeypatch):
    r = _status_models(stubenv, monkeypatch, "echo boom >&2; exit 1", KIRO_TABLE)
    assert "models: SKIP (kiro-cli list failed)" in r.stdout.splitlines()
    assert "models: ok" not in r.stdout


def test_status_skips_when_kiro_cli_prints_an_unknown_layout(stubenv, monkeypatch):
    r = _status_models(
        stubenv, monkeypatch, "echo 'model list v2: auto, claude-opus-5.5'", KIRO_TABLE
    )
    assert "models: SKIP (kiro-cli list failed)" in r.stdout.splitlines()
    assert "models: ok" not in r.stdout


def test_status_reports_a_bad_table_without_a_traceback(stubenv, monkeypatch):
    bin_, home = stubenv
    (home / "models.json").write_text("{not json")
    monkeypatch.setenv("OUTSIDE_AGENT_MODELS", str(home / "models.json"))
    r = cli("status")
    assert r.returncode == 0 and "Traceback" not in r.stderr
    lines = r.stdout.splitlines()
    assert lines[0].startswith("conf: ")
    assert lines[-1].startswith("models: ") and "\n" not in lines[-1]


def test_kiro_aliases_use_the_table_normal_model(monkeypatch):
    monkeypatch.delenv("OUTSIDE_AGENT_MODELS", raising=False)
    gateway = (REPO_ROOT / "skills/infra/kiro-gateway/lib/kiro-gateway.sh").read_text()
    claude = re.search(r"ANTHROPIC_MODEL=([A-Za-z0-9.-]+)", gateway)
    codex = re.search(r"-c model=([A-Za-z0-9.-]+)", gateway)
    assert claude and codex
    assert claude.group(1) == oa.model_for("claude-kiro", "delegate")
    assert codex.group(1) == oa.model_for("codex-kiro", "delegate")
