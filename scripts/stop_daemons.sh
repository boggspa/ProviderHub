#!/bin/bash
# Stop detached Provider Hub daemons before replacing an installed app bundle
# (for example before running `ditto 'Provider Hub.app' '/Applications/Provider Hub.app'`).
#
# By default this passes `--if-idle` to both `chat_host.py` and `gateway_service.py`
# and exits non-zero if either daemon still has active work, so an install never
# overwrites worker files underneath a live run. Pass `--force` to stop active
# daemons explicitly.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
WORKER_DIR="${PROVIDER_HUB_WORKER_DIR:-$REPO_ROOT/Source}"

IF_IDLE_FLAG="--if-idle"
for arg in "$@"; do
  case "$arg" in
    --force) IF_IDLE_FLAG="" ;;
    --if-idle) IF_IDLE_FLAG="--if-idle" ;;
    -h|--help)
      echo "Usage: bash scripts/stop_daemons.sh [--if-idle | --force]" >&2
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: bash scripts/stop_daemons.sh [--if-idle | --force]" >&2
      exit 2
      ;;
  esac
done

PYTHON="${PROVIDER_HUB_PYTHON:-}"
if [ -z "$PYTHON" ]; then
  for candidate in \
    "$REPO_ROOT/Provider Hub.app/Contents/Resources/python/bin/python3" \
    "/Applications/Provider Hub.app/Contents/Resources/python/bin/python3" \
    "$(command -v python3 || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      PYTHON="$candidate"
      break
    fi
  done
fi
if [ -z "$PYTHON" ]; then
  echo "Could not find a Python 3 runtime to stop Provider Hub daemons." >&2
  exit 1
fi

stop_args=(stop)
if [ -n "$IF_IDLE_FLAG" ]; then
  stop_args+=("$IF_IDLE_FLAG")
fi

PYTHONPATH="$WORKER_DIR${PYTHONPATH:+:$PYTHONPATH}" \
  "$PYTHON" "$WORKER_DIR/chat_host.py" "${stop_args[@]}"
PYTHONPATH="$WORKER_DIR${PYTHONPATH:+:$PYTHONPATH}" \
  "$PYTHON" "$WORKER_DIR/gateway_service.py" "${stop_args[@]}"
