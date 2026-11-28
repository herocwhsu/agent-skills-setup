#!/usr/bin/env bash
# setup-host.sh — configure Claude Code host environment
# Run after install.sh to set up statusline, notifications, MCP, and remote control.
#
# Usage:
#   bash scripts/setup-host.sh                  # interactive
#   bash scripts/setup-host.sh --legacy-statusline   # keep the PS1-style statusline
#   NTFY_URL=https://ntfy.example.com/topic \
#   NTFY_TOKEN=tk_xxx \
#     bash scripts/setup-host.sh               # non-interactive
#
# Statusline: defaults to the claude-hud plugin (context bar, tools, agents,
# todos) when the plugin and a bun/node runtime are present; otherwise — or
# with --legacy-statusline — installs config/statusline-command.sh.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG_DIR="$REPO_DIR/config"
CLAUDE_DIR="$HOME/.claude"
GEMINI_CLI_DIR="$HOME/.gemini/antigravity-cli"

LEGACY_STATUSLINE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --legacy-statusline) LEGACY_STATUSLINE=1; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

# ── colours ────────────────────────────────────────────────────────────────────
green()  { printf '\033[0;32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[0;33m%s\033[0m\n' "$*"; }
bold()   { printf '\033[1m%s\033[0m\n' "$*"; }
step()   { echo; bold "==> $*"; }

# ── checks ─────────────────────────────────────────────────────────────────────
if ! command -v jq &>/dev/null; then
  echo "ERROR: jq is required. Install it first (apt install jq / brew install jq)." >&2
  exit 1
fi
if ! command -v claude &>/dev/null && ! command -v agy &>/dev/null; then
  echo "ERROR: neither claude nor agy CLI found. Install Claude Code or Antigravity first." >&2
  exit 1
fi

# ── 1. statusline ──────────────────────────────────────────────────────────────
# sh_quote <str>
#   POSIX single-quote a string safely in bash 3.2.
sh_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# atomic_write <dest> <mode>
#   Write stdin atomically to <dest> with <mode> permissions, without
#   exposing a world-readable temp file or failing on read-only targets.
atomic_write() {
  local dest="$1" mode="$2"
  (
    umask 077
    tmp=$(mktemp "$(dirname "$dest")/.$(basename "$dest").XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    chmod "$mode" "$tmp"
    cat > "$tmp"
    mv -f "$tmp" "$dest"
    trap - EXIT
  )
}

# hud_statusline_cmd <runtime_path> <source_file> <bun_flags>
#   Fallback statusLine command for older claude-hud installs that lack
#   scripts/statusline.mjs (modern 0.15+ installs invoke statusline.mjs
#   directly without spawning bash or stty </dev/tty). Preserves inherited
#   COLUMNS without touching /dev/tty and resolves the newest plugin version.
hud_statusline_cmd() {
  local runtime="$1" source_file="$2" bun_flags="$3"
  local tpl
  read -r -d '' tpl <<'TPL' || true
bash -c 'cols=${COLUMNS:-}; case "$cols" in ""|*[!0-9]*) cols=120;; esac; export COLUMNS=$(( cols > 4 ? cols - 4 : 1 )); plugin_dir=$(ls -d "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/plugins/cache/*/claude-hud/*/ 2>/dev/null | awk -F/ '"'"'{ print $(NF-1) "\t" $(0) }'"'"' | grep -E '"'"'^[0-9]+\.[0-9]+\.[0-9]+[[:space:]]'"'"' | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -1 | cut -f2-); exec "{RUNTIME_PATH}"{BUN_FLAGS} "${plugin_dir}{SOURCE}"'
TPL
  tpl="${tpl//\{RUNTIME_PATH\}/$runtime}"
  tpl="${tpl//\{SOURCE\}/$source_file}"
  tpl="${tpl//\{BUN_FLAGS\}/$bun_flags}"
  printf '%s' "$tpl"
}

step "Configuring statusline"
mkdir -p "$CLAUDE_DIR"

HUD_STATUSLINE_CMD=""
if [[ $LEGACY_STATUSLINE -eq 0 ]]; then
  HUD_DIR=$(ls -d "$CLAUDE_DIR"/plugins/cache/*/claude-hud/*/ 2>/dev/null | sort -V | tail -1 || true)
  HUD_DIR="${HUD_DIR%/}"
  HUD_RUNTIME=$(command -v node 2>/dev/null || command -v bun 2>/dev/null || true)
  if [[ -n "$HUD_DIR" && -n "$HUD_RUNTIME" ]]; then
    if [[ -f "$HUD_DIR/scripts/statusline.mjs" ]]; then
      HUD_LAUNCHER_DIR="$CLAUDE_DIR/plugins/claude-hud"
      HUD_LAUNCHER="$HUD_LAUNCHER_DIR/statusline.mjs"
      mkdir -p "$HUD_LAUNCHER_DIR"
      atomic_write "$HUD_LAUNCHER" 644 < "$HUD_DIR/scripts/statusline.mjs"
      if [[ "$(basename "$HUD_RUNTIME")" == bun* ]]; then
        HUD_STATUSLINE_CMD="$(sh_quote "$HUD_RUNTIME") --env-file /dev/null $(sh_quote "$HUD_LAUNCHER")"
      else
        HUD_STATUSLINE_CMD="$(sh_quote "$HUD_RUNTIME") $(sh_quote "$HUD_LAUNCHER")"
      fi
    elif [[ "$(basename "$HUD_RUNTIME")" == bun* ]]; then
      # --env-file /dev/null keeps bun from auto-loading project .env files
      HUD_STATUSLINE_CMD=$(hud_statusline_cmd "$HUD_RUNTIME" "src/index.ts" " --env-file /dev/null")
    else
      HUD_STATUSLINE_CMD=$(hud_statusline_cmd "$HUD_RUNTIME" "dist/index.js" "")
    fi
    green "  ✓ claude-hud statusline (runtime: $HUD_RUNTIME)"
  else
    yellow "  ⚠ claude-hud plugin or bun/node runtime not found — falling back to legacy statusline"
    yellow "    (install: claude plugin install claude-hud@claude-hud + Node 18+)"
  fi
fi

if [[ -z "$HUD_STATUSLINE_CMD" ]]; then
  if command -v claude &>/dev/null || [ -d "$CLAUDE_DIR" ]; then
    cp "$CONFIG_DIR/statusline-command.sh" "$CLAUDE_DIR/statusline-command.sh"
    chmod +x "$CLAUDE_DIR/statusline-command.sh"
    green "  ✓ $CLAUDE_DIR/statusline-command.sh (legacy PS1-style)"
  fi
  if command -v agy &>/dev/null || [ -d "$GEMINI_CLI_DIR" ]; then
    mkdir -p "$GEMINI_CLI_DIR"
    cp "$CONFIG_DIR/statusline-command.sh" "$GEMINI_CLI_DIR/statusline-command.sh"
    chmod +x "$GEMINI_CLI_DIR/statusline-command.sh"
    green "  ✓ $GEMINI_CLI_DIR/statusline-command.sh (legacy PS1-style)"
  fi
fi

# ── 2. notify.sh ──────────────────────────────────────────────────────────────
step "Configuring notification hook"

if [ -z "${NTFY_URL:-}" ]; then
  echo "  ntfy push notifications (leave blank to skip):"
  read -r -p "  ntfy topic URL (e.g. https://ntfy.example.com/claude-code): " NTFY_URL
fi
if [ -n "$NTFY_URL" ] && [ -z "${NTFY_TOKEN:-}" ]; then
  read -r -p "  ntfy token: " NTFY_TOKEN
fi

# Write notify.sh with substituted values (or pass-through env vars if blank)
sed \
  -e "s|NTFY_URL:-}|NTFY_URL:-${NTFY_URL:-}}|" \
  -e "s|NTFY_TOKEN:-}|NTFY_TOKEN:-${NTFY_TOKEN:-}}|" \
  "$CONFIG_DIR/notify.sh" > "$CLAUDE_DIR/notify.sh"
chmod +x "$CLAUDE_DIR/notify.sh"

if [ -n "${NTFY_URL:-}" ]; then
  green "  ✓ $CLAUDE_DIR/notify.sh (url: $NTFY_URL)"
else
  yellow "  ⚠ notify.sh installed without credentials — push disabled until NTFY_URL/NTFY_TOKEN are set"
fi

# ── 3. Claude settings ─────────────────────────────────────────────────────────
if command -v claude &>/dev/null || [ -d "$CLAUDE_DIR" ]; then
  step "Patching ~/.claude/settings.json"
  SETTINGS="$CLAUDE_DIR/settings.json"

  if [ -f "$SETTINGS" ]; then
    # Merge patch into existing settings (patch wins on conflicts)
    MERGED=$(jq -s '.[0] * .[1]' "$SETTINGS" "$CONFIG_DIR/claude-settings-patch.json")
    echo "$MERGED" > "$SETTINGS"
    green "  ✓ merged into existing settings.json"
  else
    cp "$CONFIG_DIR/claude-settings-patch.json" "$SETTINGS"
    green "  ✓ created settings.json"
  fi

  # The patch points statusLine at the legacy script; override when using claude-hud
  if [ -n "$HUD_STATUSLINE_CMD" ]; then
    MERGED=$(jq --arg cmd "$HUD_STATUSLINE_CMD" '.statusLine = {type: "command", command: $cmd}' "$SETTINGS")
    echo "$MERGED" > "$SETTINGS"
    green "  ✓ statusLine → claude-hud"

    # Configure claude-hud to show token usage alongside percentage
    HUD_CFG="$CLAUDE_DIR/claude-hud.json"
    if [ -f "$HUD_CFG" ]; then
      MERGED=$(jq '.display = ((.display // {}) * {"contextValue": "both", "showSessionTokens": true})' "$HUD_CFG")
      echo "$MERGED" > "$HUD_CFG"
      green "  ✓ claude-hud token usage enabled in $HUD_CFG"
    else
      jq -n '{display: {contextValue: "both", showSessionTokens: true}}' > "$HUD_CFG"
      green "  ✓ created $HUD_CFG (token usage enabled)"
    fi
  fi
fi

# ── Antigravity CLI settings ──────────────────────────────────────────────────
if command -v agy &>/dev/null || [ -d "$GEMINI_CLI_DIR" ]; then
  step "Patching ~/.gemini/antigravity-cli/settings.json"
  mkdir -p "$GEMINI_CLI_DIR"
  AGY_SETTINGS="$GEMINI_CLI_DIR/settings.json"
  AGY_STATUS_CMD="bash $GEMINI_CLI_DIR/statusline-command.sh"

  if [ -f "$AGY_SETTINGS" ]; then
    if jq -e '.statusLine != null and ((.statusLine.command // "") | contains("antigravity-cli/statusline-command.sh") | not)' "$AGY_SETTINGS" >/dev/null 2>&1; then
      if [[ -n "$HUD_STATUSLINE_CMD" ]] && jq -e '(.statusLine.command // "") | (contains("claude-hud") and contains("/dev/tty"))' "$AGY_SETTINGS" >/dev/null 2>&1; then
        MERGED=$(jq --arg cmd "$HUD_STATUSLINE_CMD" '.statusLine = ((.statusLine // {}) + {type: "command", command: $cmd}) | .clearScrollbackOnResize = false' "$AGY_SETTINGS")
        agy_target="$AGY_SETTINGS"
        if [ -L "$AGY_SETTINGS" ]; then
          agy_target=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$AGY_SETTINGS" 2>/dev/null || readlink -f "$AGY_SETTINGS" 2>/dev/null || printf '%s' "$AGY_SETTINGS")
        fi
        mode=$(stat -L -c '%a' "$agy_target" 2>/dev/null || stat -L -f '%Lp' "$agy_target" 2>/dev/null || echo 600)
        [[ "$mode" =~ ^[0-7]{3,4}$ ]] || mode=600
        printf '%s\n' "$MERGED" | atomic_write "$agy_target" "$mode"
        green "  ✓ migrated legacy claude-hud statusLine and merged clearScrollbackOnResize=false into $AGY_SETTINGS"
      else
        yellow "  ⚠ $AGY_SETTINGS has its own statusLine — statusLine left unchanged"
        MERGED=$(jq '.clearScrollbackOnResize = false' "$AGY_SETTINGS")
        echo "$MERGED" > "$AGY_SETTINGS"
        green "  ✓ clearScrollbackOnResize=false merged into $AGY_SETTINGS"
      fi
    else
      MERGED=$(jq --arg cmd "$AGY_STATUS_CMD" '.statusLine = {type: "command", command: $cmd, enabled: true} | .clearScrollbackOnResize = false | del(.stack_with_default)' "$AGY_SETTINGS")
      echo "$MERGED" > "$AGY_SETTINGS"
      green "  ✓ statusLine and clearScrollbackOnResize=false merged into $AGY_SETTINGS"
    fi
  else
    jq -n --arg cmd "$AGY_STATUS_CMD" '{statusLine: {type: "command", command: $cmd, enabled: true}, clearScrollbackOnResize: false}' > "$AGY_SETTINGS"
    green "  ✓ created $AGY_SETTINGS with statusLine and clearScrollbackOnResize=false"
  fi
fi

# ── 4. Playwright MCP ─────────────────────────────────────────────────────────
if command -v claude &>/dev/null; then
  step "Registering Playwright MCP server"
  if claude mcp list 2>/dev/null | grep -q "playwright"; then
    yellow "  ⚠ playwright MCP already registered — skipping"
  else
    claude mcp add playwright --scope user -- npx @playwright/mcp@latest --headless
    green "  ✓ playwright MCP registered (headless)"
  fi
fi

# ── 5. tmux ───────────────────────────────────────────────────────────────────
step "Configuring tmux"
TMUX_CONF="$HOME/.tmux.conf"
bash "$REPO_DIR/scripts/setup-tmux-conf.sh"
green "  ✓ $TMUX_CONF (mouse on, smooth scroll, vi-copy yank)"

# ── done ──────────────────────────────────────────────────────────────────────
echo
bold "Done. What was configured:"
if [ -n "$HUD_STATUSLINE_CMD" ]; then
  echo "  statusline                       — claude-hud (token usage, context bar, tools, agents, todos)"
else
  echo "  statusline-command.sh            — PS1-style statusline with context usage"
fi
if [ -f "$CLAUDE_DIR/notify.sh" ]; then
  echo "  ~/.claude/notify.sh              — ntfy push on Claude notifications"
fi
if [ -f "$CLAUDE_DIR/settings.json" ]; then
  echo "  ~/.claude/settings.json          — hooks, remote control, statusline, theme, tui: default"
fi
if [ -d "$GEMINI_CLI_DIR" ] || command -v agy &>/dev/null; then
  echo "  ~/.gemini/antigravity-cli/settings.json — statusline, clearScrollbackOnResize: false"
fi
if command -v claude &>/dev/null; then
  echo "  Playwright MCP                   — live browser debugging via claude mcp"
fi
echo "  ~/.tmux.conf                     — mouse mode, smooth scroll, vi-copy yank"
echo
echo "Restart Claude Code / Antigravity CLI to apply all changes."
if [ -n "${NTFY_URL:-}" ]; then
  echo
  echo "To receive push notifications, subscribe to: $NTFY_URL"
  echo "(use the ntfy app on iOS/Android)"
fi
