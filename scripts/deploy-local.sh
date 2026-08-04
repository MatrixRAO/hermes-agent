#!/bin/bash
# ============================================================================
# Hermes Agent — local deployment (macOS / Linux)
# ============================================================================
# Idempotent, re-runnable deploy for a cloned repo. Unlike `setup-hermes.sh`
# this script never drops into the interactive wizard, verifies the install
# actually boots before declaring success, and dumps a diagnostic block if any
# step fails so you can see WHY rather than just "failed".
#
#   ./scripts/deploy-local.sh              # full deploy
#   ./scripts/deploy-local.sh --check      # diagnose an existing deploy only
#   ./scripts/deploy-local.sh --reinstall  # wipe venv and rebuild from scratch
#
# Written for bash 3.2 (the /bin/bash macOS ships) — no ${var,,}, no
# associative arrays, no mapfile.
# ============================================================================

set -euo pipefail

GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

VENV_DIR="$REPO_ROOT/venv"
PYTHON_VERSION="3.11"
LINK_DIR="$HOME/.local/bin"
LOG_FILE="$REPO_ROOT/.deploy-local.log"

# uv reads uv.toml / pyproject.toml from ancestor dirs and $HOME; under
# `sudo -u` that resolves to the wrong user's home (upstream #21269).
export UV_NO_CONFIG=1

MODE="deploy"
# bash 3.2 (macOS) treats "$@" as unbound under `set -u` when there are no
# positional params, so guard the loop rather than expanding unconditionally.
while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
        --check)     MODE="check" ;;
        --reinstall) MODE="reinstall" ;;
        -h|--help)
            awk 'NR==1 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg (try --help)" >&2
            exit 2
            ;;
    esac
done

step()  { echo -e "${CYAN}→${NC} $*"; }
ok()    { echo -e "${GREEN}✓${NC} $*"; }
warn()  { echo -e "${YELLOW}⚠${NC} $*"; }
fail()  { echo -e "${RED}✗${NC} $*" >&2; }

# ----------------------------------------------------------------------------
# Diagnostics — printed on any unexpected exit so a failed deploy is actionable
# ----------------------------------------------------------------------------

diagnostics() {
    echo ""
    echo "──────────────── diagnostics ────────────────"
    echo "os            : $(uname -srm 2>/dev/null || echo unknown)"
    echo "shell         : ${SHELL:-unknown}"
    echo "repo          : $REPO_ROOT"
    echo "system python : $(command -v python3 || echo '(none)') $(python3 --version 2>&1 || true)"
    echo "uv            : $(command -v uv || echo '(none)') $(uv --version 2>/dev/null || true)"
    echo "venv python   : $([ -x "$VENV_DIR/bin/python" ] && "$VENV_DIR/bin/python" --version 2>&1 || echo '(missing)')"
    echo "venv hermes   : $([ -x "$VENV_DIR/bin/hermes" ] && echo present || echo '(missing)')"
    echo "hermes on PATH: $(command -v hermes || echo '(not on PATH)')"
    echo "~/.local/bin  : $(echo "$PATH" | tr ':' '\n' | grep -qx "$LINK_DIR" && echo 'on PATH' || echo 'NOT on PATH')"
    echo "disk free     : $(df -h "$REPO_ROOT" 2>/dev/null | tail -1 || true)"
    [ -f "$LOG_FILE" ] && echo "full log      : $LOG_FILE"
    echo "─────────────────────────────────────────────"
}

on_error() {
    local code=$?
    fail "Deploy failed (exit $code) at line ${BASH_LINENO[0]}."
    diagnostics
    if [ -f "$LOG_FILE" ]; then
        echo ""
        echo "Last 30 lines of $LOG_FILE:"
        tail -30 "$LOG_FILE" | sed 's/^/    /'
    fi
    exit "$code"
}
trap on_error ERR

# ----------------------------------------------------------------------------
# 0. Preflight
# ----------------------------------------------------------------------------

echo ""
echo -e "${CYAN}⚕ Hermes Agent — local deploy${NC}"
echo ""

OS_NAME="$(uname -s)"
case "$OS_NAME" in
    Darwin) ok "macOS detected ($(uname -m))" ;;
    Linux)  ok "Linux detected ($(uname -m))" ;;
    *)
        fail "Unsupported platform: $OS_NAME"
        echo "   Native Windows is not supported — install WSL2 and run this inside it."
        exit 1
        ;;
esac

if [ "$OS_NAME" = "Darwin" ] && ! xcode-select -p >/dev/null 2>&1; then
    warn "Xcode Command Line Tools not found — some packages may fail to build."
    echo "   Install with: xcode-select --install"
fi

if [ ! -f "$REPO_ROOT/pyproject.toml" ]; then
    fail "pyproject.toml not found in $REPO_ROOT — run this from inside the hermes-agent clone."
    exit 1
fi

if [ "$MODE" = "check" ]; then
    diagnostics
    if [ -x "$VENV_DIR/bin/hermes" ]; then
        echo ""
        step "Running hermes doctor…"
        "$VENV_DIR/bin/hermes" doctor || true
    else
        warn "No venv yet — run ./scripts/deploy-local.sh to deploy."
    fi
    exit 0
fi

: > "$LOG_FILE"

# ----------------------------------------------------------------------------
# 1. uv
# ----------------------------------------------------------------------------

step "Locating uv…"
UV_CMD=""
if command -v uv >/dev/null 2>&1; then
    UV_CMD="uv"
elif [ -x "$HOME/.local/bin/uv" ]; then
    UV_CMD="$HOME/.local/bin/uv"
elif [ -x "$HOME/.cargo/bin/uv" ]; then
    UV_CMD="$HOME/.cargo/bin/uv"
fi

if [ -z "$UV_CMD" ]; then
    step "Installing uv…"
    if ! curl -LsSf https://astral.sh/uv/install.sh -o "$REPO_ROOT/.uv-install.sh" >>"$LOG_FILE" 2>&1; then
        fail "Could not download the uv installer — check your network / proxy."
        exit 1
    fi
    sh "$REPO_ROOT/.uv-install.sh" >>"$LOG_FILE" 2>&1
    rm -f "$REPO_ROOT/.uv-install.sh"
    if [ -x "$HOME/.local/bin/uv" ]; then
        UV_CMD="$HOME/.local/bin/uv"
    elif [ -x "$HOME/.cargo/bin/uv" ]; then
        UV_CMD="$HOME/.cargo/bin/uv"
    else
        fail "uv installed but binary not found — see $LOG_FILE"
        exit 1
    fi
fi
ok "uv ready ($($UV_CMD --version))"

# ----------------------------------------------------------------------------
# 2. Virtualenv
# ----------------------------------------------------------------------------
# hermes requires Python >= 3.11. macOS ships 3.9, so let uv fetch a managed
# 3.11 rather than failing on the system interpreter.

if [ "$MODE" = "reinstall" ] && [ -d "$VENV_DIR" ]; then
    step "Removing existing venv (--reinstall)…"
    rm -rf "$VENV_DIR"
fi

if [ -x "$VENV_DIR/bin/python" ]; then
    VENV_PY_VER="$("$VENV_DIR/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || echo "0.0")"
    VENV_PY_MAJOR="${VENV_PY_VER%%.*}"
    VENV_PY_MINOR="${VENV_PY_VER##*.}"
    if [ "$VENV_PY_MAJOR" -lt 3 ] || { [ "$VENV_PY_MAJOR" -eq 3 ] && [ "$VENV_PY_MINOR" -lt 11 ]; }; then
        warn "Existing venv runs Python $VENV_PY_VER (< 3.11) — rebuilding it."
        rm -rf "$VENV_DIR"
    else
        ok "Reusing venv (Python $VENV_PY_VER)"
    fi
fi

if [ ! -x "$VENV_DIR/bin/python" ]; then
    step "Creating venv with Python $PYTHON_VERSION (uv downloads it if missing)…"
    $UV_CMD venv "$VENV_DIR" --python "$PYTHON_VERSION" >>"$LOG_FILE" 2>&1
    ok "venv created ($("$VENV_DIR/bin/python" --version))"
fi

# ----------------------------------------------------------------------------
# 3. Dependencies
# ----------------------------------------------------------------------------

step "Installing hermes-agent[all,dev] (this takes a few minutes)…"
VIRTUAL_ENV="$VENV_DIR" $UV_CMD pip install -e ".[all,dev]" >>"$LOG_FILE" 2>&1
ok "Dependencies installed"

# ----------------------------------------------------------------------------
# 4. .env template
# ----------------------------------------------------------------------------
# Note: this repo-local .env is only a template copy. Hermes reads its real
# secrets from ~/.hermes/.env (see `hermes config env-path`).

if [ -f "$REPO_ROOT/.env" ]; then
    ok ".env exists"
elif [ -f "$REPO_ROOT/.env.example" ]; then
    cp "$REPO_ROOT/.env.example" "$REPO_ROOT/.env"
    ok "Created .env from .env.example"
fi

# ----------------------------------------------------------------------------
# 5. hermes command on PATH
# ----------------------------------------------------------------------------
# IMPORTANT: link the venv console script, never the repo-root ./hermes
# wrapper — that one runs under `#!/usr/bin/env python3` (the SYSTEM python)
# and dies with "ModuleNotFoundError: No module named 'dotenv'".

step "Linking hermes into $LINK_DIR…"
mkdir -p "$LINK_DIR"
ln -sf "$VENV_DIR/bin/hermes" "$LINK_DIR/hermes"
ok "Symlinked hermes → $LINK_DIR/hermes"

PATH_LINE='export PATH="$HOME/.local/bin:$PATH"'
PATH_COMMENT='# Added by Hermes Agent deploy-local.sh'
if ! echo "$PATH" | tr ':' '\n' | grep -qx "$LINK_DIR"; then
    LOGIN_SHELL="$(basename "${SHELL:-/bin/bash}")"
    RC_FILE=""
    case "$LOGIN_SHELL" in
        zsh)  RC_FILE="$HOME/.zshrc"; [ -f "$RC_FILE" ] || touch "$RC_FILE" ;;
        bash) if [ -f "$HOME/.bashrc" ]; then RC_FILE="$HOME/.bashrc"; else RC_FILE="$HOME/.bash_profile"; touch "$RC_FILE"; fi ;;
        fish) RC_FILE="$HOME/.config/fish/config.fish"; mkdir -p "$(dirname "$RC_FILE")"; touch "$RC_FILE" ;;
        *)    RC_FILE="$HOME/.profile"; [ -f "$RC_FILE" ] || touch "$RC_FILE" ;;
    esac

    if [ "$LOGIN_SHELL" = "fish" ]; then
        if ! grep -q 'fish_add_path .*\.local/bin' "$RC_FILE" 2>/dev/null; then
            printf '%s\nfish_add_path "$HOME/.local/bin"\n' "$PATH_COMMENT" >> "$RC_FILE"
            ok "Added ~/.local/bin to PATH in $RC_FILE"
        fi
    elif ! grep -qF "$PATH_LINE" "$RC_FILE" 2>/dev/null; then
        printf '%s\n%s\n' "$PATH_COMMENT" "$PATH_LINE" >> "$RC_FILE"
        ok "Added ~/.local/bin to PATH in $RC_FILE"
    fi
    PATH_NEEDS_RELOAD="$RC_FILE"
else
    ok "~/.local/bin already on PATH"
    PATH_NEEDS_RELOAD=""
fi

export PATH="$LINK_DIR:$PATH"

# ----------------------------------------------------------------------------
# 6. Verify it actually boots
# ----------------------------------------------------------------------------

step "Verifying install…"
if ! VERSION_OUT="$("$VENV_DIR/bin/hermes" --version 2>&1)"; then
    fail "hermes is installed but won't start:"
    echo "$VERSION_OUT" | sed 's/^/    /'
    diagnostics
    exit 1
fi
ok "$(echo "$VERSION_OUT" | head -1)"

echo ""
"$VENV_DIR/bin/hermes" doctor || true

# ----------------------------------------------------------------------------
# 7. Next steps
# ----------------------------------------------------------------------------

echo ""
echo -e "${GREEN}Deploy complete.${NC}"
echo ""
if [ -n "$PATH_NEEDS_RELOAD" ]; then
    echo "  1. Reload your shell:   source $PATH_NEEDS_RELOAD"
    echo "  2. Pick a model:        hermes model"
    echo "  3. Start chatting:      hermes"
else
    echo "  1. Pick a model:        hermes model"
    echo "  2. Start chatting:      hermes"
fi
echo ""
echo "  Config:  $(  "$VENV_DIR/bin/hermes" config path     2>/dev/null || echo '~/.hermes/config.yaml')"
echo "  Secrets: $(  "$VENV_DIR/bin/hermes" config env-path 2>/dev/null || echo '~/.hermes/.env')"
echo ""
echo "  Re-diagnose any time with: ./scripts/deploy-local.sh --check"
echo ""
