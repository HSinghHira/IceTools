#!/usr/bin/env bash
# Runs the image and checks every tool through HTTPS and the login, the way
# a browser would. Used by CI before an image is tagged; also works locally:
#   bash scripts/smoke.sh ghcr.io/hsinghhira/icetools:latest
set -uo pipefail

IMAGE=${1:?usage: smoke.sh <image>}
NAME=icetools-smoke
B=https://127.0.0.1:8443
O=https://127.0.0.1:8444
V=https://127.0.0.1:8445
JAR=$(mktemp)
CA=$(mktemp)
fails=0

start() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --privileged \
    -p 8443:8443 -p 8444:8444 -p 8445:8445 \
    -e ICETOOLS_PORT=8443 -e OMNITOOLS_PORT=8444 -e VERT_PORT=8445 \
    -e ICETOOLS_ADDRESS=127.0.0.1 \
    "$@" "$IMAGE" >/dev/null
}

# -k: the certificate comes from IceTools' own authority; one check below
# verifies it properly against /ca.crt.
wait_for() { # url, seconds, [curl args]
  local url=$1 limit=$2 waited=0
  shift 2
  until curl -kfsS -o /dev/null -m 10 "$@" "$url"; do
    [ "$waited" -ge "$limit" ] && return 1
    sleep 5; waited=$((waited + 5))
  done
}

pass() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }

check() { # name, expected code, url, [curl args]
  local name=$1 want=$2 url=$3 got
  shift 3
  got=$(curl -k -s -o /dev/null -m 30 -w '%{http_code}' "$@" "$url")
  if [ "$got" = "$want" ]; then pass "$name ($got)"; else fail "$name: wanted $want, got $got ($url)"; fi
}

# check_page: the page loads AND the first script/stylesheet it links loads
# too (catches a tool built for the wrong sub-path).
check_page() { # name, url
  local name=$1 url=$2 html asset abs
  html=$(curl -k -s -m 30 -b "$JAR" "$url")
  check "$name page" 200 "$url" -b "$JAR"
  # Quoted or unquoted (minified pages), .js/.mjs/.css only, query allowed.
  asset=$(printf '%s' "$html" | grep -oE "(src|href)=[\"']?[^\"' >]+\.(m?js|css)(\?[^\"' >]*)?([\"' >]|$)" | head -1 | sed -E "s/^(src|href)=[\"']?//; s/[\"' >]$//")
  if [ -z "$asset" ]; then
    fail "$name: no script or stylesheet found in the page"; return
  fi
  case $asset in
    http*) abs=$asset ;;
    /*) abs="${url%%://*}://$(printf '%s' "$url" | sed -E 's#^[a-z]+://([^/]+).*#\1#')$asset" ;;
    *) abs="${url%/*}/$asset" ;;
  esac
  check "$name asset $asset" 200 "$abs" -b "$JAR"
}

location() { curl -k -s -o /dev/null -m 30 -w '%{redirect_url}' "$@"; }

echo "== start (all tools on, HTTPS)"
start
if ! wait_for "$B/healthz" 180; then
  fail "the gateway never answered over HTTPS"; docker logs "$NAME" | tail -100; exit 1
fi

echo "== HTTPS"
got=$(location "http://127.0.0.1:8443/cyberchef/")
case $got in https://127.0.0.1:8443/cyberchef/) pass "http:// is redirected to https:// ($got)" ;; *) fail "http redirect went to '$got'" ;; esac
check "root certificate download" 200 "$B/ca.crt"
curl -k -s "$B/ca.crt" > "$CA"
if grep -q "BEGIN CERTIFICATE" "$CA" && curl -s -o /dev/null --cacert "$CA" "$B/healthz"; then
  pass "certificate verifies against /ca.crt for 127.0.0.1 (no -k)"
else
  fail "certificate does not verify against /ca.crt"
fi
check "trust page" 200 "$B/trust"
check "tls-ask is not public" 404 "$B/tls-ask?domain=x"

echo "== login gate"
check "dashboard sends to setup" 303 "$B/"
check "tool without a session" 302 "$B/cyberchef/"
check "OmniTools without a session" 302 "$O/"
got=$(location "$O/")
case $got in "https://127.0.0.1:8443/login?next=https://127.0.0.1:8444/") pass "OmniTools login redirect stays on https ($got)" ;; *) fail "OmniTools login redirect went to '$got'" ;; esac
check "vertd without a session" 401 "$V/vertd/api/version"
check "first-run setup" 303 "$B/setup" -c "$JAR" -d 'username=admin&password=smoke-test-pw&confirm=smoke-test-pw'
if awk '$0 ~ /icetools_session/ && $4 == "TRUE" { found = 1 } END { exit !found }' "$JAR"; then
  pass "session cookie is Secure"
else
  fail "session cookie is not Secure"
fi
check "setup is gone" 303 "$B/setup" -d 'username=x&password=another-pw-1&confirm=another-pw-1'
check "dashboard" 200 "$B/" -b "$JAR"

echo "== tools on paths"
check_page "IT-Tools" "$B/it-tools/"
check_page "xtools" "$B/x-tools/"
check_page "CyberChef" "$B/cyberchef/"
check_page "BentoPDF" "$B/bentopdf/"

echo "== tools on their own port"
check_page "OmniTools" "$O/"
check_page "VERT" "$V/"
if wait_for "$V/vertd/api/version" 120 -b "$JAR"; then
  check "vertd" 200 "$V/vertd/api/version" -b "$JAR"
else
  fail "vertd never answered"
fi

echo "== servers"
if wait_for "$B/convertx/" 180 -b "$JAR" -L; then
  check_page "ConvertX" "$B/convertx/"
else
  fail "ConvertX never answered"
fi
if wait_for "$B/stirling-pdf/" 420 -b "$JAR" -L; then
  check_page "Stirling-PDF" "$B/stirling-pdf/"
else
  fail "Stirling-PDF never answered"
fi

echo "== logs"
docker logs "$NAME" 2>&1 | tail -60
docker stats --no-stream "$NAME" || true

echo "== restart: plain http, ConvertX and Stirling-PDF off"
start -e DISABLED_TOOLS=convertx,stirling-pdf -e ICETOOLS_HTTPS=false
H=http://127.0.0.1:8443
wait_for "$H/healthz" 120 || fail "no gateway over http after restart"
check "setup again (http)" 303 "$H/setup" -c "$JAR" -d 'username=admin&password=smoke-test-pw&confirm=smoke-test-pw'
check "turned-off tool goes to the dashboard" 302 "$H/stirling-pdf/" -b "$JAR"
check "a tool over plain http" 200 "$H/cyberchef/" -b "$JAR"
if docker exec "$NAME" pgrep -f 'java' >/dev/null; then
  fail "Stirling-PDF is running although it is off"
else
  pass "Stirling-PDF not started"
fi
docker logs "$NAME" 2>&1 | tail -15
docker rm -f "$NAME" >/dev/null

echo
if [ "$fails" -gt 0 ]; then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
