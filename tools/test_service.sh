#!/usr/bin/env bash
# Run one service's unit tests in its own virtualenv, exactly as CI does.
#
#   tools/test_service.sh farm-registry        # one service
#   tools/test_service.sh all                  # every Python service
#
# Each service gets only its own requirements, so a missing dependency fails here, not in the image.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="${PYTHON:-python3.12}"
SERVICES=(alert-function farm-analytics farm-registry irrigation-controller
          partition-manager sensor-registry telemetry-ingestion)

run() {
  local svc="$1" dir="$ROOT/services/$1" venv="${VENV_ROOT:-$ROOT/.venvs}/$1"
  echo "=== $svc"
  [ -d "$venv" ] || "$PY" -m venv "$venv"
  "$venv/bin/pip" install -q -r "$dir/requirements.txt" pytest httpx grpcio-tools
  # Services that speak gRPC import code generated from contracts/ (gen/ is git-ignored).
  if grep -qs "gen_protos" "$dir/Dockerfile"; then
    "$venv/bin/python" "$ROOT/tools/gen_protos.py" "$dir/gen" >/dev/null
  fi
  (cd "$dir" && PYTHONPATH="$ROOT/services/web-common" "$venv/bin/python" -m pytest -q)
}

if [ "${1:-all}" = all ]; then
  for s in "${SERVICES[@]}"; do run "$s"; done
else
  run "$1"
fi
