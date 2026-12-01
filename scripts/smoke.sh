#!/usr/bin/env bash
# Runs the image and checks every tool through the login, the way a browser
# would. Used by CI before an image is tagged; also works locally:
#   bash scripts/smoke.sh ghcr.io/hsinghhira/icetools:latest
set -uo pipefail

IMAGE=${1:?usage: smoke.sh <image>}
NAME=icetools-smoke
B=http://127.0.0.1:8080
JAR=$(mktemp)
fails=0

start() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --privileged \
    -p 8080:8080 -p 8081:8081 -p 8082:8082 \
    -e ICETOOLS_PORT=8080 -e OMNITOOLS_PORT=8081 -e VERT_PORT=8082 \
    "$@" "$IMAGE" >/dev/null
}

wait_for() { # url, seconds, [curl args]
  local url=$1 limit=$2 waited=0
  shift 2
  until curl -fsS -o /dev/null -m 10 "$@" "$url"; do
    [ "$waited" -ge "$limit" ] && return 1
    sleep 5; waited=$((waited + 5))
  done
}

check() { # name, expected code, url, [curl args]
  local name=$1 want=$2 url=$3 got
  shift 3
  got=$(curl -s -o /dev/null -m 30 -w '%{http_code}' "$@" "$url")
  if [ "$got" = "$want" ]; then
    echo "ok    $name ($got)"
  else
    echo "FAIL  $name: wanted $want, got $got ($url)"; fails=$((fails + 1))
  fi
}

# check_page: the page loads AND the first script/stylesheet it links loads
# too (catches a tool built for the wrong sub-path).
check_page() { # name, url
  local name=$1 url=$2 html asset abs
  html=$(curl -s -m 30 -b "$JAR" "$url")
  check "$name page" 200 "$url" -b "$JAR"
  # Quoted or unquoted (minified pages), .js/.mjs/.css only, query allowed.
  asset=$(printf '%s' "$html" | grep -oE "(src|href)=[\"']?[^\"' >]+\.(m?js|css)(\?[^\"' >]*)?([\"' >]|$)" | head -1 | sed -E "s/^(src|href)=[\"']?//; s/[\"' >]$//")
  if [ -z "$asset" ]; then
    echo "FAIL  $name: no script or stylesheet found in the page"; fails=$((fails + 1)); return
  fi
  case $asset in
    http*) abs=$asset ;;
    /*) abs="${url%%://*}://$(printf '%s' "$url" | sed -E 's#^[a-z]+://([^/]+).*#\1#')$asset" ;;
    *) abs="${url%/*}/$asset" ;;
  esac
  check "$name asset $asset" 200 "$abs" -b "$JAR"
}

echo "== start (all tools on)"
start
if ! wait_for "$B/healthz" 180; then
  echo "FAIL  the gateway never answered"; docker logs "$NAME" | tail -100; exit 1
fi

echo "== login gate"
check "dashboard sends to setup" 303 "$B/"
check "tool without a session" 302 "$B/cyberchef/"
check "OmniTools without a session" 302 "http://127.0.0.1:8081/"
check "vertd without a session" 401 "http://127.0.0.1:8082/vertd/api/version"
check "first-run setup" 303 "$B/setup" -c "$JAR" -d 'username=admin&password=smoke-test-pw&confirm=smoke-test-pw'
check "setup is gone" 303 "$B/setup" -d 'username=x&password=another-pw-1&confirm=another-pw-1'
check "dashboard" 200 "$B/" -b "$JAR"

echo "== tools on paths"
check_page "IT-Tools" "$B/it-tools/"
check_page "xtools" "$B/x-tools/"
check_page "CyberChef" "$B/cyberchef/"
check_page "BentoPDF" "$B/bentopdf/"

echo "== tools on their own port"
check_page "OmniTools" "http://127.0.0.1:8081/"
check_page "VERT" "http://127.0.0.1:8082/"
if wait_for "http://127.0.0.1:8082/vertd/api/version" 120 -b "$JAR"; then
  check "vertd" 200 "http://127.0.0.1:8082/vertd/api/version" -b "$JAR"
else
  echo "FAIL  vertd never answered"; fails=$((fails + 1))
fi

echo "== servers"
if wait_for "$B/convertx/" 180 -b "$JAR" -L; then
  check_page "ConvertX" "$B/convertx/"
else
  echo "FAIL  ConvertX never answered"; fails=$((fails + 1))
fi
if wait_for "$B/stirling-pdf/" 420 -b "$JAR" -L; then
  check_page "Stirling-PDF" "$B/stirling-pdf/"
else
  echo "FAIL  Stirling-PDF never answered"; fails=$((fails + 1))
fi

echo "== logs"
docker logs "$NAME" 2>&1 | tail -60
docker stats --no-stream "$NAME" || true

echo "== restart with ConvertX and Stirling-PDF off"
start -e DISABLED_TOOLS=convertx,stirling-pdf
wait_for "$B/healthz" 120 || { echo "FAIL  no gateway after restart"; fails=$((fails + 1)); }
check "setup again" 303 "$B/setup" -c "$JAR" -d 'username=admin&password=smoke-test-pw&confirm=smoke-test-pw'
check "turned-off tool goes to the dashboard" 302 "$B/stirling-pdf/" -b "$JAR"
if docker exec "$NAME" pgrep -f 'java' >/dev/null; then
  echo "FAIL  Stirling-PDF is running although it is off"; fails=$((fails + 1))
else
  echo "ok    Stirling-PDF not started"
fi
docker rm -f "$NAME" >/dev/null

echo
if [ "$fails" -gt 0 ]; then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
