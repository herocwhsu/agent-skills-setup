#!/usr/bin/env bash
# _lib.sh — shared helpers for install/uninstall/update/setup scripts
# Source this file: source "$(dirname "$0")/_lib.sh"

# Detect OS type
# Returns: darwin | linux | unknown
#
# Supported targets are Linux and macOS, on x86_64 and arm64 alike: nothing here
# fetches an arch-specific binary (GitHub source archives and npm packages only)
# and every external tool is located with `command -v`, never a hardcoded
# prefix, so Apple Silicon's /opt/homebrew and Intel's /usr/local both work.
detect_os() {
  case "$(uname -s)" in
    Darwin) echo "darwin" ;;
    Linux)  echo "linux" ;;
    *)      echo "unknown" ;;
  esac
}

# Abort with a clear message on an unsupported OS, rather than half-installing:
# under Git Bash some helpers would act linux-ish and others would not.
require_supported_os() {
  local os; os=$(detect_os)
  if [[ "$os" == "unknown" ]]; then
    echo "ERROR: unsupported platform '$(uname -s) $(uname -m)'." >&2
    echo "       Supported: Linux and macOS (x86_64 or arm64)." >&2
    echo "       Windows support was removed 2026-08-20 — see README." >&2
    return 1
  fi
  return 0
}

# require_main_checkout <repo_dir>
#   install.sh symlinks local skills to wherever it runs from. Run from a linked
#   worktree or a non-default branch, it points every agent on the host at
#   unmerged skill code, and deleting that worktree later dangles every link.
#   A copy with no .git (e.g. a release tarball) passes: there is no branch to judge.
require_main_checkout() {
  local repo_dir="$1" git_dir common_dir branch default
  git_dir=$(git -C "$repo_dir" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 0
  common_dir=$(git -C "$repo_dir" rev-parse --path-format=absolute --git-common-dir)
  if [[ "$git_dir" != "$common_dir" ]]; then
    echo "ERROR: $repo_dir is a linked git worktree." >&2
    echo "       Installing from it would point every agent at this worktree's skills." >&2
    echo "       Run install.sh from the main checkout, or pass --allow-non-main." >&2
    return 1
  fi
  default=$(git -C "$repo_dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  default="${default#origin/}"
  default="${default:-main}"
  branch=$(git -C "$repo_dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  if [[ "$branch" != "$default" ]]; then
    echo "ERROR: $repo_dir is on '${branch:-detached HEAD}', not '$default'." >&2
    echo "       Installing would point every agent at this branch's skills." >&2
    echo "       Switch to $default, or pass --allow-non-main." >&2
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# skills_runtime_dir <repo_dir>
#   Echo the runtime state dir for <repo_dir>: ~/.<its .skills-repo-id>, or
#   ~/.agent-skills-setup when it ships no marker. Keeps two installed repos
#   from sharing config.sh, installed.txt and a keychain prefix.
#   install.sh needs this BEFORE the runtime lib exists, so it lives here (in
#   the tree-side lib) rather than in lib/lib.sh.
# ---------------------------------------------------------------------------
skills_runtime_dir() {
  local repo_dir="${1:-}" id=""
  if [[ -n "$repo_dir" && -f "$repo_dir/.skills-repo-id" ]]; then
    id=$(head -1 "$repo_dir/.skills-repo-id" | tr -d '[:space:]')
  fi
  echo "$HOME/.${id:-agent-skills-setup}"
}

# record_harness_version <repo_dir>
#   Write <runtime-dir>/harness-version.json: the commit this install came from,
#   so a target repo can tell whether its harness copies match what is installed.
#   Outside a git checkout it records commit null and warns; the install goes on.
record_harness_version() {
  local repo_dir="$1" out commit="" short="" describe="" dirty=false source_dir
  out="$(skills_runtime_dir "$repo_dir")/harness-version.json"
  source_dir=$(cd "$repo_dir" && pwd -P)
  mkdir -p "$(dirname "$out")"
  if commit=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null); then
    short=$(git -C "$repo_dir" rev-parse --short HEAD)
    describe=$(git -C "$repo_dir" describe --tags --always 2>/dev/null || echo "$short")
    git -C "$repo_dir" diff --quiet HEAD -- 2>/dev/null || dirty=true
  else
    commit=""
    echo "  WARN  $repo_dir is not a git checkout; harness version recorded as unknown" >&2
  fi
  python3 - "$out" "$commit" "$short" "$describe" "$dirty" "$source_dir" <<'PY'
import datetime, json, sys
out, commit, short, describe, dirty, source_dir = sys.argv[1:7]
data = {"source_dir": source_dir, "commit": commit or None, "short": short or None, "describe": describe or None,
        "dirty": dirty == "true",
        "installed_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds")}
if not commit:
    data["reason"] = "not a git checkout"
with open(out, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
}

# ---------------------------------------------------------------------------
# _other_skills_runtimes <own_runtime_dir>
#   Echo each other installed repo's runtime dir, one per line. A runtime dir is
#   identified by the .skills-repo-id install_runtime_dir copies into it.
#   Used before removing anything global, which no HOME-scoped reasoning covers.
# ---------------------------------------------------------------------------
_other_skills_runtimes() {
  local own="${1:-}" d base
  for d in "$HOME"/.*; do
    # "$HOME"/.* also matches . and .., and $HOME/.. is the parent directory --
    # a marker anywhere above HOME would then read as a sibling repo and block a
    # legitimate uninstall. Skip them by basename.
    base=${d##*/}
    [[ "$base" == "." || "$base" == ".." ]] && continue
    [[ -d "$d" && -f "$d/.skills-repo-id" ]] || continue
    [[ "$d" == "$own" ]] && continue
    echo "$d"
  done
}

# Download a URL to a file; tries curl then wget
# Usage: download_file <url> <dest>
download_file() {
  local url="$1" dest="$2"
  if command -v curl &>/dev/null; then
    curl -fsSL "$url" -o "$dest"
  elif command -v wget &>/dev/null; then
    wget -q "$url" -O "$dest"
  else
    echo "ERROR: neither curl nor wget found. Install one and retry." >&2
    return 1
  fi
}

# Agent skills directory for a given agent name
# Usage: agent_skills_dir kiro
agent_skills_dir() {
  local agent="$1"
  case "$agent" in
    kiro)    echo "$HOME/.kiro/skills" ;;
    claude)  echo "$HOME/.claude/skills" ;;
    gemini)  echo "$HOME/.gemini/antigravity-cli/skills" ;;
    codex)   echo "${CODEX_HOME:-$HOME/.codex}/skills" ;;
    *)       echo "" ;;
  esac
}

# Prompts this repo once shipped and deleted (feat-104): install and uninstall
# still remove them, since hosts that installed them keep the old copies.
RETIRED_KIRO_PROMPTS="apidog audit create-story-tasks fetch-jira-story intake jira-subtasks jira plan-story release review testing"

# install_kiro_prompts <repo_dir>
#   Copy agents/kiro/prompts/*.md to ~/.kiro/prompts/, substituting <user> with $USER.
#   Idempotent: copies every file in agents/kiro/prompts/, overwriting old versions.
#   A prompt naming a SKILL.md that is not in the global dir (a pack skill, linked
#   only into the repos that list it) is skipped and its old copy removed.
install_kiro_prompts() {
  local repo_dir="$1"
  local src="$repo_dir/agents/kiro/prompts"
  local target="$HOME/.kiro/prompts"
  [[ -d "$src" ]] || return 0
  mkdir -p "$target"
  local count=0 skipped="" retired
  for retired in $RETIRED_KIRO_PROMPTS; do rm -f "$target/$retired.md"; done
  for f in "$src"/*.md; do
    [[ -f "$f" ]] || continue
    local name dest skill missing=0
    name=$(basename "$f")
    dest="$target/$name"
    while IFS= read -r skill; do
      [[ -f "$skill" ]] || missing=1
    done < <(grep -oE '/Users/<user>/\.kiro/skills/[^ ]+/SKILL\.md' "$f" | sed "s|/Users/<user>|$HOME|")
    if [[ $missing -eq 1 ]]; then
      rm -f "$dest"
      skipped="$skipped $name"
      continue
    fi
    sed "s|/Users/<user>|$HOME|g" "$f" > "$dest"
    count=$((count + 1))
  done
  echo "  ✓ kiro prompts ($count files) → $target"
  [[ -z "$skipped" ]] || echo "  kiro prompts skipped (skill not in the global dir):$skipped"
}

# uninstall_kiro_prompts <repo_dir>
#   Remove prompt files this repo installed from ~/.kiro/prompts/.
#   Only removes files that still exist in the repo's agents/kiro/prompts/ dir.
uninstall_kiro_prompts() {
  local repo_dir="$1"
  local src="$repo_dir/agents/kiro/prompts"
  local target="$HOME/.kiro/prompts"
  [[ -d "$src" ]] || return 0
  [[ -d "$target" ]] || return 0
  local count=0 retired
  for retired in $RETIRED_KIRO_PROMPTS; do rm -f "$target/$retired.md"; done
  for f in "$src"/*.md; do
    [[ -f "$f" ]] || continue
    local dest="$target/$(basename "$f")"
    if [[ -f "$dest" ]]; then
      rm "$dest"
      count=$((count + 1))
    fi
  done
  echo "  ✓ removed kiro prompts ($count files)"
}

# install_kiro_agent_config <skills_target_dir>
#   Write ~/.kiro/agents/default.json with the correct name and resource list.
#   Lists every SKILL.md found under the skills dir (symlink-following).
#   Idempotent: overwrites on every install to pick up new/removed groups.
install_kiro_agent_config() {
  local skills_dir="$1"
  local agents_dir="$HOME/.kiro/agents"
  local out="$agents_dir/default.json"
  local steering_entry='    "file://~/.kiro/steering/engineering-rules.md"'

  mkdir -p "$agents_dir"

  # Collect SKILL.md paths under skills_dir (follow symlinks), sort
  local entries=()
  entries+=("$steering_entry")
  while IFS= read -r skill_md; do
    [[ -n "$skill_md" ]] || continue
    local rel="${skill_md/#$HOME/~}"
    entries+=("    \"skill://$rel\"")
  done < <(find -L "$skills_dir" -maxdepth 2 -name "SKILL.md" 2>/dev/null | sort)

  local count="${#entries[@]}"

  # Write JSON without negative array index (bash 3.2 compat)
  {
    echo '{'
    echo '    "name": "kiro_default",'
    echo '    "description": "Default Kiro agent with spec-gated workflow skills.",'
    echo '    "resources": ['
    local i=0
    for entry in "${entries[@]}"; do
      i=$((i + 1))
      if [[ "$i" -eq "$count" ]]; then
        echo "$entry"
      else
        echo "$entry,"
      fi
    done
    echo '    ]'
    echo '}'
  } > "$out"

  python3 -c "import json; json.load(open('$out'))" 2>/dev/null \
    || { echo "  ERROR: generated $out is invalid JSON" >&2; return 1; }

  echo "  ✓ kiro agent config → $out ($count resources)"
}
# Usage: install_skill <skill_src_dir> <skills_target_dir>
# Always a symlink: both supported platforms have them, and a link keeps the
# installed skill tracking the repo instead of going stale as a copy would.
install_skill() {
  local src="$1" target_dir="$2"
  local name path existing
  name=$(basename "$src")
  mkdir -p "$target_dir"
  path="$target_dir/$name"

  # ~/.claude/skills is one flat namespace shared by every installed repo, and a
  # skill name is the only key an agent has -- it has no notion of which repo a
  # skill came from. So print the resolved target on every install: that line is
  # the only place the repo behind a name is visible.
  if [[ -L "$path" ]]; then
    existing=$(readlink "$path")
    if [[ "$existing" != "$src" ]]; then
      # Two repos claiming one name. `ln -sfn` would just overwrite, and the
      # loser's version would vanish with no output at all.
      echo "  WARNING: $name is already installed from another tree -- overwriting" >&2
      echo "      was: $existing" >&2
      echo "      now: $src" >&2
    fi
  elif [[ -e "$path" ]]; then
    # A real dir or file. `ln -sfn` does NOT overwrite it: it creates the link
    # *inside* it ($path/$name) and still exits 0, so the skill never loads and
    # nothing says why. Refuse instead.
    echo "  ERROR: $name exists and is not a symlink -- refusing to install over it" >&2
    echo "      path: $path" >&2
    return 1
  fi

  ln -sfn "$src" "$path"
  echo "  ✓ $name -> $src"
  record_installed "$name"
}

# Remove a single skill from a target skills dir.
# Usage: remove_skill <skill_name> <skills_target_dir> [repo_dir]
#
# A symlink is removed ONLY when it points into <repo_dir>/skills/. With two
# repos installed that share skill names, removing by name alone let one repo's
# uninstall delete the other's live links (we-skills' apidog link, once).
# Provenance is checked the same way prune_dead_skill_links does it.
#
# A real directory carries no provenance (github/pip/npm entries are `cp -r`
# copies, not links), so it is still removed on the caller's word. Two repos
# installing the same upstream skill both claim that name; the content is
# identical and the other repo can reinstall it.
remove_skill() {
  local name="$1" target_dir="$2" repo_dir="${3:-${REPO_DIR:-}}"
  local path="$target_dir/$name" target
  if [[ -L "$path" ]]; then
    if [[ -n "$repo_dir" ]]; then
      target=$(readlink "$path")
      if [[ "$target" != "$repo_dir"/skills/* ]]; then
        echo "  skipped $name — installed from another tree ($target)" >&2
        return 0
      fi
    fi
    rm -f "$path"
    echo "  ✓ removed $name"
  elif [[ -d "$path" ]]; then
    rm -rf "$path"
    echo "  ✓ removed $name"
  fi
}

# ---------------------------------------------------------------------------
# Registry-based install handlers
# ---------------------------------------------------------------------------

# install_python_sdk <repo_dir> <package>
#   Installs or upgrades a Python package into an isolated runtime venv
#   (~/.<repo_id>/venv) to avoid PEP 668 restrictions (Homebrew/Debian) and
#   prevent polluting global/user site-packages.
#   Falls back to pipx or ambient pip if venv creation is unavailable.
install_python_sdk() {
  local repo_dir="${1:-}" pkg="${2:-}"
  local rtdir venv_dir
  rtdir=$(skills_runtime_dir "$repo_dir")
  venv_dir="$rtdir/venv"

  # 1. Preferred: Isolated runtime venv
  if command -v python3 &>/dev/null; then
    if [[ ! -d "$venv_dir" ]]; then
      python3 -m venv "$venv_dir" 2>/dev/null || true
    fi
    if [[ -x "$venv_dir/bin/pip" ]]; then
      if "$venv_dir/bin/pip" install --quiet --upgrade "$pkg" 2>/dev/null; then
        return 0
      fi
    fi
  fi

  # 2. Try pipx if available
  if command -v pipx &>/dev/null; then
    if pipx install --quiet "$pkg" 2>/dev/null || pipx upgrade --quiet "$pkg" 2>/dev/null; then
      return 0
    fi
  fi

  # 3. Fallback to ambient pip/pip3 (for stubbed test environments or legacy hosts)
  local pip_cmd=""
  if command -v pip3 &>/dev/null; then
    pip_cmd="pip3"
  elif command -v pip &>/dev/null; then
    pip_cmd="pip"
  fi
  if [[ -n "$pip_cmd" ]]; then
    "$pip_cmd" install --user --quiet "$pkg" 2>/dev/null || \
    "$pip_cmd" install --quiet --upgrade "$pkg" 2>/dev/null || {
      return 1
    }
    return 0
  fi
  return 1
}

# install_pip_skill <package>
#   Install or upgrade a pip package. Skill files never come from pip.
install_pip_skill() {
  local pkg="$1"
  if install_python_sdk "${REPO_DIR:-}" "$pkg"; then
    echo "  ✓ $pkg (pip package updated)"
  else
    echo "  WARNING: pip install for $pkg failed" >&2
  fi
}

# install_npm_skill <package>
# Globally install an npm package (e.g. @fission-ai/openspec).
# Idempotent: npm install -g upgrades to latest if already present.
install_npm_skill() {
  local pkg="$1"
  if ! command -v npm &>/dev/null; then
    echo "  npm not found — skipping npm install for $pkg" >&2
    echo "    Install Node.js + npm to enable: https://nodejs.org/" >&2
    return 0
  fi
  npm install -g "$pkg" 2>/dev/null || {
    echo "  WARNING: npm install -g $pkg failed (try: sudo npm install -g $pkg)" >&2
    return 0
  }
  echo "  ✓ $pkg (npm package installed/updated)"
}

# install_github_skill <owner/repo[@ref]> <skills-subpath> <target_dir>
#   [@ref] pins to a commit SHA, tag, or branch instead of the mutable default
#   branch. Omit it to track HEAD.
install_github_skill() {
  local repo_ref="$1" subpath="$2" target_dir="$3"
  local repo="${repo_ref%@*}" ref="HEAD"
  [[ "$repo_ref" == *@* ]] && ref="${repo_ref##*@}"
  local reponame="${repo##*/}"
  local zip extract branch_dir
  zip=$(mktemp /tmp/agent-skills-XXXXXX)
  extract=$(mktemp -d /tmp/agent-skills-extract-XXXXXX)

  download_file "https://github.com/${repo}/archive/${ref}.zip" "$zip" || {
    rm -f "$zip"; rm -rf "$extract"; return 1
  }
  unzip -q "$zip" -d "$extract"
  rm -f "$zip"

  branch_dir=$(find "$extract" -maxdepth 1 -type d -name "${reponame}-*" | head -1)
  if [[ -z "$branch_dir" ]]; then
    echo "  ERROR: extracted dir not found for $repo" >&2
    rm -rf "$extract"; return 1
  fi

  local src_dir="${branch_dir}/${subpath}"
  if [[ ! -d "$src_dir" ]]; then
    echo "  ERROR: subpath '$subpath' not found in $repo" >&2
    rm -rf "$extract"; return 1
  fi

  mkdir -p "$target_dir"
  local count=0
  for skill_dir in "$src_dir"/*/; do
    [[ -d "$skill_dir" ]] || continue
    local skill_name
    skill_name=$(basename "$skill_dir")
    # Replace, don't merge. Without this a file deleted upstream survives forever
    # in the installed copy, and the copy only avoided nesting itself inside the
    # old dir because the `*/` glob leaves a trailing slash on $skill_dir -- which
    # BSD and GNU cp do not treat alike.
    rm -rf "${target_dir:?}/${skill_name}"
    cp -r "$skill_dir" "$target_dir/$skill_name"
    record_installed "$skill_name"
    count=$((count + 1))
  done
  rm -rf "$extract"
  echo "  ✓ $repo ($count skills)"
}

# install_github_single_skill <owner/repo[@ref]> <skill-path> <target_dir> [name]
#   Install exactly one skill directory from a GitHub repo (vs.
#   install_github_skill, which installs every dir under the subpath).
#   <skill-path> is the skill dir inside the repo; "." means the repo root
#   itself is the skill. [name] overrides the installed dir name; defaults
#   to basename of <skill-path>, or the repo name when skill-path is ".".
#   [@ref] on the repo pins to a commit SHA, tag, or branch instead of the
#   mutable default branch. Omit it to track HEAD.
install_github_single_skill() {
  local repo_ref="$1" skill_path="$2" target_dir="$3" name="${4:-}"
  local repo="${repo_ref%@*}" ref="HEAD"
  [[ "$repo_ref" == *@* ]] && ref="${repo_ref##*@}"
  local reponame="${repo##*/}"

  if [[ -z "$name" ]]; then
    if [[ "$skill_path" == "." ]]; then
      name="$reponame"
    else
      name=$(basename "$skill_path")
    fi
  fi

  local zip extract branch_dir
  zip=$(mktemp /tmp/agent-skills-XXXXXX)
  extract=$(mktemp -d /tmp/agent-skills-extract-XXXXXX)

  download_file "https://github.com/${repo}/archive/${ref}.zip" "$zip" || {
    rm -f "$zip"; rm -rf "$extract"; return 1
  }
  unzip -q "$zip" -d "$extract"
  rm -f "$zip"

  branch_dir=$(find "$extract" -maxdepth 1 -type d -name "${reponame}-*" | head -1)
  if [[ -z "$branch_dir" ]]; then
    echo "  ERROR: extracted dir not found for $repo" >&2
    rm -rf "$extract"; return 1
  fi

  local src_dir="${branch_dir}/${skill_path}"
  if [[ ! -d "$src_dir" ]]; then
    echo "  ERROR: skill path '$skill_path' not found in $repo" >&2
    rm -rf "$extract"; return 1
  fi
  if [[ ! -f "$src_dir/SKILL.md" ]]; then
    echo "  WARNING: no SKILL.md at '$skill_path' in $repo — installing anyway" >&2
  fi

  mkdir -p "$target_dir"
  rm -rf "${target_dir:?}/${name}"
  cp -r "$src_dir" "$target_dir/$name"
  record_installed "$name"
  rm -rf "$extract"
  echo "  ✓ $repo → $name"
}

# install_claude_plugin <owner/repo> <plugin-name> [marketplace-name]
#   Install a Claude Code plugin via the claude CLI. Claude-Code-only —
#   callers must gate on agent == claude. [marketplace-name] defaults to the
#   repo name; pass it when the repo's marketplace.json declares a different
#   name (e.g. anthropics/skills → anthropic-agent-skills).
install_claude_plugin() {
  local repo="$1" plugin="$2" marketplace="${3:-${1##*/}}"
  if ! command -v claude &>/dev/null; then
    echo "  claude CLI not found — skipping plugin ${plugin}" >&2
    return 0
  fi
  # marketplace add errors when already added — safe to ignore
  claude plugin marketplace add "$repo" >/dev/null 2>&1 || true
  if claude plugin install "${plugin}@${marketplace}" >/dev/null 2>&1; then
    echo "  ✓ ${plugin}@${marketplace} (claude plugin)"
  else
    echo "  WARNING: claude plugin install ${plugin}@${marketplace} failed — install manually via /plugin menu" >&2
  fi
  return 0
}

# is_plugin_opt_in <plugin-name>
#   True if <plugin-name> is present in the caller's PLUGIN_OPT_IN array
#   (populated by install.sh from repeated --with-plugin flags). Used to
#   gate "plugin-optional" registry entries, which are skipped by default.
is_plugin_opt_in() {
  local name="$1" p
  [[ ${#PLUGIN_OPT_IN[@]} -eq 0 ]] && return 1
  for p in "${PLUGIN_OPT_IN[@]}"; do
    [[ "$p" == "$name" ]] && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# prune_dead_skill_links <target_dir> <repo_dir>
#
# Remove symlinks in the agent's skills dir that point into this repo's skills/
# and no longer resolve. Installing is purely additive, and both uninstall.sh
# and the installed.txt manifest are driven from registry.txt, so a skill
# DROPPED from the registry leaves a dangling link that nothing ever cleans:
# after the 561abae regrouping, seven sat in ~/.claude/skills and eight in
# ~/.codex/skills. An agent listing its skills dir sees those names and cannot
# read them.
#
# Deliberately narrow — only broken links whose target is under repo_dir. A
# user's own symlinks, and every real directory, are left alone.
prune_dead_skill_links() {
  local target_dir="$1" repo_dir="$2"
  [[ -d "$target_dir" ]] || return 0
  local link target n=0
  while IFS= read -r -d '' link; do
    # `-xtype l` (GNU find) matches broken symlinks directly, but macOS's
    # BSD find doesn't support -xtype at all — it errors out and the loop
    # silently sees nothing. Enumerate with the portable `-type l` instead
    # and test brokenness ourselves via `-e`, which follows the link.
    [[ -e "$link" ]] && continue
    target=$(readlink "$link")
    [[ "$target" == "$repo_dir"/skills/* ]] || continue
    rm -f "$link"
    echo "  pruned dead link: $(basename "$link") -> $target"
    n=$((n+1))
    # `command find`: Claude Code installs a shell FUNCTION named find that
    # routes through its native binary, and when that binary is broken the
    # wrapper prints an error and returns nothing — silently, with status 0.
    # Exported into a script it would make this prune a no-op that reports
    # success.
  done < <(command find "$target_dir" -maxdepth 1 -type l -print0)
  [[ $n -eq 0 ]] || echo "  ($n dead link(s) removed from $target_dir)"
}

# install_local_skill <skill_name> <repo_dir> <target_dir>
install_local_skill() {
  local name="$1" repo_dir="$2" target_dir="$3"
  local src="${repo_dir}/skills/${name}"
  if [[ ! -d "$src" ]]; then
    echo "  WARNING: local skill '$name' not found at $src" >&2
    return 1
  fi
  install_skill "$src" "$target_dir"
}

# install_local_optional_skill <skill_name> <repo_dir> <target_dir>
#   Like install_local_skill but silently skips when the skill dir is absent.
#   Use for host-specific or optional skills that may not exist on all machines.
install_local_optional_skill() {
  local name="$1" repo_dir="$2" target_dir="$3"
  local src="${repo_dir}/skills/${name}"
  if [[ ! -d "$src" ]]; then
    echo "  skipping optional skill '$name' (not present on this host)" >&2
    return 0
  fi
  install_skill "$src" "$target_dir"
}

# ---------------------------------------------------------------------------
# runtime_files
#   Echo "<repo path> <runtime name>" for each file install_runtime_dir copies.
#   runtime-drift-guard.sh reads the same list, so the two cannot disagree.
# ---------------------------------------------------------------------------
runtime_files() {
  cat <<'EOF'
lib/lib.sh lib.sh
scripts/credentials/_store.sh _store.sh
scripts/outside-agent.sh outside-agent.sh
scripts/outside_agent.py outside_agent.py
scripts/agent-models.json agent-models.json
templates/hooks/global/global-hook.sh hooks/global-hook.sh
templates/hooks/common/agent-hook.sh hooks/agent-hook.sh
templates/hooks/common/sh-check.sh hooks/sh-check.sh
templates/hooks/common/secret-scan.sh hooks/secret-scan.sh
templates/hooks/common/preflight.sh hooks/preflight.sh
skills/cve-audit/assess/lib/aws_eks.py cve-audit/lib/aws_eks.py
skills/cve-audit/assess/lib/collector.py cve-audit/lib/collector.py
skills/cve-audit/assess/lib/evidence.py cve-audit/lib/evidence.py
skills/cve-audit/assess/lib/kube.py cve-audit/lib/kube.py
skills/cve-audit/assess/lib/providers.py cve-audit/lib/providers.py
skills/cve-audit/assess/lib/report.py cve-audit/lib/report.py
skills/cve-audit/assess/lib/safe_runtime.py cve-audit/lib/safe_runtime.py
skills/cve-audit/setup/lib/setup.py cve-audit/setup.py
EOF
}

# ---------------------------------------------------------------------------
# install_runtime_dir <repo_dir>
#   Create the runtime dir and copy runtime files (runtime_files, marker)
#   into it. Idempotent.
# ---------------------------------------------------------------------------
install_runtime_dir() {
  local repo_dir="$1"
  local rtdir src dst
  rtdir=$(skills_runtime_dir "$repo_dir")
  mkdir -p "$rtdir"
  while read -r src dst; do
    mkdir -p "$(dirname "$rtdir/$dst")"
    cp -f "$repo_dir/$src" "$rtdir/$dst"
  done < <(runtime_files)
  # cve-audit keeps its private configuration and per-run evidence beside the
  # collector, and safe_runtime refuses a runtime dir that is not owner-only.
  [[ -d "$rtdir/cve-audit" ]] && chmod 700 "$rtdir/cve-audit"
  # Identity of the tree this runtime was installed from. setup_repo_dir reads it
  # to pick its OWN repo when sibling forks (same shape, different id) are also
  # installed. A tree without one is a *supported* state -- setup_repo_dir falls
  # back to a shape check -- so a missing marker must warn, never abort: an
  # unguarded cp here under `set -e` took the whole install down.
  # Clear a marker left by an earlier install, or the runtime keeps hunting for an
  # identity this tree no longer claims.
  if [[ -f "$repo_dir/.skills-repo-id" ]]; then
    cp -f "$repo_dir/.skills-repo-id" "$rtdir/.skills-repo-id"
  else
    rm -f "$rtdir/.skills-repo-id"
    echo "  WARNING: no .skills-repo-id in $repo_dir -- skills will select their tree by shape" >&2
  fi
  echo "  ✓ runtime → $rtdir"
}

# ---------------------------------------------------------------------------
# record_installed <skill_name>
#   Append a skill name to <runtime-dir>/installed.txt for offline
#   uninstall. No-op if INSTALLED_LIST is unset.
# ---------------------------------------------------------------------------
record_installed() {
  local name="$1"
  # Per agent, for store-packs: the shared list cannot tell which agent's dir a
  # name was installed into.
  if [[ -n "${AGENT_INSTALLED:-}" ]]; then echo "$name" >> "$AGENT_INSTALLED"; fi
  [[ -n "${INSTALLED_LIST:-}" ]] || return 0
  if [[ -f "$INSTALLED_LIST" ]] && grep -Fxq "$name" "$INSTALLED_LIST"; then
    return 0
  fi
  echo "$name" >> "$INSTALLED_LIST"
}

# ---------------------------------------------------------------------------
# Registry-based uninstall handlers
# ---------------------------------------------------------------------------

# uninstall_pip_skill <package>
uninstall_pip_skill() {
  local pkg="$1"
  local other rtdir venv_dir
  rtdir=$(skills_runtime_dir "${REPO_DIR:-}")
  venv_dir="$rtdir/venv"
  other=$(_other_skills_runtimes "$rtdir")
  if [[ -n "$other" ]]; then
    echo "  - $pkg (kept: another skills repo is installed)" >&2
    echo "      $(echo "$other" | tr '\n' ' ')" >&2
    echo "      remove manually with: pip uninstall -y $pkg" >&2
    return 0
  fi

  local uninstalled=0
  if [[ -x "$venv_dir/bin/pip" ]]; then
    if "$venv_dir/bin/pip" uninstall -y --quiet "$pkg" >/dev/null 2>&1; then
      uninstalled=1
    fi
  fi

  local pip_cmd=""
  if command -v pip3 &>/dev/null; then pip_cmd="pip3"
  elif command -v pip &>/dev/null; then pip_cmd="pip"
  fi
  if [[ -n "$pip_cmd" ]]; then
    if "$pip_cmd" uninstall -y "$pkg" >/dev/null 2>&1; then
      uninstalled=1
    fi
  fi

  if [[ $uninstalled -eq 1 ]]; then
    echo "  ✓ $pkg (pip uninstalled)"
  else
    echo "  - $pkg (not installed via pip, or removal failed)" >&2
  fi
}

# uninstall_npm_skill <package>
uninstall_npm_skill() {
  local pkg="$1"
  if ! command -v npm &>/dev/null; then return 0; fi
  # Global packages are NOT scoped to this repo: another installed skills repo may
  # declare the same one (both declare @fission-ai/openspec, which the /opsx:*
  # archive step needs). Removing it would break that repo, so skip and say so --
  # the same "don't delete what isn't unambiguously ours" rule remove_skill follows.
  local other
  other=$(_other_skills_runtimes "$(skills_runtime_dir "${REPO_DIR:-}")")
  if [[ -n "$other" ]]; then
    echo "  - $pkg (kept: another skills repo is installed)" >&2
    echo "      $(echo "$other" | tr '\n' ' ')" >&2
    echo "      remove manually with: npm uninstall -g $pkg" >&2
    return 0
  fi
  if npm uninstall -g "$pkg" >/dev/null 2>&1; then
    echo "  ✓ $pkg (npm uninstalled)"
  else
    echo "  - $pkg (not installed globally, or removal failed)" >&2
  fi
}

# uninstall_github_skill <owner/repo[@ref]> <skills-subpath> <target_dir>
# Reads <runtime-dir>/installed.txt to know which skills to remove.
# Falls back to network re-fetch only if installed.txt is missing.
uninstall_github_skill() {
  local repo_ref="$1" subpath="$2" target_dir="$3"
  local repo="${repo_ref%@*}" ref="HEAD"
  [[ "$repo_ref" == *@* ]] && ref="${repo_ref##*@}"
  local list="$(skills_runtime_dir "${REPO_DIR:-}")/installed.txt"

  if [[ -f "$list" ]]; then
    local count=0
    while IFS= read -r skill_name; do
      [[ -n "$skill_name" ]] || continue
      if [[ -d "$target_dir/$skill_name" || -L "$target_dir/$skill_name" ]]; then
        remove_skill "$skill_name" "$target_dir"
        count=$((count + 1))
      fi
    done < "$list"
    echo "  ✓ $repo ($count skills removed via installed.txt)"
    return 0
  fi

  # No installed.txt: re-fetch the repo to learn which skill names it installs.
  echo "  WARNING: $list missing — falling back to network re-fetch" >&2
  local reponame="${repo##*/}"
  local zip extract branch_dir
  zip=$(mktemp /tmp/agent-skills-XXXXXX)
  extract=$(mktemp -d /tmp/agent-skills-extract-XXXXXX)

  download_file "https://github.com/${repo}/archive/${ref}.zip" "$zip" || {
    echo "  WARNING: could not fetch $repo; skipping uninstall." >&2
    rm -f "$zip"; rm -rf "$extract"; return 0
  }
  unzip -q "$zip" -d "$extract"
  rm -f "$zip"

  branch_dir=$(find "$extract" -maxdepth 1 -type d -name "${reponame}-*" | head -1)
  local src_dir="${branch_dir}/${subpath}"
  local count=0
  if [[ -d "$src_dir" ]]; then
    for skill_dir in "$src_dir"/*/; do
      [[ -d "$skill_dir" ]] || continue
      local skill_name
      skill_name=$(basename "$skill_dir")
      remove_skill "$skill_name" "$target_dir"
      count=$((count + 1))
    done
  fi
  rm -rf "$extract"
  echo "  ✓ $repo ($count skills removed via fallback)"
}

# uninstall_github_single_skill <owner/repo[@ref]> <skill-path> <target_dir> [name]
#   Removes the single skill by its resolved name — no network needed.
uninstall_github_single_skill() {
  local repo_ref="$1" skill_path="$2" target_dir="$3" name="${4:-}"
  local repo="${repo_ref%@*}"
  local reponame="${repo##*/}"
  if [[ -z "$name" ]]; then
    if [[ "$skill_path" == "." ]]; then
      name="$reponame"
    else
      name=$(basename "$skill_path")
    fi
  fi
  remove_skill "$name" "$target_dir"
}

# uninstall_claude_plugin <owner/repo> <plugin-name> [marketplace-name]
uninstall_claude_plugin() {
  local repo="$1" plugin="$2" marketplace="${3:-${1##*/}}"
  command -v claude &>/dev/null || return 0
  claude plugin uninstall "${plugin}@${marketplace}" >/dev/null 2>&1 || true
  echo "  ✓ ${plugin}@${marketplace} (claude plugin removed)"
}

# uninstall_local_skill <skill_name> <target_dir>
uninstall_local_skill() {
  local name="$1" target_dir="$2"
  remove_skill "$name" "$target_dir"
}

# uninstall_local_optional_skill <skill_name> <target_dir>
uninstall_local_optional_skill() {
  local name="$1" target_dir="$2"
  remove_skill "$name" "$target_dir"
}

AGENTS=("kiro" "claude" "gemini" "codex")

# Accept agent via $1 (kiro|claude|gemini|codex|all, or a comma-separated list
# such as "claude,codex"). Prompt only if empty.
# Sets global SELECTED_AGENTS array.
#
# The list form exists because a host can legitimately run more than one agent
# and only one of them was ever kept up to date: install.sh records the choice
# for update.sh to replay, that record held a single token, so on a claude+codex
# host update.sh silently refreshed whichever was installed last and let the
# other rot. Found 2026-08-20 with ~/.codex/skills 11 weeks stale.
select_agents() {
  local choice="${1:-}"

  if [[ -z "$choice" ]]; then
    echo ""
    echo "Which agent(s) to target?"
    echo "  1) Kiro IDE    (~/.kiro/skills/)"
    echo "  2) Claude Code (~/.claude/skills/)"
    echo "  3) Antigravity CLI (~/.gemini/antigravity-cli/skills/)"
    echo "  4) Codex CLI   (~/.codex/skills/)"
    echo "  5) All of the above"
    echo ""
    echo "  (or type a comma-separated list, e.g. claude,codex)"
    echo ""
    read -rp "Choice [1-5 or list]: " input
    # Bare Enter (or EOF) defaults to claude. Anything else is parsed as a
    # literal agent list and validated below, so "claude,codex" works and a
    # typo is rejected instead of becoming claude.
    [[ -n "$input" ]] || input=2
    case "$input" in
      1) choice="kiro" ;;
      2) choice="claude" ;;
      3) choice="gemini" ;;
      4) choice="codex" ;;
      5) choice="all" ;;
      *) choice="$input" ;;
    esac
  fi

  local -a requested=()
  local a seen
  IFS=',' read -ra requested <<< "$choice"

  SELECTED_AGENTS=()
  for a in "${requested[@]}"; do
    a="${a//[[:space:]]/}"
    [[ -n "$a" ]] || continue
    if [[ "$a" == "all" ]]; then
      SELECTED_AGENTS=("${AGENTS[@]}")
      break
    fi
    # Validate against the agent list, so adding an agent needs one edit here.
    printf '%s\n' "${AGENTS[@]}" | grep -qx -- "$a" \
      || { echo "Invalid agent: $a (valid: ${AGENTS[*]}, all)" >&2; exit 1; }
    # De-duplicate: "claude,claude" must not install twice.
    seen=""
    for existing in "${SELECTED_AGENTS[@]:-}"; do
      [[ "$existing" == "$a" ]] && seen=1 && break
    done
    [[ -n "$seen" ]] || SELECTED_AGENTS+=("$a")
  done

  [[ ${#SELECTED_AGENTS[@]} -gt 0 ]] \
    || { echo "No agent selected (got: '$choice')" >&2; exit 1; }
}

# ---------------------------------------------------------------------------
# wire_hook <skill_name> <repo_dir> <agent_name>
#   Merge a skill's hook.json into the agent's settings.json.
# ---------------------------------------------------------------------------
wire_hook() {
  local skill="$1" repo_dir="$2" agent="${3:-claude}"
  local hook_path settings

  # Kiro has no settings.json (hooks live in its IDE hook files). Falling through
  # to Claude's settings.json would wire a second copy of the hook, pointing at
  # ~/.kiro/skills, into every Claude Code prompt.
  if [[ "$agent" == "kiro" ]]; then
    echo "  hooks unsupported on kiro (no settings.json equivalent) — skipped" >&2
    return 0
  fi

  # Flat skills/<skill>/hook.json first, else skills/<group>/<skill>/hook.json.
  if [[ -f "$repo_dir/skills/$skill/hook.json" ]]; then
    hook_path="$repo_dir/skills/$skill/hook.json"
  else
    hook_path=$(find "$repo_dir/skills" -maxdepth 3 -name "hook.json" \
      -path "*/$skill/hook.json" 2>/dev/null | head -1)
  fi

  case "$agent" in
    gemini) settings="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}/hooks.json" ;;
    claude) settings="$HOME/.claude/settings.json" ;;
    codex)  settings="${CODEX_HOME:-$HOME/.codex}/hooks.json" ;;
    *)      echo "  ERROR: no hook settings path known for agent '$agent'" >&2; return 1 ;;
  esac

  if [[ -z "$hook_path" || ! -f "$hook_path" ]]; then
    echo "  ERROR: $skill has no hook.json (searched flat and group layouts)" >&2
    return 1
  fi

  if [[ "$skill" == "polish-input" ]]; then
    # Gemini (Antigravity CLI) talks to google-genai; every other
    # agent goes through the Anthropic client.
    local pkg="anthropic"
    if [[ "$agent" == "gemini" ]]; then
      pkg="google-genai"
    fi

    echo "  Installing required SDK ($pkg)..."
    if ! install_python_sdk "$repo_dir" "$pkg"; then
      echo "  WARNING: install $pkg failed. Hook will fail open." >&2
    fi
  fi

  echo "  Merging $skill hook into $settings..."
  local skills_dir
  skills_dir=$(agent_skills_dir "$agent")
  local tmp_hook
  tmp_hook=$(mktemp /tmp/hook-XXXXXX)
  sed "s|\${AGENT_SKILLS_DIR}|${skills_dir}|g" "$hook_path" > "$tmp_hook"
  python3 "$repo_dir/scripts/_settings_merge.py" --merge "$tmp_hook" "$settings" --agent "$agent" --hook-name "$skill"
  rm -f "$tmp_hook"

  # Clean up obsolete hooks entry from ~/.gemini/antigravity-cli/settings.json if present
  if [[ "$agent" == "gemini" && -f "$HOME/.gemini/antigravity-cli/settings.json" ]]; then
    python3 -c "
import json, sys
p = sys.argv[1]
try:
    with open(p) as f:
        d = json.load(f)
    if 'hooks' in d:
        del d['hooks']
        with open(p, 'w') as f:
            json.dump(d, f, indent=2)
except Exception:
    pass
" "$HOME/.gemini/antigravity-cli/settings.json" 2>/dev/null || true
  fi

  echo "  Hook wired."
}

# ---------------------------------------------------------------------------
# wire_global_hooks <repo_dir> <agent_name> [--merge|--remove]
#   Merge (or remove) the harness's global hooks in the agent's user hook
#   settings: <runtime>/hooks/global-hook.sh on edit, Stop and (claude) session
#   start, shaped per agent by `harness_adapter.py global-wiring`. Kiro has no
#   hook settings and is skipped. Never fails the install.
# ---------------------------------------------------------------------------
wire_global_hooks() {
  local repo_dir="$1" agent="$2" mode="${3:---merge}" settings tmp
  case "$agent" in
    gemini) settings="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}/hooks.json" ;;
    claude) settings="$HOME/.claude/settings.json" ;;
    codex)  settings="${CODEX_HOME:-$HOME/.codex}/hooks.json" ;;
    *)      return 0 ;;
  esac
  [[ "$mode" == --remove && ! -f "$settings" ]] && return 0
  local hooks_dir prune=()
  hooks_dir="$(skills_runtime_dir "$repo_dir")/hooks"
  # This runtime's path only: another installed harness repo wires its own copy.
  [[ "$mode" == --merge ]] && prune=(--prune-marker "$hooks_dir/global-hook.sh")
  tmp=$(mktemp /tmp/hook-XXXXXX)
  if python3 "$repo_dir/scripts/harness_adapter.py" global-wiring --agent "$agent" \
       --hooks-dir "$hooks_dir" > "$tmp" \
     && python3 "$repo_dir/scripts/_settings_merge.py" "$mode" "$tmp" "$settings" \
       --agent "$agent" --hook-name harness-global ${prune[@]+"${prune[@]}"}; then
    echo "  ✓ global hooks ${mode#--} ($agent) → $settings"
  else
    echo "  WARNING: global hooks not ${mode#--}d for $agent" >&2
  fi
  rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# rewire_hooks <repo_dir> <agent_name>
#   Refresh already-wired hook commands whose embedded skills path has drifted.
#   Adds nothing: a hook absent from settings.json (e.g. an agent install.sh
#   never wired it for, such as codex) stays absent. Only a stale path already
#   present is rewritten.
#
#   Exists because a wired command embeds an absolute path. Move or reinstall the
#   skills tree and the command still parses but resolves to nothing, so the hook
#   silently stops firing -- and update.sh, which refreshes the symlinks, had no
#   step that noticed. Idempotent.
# ---------------------------------------------------------------------------
rewire_hooks() {
  local repo_dir="$1" agent="${2:-claude}"
  local settings skills_dir

  case "$agent" in
    gemini) settings="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}/hooks.json" ;;
    claude) settings="$HOME/.claude/settings.json" ;;
    codex)  settings="${CODEX_HOME:-$HOME/.codex}/hooks.json" ;;
    *)      return 0 ;;
  esac

  [[ -f "$settings" ]] || return 0

  skills_dir=$(agent_skills_dir "$agent")
  [[ -n "$skills_dir" ]] || return 0

  local hook_path tmp_hook
  while IFS= read -r hook_path; do
    [[ -n "$hook_path" ]] || continue
    local hname
    hname=$(basename "$(dirname "$hook_path")")
    tmp_hook=$(mktemp /tmp/hook-XXXXXX)
    sed "s|\${AGENT_SKILLS_DIR}|${skills_dir}|g" "$hook_path" > "$tmp_hook"
    python3 "$repo_dir/scripts/_settings_merge.py" --rewire "$tmp_hook" "$settings" \
      --skills-dir "$skills_dir" --agent "$agent" --hook-name "$hname"
    rm -f "$tmp_hook"
  done < <(find "$repo_dir/skills" -maxdepth 3 -name "hook.json" 2>/dev/null)
}

# ---------------------------------------------------------------------------
# install_statusline <agent_name> <repo_dir>
#   Ensure the agent has a statusline configured. If settings.json already has
#   statusLine configured (e.g. claude-hud or custom command), leave it intact.
#   Otherwise, install config/statusline-command.sh and enable it.
# ---------------------------------------------------------------------------
install_statusline() {
  local agent="$1" repo_dir="$2"
  local settings status_script status_cmd

  case "$agent" in
    gemini)
      local dir="$HOME/.gemini/antigravity-cli"
      settings="$dir/settings.json"
      status_script="$dir/statusline-command.sh"
      status_cmd="bash $status_script"
      ;;
    claude)
      local dir="$HOME/.claude"
      settings="$dir/settings.json"
      status_script="$dir/statusline-command.sh"
      status_cmd="bash $status_script"
      ;;
    *) return 0 ;;
  esac

  # If settings.json already has statusLine configured, keep existing configuration.
  # When it points at our own script, still refresh the copy so fixes reach it.
  if [[ -f "$settings" ]] && grep -q '"statusLine"' "$settings" 2>/dev/null; then
    if grep -qF "$status_script" "$settings" 2>/dev/null; then
      cp "$repo_dir/config/statusline-command.sh" "$status_script"
      chmod +x "$status_script"
      if [[ "$agent" == "gemini" ]] && command -v jq &>/dev/null; then
        local merged
        merged=$(jq 'del(.stack_with_default) | del(.statusLine.stack_with_default)' "$settings" 2>/dev/null)
        [[ -n "$merged" ]] && echo "$merged" > "$settings"
      fi
      echo "  ✓ refreshed statusline script for $agent"
    fi
    return 0
  fi

  mkdir -p "$(dirname "$status_script")"
  cp "$repo_dir/config/statusline-command.sh" "$status_script"
  chmod +x "$status_script"

  mkdir -p "$(dirname "$settings")"
  if [[ ! -f "$settings" ]]; then
    if [[ "$agent" == "gemini" ]]; then
      printf '{\n  "statusLine": {\n    "type": "command",\n    "command": "%s",\n    "enabled": true\n  }\n}\n' "$status_cmd" > "$settings"
    else
      printf '{\n  "statusLine": {\n    "type": "command",\n    "command": "%s",\n    "enabled": true\n  }\n}\n' "$status_cmd" > "$settings"
    fi
  elif command -v jq &>/dev/null; then
    local merged
    if [[ "$agent" == "gemini" ]]; then
      merged=$(jq --arg cmd "$status_cmd" '.statusLine = {type: "command", command: $cmd, enabled: true} | del(.stack_with_default)' "$settings" 2>/dev/null)
    else
      merged=$(jq --arg cmd "$status_cmd" '.statusLine = {type: "command", command: $cmd, enabled: true}' "$settings" 2>/dev/null)
    fi
    if [[ -n "$merged" ]]; then
      echo "$merged" > "$settings"
    fi
  elif command -v python3 &>/dev/null; then
    python3 -c "
import json, sys
p = sys.argv[1]
cmd = sys.argv[2]
agent = sys.argv[3]
try:
    with open(p, 'r') as f:
        d = json.load(f)
except Exception:
    d = {}
d['statusLine'] = {'type': 'command', 'command': cmd, 'enabled': True}
if agent == 'gemini':
    d.pop('stack_with_default', None)
with open(p, 'w') as f:
    json.dump(d, f, indent=2)
" "$settings" "$status_cmd" "$agent" 2>/dev/null || true
  fi
  echo "  ✓ configured statusline for $agent"
}

# ---------------------------------------------------------------------------
# unwire_hook <skill_name> <repo_dir> <agent_name>
#   Remove a skill's hook entry from the agent's settings.json. Idempotent.
# ---------------------------------------------------------------------------
unwire_hook() {
  local skill="$1" repo_dir="$2" agent="${3:-claude}"
  local hook_path settings

  # Flat skills/<skill>/hook.json first, else skills/<group>/<skill>/hook.json.
  if [[ -f "$repo_dir/skills/$skill/hook.json" ]]; then
    hook_path="$repo_dir/skills/$skill/hook.json"
  else
    hook_path=$(find "$repo_dir/skills" -maxdepth 3 -name "hook.json" \
      -path "*/$skill/hook.json" 2>/dev/null | head -1)
  fi

  case "$agent" in
    gemini)      settings="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}/hooks.json" ;;
    codex)       settings="${CODEX_HOME:-$HOME/.codex}/hooks.json" ;;
    # kiro stays mapped here so uninstall removes entries older installs wired
    # into Claude's settings.json; wire_hook no longer adds them.
    claude|kiro) settings="$HOME/.claude/settings.json" ;;
    *)           echo "  ERROR: no hook settings path known for agent '$agent'" >&2; return 1 ;;
  esac

  if [[ -z "$hook_path" || ! -f "$hook_path" ]]; then
    echo "  WARNING: $skill has no hook.json; nothing to remove." >&2
    return 0
  fi
  if [[ ! -f "$settings" ]]; then
    echo "  No $settings; nothing to remove."
    return 0
  fi

  echo "  Removing $skill hook from $settings..."
  local skills_dir
  skills_dir=$(agent_skills_dir "$agent")
  local tmp_hook
  tmp_hook=$(mktemp /tmp/hook-XXXXXX)
  sed "s|\${AGENT_SKILLS_DIR}|${skills_dir}|g" "$hook_path" > "$tmp_hook"
  python3 "$repo_dir/scripts/_settings_merge.py" --remove "$tmp_hook" "$settings" --agent "$agent" --hook-name "$skill"
  rm -f "$tmp_hook"
}
