#!/usr/bin/env bash
# Minimal test runner — no bats dependency.
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/lib/kiro-gateway.sh"
PASS=0
FAIL=0

expect_output() {
  local name="$1" expected="$2"
  shift 2
  local tmpdir
  tmpdir=$(mktemp -d)
  local actual
  actual=$(KIRO_GATEWAY_STATE_FILE="$tmpdir/kiro-gateway.state" bash "$SCRIPT" "$@" 2>&1 || true)
  if echo "$actual" | grep -qF "$expected"; then
    echo "PASS: $name"
    PASS=$((PASS+1))
  else
    echo "FAIL: $name (expected '$expected', got '$actual')"
    FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}

expect_exit() {
  local name="$1" expected_code="$2"
  shift 2
  local tmpdir
  tmpdir=$(mktemp -d)
  local actual_code=0
  KIRO_GATEWAY_STATE_FILE="$tmpdir/kiro-gateway.state" bash "$SCRIPT" "$@" >/dev/null 2>&1 || actual_code=$?
  if [[ "$actual_code" == "$expected_code" ]]; then
    echo "PASS: $name"
    PASS=$((PASS+1))
  else
    echo "FAIL: $name (expected exit $expected_code, got $actual_code)"
    FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}

# Prepend a fake `security` so tests never touch the real keychain.
make_mock_bin() {
  local dir="$1"
  mkdir -p "$dir/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/security"
  chmod +x "$dir/bin/security"
}

# --- tests ---

expect_output "status no state file shows no state" "no state file" status
expect_output "rollback no previous exits with message" "no previous version" rollback
expect_exit   "rollback no previous exits 1" 1 rollback
expect_exit   "unknown subcommand exits 1" 1 unknown-cmd

# setup-alias: writes alias to a temp rc file (mock security, assert macOS path)
setup_alias_test() {
  local name="$1"
  local tmpdir
  tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"
  local rc="$tmpdir/.zshrc"
  touch "$rc"
  local actual
  actual=$(PATH="$tmpdir/bin:$PATH" \
           KIRO_GATEWAY_STATE_FILE="$tmpdir/kiro-gateway.state" \
           SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="test-key" \
           bash "$SCRIPT" setup-alias 2>&1 || true)
  if grep -q "claude-kiro" "$rc" && grep -q "agent-skills-setup:kiro-gateway" "$rc"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (rc file missing alias; output: $actual)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_alias_test "setup-alias writes alias and key to rc file"

# Regression: setup-alias must NOT overwrite an already-stored proxy key. It
# calls store_proxy_key only for the read-back snippet; the buggy version
# unconditionally delete+add, so with no KIRO_PROXY_KEY and closed stdin the
# read hit EOF and stored the 'kiro-local' default — silently breaking auth
# against a gateway built with the real key. Stateful security mock holds a
# real key; assert it is unchanged after setup-alias. Fails on buggy code.
setup_alias_preserves_key_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/bin"
  cat > "$tmpdir/bin/security" <<EOF
#!/usr/bin/env bash
KF="$tmpdir/kc"
case "\$1" in
  find-generic-password) if [[ -f "\$KF" ]]; then cat "\$KF"; else exit 44; fi ;;
  add-generic-password) p=""; for a in "\$@"; do [[ "\$p" == "-w" ]] && printf '%s' "\$a" > "\$KF"; p="\$a"; done ;;
  delete-generic-password) rm -f "\$KF" ;;
esac
exit 0
EOF
  chmod +x "$tmpdir/bin/security"
  printf 'REAL-32-char-key-aaaaaaaaaaaaaaaa' > "$tmpdir/kc"   # preexisting good key
  local before after
  before=$(cat "$tmpdir/kc")
  # NO KIRO_PROXY_KEY; closed stdin so the prompt (if reached) hits EOF.
  # env -u: under codex-kiro the real key is exported into every hook, and an
  # inherited KIRO_PROXY_KEY made this test write and print it (2026-10-02).
  env -u KIRO_PROXY_KEY PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" SHELL="/bin/zsh" \
    KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    bash "$SCRIPT" setup-alias >/dev/null 2>&1 </dev/null || true
  after=$(cat "$tmpdir/kc")
  if [[ "$before" == "$after" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (stored key changed; value not printed)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_alias_preserves_key_test "setup-alias preserves an existing proxy key (no clobber)"

# codex-kiro works like claude-kiro: plain codex on the normal ~/.codex home,
# with the kiro provider passed as -c overrides. A separate CODEX_HOME hid the
# rules, hooks and skills installed into ~/.codex.
run_setup_codex() {
  local tmpdir="$1"; shift
  PATH="${CODEX_TEST_PATH:-$tmpdir/bin:$PATH}" \
    KIRO_GATEWAY_STATE_FILE="$tmpdir/kiro-gateway.state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="test-key" \
    bash "$SCRIPT" setup-codex 2>&1 || true
}

# setup-codex: alias routes plain codex through the gateway
setup_codex_alias_test() {
  local name="$1" tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  run_setup_codex "$tmpdir" >/dev/null
  local line; line=$(grep "alias codex-kiro=" "$rc" || true)
  if [[ "$line" == *"codex -c model_provider=kiro"* \
     && "$line" == *"model_providers.kiro.base_url=http://localhost:7788/v1"* \
     && "$line" == *"model_providers.kiro.env_key=KIRO_PROXY_KEY"* \
     && "$line" == *"model_providers.kiro.wire_api=responses"* \
     && "$line" == *"-c model=gpt-6-luna -c model_reasoning_effort=medium"* \
     && "$line" == *"-c model_context_window=1000000 -c model_auto_compact_token_limit=700000"* \
     && "$line" != *"claude-"* \
     && "$line" != *"CODEX_HOME"* && "$line" != *"--profile"* ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (alias: $line)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_codex_alias_test "setup-codex writes a codex-kiro alias on the default codex home"

# setup-codex: writes no codex home at all
setup_codex_no_home_test() {
  local name="$1" tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; touch "$tmpdir/.zshrc"
  run_setup_codex "$tmpdir" >/dev/null
  if [[ ! -e "$tmpdir/.codex-kiro" && ! -e "$tmpdir/.codex" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name ($(ls -a "$tmpdir" | tr '\n' ' '))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_codex_no_home_test "setup-codex creates neither ~/.codex-kiro nor ~/.codex"

# setup-codex: idempotent, one alias line after two runs
setup_codex_idempotent_test() {
  local name="$1" tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  run_setup_codex "$tmpdir" >/dev/null
  run_setup_codex "$tmpdir" >/dev/null
  local n; n=$(grep -cF "alias codex-kiro" "$rc" || true)
  if [[ "$n" -eq 1 ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (alias count=$n)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_codex_idempotent_test "setup-codex is idempotent"

# setup-codex: missing codex binary still writes the alias + prints install hint
setup_codex_missing_binary_test() {
  local name="$1" tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  # PATH has ONLY the mock bin dir + coreutils; codex is absent by construction
  local out; out=$(CODEX_TEST_PATH="$tmpdir/bin:/usr/bin:/bin" run_setup_codex "$tmpdir")
  if grep -Fq "alias codex-kiro" "$rc" && echo "$out" | grep -q "npm i -g @openai/codex"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (out=$out)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_codex_missing_binary_test "setup-codex handles missing codex binary"

# setup-codex: points out a leftover ~/.codex-kiro from the old layout
setup_codex_legacy_note_test() {
  local name="$1" tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; touch "$tmpdir/.zshrc"; mkdir -p "$tmpdir/.codex-kiro"
  local out; out=$(run_setup_codex "$tmpdir")
  if echo "$out" | grep -q "\.codex-kiro is no longer used" && [[ -d "$tmpdir/.codex-kiro" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (out=$out)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_codex_legacy_note_test "setup-codex reports a leftover ~/.codex-kiro without deleting it"

# remove-codex: strips the alias and never deletes a codex home
remove_codex_test() {
  local name="$1" tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  mkdir -p "$tmpdir/.codex" "$tmpdir/.codex-kiro"
  echo 'model = "keep-me"' > "$tmpdir/.codex/config.toml"
  run_setup_codex "$tmpdir" >/dev/null
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/kiro-gateway.state" \
    SHELL="/bin/zsh" HOME="$tmpdir" \
    bash "$SCRIPT" remove-codex >/dev/null 2>&1 || true
  if ! grep -Fq "codex-kiro" "$rc" \
     && [[ "$(cat "$tmpdir/.codex/config.toml")" == 'model = "keep-me"' && -d "$tmpdir/.codex-kiro" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (alias left, or a codex home was touched)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
remove_codex_test "remove-codex strips the alias and leaves codex homes alone"

# status: configured is decided by the alias, not by files in a codex home
status_codex_configured_test() {
  local name="$1" tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; touch "$tmpdir/.zshrc"
  local before after
  before=$(KIRO_GATEWAY_STATE_FILE="$tmpdir/kiro-gateway.state" SHELL="/bin/zsh" HOME="$tmpdir" \
    bash "$SCRIPT" status 2>&1 || true)
  run_setup_codex "$tmpdir" >/dev/null
  after=$(KIRO_GATEWAY_STATE_FILE="$tmpdir/kiro-gateway.state" SHELL="/bin/zsh" HOME="$tmpdir" \
    bash "$SCRIPT" status 2>&1 || true)
  if echo "$before" | grep -q "Codex:      not configured" \
     && echo "$after" | grep -q "Codex:      configured"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (before=$before after=$after)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
status_codex_configured_test "status reports codex configured from the alias"

# patch: tracked fix patch exists and targets the role field
patch_exists_test() {
  local name="$1"
  local patch
  patch="$(cd "$(dirname "$0")/.." && pwd)/patches/kiro-gateway-system-role.patch"
  local nspatch="$(cd "$(dirname "$0")/.." && pwd)/patches/kiro-gateway-namespace-tools.patch"
  local ixpatch="$(cd "$(dirname "$0")/.." && pwd)/patches/kiro-gateway-toolcall-index.patch"
  if [[ -f "$patch" ]] && grep -Fq "models_anthropic.py" "$patch" && grep -Eq 'role' "$patch" \
     && [[ -f "$nspatch" ]] && grep -Fq "_flatten_tool_namespaces" "$nspatch" \
     && [[ -f "$ixpatch" ]] && grep -Fq "assistant_tool_calls" "$ixpatch"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (patch missing or wrong target: $patch)"; FAIL=$((FAIL+1))
  fi
}
patch_exists_test "fix patch exists and targets role field"

# build-path: KIRO_GATEWAY_DIR pointing at a git checkout creates a symlink
resolve_symlink_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local target="$tmpdir/realrepo"; mkdir -p "$target/.git"
  HOME="$tmpdir" KIRO_GATEWAY_DIR="$target" \
    bash "$SCRIPT" __resolve_build_path >/dev/null 2>&1 || true
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  if [[ -L "$canon" && "$(readlink "$canon")" == "$target" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (canon=$canon link=$(readlink "$canon" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
resolve_symlink_test "resolve: existing checkout becomes a symlink"

# build-path: a real dir with content at canonical refuses to clobber
resolve_refuse_clobber_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon"; echo x > "$canon/file"
  local target="$tmpdir/realrepo"; mkdir -p "$target/.git"
  local code=0
  HOME="$tmpdir" KIRO_GATEWAY_DIR="$target" \
    bash "$SCRIPT" __resolve_build_path >/dev/null 2>&1 || code=$?
  if [[ "$code" -ne 0 && -e "$canon/file" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (code=$code)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
resolve_refuse_clobber_test "resolve: refuses to clobber a real canonical dir"

# build-path: non-git target fails without leaving a dangling link
resolve_nongit_fails_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local target="$tmpdir/notrepo"; mkdir -p "$target"
  local code=0
  HOME="$tmpdir" KIRO_GATEWAY_DIR="$target" \
    bash "$SCRIPT" __resolve_build_path >/dev/null 2>&1 || code=$?
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  if [[ "$code" -ne 0 && ! -e "$canon" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (code=$code, canon exists=$([[ -e "$canon" ]] && echo yes || echo no))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
resolve_nongit_fails_test "resolve: non-git target fails without dangling link"

# fix-guard: passes when the role Literal already includes system
fix_guard_present_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"
  printf 'class Message:\n    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  # fix_guard asserts every tracked fix, so a fake checkout needs a marker for
  # each one; with only models_anthropic.py the guard aborts on the second.
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  local code=0
  HOME="$tmpdir" CANONICAL_DIR="$canon" \
    bash "$SCRIPT" __fix_guard >/dev/null 2>&1 || code=$?
  if [[ "$code" -eq 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (code=$code)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
fix_guard_present_test "fix-guard passes when role Literal includes system"

# fix-guard: "system" in a trailing COMMENT must NOT false-positive as the fix.
# The marker requires system INSIDE the Literal brackets, so a narrow upstream
# Literal with an explanatory comment counts as unfixed and must abort (no git
# repo here → patch cannot apply → non-zero).
fix_guard_no_false_positive_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"
  printf 'class Message:\n    role: Literal["user", "assistant"]  # system handled elsewhere\n' > "$canon/kiro/models_anthropic.py"
  local code=0
  HOME="$tmpdir" CANONICAL_DIR="$canon" \
    bash "$SCRIPT" __fix_guard >/dev/null 2>&1 || code=$?
  if [[ "$code" -ne 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (system in a comment false-positived as fixed)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
fix_guard_no_false_positive_test "fix-guard does not false-positive on system in a comment"

# fix-guard: aborts when the field is strict and no applicable patch
fix_guard_aborts_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"
  printf 'class Message:\n    role: Literal["user", "assistant"]\n' > "$canon/kiro/models_anthropic.py"
  # No git repo in canon → patch cannot apply cleanly → must abort non-zero
  local code=0
  HOME="$tmpdir" CANONICAL_DIR="$canon" \
    bash "$SCRIPT" __fix_guard >/dev/null 2>&1 || code=$?
  if [[ "$code" -ne 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (expected non-zero, got 0)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
fix_guard_aborts_test "fix-guard aborts when fix cannot be applied"

# fix-guard: role fix present but the namespace flattening absent must STILL
# abort. The role guard runs first, so without this case a regression in the
# second fix would pass every other test here.
fix_guard_namespace_missing_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"
  printf 'class Message:\n    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  # adapter present but WITHOUT the marker → patch must apply; no git repo here
  # → cannot apply → must abort non-zero.
  printf 'def something_else(x):\n    return x\n' > "$canon/kiro/responses_adapter.py"
  local code=0 out
  out=$(HOME="$tmpdir" CANONICAL_DIR="$canon" \
    bash "$SCRIPT" __fix_guard 2>&1) || code=$?
  if [[ "$code" -ne 0 ]] && echo "$out" | grep -q 'namespace tool flattening'; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (code=$code out=$out)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
fix_guard_namespace_missing_test "fix-guard aborts when namespace fix is absent"

# fix-guard: role fix AND namespace flattening present, but the tool-call index
# keying absent, must STILL abort — and name the right fix.
fix_guard_toolindex_missing_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"
  printf 'class Message:\n    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  # namespace marker present, index marker absent (list-based, the old shape)
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: List[Dict[str, Any]] = []\n' \
    > "$canon/kiro/responses_adapter.py"
  local code=0 out
  out=$(HOME="$tmpdir" CANONICAL_DIR="$canon" \
    bash "$SCRIPT" __fix_guard 2>&1) || code=$?
  if [[ "$code" -ne 0 ]] && echo "$out" | grep -q 'tool-call index keying'; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (code=$code out=$out)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
fix_guard_toolindex_missing_test "fix-guard aborts when tool-index fix is absent"

# Adds mock `docker` and `git` that record calls, so build/run logic is testable
# without a daemon. `git rev-parse --short HEAD` returns a fixed sha.
make_docker_git_mocks() {
  local dir="$1" sha="$2"
  mkdir -p "$dir/bin"
  cat > "$dir/bin/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "$dir/docker.calls"
case "\$1" in
  inspect) exit 1 ;;   # container/image absent
  build|run|stop|rm|start|logs) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  cat > "$dir/bin/git" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"rev-parse --short HEAD"* ]]; then echo "$sha"; exit 0; fi
echo "git \$*" >> "$dir/git.calls"
exit 0
EOF
  chmod +x "$dir/bin/docker" "$dir/bin/git"
}

# init: builds a SHA-tagged image and records current=<sha>
init_builds_sha_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"; printf '    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  # kiro_data_dir's guard checks a platform-specific path (macOS vs Linux) —
  # create both so this test passes on any CI runner, not just the author's OS.
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli" "$tmpdir/.local/share/kiro-cli"
  make_docker_git_mocks "$tmpdir" "abc1234"
  # mock security so cmd_init's render_env_file never touches the real keychain
  cat > "$tmpdir/bin/security" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"find-generic-password"*"-w"*) echo "test-key-123" ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$tmpdir/bin/security"
  local state="$tmpdir/state"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    KIRO_GATEWAY_STATE_FILE="$state" KIRO_GATEWAY_DIR="" SKIP_HEALTH_PROBE=1 \
    bash "$SCRIPT" init >/dev/null 2>&1 || true
  if grep -q "build -t kiro-gateway:abc1234" "$tmpdir/docker.calls" 2>/dev/null \
     && grep -q "current=abc1234" "$state" 2>/dev/null; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (calls=$(cat "$tmpdir/docker.calls" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
init_builds_sha_test "init builds SHA-tagged image and records current"

# init with a REAL-docker-style absent container: `docker inspect` prints a
# blank line to stdout AND exits 1 when the container is missing. container_status
# must still resolve to "absent" (not "\nabsent") so init reaches the build branch.
init_realdocker_absent_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"; printf '    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli" "$tmpdir/.local/share/kiro-cli" "$tmpdir/bin"
  # docker mock: inspect prints a BLANK line to stdout and exits 1 (real 29.x behavior)
  cat > "$tmpdir/bin/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "$tmpdir/docker.calls"
case "\$1" in
  inspect) echo ""; exit 1 ;;
  build|run|stop|rm|start|logs) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  cat > "$tmpdir/bin/git" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"rev-parse --short HEAD"* ]]; then echo "def5678"; exit 0; fi
exit 0
EOF
  cat > "$tmpdir/bin/security" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"find-generic-password"*"-w"*) echo "k";; *) exit 0;; esac
EOF
  chmod +x "$tmpdir/bin/docker" "$tmpdir/bin/git" "$tmpdir/bin/security"
  local state="$tmpdir/state"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    KIRO_GATEWAY_STATE_FILE="$state" KIRO_GATEWAY_DIR="" SKIP_HEALTH_PROBE=1 \
    bash "$SCRIPT" init >/dev/null 2>&1 || true
  # must have reached the build branch (built def5678) and recorded it
  if grep -q "build -t kiro-gateway:def5678" "$tmpdir/docker.calls" 2>/dev/null \
     && grep -q "current=def5678" "$state" 2>/dev/null; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (did not reach build branch: calls=$(cat "$tmpdir/docker.calls" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
init_realdocker_absent_test "init handles real-docker absent (blank stdout + exit 1)"

# Regression (C1): a FRESH init (no prior 'previous' sha) must EXIT 0 and must
# actually RUN the health probe. write_state's last command is a conditional
# echo that returns 1 when previous is empty; as cmd_init's last statement
# before health_probe, a non-zero return aborts init under set -e — silently
# skipping the probe (the branch's core verification) on every new build. This
# test does NOT set SKIP_HEALTH_PROBE and asserts init exit 0 + probe ran (curl
# mock touches a sentinel). Fails on buggy code (init exits 1, sentinel absent).
init_fresh_exits_zero_and_probes_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"; printf '    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli" "$tmpdir/.local/share/kiro-cli"
  make_docker_git_mocks "$tmpdir" "abc1234"
  cat > "$tmpdir/bin/security" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"find-generic-password"*"-w"*) echo "test-key-123";; *) exit 0;; esac
EOF
  # curl mock: prove the probe ran by touching a sentinel, then report HTTP 200.
  cat > "$tmpdir/bin/curl" <<EOF
#!/usr/bin/env bash
touch "$tmpdir/probe.ran"
echo -n 200
EOF
  chmod +x "$tmpdir/bin/security" "$tmpdir/bin/curl"
  local state="$tmpdir/state" code=0
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    KIRO_GATEWAY_STATE_FILE="$state" KIRO_GATEWAY_DIR="" \
    HEALTH_PROBE_RETRIES=2 HEALTH_PROBE_INTERVAL=0 \
    bash "$SCRIPT" init >/dev/null 2>&1 || code=$?
  if [[ "$code" -eq 0 ]] && [[ -f "$tmpdir/probe.ran" ]] \
     && grep -q "current=abc1234" "$state" 2>/dev/null; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (init exit=$code, probe.ran=$([[ -f "$tmpdir/probe.ran" ]] && echo yes || echo no))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
init_fresh_exits_zero_and_probes_test "fresh init exits 0 and runs the health probe"

# Regression (I1): render_env_file must reach its store-and-retry fallback when
# the keychain is EMPTY. `security find-generic-password -w` exits 44 when the
# item is absent; a bare key="$(read_proxy_key)" inherits that under set -e and
# aborts BEFORE the fallback can store+reread. Stateful security mock: find
# exits 44 until add-generic-password stores a key. With KIRO_PROXY_KEY set, the
# fallback stores non-interactively. Fixed code writes the key; buggy code
# aborts and writes no env file.
render_env_empty_keychain_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/bin" "$tmpdir/Library/Application Support/kiro-cli"
  cat > "$tmpdir/bin/security" <<EOF
#!/usr/bin/env bash
KEYFILE="$tmpdir/kc.key"
case "\$1" in
  find-generic-password)
    if [[ "\$*" == *"-w"* ]]; then
      if [[ -f "\$KEYFILE" ]]; then cat "\$KEYFILE"; exit 0; else exit 44; fi
    fi
    exit 0 ;;
  add-generic-password)
    prev=""; for a in "\$@"; do [[ "\$prev" == "-w" ]] && printf '%s' "\$a" > "\$KEYFILE"; prev="\$a"; done
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$tmpdir/bin/security"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" KIRO_PROXY_KEY="bootstrap-key" \
    bash "$SCRIPT" __render_env >/dev/null 2>&1 || true
  local envf="$tmpdir/.env.kiro-gateway"
  if [[ -f "$envf" ]] && grep -q "^PROXY_API_KEY=bootstrap-key$" "$envf"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (env missing or key not stored: $(cat "$envf" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
render_env_empty_keychain_test "render_env_file bootstraps from empty keychain (no set -e abort)"

# init idempotency: on an ALREADY-RUNNING container, init must NOT rebuild and
# must NOT rewrite state (else state.current drifts from the live image).
init_running_noop_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"; printf '    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  mkdir -p "$tmpdir/bin"
  cat > "$tmpdir/bin/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "$tmpdir/docker.calls"
case "\$1" in
  inspect) echo "running"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
  cat > "$tmpdir/bin/git" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"rev-parse --short HEAD"* ]]; then echo "new999"; exit 0; fi
exit 0
EOF
  chmod +x "$tmpdir/bin/docker" "$tmpdir/bin/git"
  local state="$tmpdir/state"; printf 'current=old111\n' > "$state"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    KIRO_GATEWAY_STATE_FILE="$state" KIRO_GATEWAY_DIR="" SKIP_HEALTH_PROBE=1 \
    bash "$SCRIPT" init >/dev/null 2>&1 || true
  if ! grep -q "build -t" "$tmpdir/docker.calls" 2>/dev/null \
     && grep -q "current=old111" "$state" 2>/dev/null \
     && ! grep -q "new999" "$state" 2>/dev/null; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (rebuilt or rewrote state: calls=$(cat "$tmpdir/docker.calls" 2>/dev/null) state=$(cat "$state" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
init_running_noop_test "init on running container does not rebuild or rewrite state"

# rollback: fails loud when previous image absent from host
rollback_missing_image_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_docker_git_mocks "$tmpdir" "abc1234"
  local state="$tmpdir/state"; printf 'current=new123\nprevious=old999\n' > "$state"
  # docker inspect returns 1 (image absent) via the mock → rollback must die
  local code=0
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" \
    KIRO_GATEWAY_STATE_FILE="$state" \
    bash "$SCRIPT" rollback >/dev/null 2>&1 || code=$?
  if [[ "$code" -ne 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (expected non-zero)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
rollback_missing_image_test "rollback fails loud when previous image absent"

# render_env_file writes a chmod 600 file containing the proxy key
render_env_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"   # mock security (exit 0)
  # mock security to echo a key on find-generic-password -w
  cat > "$tmpdir/bin/security" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"find-generic-password"*"-w"*) echo "test-key-123" ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$tmpdir/bin/security"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" \
    bash "$SCRIPT" __render_env >/dev/null 2>&1 || true
  local envf="$tmpdir/.env.kiro-gateway"
  # GNU stat (-c) first: BSD's `stat -f` means something else on Linux
  # ("report on the filesystem") and exits 0 with irrelevant output instead of
  # erroring, so the `||` fallback never fires if tried second.
  local perm; perm=$(stat -c '%a' "$envf" 2>/dev/null || stat -f '%Lp' "$envf" 2>/dev/null)
  # Assert the exact UNQUOTED line (docker --env-file keeps literal quotes, so a
  # quoted value would be a bug). `^PROXY_API_KEY=test-key-123$` fails if quoted.
  # KIRO_CLI_DB_FILE must be the CONTAINER path (where the data dir is mounted),
  # never the host path — the host path exists nowhere in the container and the
  # app crash-loops with "No Kiro credentials". The `! grep host-path` clause is
  # the discriminating assertion that catches that regression.
  if [[ -f "$envf" ]] && grep -q "^PROXY_API_KEY=test-key-123$" "$envf" \
     && grep -q "^FIRST_TOKEN_TIMEOUT=240$" "$envf" \
     && grep -q "^STREAMING_READ_TIMEOUT=600$" "$envf" \
     && grep -q "^SQLITE_READONLY=true$" "$envf" \
     && grep -q "^FAKE_REASONING=false$" "$envf" \
     && grep -q "^WEB_SEARCH_ENABLED=false$" "$envf" \
     && grep -q "^DEFAULT_MAX_INPUT_TOKENS=1000000$" "$envf" \
     && grep -q "^KIRO_CLI_DB_FILE=/home/kiro/.local/share/kiro-cli/data.sqlite3$" "$envf" \
     && ! grep -q "^KIRO_CLI_DB_FILE=$tmpdir" "$envf" \
     && [[ "$perm" == "600" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (perm=$perm content=$(cat "$envf" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
render_env_test "render_env_file writes chmod 600 env with key"

# The Hermes gateway service (launchd) runs scheduled jobs and cannot read the
# keychain, so render_env_file mirrors the key into ~/.hermes/.env for it. It must
# keep every other line, replace a stale key in place, and never create ~/.hermes.
hermes_env_sync_test() {
  local name="$1" mode="$2"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"
  cat > "$tmpdir/bin/security" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"find-generic-password"*"-w"*) echo "test-key-123" ;;
  *) exit 0 ;;
esac
MOCK
  chmod +x "$tmpdir/bin/security"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli"
  local henv="$tmpdir/.hermes/.env"
  case "$mode" in
    fresh)  mkdir -p "$tmpdir/.hermes"; printf 'SLACK_BOT_TOKEN=xoxb\n# note\n' > "$henv" ;;
    stale)  mkdir -p "$tmpdir/.hermes"; printf 'A=1\nKIRO_PROXY_KEY=old-key\nB=2\n' > "$henv" ;;
    nohome) : ;;
  esac
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" bash "$SCRIPT" __render_env >/dev/null 2>&1 || true
  local ok=1
  case "$mode" in
    fresh)
      { grep -q '^SLACK_BOT_TOKEN=xoxb$' "$henv" && grep -q '^# note$' "$henv" \
        && [[ "$(grep -c '^KIRO_PROXY_KEY=test-key-123$' "$henv")" == 1 ]]; } || ok=0 ;;
    stale)
      { [[ "$(grep -c '^KIRO_PROXY_KEY=' "$henv")" == 1 ]] && grep -q '^KIRO_PROXY_KEY=test-key-123$' "$henv" \
        && grep -q '^A=1$' "$henv" && grep -q '^B=2$' "$henv"; } || ok=0 ;;
    nohome)
      [[ ! -e "$tmpdir/.hermes" ]] || ok=0 ;;
  esac
  if [[ "$mode" != nohome ]]; then
    local perm; perm=$(stat -c '%a' "$henv" 2>/dev/null || stat -f '%Lp' "$henv" 2>/dev/null)
    [[ "$perm" == "600" ]] || ok=0
  fi
  if [[ $ok == 1 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name ($(sed 's/=.*/=…/' "$henv" 2>/dev/null | tr '\n' ' '))"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
hermes_env_sync_test "render_env_file adds KIRO_PROXY_KEY to ~/.hermes/.env, keeps other lines" fresh
hermes_env_sync_test "render_env_file replaces a stale KIRO_PROXY_KEY in ~/.hermes/.env" stale
hermes_env_sync_test "render_env_file does not create ~/.hermes when Hermes is absent" nohome

# health_probe: mocks curl (emulates -w '%{http_code}' -o /dev/null) and docker
make_curl_mock() {
  local dir="$1" code="$2"
  mkdir -p "$dir/bin"
  cat > "$dir/bin/curl" <<EOF
#!/usr/bin/env bash
# emulate -w '%{http_code}' -o /dev/null
echo -n "$code"
EOF
  chmod +x "$dir/bin/curl"
  cat > "$dir/bin/docker" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$dir/bin/docker"
}

health_probe_200_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_curl_mock "$tmpdir" "200"
  local code=0
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" \
    HEALTH_PROBE_RETRIES=2 HEALTH_PROBE_INTERVAL=0 \
    bash "$SCRIPT" __health_probe >/dev/null 2>&1 || code=$?
  if [[ "$code" -eq 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (code=$code)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
health_probe_200_test "health probe passes on HTTP 200"

health_probe_422_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_curl_mock "$tmpdir" "422"
  local code=0
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" \
    HEALTH_PROBE_RETRIES=2 HEALTH_PROBE_INTERVAL=0 \
    bash "$SCRIPT" __health_probe >/dev/null 2>&1 || code=$?
  if [[ "$code" -ne 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (expected non-zero)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
health_probe_422_test "health probe fails on non-200"

# readiness race: curl returns 000 (connection refused) repeatedly, then the
# probe must retry and finally die non-zero after the window — NOT die on the
# first 000. Uses a tiny window so the test is instant.
health_probe_retries_then_fails_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/bin"
  printf '#!/usr/bin/env bash\necho -n 000\n' > "$tmpdir/bin/curl"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmpdir/bin/docker"
  chmod +x "$tmpdir/bin/curl" "$tmpdir/bin/docker"
  local code=0
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" \
    HEALTH_PROBE_RETRIES=3 HEALTH_PROBE_INTERVAL=0 \
    bash "$SCRIPT" __health_probe >/dev/null 2>&1 || code=$?
  if [[ "$code" -ne 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (expected non-zero after retries)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
health_probe_retries_then_fails_test "health probe retries on 000 then fails after window"

# readiness race success: curl returns 000 twice, then 200 — probe must retry
# through the 000s and succeed (exit 0), proving polling works end-to-end.
health_probe_eventual_200_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/bin"
  cat > "$tmpdir/bin/curl" <<EOF
#!/usr/bin/env bash
n=\$(cat "$tmpdir/n" 2>/dev/null || echo 0); n=\$((n+1)); echo "\$n" > "$tmpdir/n"
if [[ "\$n" -ge 3 ]]; then echo -n 200; else echo -n 000; fi
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmpdir/bin/docker"
  chmod +x "$tmpdir/bin/curl" "$tmpdir/bin/docker"
  local code=0
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" \
    HEALTH_PROBE_RETRIES=5 HEALTH_PROBE_INTERVAL=0 \
    bash "$SCRIPT" __health_probe >/dev/null 2>&1 || code=$?
  if [[ "$code" -eq 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (expected success after eventual 200)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
health_probe_eventual_200_test "health probe succeeds when server ready after initial 000s"

# Regression: real curl EXITS NON-ZERO (7) on connection-refused while still
# printing 000. Under `set -e`, a bare `code=$(curl ...)` inherits that exit
# and kills the script on the FIRST probe — before any retry, sleep, or echo
# (the observed silent `init` exit-1). Prior 000 mocks all `exit 0`, so they
# never caught this. Mock: exit 7 (prints 000) twice, then 200 (exit 0). Buggy
# code dies before reaching 200; fixed code retries through and exits 0.
health_probe_curl_nonzero_exit_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/bin"
  cat > "$tmpdir/bin/curl" <<EOF
#!/usr/bin/env bash
n=\$(cat "$tmpdir/n" 2>/dev/null || echo 0); n=\$((n+1)); echo "\$n" > "$tmpdir/n"
if [[ "\$n" -ge 3 ]]; then echo -n 200; exit 0; else echo -n 000; exit 7; fi
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmpdir/bin/docker"
  chmod +x "$tmpdir/bin/curl" "$tmpdir/bin/docker"
  local code=0
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" \
    HEALTH_PROBE_RETRIES=5 HEALTH_PROBE_INTERVAL=0 \
    bash "$SCRIPT" __health_probe >/dev/null 2>&1 || code=$?
  if [[ "$code" -eq 0 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name (curl exit-7 killed probe before retry; code=$code)"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
health_probe_curl_nonzero_exit_test "health probe survives curl non-zero exit (connection refused) and retries"

# managed block: changing a definition updates in place (not duplicate, not stale)
managed_update_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"
  printf 'export FOO=1\n' > "$rc"   # pre-existing unrelated content
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="k" \
    bash "$SCRIPT" setup-alias >/dev/null 2>&1 || true
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="k" \
    bash "$SCRIPT" setup-alias >/dev/null 2>&1 || true
  local blocks aliases foo
  blocks=$(grep -c ">>> agent-skills-setup kiro-gateway >>>" "$rc")
  aliases=$(grep -c "alias claude-kiro" "$rc")
  foo=$(grep -c "export FOO=1" "$rc")
  if [[ "$blocks" -eq 1 && "$aliases" -eq 1 && "$foo" -eq 1 ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (blocks=$blocks aliases=$aliases foo=$foo)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
managed_update_test "managed block updates in place, preserves surrounding lines"

# Kiro stopped serving claude-sonnet-5 by 2026-10-05 (HTTP 400 "Invalid model ID");
# claude-sonnet-5.5 is the Sonnet it serves now.
alias_pins_sonnet_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="k" \
    bash "$SCRIPT" setup-alias >/dev/null 2>&1 || true
  if grep "alias claude-kiro=" "$rc" | grep -q "ANTHROPIC_DEFAULT_SONNET_MODEL=claude-sonnet-5.5 "; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name ($(grep 'alias claude-kiro=' "$rc"))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
alias_pins_sonnet_test "claude-kiro alias maps Sonnet to the Kiro-served claude-sonnet-5.5"

# claude-kiro sets ANTHROPIC_MODEL to the literal claude-sonnet-5.5, as
# hermes-kiro does with --model, so the default no longer follows the model
# alias in settings.json (opus on this host). Every family is also pinned to an
# ID Kiro serves, so /model and --model switches stay inside what Kiro accepts.
alias_pins_all_families_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="k" \
    bash "$SCRIPT" setup-alias >/dev/null 2>&1 || true
  local line; line=$(grep "alias claude-kiro=" "$rc")
  local missing=""
  for want in "ANTHROPIC_MODEL=claude-sonnet-5.5 " \
              "ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus-5.5 " \
              "ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-sonnet-5.5 " \
              "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=70 " \
              "--disallowedTools WebSearch"; do
    grep -q -- "$want" <<<"$line" || missing="$missing [$want]"
  done
  if [[ -z "$missing" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (missing$missing in: $(sed -E 's/API_KEY=[^ ]*/API_KEY=…/' <<<"$line"))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
alias_pins_all_families_test "claude-kiro alias defaults to Sonnet 5.5 and pins every family to a Kiro-served ID"

setup_alias_warns_open_shells_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  local out
  out=$(PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="k" \
    bash "$SCRIPT" setup-alias 2>&1) || true
  if grep -q "already open keep the old aliases" <<<"$out" && grep -qF "source $rc" <<<"$out"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (output: $out)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
setup_alias_warns_open_shells_test "setup-alias warns that open shells keep the old alias until re-sourced"

hermes_alias_model_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="k" \
    bash "$SCRIPT" setup-alias >/dev/null 2>&1 || true
  if grep "alias hermes-kiro=" "$rc" | grep -q -- "--model claude-sonnet-5.5'"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name ($(grep 'alias hermes-kiro=' "$rc" | sed -E 's/API_KEY=[^ ]*/API_KEY=…/'))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
hermes_alias_model_test "hermes-kiro alias runs the Kiro-served claude-sonnet-5.5"

# remove-codex: drops only codex line; if block empties, whole block removed
remove_codex_empties_block_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"; local rc="$tmpdir/.zshrc"; touch "$rc"
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" KIRO_PROXY_KEY="k" \
    bash "$SCRIPT" setup-codex >/dev/null 2>&1 || true
  PATH="$tmpdir/bin:$PATH" KIRO_GATEWAY_STATE_FILE="$tmpdir/state" \
    SHELL="/bin/zsh" HOME="$tmpdir" \
    bash "$SCRIPT" remove-codex >/dev/null 2>&1 || true
  if ! grep -q "codex-kiro" "$rc" && ! grep -q "agent-skills-setup kiro-gateway" "$rc"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (residue in rc)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
remove_codex_empties_block_test "remove-codex empties and removes the block"

# status: reports build path (symlinked checkout) and image tag from state
status_build_path_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$tmpdir/.agent-skills-setup"
  local target="$tmpdir/realrepo"; mkdir -p "$target/.git"; ln -s "$target" "$canon"
  local state="$tmpdir/state"; printf 'current=abc1234\n' > "$state"
  local out
  out=$(KIRO_GATEWAY_STATE_FILE="$state" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    bash "$SCRIPT" status 2>&1 || true)
  if echo "$out" | grep -q "Build path: linked" && echo "$out" | grep -q "kiro-gateway:abc1234"; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (out=$out)"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
status_build_path_test "status reports build path and image tag"


# Regression (S1): init on an ABSENT container that builds a DIFFERENT sha must
# rotate the displaced image into 'previous'. cmd_init passed
# `$(read_state previous)` — carrying the stale previous forward and dropping
# the image it just displaced — so a stop+rm+init deploy cycle (the only path
# used in practice, since --env-file binds at create time) never recorded a
# rollback target. cmd_update already does this correctly. Rebuilding the SAME
# sha must NOT rotate, else a no-op re-init would clobber real history.
init_absent_rotates_previous_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"; printf '    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli" "$tmpdir/.local/share/kiro-cli"
  make_docker_git_mocks "$tmpdir" "new999"
  cat > "$tmpdir/bin/security" <<'EOS'
#!/usr/bin/env bash
case "$*" in *"find-generic-password"*"-w"*) echo "test-key-123";; *) exit 0;; esac
EOS
  chmod +x "$tmpdir/bin/security"
  local state="$tmpdir/state"; printf 'current=old111\nprevious=ancient0\n' > "$state"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    KIRO_GATEWAY_STATE_FILE="$state" KIRO_GATEWAY_DIR="" SKIP_HEALTH_PROBE=1 \
    bash "$SCRIPT" init >/dev/null 2>&1 || true
  # displaced old111 becomes previous; stale ancient0 is dropped
  if grep -q "current=new999" "$state" 2>/dev/null \
     && grep -q "previous=old111" "$state" 2>/dev/null; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (state=$(tr '\n' ' ' < "$state" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
init_absent_rotates_previous_test "init rotates displaced sha into previous"

# Guard the other half: a re-init that rebuilds the SAME sha must preserve the
# existing previous rather than setting previous=current (which would make
# rollback a no-op pointing at the running image).
init_absent_same_sha_keeps_previous_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"; printf '    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli" "$tmpdir/.local/share/kiro-cli"
  make_docker_git_mocks "$tmpdir" "same777"
  cat > "$tmpdir/bin/security" <<'EOS'
#!/usr/bin/env bash
case "$*" in *"find-generic-password"*"-w"*) echo "test-key-123";; *) exit 0;; esac
EOS
  chmod +x "$tmpdir/bin/security"
  local state="$tmpdir/state"; printf 'current=same777\nprevious=older22\n' > "$state"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    KIRO_GATEWAY_STATE_FILE="$state" KIRO_GATEWAY_DIR="" SKIP_HEALTH_PROBE=1 \
    bash "$SCRIPT" init >/dev/null 2>&1 || true
  if grep -q "current=same777" "$state" 2>/dev/null \
     && grep -q "previous=older22" "$state" 2>/dev/null; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (state=$(tr '\n' ' ' < "$state" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
init_absent_same_sha_keeps_previous_test "re-init with same sha preserves previous"

langfuse_env_sync_test() {
  local name="$1" mode="$2"; local tmpdir; tmpdir=$(mktemp -d)
  make_mock_bin "$tmpdir"
  cat > "$tmpdir/bin/security" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"find-generic-password"*"-w"*) echo "test-key-123" ;;
  *) exit 0 ;;
esac
MOCK
  chmod +x "$tmpdir/bin/security"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli"
  case "$mode" in
    local)
      mkdir -p "$tmpdir/.pi/agent"
      printf 'LANGFUSE_HOST=http://localhost:3000\nLANGFUSE_PUBLIC_KEY=pk-lf-abc\nLANGFUSE_SECRET_KEY=sk-lf-xyz\n' > "$tmpdir/.pi/agent/langfuse.env"
      ;;
    remote)
      mkdir -p "$tmpdir/.pi/agent"
      printf 'LANGFUSE_HOST=https://langfuse.firstdigital.top\nLANGFUSE_PUBLIC_KEY=pk-lf-abc\nLANGFUSE_SECRET_KEY=sk-lf-xyz\n' > "$tmpdir/.pi/agent/langfuse.env"
      ;;
    absent) : ;;
  esac
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" bash "$SCRIPT" __render_env >/dev/null 2>&1 || true
  local envf="$tmpdir/.env.kiro-gateway"
  local ok=1
  case "$mode" in
    local)
      grep -q '^LANGFUSE_HOST=http://host\.docker\.internal:3000$' "$envf" \
        && grep -q '^LANGFUSE_PUBLIC_KEY=pk-lf-abc$' "$envf" \
        && grep -q '^LANGFUSE_SECRET_KEY=sk-lf-xyz$' "$envf" \
        && grep -q '^LANGFUSE_SKIP_CLIENTS=pi$' "$envf" || ok=0 ;;
    remote)
      grep -q '^LANGFUSE_HOST=https://langfuse\.firstdigital\.top$' "$envf" \
        && grep -q '^LANGFUSE_PUBLIC_KEY=pk-lf-abc$' "$envf" || ok=0 ;;
    absent)
      ! grep -q '^LANGFUSE_' "$envf" || ok=0 ;;
  esac
  if [[ $ok == 1 ]]; then echo "PASS: $name"; PASS=$((PASS+1))
  else echo "FAIL: $name ($(cat "$envf" 2>/dev/null | tr '\n' ' '))"; FAIL=$((FAIL+1)); fi
  rm -rf "$tmpdir"
}
langfuse_env_sync_test "render_env_file propagates local langfuse.env with host.docker.internal" local
langfuse_env_sync_test "render_env_file preserves remote LANGFUSE_HOST verbatim" remote
langfuse_env_sync_test "render_env_file omits LANGFUSE_* when langfuse.env absent" absent

start_container_telemetry_test() {
  local name="$1"; local tmpdir; tmpdir=$(mktemp -d)
  local canon="$tmpdir/.agent-skills-setup/kiro-gateway"
  mkdir -p "$canon/kiro"; printf '    role: Literal["user", "assistant", "system", "developer"]\n' > "$canon/kiro/models_anthropic.py"
  printf 'def _flatten_tool_namespaces(x):\n    return x\n\n\ndef stream():\n    assistant_tool_calls: Dict[int, Dict[str, Any]] = {}\n' > "$canon/kiro/responses_adapter.py"
  mkdir -p "$tmpdir/Library/Application Support/kiro-cli" "$tmpdir/.local/share/kiro-cli"
  make_docker_git_mocks "$tmpdir" "tel123"
  cat > "$tmpdir/bin/docker" <<MOCK
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tmpdir/docker.log"
case "\$1" in
  inspect) echo ""; exit 1 ;;
  *) exit 0 ;;
esac
MOCK
  chmod +x "$tmpdir/bin/docker"
  cat > "$tmpdir/bin/security" <<'EOS'
#!/usr/bin/env bash
case "$*" in *"find-generic-password"*"-w"*) echo "test-key-123";; *) exit 0;; esac
EOS
  chmod +x "$tmpdir/bin/security"
  PATH="$tmpdir/bin:/usr/bin:/bin" HOME="$tmpdir" CANONICAL_DIR="$canon" \
    KIRO_GATEWAY_STATE_FILE="$tmpdir/state" KIRO_GATEWAY_DIR="" SKIP_HEALTH_PROBE=1 \
    bash "$SCRIPT" init >/dev/null 2>&1 || true
  local perm; perm=$(stat -c '%a' "$tmpdir/kiro-gateway-logs" 2>/dev/null || stat -f '%Lp' "$tmpdir/kiro-gateway-logs" 2>/dev/null)
  if grep -q -- '--add-host=host.docker.internal:host-gateway' "$tmpdir/docker.log" 2>/dev/null \
     && [[ "$perm" == "777" ]]; then
    echo "PASS: $name"; PASS=$((PASS+1))
  else
    echo "FAIL: $name (perm=$perm docker=$(cat "$tmpdir/docker.log" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  rm -rf "$tmpdir"
}
start_container_telemetry_test "start_container adds host.docker.internal and writable kiro-gateway-logs"
echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
