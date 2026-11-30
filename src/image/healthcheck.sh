#!/usr/bin/env bash
# Healthy when the guest agent reported ready for this container start (NI services running, HTTP answering, runtime
# settings applied; start.sh removes the previous ready.json) and SystemLink answers:
#   with credentials (SLS_HEALTH_AUTH=user:password, else admin:$SLS_ADMIN_PASSWORD): authenticated 200 from the auth
#     and tag services - API usable (basic auth and the tag service lag the web server by ~15-30 s)
#   otherwise: the auth endpoint returns 401 (anonymous) or 200 - web server up
# Never healthy after a Windows bugcheck (sls-panic-watch wrote sls-panic.txt; the guest stays paused).
# Prints why it is not healthy (docker inspect .State.Health.Log; never the credentials).
fail() { echo "$*"; exit 1; }
[ -e "${STORAGE:-/storage}/sls-panic.txt" ] && fail "Windows bugcheck: $(cat "${STORAGE:-/storage}/sls-panic.txt" 2>/dev/null)"
if [ ! -s /shared/agent/ready.json ]; then
  phase=$(jq -r '"phase \(.phase), http \(.http), not running: \([.services // {} | to_entries[] | select(.value != "Running") | "\(.key)=\(.value)"] | join(", "))"' /shared/agent/status.json 2>/dev/null)
  fail "agent not ready${phase:+ ($phase)}"
fi
if [ -s /shared/agent/runtime.json ] && jq -e '.status == "failed"' /shared/agent/runtime.json >/dev/null 2>&1; then fail 'runtime settings failed'; fi
ip=$(cat /run/shm/qemu.ip 2>/dev/null) || fail 'no guest IP (/run/shm/qemu.ip)'
[ -n "$ip" ] || fail 'no guest IP (/run/shm/qemu.ip empty)'
auth=${SLS_HEALTH_AUTH:-}
if [ -z "$auth" ] && [ -n "${SLS_ADMIN_PASSWORD:-}" ]; then auth="admin:$SLS_ADMIN_PASSWORD"; fi
if [ -n "$auth" ]; then
  for path in 'niauth/v1/user' 'nitag/v2/tags?take=1'; do
    code=$(curl -s -o /dev/null -m 4 -u "$auth" -w '%{http_code}' "http://$ip/$path"); rc=$?
    [ "$rc" -eq 0 ] || fail "GET $path (authenticated): curl exit $rc"
    [[ "$code" == "200" ]] || fail "GET $path (authenticated): HTTP $code"
  done
  exit 0
fi
code=$(curl -s -o /dev/null -m 4 -w '%{http_code}' "http://$ip/niauth/v1/user"); rc=$?
[ "$rc" -eq 0 ] || fail "GET niauth/v1/user: curl exit $rc"
[[ "$code" == "200" || "$code" == "401" ]] || fail "GET niauth/v1/user: HTTP $code"
