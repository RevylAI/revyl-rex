#!/bin/sh
# Installs or updates revyl-rex.
#   curl -fsSL https://raw.githubusercontent.com/RevylAI/revyl-rex/main/install.sh | sh
#   sh install.sh                 from a checkout
#   revyl-rex update              later
set -eu

repo="${REVYL_REX_REPO:-https://github.com/RevylAI/revyl-rex.git}"
share="${REVYL_REX_HOME:-$HOME/.local/share/revyl-rex}"
src="$share/src"
bin="${REVYL_REX_BIN:-$HOME/.local/bin}"
config_file="${REX_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/rex/init.lua}"

fail() { echo "revyl-rex: $*" >&2; exit 1; }

from=""
if [ "${1:-}" = "--from" ]; then from="${2:?--from needs a folder}"; fi
here="$(cd "$(dirname "$0")" 2>/dev/null && pwd -P || true)"
if [ -z "$from" ] && [ -n "$here" ] && [ -f "$here/bin/revyl-rex" ] && [ -f "$here/lua/revyl-rex/init.lua" ]; then from="$here"; fi

mkdir -p "$share" "$bin"
if [ -n "$from" ]; then
  from="$(cd "$from" && pwd -P)"
  if [ "$from" != "$(cd "$src" 2>/dev/null && pwd -P || echo none)" ]; then
    rm -rf "$src.new"
    mkdir -p "$src.new"
    (cd "$from" && tar cf - --exclude .build --exclude .git .) | (cd "$src.new" && tar xf -)
    rm -rf "$src" && mv "$src.new" "$src"
  fi
elif [ -d "$src/.git" ]; then
  git -C "$src" pull --ff-only --quiet || fail "could not update $src"
else
  command -v git >/dev/null 2>&1 || fail "git is missing"
  rm -rf "$src"
  git clone --quiet --depth 1 "$repo" "$src" || fail "could not clone $repo"
fi

# The live pane: a small Swift program that plays the device's stream over the Rex pane.
pane_note=""
if [ "$(uname -s)" = Darwin ] && xcrun --find swift >/dev/null 2>&1; then
  echo "Building the live device pane. The first build takes about a minute."
  if out="$(swift build --package-path "$src/pane" -c release 2>&1)"; then
    cp "$src/pane/.build/release/revyl-rex-pane" "$bin/revyl-rex-pane.new" && mv -f "$bin/revyl-rex-pane.new" "$bin/revyl-rex-pane"
  else
    echo "$out" | tail -20 >&2
    pane_note="The live pane did not build, so devices show as terminal graphics."
  fi
else
  pane_note="No Swift toolchain, so devices show as terminal graphics (revyl device view --terminal)."
fi

cp "$src/bin/revyl-rex" "$bin/revyl-rex.new" && chmod +x "$bin/revyl-rex.new" && mv -f "$bin/revyl-rex.new" "$bin/revyl-rex"
# The Lua actions run the copy beside the module; keep it the same.
chmod +x "$src/bin/revyl-rex"
[ -x "$bin/revyl-rex-pane" ] && ln -sf "$bin/revyl-rex-pane" "$src/bin/revyl-rex-pane"

# Edit the init.lua the running Rex server reads, which can differ from $HOME's
# when Rex was started with another HOME.
if [ -z "${REX_CONFIG:-}" ] && command -v rex >/dev/null 2>&1; then
  served="$(rex keymap --json --autostart=false 2>/dev/null | tr -d '\n' | sed -n 's/.*"config": *{[^}]*"path": *"\([^"]*\)".*/\1/p')"
  [ -n "$served" ] && config_file="$served"
fi

rex_note=""
line="dofile(\"$src/lua/revyl-rex/init.lua\").setup{}"
if [ "${REVYL_REX_NO_CONFIG:-}" = 1 ]; then
  rex_note="Skipped Rex config. Load it yourself: $line"
elif [ -d "$(dirname "$config_file")" ] || command -v rex >/dev/null 2>&1; then
  mkdir -p "$(dirname "$config_file")"
  if ! grep -qs 'revyl-rex' "$config_file"; then
    [ -f "$config_file" ] && cp "$config_file" "$config_file.before-revyl-rex"
    printf '\n-- Revyl cloud devices in a pane: Shift-Cmd-R, then I (iPhone), A (Android), M (Mac), D (revyl dev), P (replay), T (Atlas), S (stop).\n%s\n' "$line" >> "$config_file"
    if command -v rex >/dev/null 2>&1 && ! rex config check "$config_file" >/dev/null 2>&1; then
      if [ -f "$config_file.before-revyl-rex" ]; then cp "$config_file.before-revyl-rex" "$config_file"; else rm -f "$config_file"; fi
      fail "adding revyl-rex made $config_file invalid, so it was put back. Add this line yourself: $line"
    fi
    rex_note="Added the Revyl actions to $config_file."
  fi
  command -v rex >/dev/null 2>&1 && rex config reload >/dev/null 2>&1 || true
fi

# The agent skill, for every agent on this Mac.
skill_note=""
targets=""
[ -d "$HOME/.claude" ] && targets="$HOME/.claude/skills"
if [ -d "$HOME/.codex" ] || [ -d "$HOME/.agents" ] || [ -d "$HOME/.pi" ]; then targets="$targets $HOME/.agents/skills"; fi
for dir in $targets; do
  mkdir -p "$dir/revyl-rex"
  cp -R "$src/skills/revyl-rex/." "$dir/revyl-rex/"
  skill_note="$skill_note
Skill: $dir/revyl-rex"
done

echo "Installed $("$bin/revyl-rex" version) to $bin/revyl-rex."
[ -n "$rex_note" ] && echo "$rex_note"
[ -n "$pane_note" ] && echo "$pane_note"
[ -n "$skill_note" ] && echo "$skill_note"
command -v revyl >/dev/null 2>&1 || echo "Install the revyl CLI too: curl -fsSL https://revyl.com/install.sh | sh"
case ":$PATH:" in
  *":$bin:"*) ;;
  *) echo "Add $bin to your PATH to run revyl-rex." ;;
esac
echo
echo "In Rex, press Shift-Cmd-R then I for a cloud iPhone, or tell your agent: run the app on a Revyl cloud iPhone."
echo "Sign in once with 'revyl auth login' (or set REVYL_API_KEY). For Revyl's hosted MCP: revyl-rex mcp claude"
