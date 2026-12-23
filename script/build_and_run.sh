#!/usr/bin/env bash
# Builds the app and runs it from dist/. `make -C swift install` installs it.
set -euo pipefail

MODE="${1:-run}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/dist/iMessage Max.app"
COMPANION="$APP_BUNDLE/Contents/MacOS/iMessageMaxMenu"
case "$MODE" in
  run|--verify|--build-only|--logs|--telemetry|--debug) ;;
  *) echo "usage: $0 [--verify|--build-only|--logs|--telemetry|--debug]" >&2; exit 2 ;;
esac

# Only the copy in dist/. The installed companion and test variants keep running.
pkill -f "$COMPANION" >/dev/null 2>&1 || true
for _ in {1..50}; do
  pgrep -f "$COMPANION" >/dev/null || break
  sleep 0.1
done
if pgrep -f "$COMPANION" >/dev/null; then
  echo "The iMessage Max in dist/ did not quit within 5 s. Quit it, then try again." >&2
  exit 1
fi
"$ROOT_DIR/script/assemble_app.sh" "$APP_BUNDLE" release

case "$MODE" in
  --build-only) echo "Built and signed: $APP_BUNDLE" ;;
  --debug) lldb -- "$COMPANION" ;;
  *)
    /usr/bin/open -n "$APP_BUNDLE"
    if [ "$MODE" = "--verify" ]; then
      sleep 1
      pgrep -f "$COMPANION" >/dev/null
      echo "Running: $APP_BUNDLE"
    fi
    if [ "$MODE" = "--logs" ] || [ "$MODE" = "--telemetry" ]; then
      /usr/bin/log stream --info --style compact --predicate "process == 'iMessageMaxMenu'"
    fi
    ;;
esac
