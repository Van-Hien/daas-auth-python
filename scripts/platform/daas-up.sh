#!/usr/bin/env bash
#
# daas-up.sh — start the whole DESIGN DaaS system, in the order that works.
#
#   AUTH_TOML=/path/to/design-daas/src/config/auth.toml [LAN_IP=192.168.2.100] ./daas-up.sh
#
# Order matters and is not arbitrary:
#   1. docker must be up, or nothing else can start.
#   2. The auth service, because Quart asks it about every request.
#   3. Quart, which also (re)creates the four daas-0-* containers.
#   4. nginx and the frontend container are normally already up: nginx is a
#      boot service and daas-frontend is `restart: always`. We verify rather
#      than start them.
#
# No rebuild is performed. Images, vendor/, var/generated-configs/ and the
# OAuth keypair all persist, so `make init` is neither needed nor wanted —
# it would rebuild images for no reason. See RUNBOOK.md §"Starting from cold".

# -u: abort on an unset variable. -o pipefail: a pipeline fails if any stage
# fails. No -e: failures are handled explicitly with `|| die` / `|| warn`.
set -uo pipefail

: "${AUTH_TOML:?Set AUTH_TOML=/path/to/design-daas/src/config/auth.toml}"
[[ -f $AUTH_TOML ]] || { echo "AUTH_TOML not found: $AUTH_TOML" >&2; exit 1; }
FRONT_HOST=${FRONT_HOST:-front1.cluster.local}
export AUTH_TOML FRONT_HOST
# Absolute path of the directory this script is in, wherever it is called
# from. BASH_SOURCE[0] is the script's path; cd + pwd turns it absolute.
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ANSI colour escapes. $'...' makes bash turn \e into a real ESC character.
RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; DIM=$'\e[2m'; RST=$'\e[0m'

# say: print a green step heading. warn: print a yellow note and continue.
# die: print a red error and stop the script with exit code 1.
say()  { printf '\n%s==>%s %s\n' "$GRN" "$RST" "$1"; }
warn() { printf '%s!!%s  %s\n' "$YEL" "$RST" "$1"; }
die()  { printf '%s!!%s  %s\n' "$RED" "$RST" "$1"; exit 1; }

# wait_for <label> <seconds> <command...> — poll until the command succeeds.
wait_for() {
    # Take the first two arguments; `shift 2` drops them, so "$@" is now the
    # command to run.
    local label=$1 limit=$2; shift 2
    printf '    waiting for %s ' "$label"
    # Try once per second, at most $limit times, printing a dot per attempt.
    for (( i = 0; i < limit; i++ )); do
        if "$@" >/dev/null 2>&1; then printf ' %sok%s\n' "$GRN" "$RST"; return 0; fi
        printf '.'; sleep 1
    done
    printf ' %stimeout%s\n' "$RED" "$RST"; return 1
}

# Request a URL quietly: -s silent, -k accept the lab cert, -o /dev/null drop
# the body, --max-time 5 give up after 5 s.
answers() { curl -sk -o /dev/null --max-time 5 "$1"; }

# check_auth_endpoint_flag — called before anything is started.
#
# Reads enable_auth_endpoint from auth.toml. When it is `true`, the system will
# come up looking healthy but will fail every authenticated request with 500:
# Quart calls GET /permissions/debug/<id>, the service always answers 400, and Quart's
# task_authentication() errors out. This is WORKLOG issue 1.
#
# Returning non-zero from this function aborts the whole startup.
check_auth_endpoint_flag() {
    local flag
    # Find the setting in auth.toml and delete all spaces with tr, so
    # "enable_auth_endpoint = false" becomes "enable_auth_endpoint=false".
    flag=$(grep -E '^\s*enable_auth_endpoint' "$AUTH_TOML" 2>/dev/null | tr -d ' ')

    if [[ $flag == "enable_auth_endpoint=false" ]]; then
        printf '    enable_auth_endpoint = false %s(safe)%s\n' "$DIM" "$RST"
        return 0
    fi

    # Any other value, a missing line included, means true: Quart's own default is
    # enable_auth_endpoint=True (src/app/qweb/common/config.py:243). Then every
    # authenticated request fails with 500 while all probes pass (RUNBOOK.md
    # Appendix A). So stop before starting Quart, and say how to fix it.
    local value=${flag#enable_auth_endpoint=}
    printf '    enable_auth_endpoint is %s, not false %s(Quart default: true)%s\n' \
        "${value:-missing}" "$DIM" "$RST"
    printf '    set "enable_auth_endpoint = false" in %s, then run this script again\n' "$AUTH_TOML"
    return 1
}

# ---------------------------------------------------------------------------

echo
echo "Starting DESIGN DaaS"

say "0. Preflight"
# `docker info` only succeeds if the daemon runs. `a || die` runs die only if a
# fails, so the script stops right here when docker is down.
docker info >/dev/null 2>&1 || die "docker is not running — sudo systemctl start docker"
printf '    docker daemon ok\n'
# [[ -f FILE ]] is true if the file exists and is a regular file.
[[ -f $AUTH_TOML ]] || die "auth.toml not found at $AUTH_TOML"
check_auth_endpoint_flag || die "aborted before starting anything — nothing was changed"

say "1. Auth service (daas-auth-python.service)"
# restart, not start: the unit may be up with old code. It waits for MariaDB itself.
sudo systemctl restart daas-auth-python.service || die "could not start the auth service — sudo journalctl -u daas-auth-python -n 30"
wait_for ":5003" 60 bash -c '[[ $(curl -s -o /dev/null -w "%{http_code}" --max-time 5 http://127.0.0.1:5003/health) == 200 ]] ' \
    || die "the auth service started but is not answering on :5003"

say "2. Quart (daas.service)"
# restart, not start: if it is already running it is holding a stale auth.toml
# in memory, which is the exact trap this script exists to avoid.
sudo systemctl restart daas.service || die "could not restart daas.service"
# Same polling as for the auth service, with a longer limit: Quart also has to create the
# daas-0-* containers and connect to Proxmox before it listens.
wait_for ":5000" 90 bash -c '[[ $(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 https://127.0.0.1:5000/) != 000 ]] ' \
    || die "Quart did not come up — check ${AUTH_TOML%/config/auth.toml}/data/logs/error.log
   A bare AssertionError there means the Proxmox password in vm.toml is wrong."

say "3. Verifying the layers we did not start"
# `test && on-success || on-failure`: these only warn, they do not abort.
[[ $(answers http://127.0.0.1:5001/) == 200 ]] \
    && printf '    frontend :5001 ok\n' \
    || warn "daas-frontend not answering — docker start daas-frontend"
systemctl is-active --quiet nginx \
    && printf '    nginx ok\n' \
    || warn "nginx is not running — sudo systemctl start nginx"

say "4. Status"
# Run the full status check, including the OAuth round-trip, as the final verdict.
bash "$SCRIPT_DIR/daas-status.sh" --auth

# Print the closing instructions. The heredoc delimiter is unquoted (EOF), so
# the ${GRN}-style colour variables inside are expanded.
cat <<EOF
  Open ${GRN}https://${FRONT_HOST}:8443/${RST} from the Windows host.
  ${DIM}All four hostnames must be in the Windows hosts file -> ${LAN_IP:-<host-ip>},${RST}
  ${DIM}and the self-signed cert accepted once per origin.${RST}

EOF
