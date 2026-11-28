#!/usr/bin/env bash
# Tests config/statusline-command.sh against how each host feeds stdin.
#
# Antigravity CLI writes the JSON payload but never closes stdin, then kills the
# command on timeout ("signal: killed"), so the status line renders empty. The
# script must return as soon as the JSON object is complete, not wait for EOF.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_DIR/config/statusline-command.sh"

pass=0
fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }

now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
plain() { perl -pe 's/\e\[[0-9;]*m//g'; }
vis_len() { plain | perl -CS -0777 -ne 'print length'; }

PAYLOAD='{"cwd":"/tmp/work","context_window":{"total_input_tokens":1000,"context_window_size":200000}}'

# stdin held open for 3s after the payload, like AGY. Time the reader side only:
# $(...) around the whole pipeline would also wait out the writer's sleep.
tmp_out=$(mktemp)
tmp_time=$(mktemp)
{ printf '%s' "$PAYLOAD"; sleep 3; } | {
  start=$(now)
  COLUMNS=120 bash "$SCRIPT" > "$tmp_out"
  perl -e "printf '%.2f', $(now) - $start" > "$tmp_time"
}
out=$(plain < "$tmp_out")
elapsed=$(cat "$tmp_time")
rm -f "$tmp_out" "$tmp_time"
if perl -e "exit !($elapsed < 1.5)"; then
  ok "returns without waiting for EOF (${elapsed}s)"
else
  bad "returns without waiting for EOF" "took ${elapsed}s"
fi
[[ "$out" == *"work"* && "$out" == *"1% 1k/200k"* ]] \
  && ok "renders cwd and ctx with stdin open" \
  || bad "renders cwd and ctx with stdin open" "$out"

# stdin closed after the payload, like Claude Code
out=$(printf '%s' "$PAYLOAD" | COLUMNS=120 bash "$SCRIPT" | plain)
[[ "$out" == *"work"* && "$out" == *"1% 1k/200k"* ]] \
  && ok "renders cwd and ctx with stdin closed" \
  || bad "renders cwd and ctx with stdin closed" "$out"

# a brace inside a JSON string must not end the read early
out=$( { printf '%s' '{"cwd":"/tmp/a}b","context_window":{"total_input_tokens":1000,"context_window_size":200000}}'; sleep 3; } \
  | COLUMNS=120 bash "$SCRIPT" | plain )
[[ "$out" == *"a}b"* && "$out" == *"1% 1k/200k"* ]] \
  && ok "brace inside a string does not truncate the payload" \
  || bad "brace inside a string does not truncate the payload" "$out"

# terminal_width in payload overrides COLUMNS and sets right padding properly
PAYLOAD_WIDE='{"cwd":"/tmp/work","context_window":{"total_input_tokens":1000,"context_window_size":200000},"terminal_width":200}'
out=$(printf '%s' "$PAYLOAD_WIDE" | COLUMNS=80 bash "$SCRIPT")
visible_len=$(printf '%s' "$out" | vis_len)
[[ "$visible_len" -ge 199 && "$visible_len" -le 200 ]] \
  && ok "payload terminal_width overrides COLUMNS (${visible_len} cols)" \
  || bad "payload terminal_width overrides COLUMNS" "got ${visible_len} cols"

# AGY payload: one adaptive line, fields dropped by priority to fit terminal_width
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
REPO_CWD="$TMP/agent-skills-setup"
mkdir -p "$REPO_CWD"
git -C "$REPO_CWD" init -q
git -C "$REPO_CWD" symbolic-ref HEAD refs/heads/feat-x

agy_payload() {
  jq -nc --arg cwd "$1" --argjson w "$2" '{
    cwd: $cwd, terminal_width: $w,
    model: {display_name: "Gemini 3.8 Flash (High)", effort: "high"},
    context_window: {total_input_tokens: 70000, total_output_tokens: 500,
      context_window_size: 1048576, used_percentage: 7, current_usage: null},
    quota: {"3p-5h": {remaining_fraction: 1}, "gemini-5h": {remaining_fraction: 0.8229455},
      "gemini-weekly": {remaining_fraction: 0.89}}}'
}

raw=$(agy_payload "$REPO_CWD" 160 | bash "$SCRIPT")
out=$(printf '%s' "$raw" | plain)
[[ "$raw" != *$'\n'* ]] && ok "prints a single line" || bad "prints a single line" "newline in output"
for want in "[Gemini 3.8 Flash (High)]" "agent-skills-setup" "git:(feat-x)" "7% 70k/1.0M" "5h 82%"; do
  [[ "$out" == *"$want"* ]] && ok "160 cols shows: $want" || bad "160 cols shows: $want" "$out"
done

for w in 80 60 40; do
  out=$(agy_payload "$REPO_CWD" "$w" | bash "$SCRIPT")
  len=$(printf '%s' "$out" | vis_len)
  [[ "$len" -le "$w" ]] && ok "fits $w cols (${len})" || bad "fits $w cols" "got ${len} cols"
  [[ "$(printf '%s' "$out" | plain)" == *"7%"* ]] && ok "$w cols keeps context percent" || bad "$w cols keeps context percent" "$(printf '%s' "$out" | plain)"
done

out=$(agy_payload "$REPO_CWD" 80 | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 82%"* && "$out" == *"70k/1.0M"* ]] \
  && ok "80 cols keeps quota and tokens" || bad "80 cols keeps quota and tokens" "$out"
out=$(agy_payload "$REPO_CWD" 60 | bash "$SCRIPT" | plain)
[[ "$out" != *"git:("* && "$out" == *"agent-skills-setup"* && "$out" == *"70k/1.0M"* ]] \
  && ok "60 cols drops branch before cwd and tokens" || bad "60 cols drops branch before cwd and tokens" "$out"

# fresh session: zero tokens so far must still show context and quota
FRESH='{"cwd":"/tmp/a","model":{"display_name":"G"},"context_window":{"total_input_tokens":0,"context_window_size":1000000,"used_percentage":0,"current_usage":null},"quota":{"gemini-5h":{"remaining_fraction":0.5}},"terminal_width":80}'
out=$(printf '%s' "$FRESH" | bash "$SCRIPT" | plain)
[[ "$out" == *"0% 0/1.0M"* && "$out" == *"5h 50%"* ]] \
  && ok "zero-token fresh session shows context and quota" \
  || bad "zero-token fresh session shows context and quota" "$out"

# wide characters take two cells: the line must still fit
WIDE='{"cwd":"/tmp/專案目錄測試","model":{"display_name":"模型"},"context_window":{"total_input_tokens":5000,"context_window_size":10000,"used_percentage":50},"terminal_width":30}'
cells=$(printf '%s' "$WIDE" | bash "$SCRIPT" | plain | perl -CS -MEncode -ne 'my $n=0; for (split //) { $n += (/[\x{1100}-\x{115F}\x{2E80}-\x{A4CF}\x{AC00}-\x{D7A3}\x{F900}-\x{FAFF}\x{FE30}-\x{FE6F}\x{FF00}-\x{FF60}]/) ? 2 : 1 } print $n')
[[ "$cells" -le 30 ]] && ok "CJK cwd fits 30 cols (${cells} cells)" || bad "CJK cwd fits 30 cols" "${cells} cells"

# trailing slash and root cwd still name a directory
out=$(printf '%s' '{"cwd":"/tmp/proj/","terminal_width":80}' | bash "$SCRIPT" | plain)
[[ "$out" == *"proj"* ]] && ok "trailing-slash cwd shows its directory" || bad "trailing-slash cwd shows its directory" "[$out]"
out=$(printf '%s' '{"cwd":"/","terminal_width":80}' | bash "$SCRIPT" | plain)
[[ "$out" == *"/"* ]] && ok "root cwd shows /" || bad "root cwd shows /" "[$out]"

# output tokens: shown when above 0, dropped before the token detail when narrow
out=$(agy_payload "$REPO_CWD" 160 | bash "$SCRIPT" | plain)
[[ "$out" == *"out 500"* ]] && ok "160 cols shows output tokens" || bad "160 cols shows output tokens" "$out"
out=$(agy_payload "$REPO_CWD" 60 | bash "$SCRIPT" | plain)
[[ "$out" != *"out "* && "$out" == *"70k/1.0M"* ]] \
  && ok "60 cols drops output tokens before the token detail" || bad "60 cols drops output tokens before the token detail" "$out"
out=$(printf '%s' "$FRESH" | bash "$SCRIPT" | plain)
[[ "$out" != *"out "* ]] && ok "zero output tokens are not shown" || bad "zero output tokens are not shown" "$out"

# a count that rounds up to a million reads 1.0M, not 1000k
NEAR='{"cwd":"/tmp/a","context_window":{"total_input_tokens":999600,"total_output_tokens":999500,"context_window_size":1048576,"used_percentage":95},"terminal_width":120}'
out=$(printf '%s' "$NEAR" | bash "$SCRIPT" | plain)
[[ "$out" != *"1000k"* && "$out" == *"1.0M/1.0M"* && "$out" == *"out 1.0M"* ]] \
  && ok "counts near a million read 1.0M" || bad "counts near a million read 1.0M" "$out"

# the 5h limit shown follows the model's family, not the lowest of all buckets
quota_payload() {
  jq -nc --arg m "$1" --argjson q "$2" '{cwd:"/tmp/a", terminal_width:160, model:{display_name:$m},
    context_window:{total_input_tokens:1000, context_window_size:200000, used_percentage:1}, quota:$q}'
}
Q_BOTH='{"gemini-5h":{"remaining_fraction":0.59},"3p-5h":{"remaining_fraction":0},"gemini-weekly":{"remaining_fraction":0.88}}'
Q_3P_HIGH='{"gemini-5h":{"remaining_fraction":0.1},"3p-5h":{"remaining_fraction":0.8}}'
out=$(quota_payload "Gemini 4 Argon (Medium)" "$Q_BOTH" | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 59%"* ]] && ok "a Gemini model shows gemini-5h, not the lower 3p-5h" || bad "a Gemini model shows gemini-5h, not the lower 3p-5h" "$out"
out=$(quota_payload "Claude Opus 5" "$Q_3P_HIGH" | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 80%"* ]] && ok "a Claude model shows 3p-5h, not the lower gemini-5h" || bad "a Claude model shows 3p-5h, not the lower gemini-5h" "$out"
out=$(quota_payload "GPT-6" "$Q_3P_HIGH" | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 80%"* ]] && ok "a GPT model shows 3p-5h" || bad "a GPT model shows 3p-5h" "$out"
out=$(quota_payload "Mystery Model" "$Q_3P_HIGH" | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 10%"* ]] && ok "an unknown model name shows the lowest 5h bucket" || bad "an unknown model name shows the lowest 5h bucket" "$out"
out=$(quota_payload "Gemini 4 Argon (Medium)" '{"3p-5h":{"remaining_fraction":0.3}}' | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 30%"* ]] && ok "a missing family bucket falls back to the lowest" || bad "a missing family bucket falls back to the lowest" "$out"
out=$(quota_payload "" "$Q_BOTH" | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 0%"* ]] && ok "an empty model name falls back to the lowest" || bad "an empty model name falls back to the lowest" "$out"
out=$(quota_payload "Gemini 4 Argon (Medium)" '{"gemini-5h":"x","3p-5h":null}' | bash "$SCRIPT" | plain)
[[ "$out" == *"1% 1k/200k"* && "$out" != *"5h "* ]] && ok "a malformed quota does not blank the line" || bad "a malformed quota does not blank the line" "$out"

# out-of-range fractions are ignored, so the valid fallback bucket still shows
out=$(quota_payload "Gemini 4 Argon (Medium)" '{"gemini-5h":{"remaining_fraction":-0.5}}' | bash "$SCRIPT" | plain)
[[ "$out" == *"1% 1k/200k"* && "$out" != *"5h "* ]] && ok "a negative remaining_fraction shows no quota" || bad "a negative remaining_fraction shows no quota" "$out"
out=$(quota_payload "Gemini 4 Argon (Medium)" '{"gemini-5h":{"remaining_fraction":1.5},"3p-5h":{"remaining_fraction":0.4}}' | bash "$SCRIPT" | plain)
[[ "$out" == *"5h 40%"* ]] && ok "an over-range own bucket falls back to the valid lowest one" || bad "an over-range own bucket falls back to the valid lowest one" "$out"
out=$(quota_payload "Gemini 4 Argon (Medium)" '{"gemini-5h":{"remaining_fraction":1e999}}' | bash "$SCRIPT" | plain)
[[ "$out" != *"e+"* && "$out" != *"5h "* ]] && ok "an infinite remaining_fraction shows no quota" || bad "an infinite remaining_fraction shows no quota" "$out"

# a model that is not an object must not blank the whole line
out=$(printf '%s' '{"cwd":"/tmp/a","terminal_width":160,"model":"Gemini","context_window":{"total_input_tokens":1000,"context_window_size":200000,"used_percentage":1}}' | bash "$SCRIPT" | plain)
[[ "$out" == *"1% 1k/200k"* ]] && ok "a string model does not blank the line" || bad "a string model does not blank the line" "[$out]"

# install_statusline, each case in its own HOME so real ~/.gemini and ~/.claude
# are never touched.
# fresh AGY install writes the object form; AGY runs it (verified in a live session)
h="$TMP/fresh"; mkdir -p "$h"
res=$( HOME="$h"; export HOME
  # shellcheck source=scripts/_lib.sh
  source "$REPO_DIR/scripts/_lib.sh"
  install_statusline gemini "$REPO_DIR" >/dev/null
  jq -r '.statusLine | "\(.type) \(.command)"' "$h/.gemini/antigravity-cli/settings.json" )
[[ "$res" == "command bash $h/.gemini/antigravity-cli/statusline-command.sh" ]] \
  && ok "gemini fresh install writes command-object statusLine" \
  || bad "gemini fresh install writes command-object statusLine" "$res"
[[ "$(jq '.statusLine | has("stack_with_default")' "$h/.gemini/antigravity-cli/settings.json")" == "false" \
   && "$(jq 'has("stack_with_default")' "$h/.gemini/antigravity-cli/settings.json")" == "false" ]] \
  && ok "gemini fresh install writes no stack_with_default anywhere (absent is off)" \
  || bad "gemini fresh install writes no stack_with_default anywhere (absent is off)" "$(cat "$h/.gemini/antigravity-cli/settings.json")"

# an old install left stack_with_default true at the top level, where AGY ignores it
h="$TMP/legacy"; d="$h/.gemini/antigravity-cli"; mkdir -p "$d"
printf '{"statusLine":{"type":"command","command":"bash %s","enabled":true},"stack_with_default":true,"model":"m"}\n' \
  "$d/statusline-command.sh" > "$d/settings.json"
( HOME="$h"; export HOME
  source "$REPO_DIR/scripts/_lib.sh"
  install_statusline gemini "$REPO_DIR" >/dev/null )
[[ "$(jq '.statusLine | has("stack_with_default")' "$d/settings.json")" == "false" \
   && "$(jq 'has("stack_with_default")' "$d/settings.json")" == "false" \
   && "$(jq -r '.model' "$d/settings.json")" == "m" ]] \
  && ok "an old top-level stack_with_default true is removed" \
  || bad "an old top-level stack_with_default true is removed" "$(cat "$d/settings.json")"

# a nested true left by hand would draw AGY's own line above ours: our statusLine owns the row, so it goes
h="$TMP/nested-true"; d="$h/.gemini/antigravity-cli"; mkdir -p "$d"
printf '{"statusLine":{"type":"command","command":"bash %s","enabled":true,"stack_with_default":true},"model":"m"}\n' \
  "$d/statusline-command.sh" > "$d/settings.json"
( HOME="$h"; export HOME
  source "$REPO_DIR/scripts/_lib.sh"
  install_statusline gemini "$REPO_DIR" >/dev/null )
[[ "$(jq '.statusLine | has("stack_with_default")' "$d/settings.json")" == "false" \
   && "$(jq -r '.model' "$d/settings.json")" == "m" ]] \
  && ok "a nested stack_with_default true is removed on refresh" \
  || bad "a nested stack_with_default true is removed on refresh" "$(cat "$d/settings.json")"

# no jq: the python fallback writes the same shape
h="$TMP/nojq"; d="$h/.gemini/antigravity-cli"; mkdir -p "$d" "$TMP/nojq-bin"
REAL_PY=$(python3 -c 'import sys; print(sys.executable)')
for t in bash cp chmod mkdir dirname grep cat; do p=$(command -v "$t") && ln -sf "$p" "$TMP/nojq-bin/$t"; done
ln -sf "$REAL_PY" "$TMP/nojq-bin/python3"
printf '{"colorScheme":"dark","stack_with_default":true}\n' > "$d/settings.json"
( HOME="$h"; export HOME; PATH="$TMP/nojq-bin"
  source "$REPO_DIR/scripts/_lib.sh"
  install_statusline gemini "$REPO_DIR" >/dev/null 2>&1 )
[[ "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("stack_with_default" in d["statusLine"], "stack_with_default" in d, d["colorScheme"])' "$d/settings.json")" == "False False dark" ]] \
  && ok "python fallback writes no stack_with_default and removes the top-level one" \
  || bad "python fallback writes no stack_with_default and removes the top-level one" "$(cat "$d/settings.json")"

# a foreign AGY statusLine is left alone, including by setup-host.sh
h="$TMP/foreign-agy"; d="$h/.gemini/antigravity-cli"; mkdir -p "$d"
printf '{"statusLine":{"type":"command","command":"node custom.js"},"theme":"dark"}\n' > "$d/settings.json"
before=$(cat "$d/settings.json")
( HOME="$h"; export HOME
  source "$REPO_DIR/scripts/_lib.sh"
  install_statusline gemini "$REPO_DIR" >/dev/null )
[[ "$(cat "$d/settings.json")" == "$before" ]] \
  && ok "install_statusline leaves a foreign AGY statusLine untouched" \
  || bad "install_statusline leaves a foreign AGY statusLine untouched" "$(cat "$d/settings.json")"
# setup-host.sh runs interactively and also touches tmux/MCP: give it a throwaway HOME,
# a PATH with only agy and the basics, and closed stdin so no prompt can wait.
sh_bin="$TMP/sethost-bin"; mkdir -p "$sh_bin"
for t in bash jq cp chmod mkdir dirname basename grep sed cat ls sort tail head tr mv rm date uname env awk; do
  tp=$(command -v "$t") && ln -sf "$tp" "$sh_bin/$t"
done
ln -sf "$REAL_PY" "$sh_bin/python3"
printf '#!/bin/sh\nexit 0\n' > "$sh_bin/agy"; chmod +x "$sh_bin/agy"
sh_out=$( HOME="$h" PATH="$sh_bin" NTFY_URL="https://ntfy.invalid/t" NTFY_TOKEN="x" \
  bash "$REPO_DIR/scripts/setup-host.sh" </dev/null 2>&1 ) || true
[[ "$sh_out" == *"Patching ~/.gemini/antigravity-cli/settings.json"* ]] \
  && ok "setup-host.sh reached the AGY settings step in the test" \
  || bad "setup-host.sh reached the AGY settings step in the test" "$(printf '%s' "$sh_out" | tail -4)"
[[ "$(jq -r '.statusLine.command' "$d/settings.json")" == "node custom.js" \
   && "$(jq -r '.theme' "$d/settings.json")" == "dark" ]] \
  && ok "setup-host.sh leaves a foreign AGY statusLine untouched" \
  || bad "setup-host.sh leaves a foreign AGY statusLine untouched" "$(cat "$d/settings.json")"
[[ "$(jq -r '.clearScrollbackOnResize' "$d/settings.json")" == "false" ]] \
  && ok "setup-host.sh sets clearScrollbackOnResize false with foreign AGY statusLine" \
  || bad "setup-host.sh sets clearScrollbackOnResize false with foreign AGY statusLine" "$(cat "$d/settings.json")"

# setup-host.sh on a fresh HOME creates AGY settings.json with statusLine and clearScrollbackOnResize=false
h_fresh="$TMP/fresh-sethost"; mkdir -p "$h_fresh"
HOME="$h_fresh" PATH="$sh_bin" NTFY_URL="https://ntfy.invalid/t" NTFY_TOKEN="x" \
  bash "$REPO_DIR/scripts/setup-host.sh" </dev/null >/dev/null 2>&1 || true
d_fresh="$h_fresh/.gemini/antigravity-cli"
[[ -f "$d_fresh/settings.json" \
   && "$(jq -r '.clearScrollbackOnResize' "$d_fresh/settings.json")" == "false" \
   && "$(jq -r '.statusLine.command' "$d_fresh/settings.json")" == "bash $d_fresh/statusline-command.sh" ]] \
  && ok "setup-host.sh fresh AGY install sets statusLine and clearScrollbackOnResize false" \
  || bad "setup-host.sh fresh AGY install sets statusLine and clearScrollbackOnResize false" "$(cat "$d_fresh/settings.json" 2>/dev/null || echo missing)"

# setup-host.sh with modern claude-hud (scripts/statusline.mjs) prefers node and drops stty /dev/tty
sh_hud_bin="$TMP/sethost-hud-bin"; mkdir -p "$sh_hud_bin"
for t in bash jq cp chmod mkdir dirname basename grep sed cat ls sort tail head tr mv rm date uname env awk stat mktemp readlink; do
  tp=$(command -v "$t" 2>/dev/null || true) && [[ -n "$tp" ]] && ln -sf "$tp" "$sh_hud_bin/$t"
done
ln -sf "$REAL_PY" "$sh_hud_bin/python3"
for c in agy claude node bun; do
  printf '#!/bin/sh\nexit 0\n' > "$sh_hud_bin/$c"; chmod +x "$sh_hud_bin/$c"
done

h_hud="$TMP/hud-modern"
mkdir -p "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts"
printf 'console.log("hud-0.15.5");\n' > "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs"
chmod 444 "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs"
HOME="$h_hud" PATH="$sh_hud_bin" NTFY_URL="https://ntfy.invalid/t" NTFY_TOKEN="x" \
  bash "$REPO_DIR/scripts/setup-host.sh" </dev/null >/dev/null 2>&1 || true
expected_hud_cmd="'$sh_hud_bin/node' '$h_hud/.claude/plugins/claude-hud/statusline.mjs'"
actual_claude_cmd=$(jq -r '.statusLine.command // ""' "$h_hud/.claude/settings.json" 2>/dev/null || true)
[[ -f "$h_hud/.claude/plugins/claude-hud/statusline.mjs" ]] \
  && cmp -s "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs" "$h_hud/.claude/plugins/claude-hud/statusline.mjs" \
  && ok "setup-host.sh copies scripts/statusline.mjs to claude-hud launcher path" \
  || bad "setup-host.sh copies scripts/statusline.mjs to claude-hud launcher path" "missing or mismatched copy"
[[ "$actual_claude_cmd" == "$expected_hud_cmd" \
   && "$actual_claude_cmd" != *"bun"* \
   && "$actual_claude_cmd" != *"stty"* \
   && "$actual_claude_cmd" != *"/dev/tty"* ]] \
  && ok "setup-host.sh modern claude-hud uses direct node statusline.mjs without stty" \
  || bad "setup-host.sh modern claude-hud uses direct node statusline.mjs without stty" "$actual_claude_cmd"

# Re-running setup-host.sh succeeds even when cached statusline.mjs is 0444
printf 'console.log("hud-0.15.5-updated");\n' > "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs.new"
chmod 444 "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs.new"
mv -f "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs.new" \
  "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs"
rerun_rc=0
HOME="$h_hud" PATH="$sh_hud_bin" NTFY_URL="https://ntfy.invalid/t" NTFY_TOKEN="x" \
  bash "$REPO_DIR/scripts/setup-host.sh" </dev/null >/dev/null 2>&1 || rerun_rc=$?
[[ $rerun_rc -eq 0 ]] \
  && cmp -s "$h_hud/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs" "$h_hud/.claude/plugins/claude-hud/statusline.mjs" \
  && ok "setup-host.sh re-run updates statusline.mjs when source is 0444" \
  || bad "setup-host.sh re-run updates statusline.mjs when source is 0444" "rc=$rerun_rc"

# setup-host.sh migrates legacy stty </dev/tty claude-hud command in AGY settings.json and preserves 0600 mode
h_mig="$TMP/hud-migrate"
mkdir -p "$h_mig/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts" "$h_mig/.gemini/antigravity-cli"
printf 'console.log("hud-0.15.5");\n' > "$h_mig/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs"
printf '{"statusLine":{"type":"command","command":"bash -c '\''cols=$(stty size </dev/tty); exec bun claude-hud'\''","enabled":true},"theme":"dark"}\n' \
  > "$h_mig/.gemini/antigravity-cli/settings.json"
chmod 600 "$h_mig/.gemini/antigravity-cli/settings.json"
HOME="$h_mig" PATH="$sh_hud_bin" NTFY_URL="https://ntfy.invalid/t" NTFY_TOKEN="x" \
  bash "$REPO_DIR/scripts/setup-host.sh" </dev/null >/dev/null 2>&1 || true
expected_mig_cmd="'$sh_hud_bin/node' '$h_mig/.claude/plugins/claude-hud/statusline.mjs'"
actual_mig_cmd=$(jq -r '.statusLine.command // ""' "$h_mig/.gemini/antigravity-cli/settings.json" 2>/dev/null || true)
mig_mode=$(stat -c '%a' "$h_mig/.gemini/antigravity-cli/settings.json" 2>/dev/null || stat -f '%Lp' "$h_mig/.gemini/antigravity-cli/settings.json" 2>/dev/null || true)
[[ "$actual_mig_cmd" == "$expected_mig_cmd" \
   && "$actual_mig_cmd" != *"stty"* \
   && "$actual_mig_cmd" != *"/dev/tty"* \
   && "$(jq -r '.statusLine.enabled' "$h_mig/.gemini/antigravity-cli/settings.json")" == "true" \
   && "$(jq -r '.clearScrollbackOnResize' "$h_mig/.gemini/antigravity-cli/settings.json")" == "false" \
   && "$(jq -r '.theme' "$h_mig/.gemini/antigravity-cli/settings.json")" == "dark" \
   && "$mig_mode" == "600" ]] \
  && ok "setup-host.sh migrates legacy claude-hud AGY statusLine and preserves 0600 mode" \
  || bad "setup-host.sh migrates legacy claude-hud AGY statusLine and preserves 0600 mode" "cmd=$actual_mig_cmd mode=$mig_mode json=$(cat "$h_mig/.gemini/antigravity-cli/settings.json")"

# setup-host.sh migrates symlinked AGY settings.json without breaking symlink or widening 0600 mode
h_sym="$TMP/hud-symlink"
mkdir -p "$h_sym/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts" "$h_sym/.gemini/antigravity-cli" "$h_sym/dotfiles"
printf 'console.log("hud-0.15.5");\n' > "$h_sym/.claude/plugins/cache/claude-hud/claude-hud/0.15.5/scripts/statusline.mjs"
printf '{"statusLine":{"type":"command","command":"bash -c '\''cols=$(stty size </dev/tty); exec bun claude-hud'\''","enabled":true},"theme":"dark"}\n' \
  > "$h_sym/dotfiles/agy-settings.json"
chmod 600 "$h_sym/dotfiles/agy-settings.json"
ln -s "$h_sym/dotfiles/agy-settings.json" "$h_sym/.gemini/antigravity-cli/settings.json"
HOME="$h_sym" PATH="$sh_hud_bin" NTFY_URL="https://ntfy.invalid/t" NTFY_TOKEN="x" \
  bash "$REPO_DIR/scripts/setup-host.sh" </dev/null >/dev/null 2>&1 || true
sym_target_mode=$(stat -c '%a' "$h_sym/dotfiles/agy-settings.json" 2>/dev/null || stat -f '%Lp' "$h_sym/dotfiles/agy-settings.json" 2>/dev/null || true)
sym_cmd=$(jq -r '.statusLine.command // ""' "$h_sym/.gemini/antigravity-cli/settings.json" 2>/dev/null || true)
[[ -L "$h_sym/.gemini/antigravity-cli/settings.json" \
   && "$sym_target_mode" == "600" \
   && "$sym_cmd" == "'$sh_hud_bin/node' '$h_sym/.claude/plugins/claude-hud/statusline.mjs'" ]] \
  && ok "setup-host.sh preserves symlink and 0600 target mode when migrating AGY settings.json" \
  || bad "setup-host.sh preserves symlink and 0600 target mode when migrating AGY settings.json" "is_sym=$(test -L "$h_sym/.gemini/antigravity-cli/settings.json" && echo yes || echo no) mode=$sym_target_mode cmd=$sym_cmd"

# setup-host.sh fallback claude-hud without scripts/statusline.mjs prefers node and drops stty /dev/tty
h_old="$TMP/hud-legacy-plugin"
mkdir -p "$h_old/.claude/plugins/cache/claude-hud/claude-hud/0.3.0/dist"
printf 'console.log("hud-0.3.0");\n' > "$h_old/.claude/plugins/cache/claude-hud/claude-hud/0.3.0/dist/index.js"
HOME="$h_old" PATH="$sh_hud_bin" NTFY_URL="https://ntfy.invalid/t" NTFY_TOKEN="x" \
  bash "$REPO_DIR/scripts/setup-host.sh" </dev/null >/dev/null 2>&1 || true
actual_old_cmd=$(jq -r '.statusLine.command // ""' "$h_old/.claude/settings.json" 2>/dev/null || true)
[[ "$actual_old_cmd" == *"$sh_hud_bin/node"* \
   && "$actual_old_cmd" == *"dist/index.js"* \
   && "$actual_old_cmd" != *"stty"* \
   && "$actual_old_cmd" != *"/dev/tty"* ]] \
  && ok "setup-host.sh fallback claude-hud prefers node without stty /dev/tty" \
  || bad "setup-host.sh fallback claude-hud prefers node without stty /dev/tty" "$actual_old_cmd"

# config/claude-settings-patch.json is valid JSON and sets tui=default
[[ "$(jq -r '.tui' "$REPO_DIR/config/claude-settings-patch.json")" == "default" ]] \
  && ok "claude-settings-patch.json sets tui=default" \
  || bad "claude-settings-patch.json sets tui=default" "$(cat "$REPO_DIR/config/claude-settings-patch.json")"

# settings already point at our script: the stale copy gets refreshed and stack_with_default removed
h="$TMP/stale"; d="$h/.gemini/antigravity-cli"; mkdir -p "$d"
echo "stale" > "$d/statusline-command.sh"
printf '{"statusLine":{"type":"command","command":"bash %s","enabled":true},"colorScheme":"dark"}\n' \
  "$d/statusline-command.sh" > "$d/settings.json"
( HOME="$h"; export HOME
  source "$REPO_DIR/scripts/_lib.sh"
  install_statusline gemini "$REPO_DIR" >/dev/null )
cmp -s "$d/statusline-command.sh" "$REPO_DIR/config/statusline-command.sh" \
  && ok "stale installed script is refreshed" \
  || bad "stale installed script is refreshed" "copy differs from config/statusline-command.sh"
[[ "$(jq '.statusLine | has("stack_with_default")' "$d/settings.json")" == "false" \
   && "$(jq 'has("stack_with_default")' "$d/settings.json")" == "false" \
   && "$(jq -r '.colorScheme' "$d/settings.json")" == "dark" ]] \
  && ok "refresh removes stack_with_default and keeps other keys" \
  || bad "refresh removes stack_with_default and keeps other keys" "$(cat "$d/settings.json")"

# a foreign statusLine (e.g. claude-hud) is left alone and no script is copied
h="$TMP/foreign"; mkdir -p "$h/.claude"
echo '{"statusLine":{"type":"command","command":"node hud.js"}}' > "$h/.claude/settings.json"
before=$(cat "$h/.claude/settings.json")
( HOME="$h"; export HOME
  source "$REPO_DIR/scripts/_lib.sh"
  install_statusline claude "$REPO_DIR" >/dev/null )
[[ "$(cat "$h/.claude/settings.json")" == "$before" && ! -e "$h/.claude/statusline-command.sh" ]] \
  && ok "foreign statusLine is untouched" \
  || bad "foreign statusLine is untouched" "settings or script changed"

echo ""
echo "Results: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
