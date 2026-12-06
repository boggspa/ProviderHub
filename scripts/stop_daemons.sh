#!/bin/bash
# Stop detached Provider Hub daemons before replacing an installed app bundle
# (for example before `mv` / `ditto -x` into `/Applications/Provider Hub.app`).
#
# Resolves MISTRAL_BRIDGE_STATE_DIR and MISTRAL_BRIDGE_DEFAULT_PORT from the
# target app's Contents/Info.plist (BridgeStateName / BridgeDefaultPort), the
# same way MistralBridge.swift launches its daemons, unless --state-dir or
# MISTRAL_BRIDGE_STATE_DIR is explicitly set.
#
# By default this passes `--if-idle` to both `chat_host.py` and `gateway_service.py`
# and exits non-zero if either daemon still has active work, so an install never
# overwrites worker files or Resources/python underneath a live run.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
WORKER_DIR="${PROVIDER_HUB_WORKER_DIR:-$REPO_ROOT/Source}"

APP_PATH=""
STATE_DIR="${MISTRAL_BRIDGE_STATE_DIR:-}"
DEFAULT_PORT="${MISTRAL_BRIDGE_DEFAULT_PORT:-}"
ACTION="stop"
IF_IDLE_FLAG="--if-idle"

usage() {
  cat >&2 <<'EOF'
Usage: bash scripts/stop_daemons.sh [options]

Options:
  --app PATH        Target .app bundle whose Info.plist defines BridgeStateName
                    (defaults to /Applications/Provider Hub.app, then repo bundle)
  --state-dir PATH  Explicit state directory (overrides --app / BridgeStateName)
  --status          Read-only status check without stopping any daemon
  --if-idle         Stop daemons only when idle (default)
  --force           Stop daemons even if active work is running
  -h, --help        Show this help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --app)
      [ "$#" -ge 2 ] || { echo "--app requires a path" >&2; exit 2; }
      APP_PATH="$2"; shift 2 ;;
    --app=*)
      APP_PATH="${1#--app=}"; shift ;;
    --state-dir)
      [ "$#" -ge 2 ] || { echo "--state-dir requires a path" >&2; exit 2; }
      STATE_DIR="$2"; shift 2 ;;
    --state-dir=*)
      STATE_DIR="${1#--state-dir=}"; shift ;;
    --status)
      ACTION="status"; shift ;;
    --force)
      IF_IDLE_FLAG=""; shift ;;
    --if-idle)
      IF_IDLE_FLAG="--if-idle"; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      if [ -z "$APP_PATH" ] && [[ "$1" == *.app ]]; then
        APP_PATH="$1"; shift
      else
        echo "Unknown option: $1" >&2
        usage; exit 2
      fi ;;
  esac
done

plist_read() {
  local plist="$1" key="$2"
  /usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null || true
}

if [ -z "$APP_PATH" ]; then
  for candidate in \
    "/Applications/Provider Hub.app" \
    "$REPO_ROOT/Provider Hub.app"; do
    if [ -f "$candidate/Contents/Info.plist" ]; then
      APP_PATH="$candidate"
      break
    fi
  done
fi

if [ -z "$STATE_DIR" ]; then
  if [ -z "$APP_PATH" ] || [ ! -f "$APP_PATH/Contents/Info.plist" ]; then
    echo "Could not locate Contents/Info.plist to resolve BridgeStateName (pass --app PATH or --state-dir PATH)." >&2
    exit 1
  fi
  PLIST="$APP_PATH/Contents/Info.plist"
  STATE_NAME="$(plist_read "$PLIST" "BridgeStateName")"
  if [ -z "$STATE_NAME" ]; then
    STATE_NAME="$(plist_read "$PLIST" "CFBundleDisplayName")"
  fi
  if [ -z "$STATE_NAME" ]; then
    STATE_NAME="$(plist_read "$PLIST" "CFBundleName")"
  fi
  if [ -z "$STATE_NAME" ]; then
    echo "Info.plist at $PLIST does not define BridgeStateName, CFBundleDisplayName, or CFBundleName." >&2
    exit 1
  fi
  STATE_DIR="$HOME/Library/Application Support/$STATE_NAME"
fi

if [ -z "$DEFAULT_PORT" ] && [ -n "$APP_PATH" ] && [ -f "$APP_PATH/Contents/Info.plist" ]; then
  DEFAULT_PORT="$(plist_read "$APP_PATH/Contents/Info.plist" "BridgeDefaultPort")"
fi
DEFAULT_PORT="${DEFAULT_PORT:-11438}"

PYTHON="${PROVIDER_HUB_PYTHON:-}"
if [ -z "$PYTHON" ]; then
  for candidate in \
    ${APP_PATH:+"$APP_PATH/Contents/Resources/python/bin/python3"} \
    "/Applications/Provider Hub.app/Contents/Resources/python/bin/python3" \
    "$REPO_ROOT/Provider Hub.app/Contents/Resources/python/bin/python3" \
    "$(command -v python3 || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      PYTHON="$candidate"
      break
    fi
  done
fi
if [ -z "$PYTHON" ]; then
  echo "Could not find a Python 3 runtime to talk to Provider Hub daemons." >&2
  exit 1
fi

export MISTRAL_BRIDGE_STATE_DIR="$STATE_DIR"
export MISTRAL_BRIDGE_DEFAULT_PORT="$DEFAULT_PORT"
export PYTHONDONTWRITEBYTECODE=1

echo "[stop_daemons] state_dir=$MISTRAL_BRIDGE_STATE_DIR default_port=$MISTRAL_BRIDGE_DEFAULT_PORT" >&2

if [ "$ACTION" = "status" ]; then
  PYTHONPATH="$WORKER_DIR${PYTHONPATH:+:$PYTHONPATH}" \
    "$PYTHON" "$WORKER_DIR/chat_host.py" status || true
  PYTHONPATH="$WORKER_DIR${PYTHONPATH:+:$PYTHONPATH}" \
    "$PYTHON" "$WORKER_DIR/gateway_service.py" status
  exit 0
fi

stop_args=(stop)
if [ -n "$IF_IDLE_FLAG" ]; then
  stop_args+=("$IF_IDLE_FLAG")
fi

PYTHONPATH="$WORKER_DIR${PYTHONPATH:+:$PYTHONPATH}" \
  "$PYTHON" "$WORKER_DIR/chat_host.py" "${stop_args[@]}"
PYTHONPATH="$WORKER_DIR${PYTHONPATH:+:$PYTHONPATH}" \
  "$PYTHON" "$WORKER_DIR/gateway_service.py" "${stop_args[@]}"
