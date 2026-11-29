#!/usr/bin/env bash
#
# daas-status.sh — report which layers of the DESIGN DaaS system are up.
#
#   AUTH_TOML=/path/to/auth.toml ./daas-status.sh          layer probes only
#   AUTH_TOML=/path/to/auth.toml ./daas-status.sh --auth   also run the OAuth round-trip
#
# Probes use --resolve rather than DNS on purpose: on this VM
# front1.cluster.local resolves to 192.168.123.111 and pve.cluster.local to
# 192.168.2.255 (a broadcast address), neither of which is this host. We want
# to know whether *this machine's* nginx answers, so we pin the address.

# -u: abort on an unset variable. -o pipefail: a pipeline fails if any stage
# fails. No -e: a failing probe must be reported as DOWN, not end the script.
set -uo pipefail

: "${AUTH_TOML:?Set AUTH_TOML=/path/to/design-daas/src/config/auth.toml}"
[[ -f $AUTH_TOML ]] || { echo "AUTH_TOML not found: $AUTH_TOML" >&2; exit 1; }
HOST_IP=${HOST_IP:-127.0.0.1}
FRONT_HOST=${FRONT_HOST:-front1.cluster.local}
CLUSTER_HOST=${CLUSTER_HOST:-cluster.daas-design.de}
AUTH_HOST=${AUTH_HOST:-backend.application.daas-design.de}

# ANSI colour escapes. $'...' makes bash turn \e into a real ESC character.
RED=$'\e[31m'; GRN=$'\e[32m'; YEL=$'\e[33m'; DIM=$'\e[2m'; RST=$'\e[0m'

# Counters of passing and failing checks; row() increments them.
ok=0; bad=0

# code <url> [curl args...] -> prints the HTTP status, or 000 if unreachable
#   -s              silent: no progress bar or error text
#   -k              accept the self-signed / lab-CA certificate
#   -o /dev/null    throw the response body away
#   -w '%{http_code}'  print only the status code after the transfer
#   --max-time 10   give up after 10 s, so a hung service cannot stall the script
#   "$@"            pass all of the function's arguments through to curl
code() { curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }

# row <layer> <expected-regex> <actual> <detail>
row() {
    # `local` keeps these variables inside the function.
    local layer=$1 want=$2 got=$3 detail=$4 mark
    # =~ matches the actual value against the expected regular expression.
    # $((...)) is arithmetic: count the result as up or down.
    if [[ $got =~ $want ]]; then mark="${GRN}up  ${RST}"; ok=$((ok+1))
    else                         mark="${RED}DOWN${RST}"; bad=$((bad+1)); fi
    # Print one aligned table row. %-22s pads the layer name to 22 characters.
    printf '  %s  %-22s %-5s %s%s%s\n' "$mark" "$layer" "$got" "$DIM" "$detail" "$RST"
}

echo
# $(date ...) inserts the current time, formatted, into the heading.
echo "DESIGN DaaS — status at $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo

# ---- Layer 1: docker daemon ------------------------------------------------
# `docker info` only succeeds if the daemon is running and reachable.
# >/dev/null 2>&1 hides both its normal output and its errors.
if docker info >/dev/null 2>&1; then
    row "docker daemon" '^ok$' ok "docker info"
else
    row "docker daemon" '^ok$' "--" "docker info failed — nothing else can run"
    echo; echo "  ${RED}Start docker first: sudo systemctl start docker${RST}"; echo
    # Every later probe depends on docker, so stop here with a failure code.
    exit 1
fi

# ---- Layer 2: auth service (daas-auth-python) -------------------------------
row "auth service"   '^active$'  "$(systemctl is-active daas-auth-python.service 2>&1)" "systemctl is-active"
# .State.Health.Status is what the compose healthcheck last said.
row "auth mariadb"   '^healthy$' "$(docker inspect -f '{{.State.Health.Status}}' daas-auth-mariadb-1 2>&1)" "127.0.0.1:3318"
row "auth :5003"     '^200$'     "$(code http://127.0.0.1:5003/health)" "/health"

# ---- Layer 3: Quart (design-daas) -----------------------------------------
# is-active prints active, inactive, failed, ...; 2>&1 captures errors too.
row "daas.service"   '^active$' "$(systemctl is-active daas.service 2>&1)" "systemctl is-active"
row "quart :5000"    '^[2-4][0-9][0-9]$' "$(code https://127.0.0.1:5000/)" \
                     "405 is healthy — / is POST-only"
# Count the running daas-0-* helper containers: docker ps -q prints one ID per line.
daas0=$(docker ps --filter 'name=daas-0' --filter 'status=running' -q | wc -l)
row "daas-0-* (4)"   '^4$' "$daas0" "db, rabbit, guacd, extensions — created by Quart"

# ---- Layer 4: frontend + nginx --------------------------------------------
# The frontend container directly, bypassing nginx.
row "frontend :5001" '^200$' "$(code http://127.0.0.1:5001/)" "daas-frontend container"
row "nginx"          '^active$' "$(systemctl is-active nginx 2>&1)" "systemctl is-active"
# The same three hostnames the browser uses, through nginx. --resolve host:port:ip
# connects to $HOST_IP but still sends the real hostname (SNI and Host header),
# so nginx picks the right server block, exactly as for a browser request.
row "nginx :8443"    '^200$' \
    "$(code "https://$FRONT_HOST:8443/" --resolve "$FRONT_HOST:8443:$HOST_IP")" \
    "$FRONT_HOST — the URL you open"
row "nginx :443 api" '^[2-4][0-9][0-9]$' \
    "$(code "https://$CLUSTER_HOST/" --resolve "$CLUSTER_HOST:443:$HOST_IP")" \
    "$CLUSTER_HOST -> Quart"
row "nginx :443 auth" '^[2-4][0-9][0-9]$' \
    "$(code "https://$AUTH_HOST/" --resolve "$AUTH_HOST:443:$HOST_IP")" \
    "$AUTH_HOST -> auth service (502 = service down)"

# ---- The configuration trap ------------------------------------------------
echo
# Find the enable_auth_endpoint line in auth.toml (-E: extended regex, \s*:
# optional leading whitespace), then delete all spaces with tr so that
# "enable_auth_endpoint = false" becomes "enable_auth_endpoint=false".
flag=$(grep -E '^\s*enable_auth_endpoint' "$AUTH_TOML" 2>/dev/null | tr -d ' ')
if [[ $flag == "enable_auth_endpoint=false" ]]; then
    echo "  ${GRN}config${RST}  enable_auth_endpoint = false ${DIM}(safe)${RST}"
else
    # ${flag:-<not found>} prints <not found> if $flag is empty.
    echo "  ${YEL}config${RST}  ${flag:-<not found>} ${YEL}<- see RUNBOOK Appendix A${RST}"
    echo "          ${DIM}With this true and the endpoint tables empty, every${RST}"
    echo "          ${DIM}authenticated request fails: Quart calls /permissions/debug/<id>,${RST}"
    echo "          ${DIM}the service answers 400, and Quart returns 500.${RST}"
fi
# auth.toml is read once at startup, so disk and memory can disagree.
# --quiet: print nothing, only set the exit code (0 = active).
if systemctl is-active --quiet daas.service; then
    # When the unit last entered the "active" state, i.e. when Quart started.
    started=$(systemctl show daas.service -p ActiveEnterTimestamp --value)
    # date -r FILE: the file's last modification time, in the same format.
    changed=$(date -r "$AUTH_TOML" '+%a %Y-%m-%d %H:%M:%S %Z' 2>/dev/null)
    # -n: the string is non-empty. date -d ... +%s converts both times to
    # seconds since 1970, so (( a > b )) can compare them numerically.
    if [[ -n $started && -n $changed ]] \
       && (( $(date -d "$changed" +%s) > $(date -d "$started" +%s) )); then
        echo "  ${YEL}config${RST}  auth.toml changed AFTER Quart started — restart to apply:"
        echo "          ${DIM}sudo systemctl restart daas.service${RST}"
    fi
fi

# ---- Optional: the OAuth round-trip ----------------------------------------
# ${1:-} is the first argument, or empty if there is none (needed under set -u).
if [[ ${1:-} == "--auth" ]]; then
    echo
    echo "OAuth protocol ${DIM}(credentials read from auth.toml, never printed)${RST}"
    echo
    # Python parses the TOML (bash cannot) and prints shell assignments such as
    # A_URL='https://...'. shlex.quote makes each value safe to paste into a
    # shell command, even with quotes or spaces. eval then runs those lines,
    # creating the A_* variables here. `python3 -` reads the script from the
    # heredoc; "$AUTH_TOML" becomes sys.argv[1].
    eval "$(python3 - "$AUTH_TOML" <<'PY'
import tomllib, shlex, sys
r = tomllib.load(open(sys.argv[1], 'rb'))['auth']['remote']
for k in ('url', 'clientid', 'scope', 'username', 'password'):
    print(f"A_{k.upper()}={shlex.quote(str(r[k]))}")
PY
)"
    # --data-urlencode is mandatory: the admin password contains '+', which
    # curl -d transmits literally and the server then decodes as a space -> invalid_grant.
    # This is the OAuth2 password grant: trade username + password for a token.
    # The JSON response is piped into Python, which prints only access_token
    # (or an empty string if the login failed).
    tok=$(curl -s -X POST "$A_URL/oauth2/user/token" --max-time 15 \
            --data-urlencode "username=$A_USERNAME" \
            --data-urlencode "password=$A_PASSWORD" \
            --data-urlencode "client_id=$A_CLIENTID" \
            --data-urlencode "grant_type=password" \
            --data-urlencode "scope=$A_SCOPE" \
          | python3 -c 'import sys,json;print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null)

    # ${#tok} is the token's length. The token itself is never printed, since
    # it is a working credential.
    row "1 token issued"   '^[0-9]{2,}$'        "${#tok}" "length in chars; 43 expected"
    # Ask the auth service directly who this bearer token belongs to.
    row "2 user/session"   '^200$' "$(code -H "Authorization: Bearer $tok" "$A_URL/oauth2/user/session")" \
                           "the service resolves the bearer to a user"
    # Send the token to Quart, which must validate it with the service to accept it.
    row "3 quart + token"  '^200$' "$(code -X POST -H "Authorization: Bearer $tok" https://127.0.0.1:5000/)" \
                           "Quart->service delegation works"
    # The negative test: a made-up token must be refused with 401 or 403.
    row "4 quart + forged" '^40[13]$' "$(code -X POST -H 'Authorization: Bearer nonsense' https://127.0.0.1:5000/)" \
                           "MUST reject — this is the check that proves auth is real"
fi

echo
# (( ... )) is an arithmetic test: true when no check failed.
if (( bad == 0 )); then echo "  ${GRN}$ok up, 0 down${RST}"
else                    echo "  ${RED}$bad down${RST}, $ok up   — see RUNBOOK.md troubleshooting"; fi
echo
# Exit 0 if everything is up and 1 otherwise, so other scripts can check it.
exit $(( bad > 0 ))
