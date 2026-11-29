#!/usr/bin/env bash
#
# contract-suite.sh — replay the browser->PHP contract against any auth backend.
#
#   AUTH_TOML=/path/to/auth.toml BASE=http://127.0.0.1:5002 ./contract-suite.sh   against PHP
#   AUTH_TOML=/path/to/auth.toml BASE=http://127.0.0.1:5003 ./contract-suite.sh   against the rewrite
#
# The only thing that changes between PHP and the rewrite is $BASE.
# Source of the expectations: api-contract/BROWSER-PHP-CONTRACT.md. "row N" is
# the row of its table in section 1. Checks tagged [R-1], [F-3], ... document a
# known DEFECT of the PHP backend: they are green on PHP because PHP has the
# defect. In the rewrite, decide per tag: reproduce it, or fix it and flip it.
# A flipped check asks $TARGET which side it tests (added 2026-11-01, R-1 first).
# [RFC] marks a check where the rewrite answers as RFC 6749 §5.2 / RFC 6750 §3
# say instead of in league's shape (decided 2026-11-01, PLAN.md decision (aa)),
# or, outside OAuth, as RFC 9457 problem details (decided 2026-11-02, (ai)).
#
# Side effects: creates and deletes its own test user and admin (names start
# with "contract-"). User groups, desktops and desktop groups have no DELETE
# route in PHP, so ONE fixture of each ("contract-suite-fixture") stays behind and
# is reused on every later run. Against the rewrite, which has the deletes
# (2026-11-03), the extra desktop group and desktop of a run are deleted again.

set -uo pipefail

: "${BASE:?Set BASE=http://127.0.0.1:5003 (rewrite) or http://127.0.0.1:5002 (php)}"
: "${AUTH_TOML:?Set AUTH_TOML=/path/to/design-daas/src/config/auth.toml}"
[[ -f $AUTH_TOML ]] || { echo "AUTH_TOML not found: $AUTH_TOML" >&2; exit 1; }
# php: a fixed defect is still expected as PHP has it. rewrite: the fix is expected.
# Default from the port, so :5002 selects php and :5003 selects rewrite.
TARGET=${TARGET:-$([[ $BASE == *:5002 ]] && echo php || echo rewrite)}
# RFC 9457 problem details, the rewrite's refusal body outside OAuth
PROBLEM='.type=="about:blank" and (.status|type=="number") and (.title|type=="string")'

RED=$'\e[31m'; GRN=$'\e[32m'; DIM=$'\e[2m'; RST=$'\e[0m'
pass=0; fail=0

RUN=contract-$(date +%s)          # unique per run, so reruns never collide
FIX=contract-suite-fixture        # the one fixture that stays behind
# Password of the throw-away accounts. The rewrite refuses a new password that
# contains a word of the account's name ($RUN starts with "contract") or "daas",
# that is shorter than 15 characters, or that is in Have I Been Pwned.
PW='Mango-Velvet-Quartz-42!'

# ---- helpers ----------------------------------------------------------------

# call <METHOD> <path> [json-body]  ->  sets STATUS and BODY
# -w '\n%{http_code}' appends the status on its own last line; the two ${..}
# expansions split it off again.
call() {
    local method=$1 path=$2 body=${3:-}
    local args=(-sk -X "$method" --max-time 15 -w '\n%{http_code}')
    [[ -n ${TOK:-} ]] && args+=(-H "Authorization: Bearer $TOK")
    [[ -n $body ]]    && args+=(-H 'Content-Type: application/json' -d "$body")
    local out; out=$(curl "${args[@]}" "$BASE$path")
    STATUS=${out##*$'\n'}
    BODY=${out%$'\n'*}
}

# noauth <same arguments as call>  ->  the same request, without a token.
# `local TOK=` hides the real TOK while call runs (bash looks variables up in
# the caller first), and it comes back when noauth returns.
noauth() { local TOK=; call "$@"; }

# tokreq <key=value>...  ->  POST /oauth2/user/token as a FORM (not JSON).
# --data-urlencode escapes each value, which the admin password needs ('+').
tokreq() {
    local args=(-sk -X POST --max-time 15 -w '\n%{http_code}') kv
    for kv in "$@"; do args+=(--data-urlencode "$kv"); done
    local out; out=$(curl "${args[@]}" "$BASE/oauth2/user/token")
    STATUS=${out##*$'\n'}
    BODY=${out%$'\n'*}
}

# check <name> <want-status> [jq-filter | EMPTY]
# The filter must print true for $BODY, e.g. 'type=="array"'. jq -e turns
# false/null into a non-zero exit status. The word EMPTY means: the body must
# have no bytes at all.
check() {
    local name=$1 want=$2 filter=${3:-} why="" err rc
    [[ $STATUS == "$want" ]] || why="status $STATUS, want $want"
    if [[ -z $why && $filter == EMPTY ]]; then
        [[ -z $BODY ]] || why="body should be empty"
    elif [[ -z $why && -n $filter ]]; then
        if [[ -z $BODY ]]; then
            why="body is empty"
        else
            err=$(jq -e "$filter" <<<"$BODY" 2>&1 >/dev/null); rc=$?
            case $rc in
                0) ;;
                1) why="filter is false for this body" ;;
                *) why="jq error: ${err%%$'\n'*}" ;;
            esac
        fi
    fi

    if [[ -z $why ]]; then pass=$((pass+1)); printf '  %sok  %s %s\n'   "$GRN" "$RST" "$name"
    else                   fail=$((fail+1)); printf '  %sFAIL%s %s %s(%s)%s\n' "$RED" "$RST" "$name" "$DIM" "$why" "$RST"; fi
}

section() { printf '\n%s%s%s\n' "$DIM" "$1" "$RST"; }

# ---- admin credentials ------------------------------------------------------
# Same recipe as daas-status.sh --auth: credentials from auth.toml, never printed.
eval "$(python3 - "$AUTH_TOML" <<'PY'
import tomllib, shlex, sys
r = tomllib.load(open(sys.argv[1], 'rb'))['auth']['remote']
for k in ('clientid', 'scope', 'username', 'password'):
    print(f"A_{k.upper()}={shlex.quote(str(r[k]))}")
PY
)"

echo
echo "Contract suite against $BASE (fixed defects expected as on: $TARGET)"

# ---- OAuth: rows 1, 2, 3 ----------------------------------------------------
section "OAuth"

tokreq username="$A_USERNAME" password="$A_PASSWORD" client_id="$A_CLIENTID" \
       grant_type=password scope=admin
check "row 1  POST /oauth2/user/token (password grant)" 200 \
      'has("token_type","expires_in","access_token","refresh_token") and (.expires_in|type=="number")'
TOK=$(jq -r '.access_token // empty' <<<"$BODY")
REFRESH=$(jq -r '.refresh_token // empty' <<<"$BODY")

# Without a token nothing below means anything, so stop here.
if [[ -z $TOK ]]; then
    echo "  ${RED}no admin token — the rest cannot run${RST}"; echo
    exit 2
fi

tokreq username="$A_USERNAME" password=wrong client_id="$A_CLIENTID" \
       grant_type=password scope=admin
if [[ $TARGET == php ]]; then
    check "row 1  wrong password -> 400 invalid_grant" 400 '.error=="invalid_grant" and has("message")'
else  # RFC 6749 §5.2 body: error, error_description; no league fields
    check "row 1  [RFC] wrong password -> 400 invalid_grant" 400 \
          '.error=="invalid_grant" and (has("message") or has("hint") | not)'
fi

tokreq username="$A_USERNAME" password="$A_PASSWORD" client_id="$A_CLIENTID" \
       grant_type=password scope=user
if [[ $TARGET == php ]]; then
    check "row 1  [R-1] admin account with scope=user -> 401" 401 '.error=="access_denied"'
else  # fixed (REQUIREMENTS.md R-1): told apart from a wrong password
    check "row 1  [R-1 fixed] admin account with scope=user -> 400 invalid_scope" 400 \
          '.error=="invalid_scope" and has("error_description")'
fi

# The refresh tests use a SECOND login: refreshing replaces the token pair, and
# it must not take the main $TOK (used by every later check) with it.
tokreq username="$A_USERNAME" password="$A_PASSWORD" client_id="$A_CLIENTID" \
       grant_type=password scope=admin
OLD_TOK=$(jq -r '.access_token // empty' <<<"$BODY")
REFRESH=$(jq -r '.refresh_token // empty' <<<"$BODY")

tokreq grant_type=refresh_token client_id="$A_CLIENTID" scope=admin refresh_token="Bearer $REFRESH"
if [[ $TARGET == php ]]; then
    check "row 2  [F-7] refresh token with 'Bearer ' prefix -> 401" 401 \
          '.error=="invalid_request" and has("hint","message")'
else  # RFC 6749 §5.2: an invalid refresh token is invalid_grant, 400
    check "row 2  [F-7][RFC] refresh token with 'Bearer ' prefix -> 400 invalid_grant" 400 \
          '.error=="invalid_grant"'
fi

tokreq grant_type=refresh_token client_id="$A_CLIENTID" scope=admin refresh_token="$REFRESH"
check "row 2  refresh grant -> 200, same shape as row 1" 200 \
      'has("token_type","expires_in","access_token","refresh_token")'

# Hypothesis from the first run: the refresh revoked the old access token.
TOK_MAIN=$TOK; TOK=$OLD_TOK
call GET /oauth2/user/session
if [[ $TARGET == php ]]; then
    check "row 2  old access token is dead after a refresh -> 401" 401 '.error=="access_denied"'
else  # RFC 6750 §3.1
    check "row 2  [RFC] old access token is dead after a refresh -> 401 invalid_token" 401 \
          '.error=="invalid_token"'
fi
TOK=$TOK_MAIN

call GET /oauth2/user/session
check "row 3  GET /oauth2/user/session" 200 \
      '(.user_id|type=="number") and has("email","name") and (.scopes|type=="array")'
ME=$(jq -r '.user_id // empty' <<<"$BODY")

noauth GET /oauth2/user/session
if [[ $TARGET == php ]]; then
    check "row 3  session without token -> 401" 401 '.error=="access_denied" and has("message")'
else  # RFC 6750 §3: no token, no error code; the body is {}
    check "row 3  [RFC] session without token -> 401, no error code" 401 '.=={}'
fi

noauth GET /users
if [[ $TARGET == php ]]; then
    check "E-1    no token -> 401 (the rewrite must not turn this into 500)" 401 '.error=="access_denied"'
else
    check "E-1    [RFC] no token -> 401, no error code (not 500)" 401 '.=={}'
fi

TOK_SAVED=$TOK; TOK=nonsense
call GET /users
if [[ $TARGET == php ]]; then
    check "E-1    forged token -> 401" 401 '.error=="access_denied"'
else
    check "E-1    [RFC] forged token -> 401 invalid_token" 401 '.error=="invalid_token"'
fi
TOK=$TOK_SAVED

call GET /ping/user
if [[ $TARGET == php ]]; then
    check "row 5  admin token on a user-only route -> 403" 403 '.error=="insufficient_permissions"'
else  # RFC 6750 §3.1, with the scope the route needs
    check "row 5  [RFC] admin token on a user-only route -> 403 insufficient_scope" 403 \
          '.error=="insufficient_scope" and .scope=="user"'
fi

# ---- fixtures: user group, desktop, desktop group (rows 13-21) --------------
# No DELETE exists for these, so look for the fixture first and create it only
# if it is missing.
section "User groups, desktops, desktop groups"

call GET /user_groups
check "row 13 GET /user_groups" 200 'type=="array" and all(.[]; has("id","description"))'
UG=$(jq -r --arg d "$FIX" 'map(select(.description==$d))[0].id // empty' <<<"$BODY")
if [[ -z $UG ]]; then
    call POST /user_group "{\"description\":\"$FIX\"}"
    check "row 14 POST /user_group" 200 '(.id|type=="number") and has("description")'
    UG=$(jq -r '.id // empty' <<<"$BODY")
fi

call PATCH "/user_group/$UG" "{\"description\":\"$FIX\"}"
check "row 15 PATCH /user_group/{id}" 200 '(.id|type=="number") and has("description")'

call GET /desktops
check "row 16 GET /desktops" 200 'type=="array" and all(.[]; has("id","description"))'
DT=$(jq -r --arg d "$FIX" 'map(select(.description==$d))[0].id // empty' <<<"$BODY")

call POST /desktop "{\"description\":\"x\",\"groups\":[{\"description\":\"x\"}]}"
if [[ $TARGET == php ]]; then
    check "row 17 [F-12] groups as objects -> 400 (must be int[])" 400 'has("message")'
else
    check "row 17 [F-12][RFC] groups as objects -> 400 problem (must be int[])" 400 "$PROBLEM"
fi

if [[ -z $DT ]]; then
    if [[ $TARGET == php ]]; then
        # PHP drops groups anyway (R-3), so any id will do here.
        call POST /desktop "{\"description\":\"$FIX\",\"groups\":[$UG]}"
        check "row 17 POST /desktop (groups as int[]) [R-3: groups not in reply]" 200 \
              '(.id|type=="number") and has("description")'
    else
        # The rewrite refuses an id that is no desktop group; groups are checked below.
        call POST /desktop "{\"description\":\"$FIX\",\"groups\":[]}"
        check "row 17 POST /desktop" 200 '(.id|type=="number") and .groups==[]'
    fi
    DT=$(jq -r '.id // empty' <<<"$BODY")
fi

call GET "/desktop/$DT"
check "row 18 GET /desktop/{id}" 200 '(.id|type=="number") and has("description")'

call GET /desktop_groups
check "row 19 GET /desktop_groups" 200 'type=="array" and all(.[]; has("id","description"))'
DG=$(jq -r --arg d "$FIX" 'map(select(.description==$d))[0].id // empty' <<<"$BODY")

if [[ $TARGET == php ]]; then
    call POST /desktop_group "{\"description\":\"$FIX\"}"
    check "row 20 [F-3] POST /desktop_group (the frontend's spelling) -> 404" 404 EMPTY
else
    # Both spellings work (decided 2026-11-03); this one is deleted again at once.
    call POST /desktop_group "{\"description\":\"$RUN-dg\"}"
    check "row 20 [F-3 fixed] POST /desktop_group (the frontend's spelling)" 200 \
          '(.id|type=="number") and .desktopIds==[]'
    NEW_DG=$(jq -r '.id // empty' <<<"$BODY")
    call DELETE "/desktop_group/$NEW_DG"
    check "extra  DELETE /desktop_group/{id}" 200
fi

if [[ -z $DG ]]; then
    call POST /desktop-group "{\"description\":\"$FIX\"}"
    check "row 20 POST /desktop-group (the spelling PHP declares)" 200 \
          '(.id|type=="number") and has("description")'
    DG=$(jq -r '.id // empty' <<<"$BODY")
fi

if [[ $TARGET == rewrite ]]; then
    # The link stays from an earlier run on the rewrite, so remove it first.
    call DELETE "/desktop_group/$DG/user_group/$UG"
fi
call POST "/desktop_group/$DG/user_group/$UG" '{}'
check "row 21 POST /desktop_group/{dg}/user_group/{ug}" 200 \
      "type==\"array\" and any(.[]; .id==$UG)"
# R-6: PHP answers 200 and stores nothing, so the same link is new every time.
call POST "/desktop_group/$DG/user_group/$UG" '{}'
if [[ $TARGET == php ]]; then
    check "row 21 [R-6] the same link again -> 200 (nothing was stored)" 200 \
          "type==\"array\" and any(.[]; .id==$UG)"
else
    check "row 21 [R-6 fixed] the same link again -> 409 problem" 409 "$PROBLEM"
    call DELETE "/desktop_group/$DG/user_group/$UG"
    check "extra  DELETE /desktop_group/{dg}/user_group/{ug}" 200 'type=="array"'
    # R-3: groups on create are stored; the desktop is deleted again at once.
    call POST /desktop "{\"description\":\"$RUN-d\",\"groups\":[$DG]}"
    check "row 17 [R-3 fixed] POST /desktop, groups stored" 200 ".groups==[$DG]"
    NEW_DT=$(jq -r '.id // empty' <<<"$BODY")
    call DELETE "/desktop/$NEW_DT"
    check "extra  DELETE /desktop/{id}" 200
fi

# ---- users: rows 4-10, 6 ----------------------------------------------------
section "Users"

call GET /users
check "row 6  GET /users" 200 \
      'type=="array" and all(.[]; has("id","name","email","role","groups","enabled") and (.groups|type=="array") and (.enabled|type=="boolean"))'

# POST /user is PUBLIC in PHP (self-registration): it works with the token too.
# The rewrite makes it admin only (PLAN.md (an)); the suite always sends the token.
call POST /user "{\"name\":\"$RUN\",\"email\":\"$RUN@example.com\",\"groups\":[$UG],\"password\":\"$PW\"}"
if [[ $TARGET == php ]]; then
    check "row 7  POST /user  [R-4: groups sent, [] returned]" 200 \
          'has("id","name","email","role","groups","enabled") and .role=="user" and .enabled==false and .groups==[]'
else  # R-4 fixed: the groups are stored (an empty list until M6 creates the fixture group)
    check "row 7  [R-4 fixed] POST /user, groups stored" 200 \
          "has(\"id\",\"name\",\"email\",\"role\",\"groups\",\"enabled\") and .role==\"user\" and .enabled==false and .groups==[$UG]"
fi
UID_NEW=$(jq -r '.id // empty' <<<"$BODY")

call PATCH "/user/$UID_NEW" "{\"name\":\"$RUN-b\",\"email\":\"$RUN@example.com\"}"
check "row 8  PATCH /user/{id}  (only {message}, unlike the others)" 200 'has("message") and (has("id")|not)'

call POST "/user/$UID_NEW/disable" '{}'
check "row 9  POST /user/{id}/disable" 200 'has("id","name","email","role","groups","enabled") and .enabled==false'

call POST "/user/$UID_NEW/enable" '{}'
check "row 10 POST /user/{id}/enable" 200 'has("id","name","email","role","groups","enabled") and .enabled==true'

call GET "/user/$UID_NEW"
check "extra  GET /user/{id}" 200 ".id==$UID_NEW and .name==\"$RUN-b\""

call POST /user '{"name":"incomplete"}'
if [[ $TARGET == php ]]; then
    check "row 7  missing email -> 400 schema error" 400 'has("message")'
else
    check "row 7  [RFC] missing email -> 400 problem" 400 "$PROBLEM"
fi

call POST /user/validate_email '{"email":"nobody@example.com","registration_code":"short"}'
if [[ $TARGET == php ]]; then
    check "row 4  validate_email, code < 8 chars -> 400 with message" 400 'has("message")'
else
    check "row 4  [RFC] validate_email, code < 8 chars -> 400 problem" 400 "$PROBLEM"
fi

call POST /user/validate_email '{"email":"nobody@example.com","registration_code":"AAAAAAAAAAA"}'
check "row 4  validate_email, wrong 11-char code -> 400, empty body" 400 EMPTY

call DELETE "/user/$UID_NEW"
check "extra  DELETE /user/{id}" 200

call GET "/user/$UID_NEW"
if [[ $TARGET == php ]]; then
    check "extra  GET /user/{id} after delete -> 404" 404 'has("message")'
else
    check "extra  [RFC] GET /user/{id} after delete -> 404 problem" 404 "$PROBLEM"
fi

# ---- admins: rows 11, 12 ----------------------------------------------------
section "Admins"

call GET /admins
check "row 11 GET /admins" 200 'type=="array" and all(.[]; has("id","name","email","role"))'

call POST /admin "{\"name\":\"$RUN\",\"email\":\"$RUN-a@example.com\",\"password\":\"$PW\"}"
check "row 12 POST /admin" 200 'has("id","name","email","role") and .role=="admin"'
AID=$(jq -r '.id // empty' <<<"$BODY")

call DELETE "/admin/$AID"
check "extra  DELETE /admin/{id}" 200

# ---- the Quart -> PHP contract ----------------------------------------------
# Call 1 (token) and call 2 (session: user_id, name) are rows 1 and 3 above.
section "Quart -> PHP"

call GET "/permissions/debug/$ME"
if [[ $TARGET == php ]]; then
    check "Quart  GET /permissions/debug/{id}  (PHP seeds no 'debug' endpoint -> 400)" 400 'has("message")'
else
    check "Quart  [RFC] GET /permissions/debug/{id} -> 400 problem (no function has a permission)" 400 "$PROBLEM"
fi

echo
if (( fail == 0 )); then echo "  ${GRN}$pass ok, 0 failed${RST}"
else                     echo "  ${RED}$fail failed${RST}, $pass ok"; fi
echo
exit $(( fail > 0 ))
