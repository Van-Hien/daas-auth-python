#!/usr/bin/env bash
#
# perf-load.sh — how fast and how big is an auth backend under parallel load?
#
# =============================================================================
# 1. PURPOSE
# =============================================================================
#
# It sends many requests at the same time to one auth backend (PHP or Python)
# and records, for each level of parallel load:
#
#   - throughput   how many successful answers per second the backend gives
#   - latency      p50, p95, p99 of the single requests
#   - peak RAM     the most memory the backend and its database used meanwhile
#   - CPU          CPU time the backend and its database spent per request
#
# It measures one of two endpoints per call, the two that Quart depends on:
#
#   GET  /oauth2/user/session   check a token   (Quart calls this on every request)
#   POST /oauth2/user/token     log in          (slow on purpose: password hashing)
#
# perf-baseline.sh sends one request at a time. This script is its parallel
# version. perf-compare.sh calls it many times to compare PHP and Python.
#
# =============================================================================
# 2. HOW TO RUN
# =============================================================================
#
# Say which backend and which endpoint. Everything else has a default.
#
#   PY_REPO=/path/to/daas-auth-python AUTH_TOML=/path/to/auth.toml LOG_DIR=./out \
#   TARGET=python ENDPOINT=session bash perf-load.sh
#
#   PHP_REPO=/path/to/php-backend AUTH_TOML=/path/to/auth.toml LOG_DIR=./out \
#   TARGET=php    ENDPOINT=login   bash perf-load.sh
#
# First the script restarts the backend and its database (part 4). For Python
# it asks for your sudo password once, right at the start. A PHP call leaves
# PHP running; stop it afterwards:
#
#   cd "$PHP_REPO" && make down
#
# A quick try against Python, ~15 s, without the restart:
#
#   PY_REPO=/path/to/daas-auth-python AUTH_TOML=/path/to/auth.toml \
#   TARGET=python ENDPOINT=session FRESH=0 LEVELS="1 2" N_SESSION=20 IDLE=1 \
#   LABEL=smoke LOG_DIR=./out-smoke bash perf-load.sh
#
# Run one copy at a time and leave the host alone meanwhile: a desktop launch
# or a second copy would slow down the backend and spoil the numbers.
#
# =============================================================================
# 3. HOW IT MEASURES
# =============================================================================
#
# Parallel load. "Level 8" means: 8 connections are kept busy. Each one sends
# a request, waits for the answer, then sends the next. So exactly 8 requests
# are in progress at any moment (a "closed loop").
#
# Steps. The level goes up in steps: 1, 2, 4, 8, 16, 32, 64. At each step the
# client sends 2000 token checks or 500 logins. If the backend can work on many
# requests at once, the answers per second rise with the level. If not, they
# stay flat and each request just waits longer.
#
# The client. Two clients, chosen with CLIENT; both speak HTTP/1.1 and open a
# new connection for every request ("Connection: close"), as the two real
# clients do: Quart opens a new aiohttp session per call, and nginx keeps no
# connections open to the backend.
#   curl  (default)  curl --parallel, the same tool as perf-baseline.sh. A fixed
#                    number of requests; every request's status and time is
#                    written down, and this script computes p50/p95/p99 from them.
#   wrk              a standard HTTP benchmark tool, as a cross-check. Runs for
#                    DURATION seconds per level; perf-load.lua sets up the
#                    requests and writes wrk's own summary.
#
# RAM and CPU. While the client runs, the memory of each part is read 5 times
# a second and added up. A part is a cgroup, the kernel's own count of a group
# of processes: each PHP container and the Python database container (as
# `docker stats` shows them), and the Python service's systemd unit. So both
# backends are counted the same way. The highest sum is the "peak". The CPU
# time of each part is read at the start and the end of each level.
#
# One endpoint per call, and the levels only go up: Python's RAM is only ever
# reported "since the fresh start", so a level's peak includes the levels before.
# Right after the fresh start, IDLE seconds without load give "RAM at rest";
# after the last level, IDLE seconds more give "RAM after", which shows memory
# that the backend kept.
#
# =============================================================================
# 4. THE FRESH START (FRESH=1, the default)
# =============================================================================
#
# Why. A database keeps the data it has read in memory (its buffer pool),
# so its RAM grows with use. Python's MariaDB had served the live system
# for days (126 MiB); PHP's would start just now (about 80 MiB). Measured
# like that, the difference would come from their history, not from the
# backends. So both are restarted first, and both start from the same state.
#
# What. The script stops the backend and its database, then starts both:
#
#   python   sudo systemctl stop daas-auth-python.service
#            docker compose stop mariadb                  (in $PY_REPO)
#            sudo systemctl start daas-auth-python.service
#                                     (its start step starts MariaDB again)
#   php      make down, then make up-release-test         (in the PHP repo)
#
# Only "stop", and "down" without -v, are used: the data stays.
#
# Then it waits. `systemctl start` returns before uvicorn listens, and
# PHP's database needs a moment too. So the script tries the login every
# 2 s, up to READY_TIMEOUT seconds, and starts measuring once it works.
#
# Note: Python is the live service. During its restart (about 20 s) logins
# and Quart's requests fail. Quart's own token is stored in the database,
# so it survives the restart; Quart needs no restart.
#
# =============================================================================
# 5. HOW PHP AND PYTHON ARE COMPARED
# =============================================================================
#
# perf-compare.sh runs this script for PHP and Python, both endpoints, in a new
# random order in each round, and puts medians and min–max side by side.
# Every call of this script adds its lines to the same file, with a column
# for the backend (target), the client, the endpoint and the level:
#
#   column -t -s$'\t' "$LOG_DIR/runs.tsv"
#
# =============================================================================
# 6. SETTINGS (environment variables; the defaults are the real measurement)
# =============================================================================
#
#   TARGET      python or php                required, no default
#
#   ENDPOINT    session or login             required, no default
#
#   CLIENT      curl or wrk                  default curl
#
#   FRESH       1: restart first (part 4)    default 1. 0: measure as it runs
#
#   READY_TIMEOUT  max. wait for a working   default 180 (seconds)
#               login before measuring
#
#   LEVELS      parallel connections         default "1 2 4 8 16 32 64"
#
#   N_SESSION   token checks per level       default 2000 (curl only)
#
#   N_LOGIN     logins per level             default 500 (curl only)
#
#   DURATION    seconds per level            default 20 (wrk only)
#
#   SETTLE      pause after each level       default 2 (seconds)
#
#   SAMPLE      time between RAM readings    default 0.2 (seconds)
#
#   IDLE        how long "RAM at rest" and   default 5 (seconds)
#               "RAM after" are sampled
#
#   LABEL       a note for the log file name default none
#
#   SERIES      groups the calls of one      default none (perf-compare.sh sets it)
#               comparison in runs.tsv
#
#   AUTH_TOML   path to Quart's auth.toml    required, no default
#
#   LOG_DIR     where the results go         required, no default
#
#   PY_REPO     daas-auth-python checkout    required when TARGET=python
#
#   PHP_REPO    PHP backend checkout         required when TARGET=php
#
# These follow from TARGET; set one only to measure something else:
#
#   BASE        the backend's address        python: http://127.0.0.1:5003
#                                            php:    http://127.0.0.1:5002
#
#   MEM_DOCKER  containers to count          python: daas-auth-mariadb
#               (part of their name)         php:    daas-auth-php (all PHP containers)
#                                            Empty: none
#
#   MEM_CGROUP  further cgroups to count     python: the service's systemd unit
#               (paths under /sys/fs/cgroup) php:    none
#
# =============================================================================
# 7. WHAT IT LEAVES BEHIND
# =============================================================================
#
# In LOG_DIR:
#   <date>_<time>_<runtime>_<endpoint>_<client>[_<LABEL>].log
#                 the report, one row per level, the client's raw output
#   runs.tsv      one line per level, all calls ever made
#
# In the backend's database: every login is a real login. A curl login block
# sends 7 levels x 500 + 6 = 3506 logins; a session block 1 (for its token).
#   - Python stores one token row and one activity_log row per login.
#     activity_log keeps them for good.
#   - PHP stores token rows. Its daily cleanup deletes them once expired.
# The report prints the start and end time, so these rows can be found later.
# Only the right password is sent, so the login limit (it counts wrong
# passwords) is never reached.
#
# The admin password is read from auth.toml and never printed. It sits in
# a temporary file only this user can read, deleted when the script ends.
# The token, too, is passed in files and environment, not on a command line.

set -uo pipefail

TARGET=${TARGET:-}
ENDPOINT=${ENDPOINT:-}
CLIENT=${CLIENT:-curl}
: "${AUTH_TOML:?Set AUTH_TOML=/path/to/design-daas/src/config/auth.toml}"
: "${LOG_DIR:?Set LOG_DIR=/path/to/output-dir}"
[[ -f $AUTH_TOML ]] || { echo "AUTH_TOML not found: $AUTH_TOML" >&2; exit 1; }
case $TARGET in
    python) : "${PY_REPO:?Set PY_REPO=/path/to/daas-auth-python}"
            [[ -f $PY_REPO/compose.yaml ]] || { echo "compose.yaml not found in PY_REPO=$PY_REPO" >&2; exit 1; }
            d_base=http://127.0.0.1:5003 d_docker=daas-auth-mariadb
            d_cgroup=/sys/fs/cgroup/system.slice/daas-auth-python.service ;;
    php)    : "${PHP_REPO:?Set PHP_REPO=/path/to/design-daas-application-backend}"
            [[ -d $PHP_REPO ]] || { echo "PHP_REPO not found: $PHP_REPO" >&2; exit 1; }
            d_base=http://127.0.0.1:5002 d_docker=daas-auth-php d_cgroup= ;;
    *)      echo "set TARGET=python or TARGET=php (header, part 2)" >&2; exit 1 ;;
esac
case $ENDPOINT in
    session) EP_PATH=/oauth2/user/session ;;
    login)   EP_PATH=/oauth2/user/token ;;
    *)       echo "set ENDPOINT=session or ENDPOINT=login (header, part 2)" >&2; exit 1 ;;
esac
case $CLIENT in
    curl|wrk) ;;
    *) echo "set CLIENT=curl or CLIENT=wrk (header, part 3)" >&2; exit 1 ;;
esac
FRESH=${FRESH:-1}
READY_TIMEOUT=${READY_TIMEOUT:-180}

BASE=${BASE:-$d_base}
LEVELS=${LEVELS:-1 2 4 8 16 32 64}
N_SESSION=${N_SESSION:-2000}
N_LOGIN=${N_LOGIN:-500}
DURATION=${DURATION:-20}
SETTLE=${SETTLE:-2}
SAMPLE=${SAMPLE:-0.2}
IDLE=${IDLE:-5}
MEM_DOCKER=${MEM_DOCKER-$d_docker}  # not use ":" like other settings to be able to set empty
MEM_CGROUP=${MEM_CGROUP-$d_cgroup}  # the same
LABEL=${LABEL:-}
SERIES=${SERIES:-}
LUA=$(dirname "$(readlink -f "$0")")/perf-load.lua
URL=$BASE$EP_PATH
[[ $ENDPOINT == session ]] && N=$N_SESSION || N=$N_LOGIN

command -v "$CLIENT" >/dev/null || { echo "$CLIENT not found (sudo apt install $CLIENT)" >&2; exit 1; }
if [[ $CLIENT == wrk && ! -r $LUA ]]; then
    echo "wrk needs $LUA next to this script" >&2
    exit 1
fi
for c in $LEVELS; do
    if [[ $CLIENT == curl ]] && ((c > N)); then
        echo "level $c is above the request count $N: each connection needs one request at least" >&2
        exit 1
    fi
done

# runs.tsv's columns. A runs.tsv of version 1 (ab) has other ones; lines added to
# it would not line up, so stop before measuring anything.
TSV="$LOG_DIR/runs.tsv"
tsv_header() {
    printf '%s\t' started label series client target runtime build fresh endpoint \
        c n complete ok errors rps mean_ms p50_ms p95_ms p99_ms littles_c ram_peak_mib \
        ram_parts_peak cpu_ms_per_req cpu_parts_ms samples failed_reads client_exit \
        ram_rest_mib ram_after_mib | sed 's/\t$/\n/'
}
if [[ -f $TSV && $(head -1 "$TSV") != "$(tsv_header)" ]]; then
    echo "$TSV has the columns of an older version of this script: use another LOG_DIR" >&2
    exit 1
fi

# ---- the temp folder ------------------------------------------------------------
TMP=$(mktemp -d)
SAMPLER=        # later holds process ID of the RAM sampler while sampler runs in background
trap '[[ -n $SAMPLER ]] && kill "$SAMPLER" 2>/dev/null; rm -rf "$TMP"' EXIT

# ---- the login form -------------------------------------------------------------
# Credentials from auth.toml, as in perf-baseline.sh, never printed. URL-encoded
# once here, so the + in the password goes out as %2B; the clients send the file as is.
python3 - "$AUTH_TOML" "$TMP/login.body" <<'PY'
import sys, tomllib, urllib.parse
r = tomllib.load(open(sys.argv[1], 'rb'))['auth']['remote']
open(sys.argv[2], 'w').write(urllib.parse.urlencode({
    'username': r['username'], 'password': r['password'], 'client_id': r['clientid'],
    'grant_type': 'password', 'scope': r['scope']}))
PY

# ---- fresh start (header, part 4) ----------------------------------------------
# Stop the backend and its database, then start both again. A failed step
# stops the script, and says how to bring the live Python service back.
FRESH_AT=-
if [[ $FRESH == 1 ]]; then
    FRESH_AT=$(date '+%H:%M:%S')
    echo "fresh start of $TARGET" >&2
    if [[ $TARGET == python ]]; then
        back="bring it back: sudo systemctl start daas-auth-python.service"
        sudo -v || exit 1                   # ask for the password now, not halfway through
        sudo systemctl stop daas-auth-python.service || exit 1
        (cd "$PY_REPO" && docker compose stop mariadb) ||
            { echo "stopping MariaDB failed; $back" >&2; exit 1; }
        sudo systemctl start daas-auth-python.service ||
            { echo "the start failed, the live service is DOWN; $back" >&2; exit 1; }
    else
        (cd "$PHP_REPO" && make down && make up-release-test) ||
            { echo "restarting PHP failed" >&2; exit 1; }
    fi
fi

# ---- wait for a working login -----------------------------------------------------
# This login is also the one whose token all session checks reuse. Right after
# a start the service may not listen yet (status 000) or its database may not
# be ready, so try every 2 s until it works or READY_TIMEOUT has passed.
waited=0
while :; do
    st=$(curl -s --max-time 15 -o "$TMP/first" -w '%{http_code}' \
        -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @"$TMP/login.body" \
        "$BASE/oauth2/user/token")
    [[ $st == 200 ]] && break
    if ((waited >= READY_TIMEOUT)); then
        echo "no working login against $BASE after ${waited}s (last status $st), nothing measured" >&2
        exit 1
    fi
    sleep 2
    waited=$((waited + 2))
done
echo "  login works after ${waited}s" >&2
TOK=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["access_token"])' "$TMP/first")

# ---- helpers --------------------------------------------------------------------

# code_rev <dir> -> short commit of the git repo at <dir>, "-dirty" if it has
# uncommitted changes, "-" if <dir> is not a repo.
code_rev() {
    local rev
    rev=$(git -C "$1" rev-parse --short HEAD 2>/dev/null) || { echo -; return; }
    [[ -n $(git -C "$1" status --porcelain 2>/dev/null) ]] && rev+=-dirty
    echo "$rev"
}

# host_state -> "<MiB available> of <MiB total> MiB available, load <1 5 15 min>"
host_state() {
    awk '/^MemTotal/ {t = $2} /^MemAvailable/ {a = $2}
         END {printf "%d of %d MiB available", a / 1024, t / 1024}' /proc/meminfo
    echo ", load $(cut -d' ' -f1-3 /proc/loadavg)"
}

# ---- what is measured -------------------------------------------------------------
# PARTS are cgroup folders: one per container (MEM_DOCKER), plus MEM_CGROUP.
# Read after the fresh start, because PHP's containers are new ones then.
# RUNTIME and BUILD (image ID or code commit) name the target in the log and runs.tsv.
PARTS=() RUNTIME=- BUILD=-
: >"$TMP/target"
if [[ -n $MEM_DOCKER ]]; then
    while read -r id name; do
        cg=/sys/fs/cgroup/system.slice/docker-$id.scope
        if [[ ! -r $cg/memory.current || ! -r $cg/cpu.stat ]]; then
            echo "no readable cgroup for container $name ($cg)" >&2
            exit 1
        fi
        PARTS+=("$cg")
        read -r ref img < <(docker inspect -f '{{.Config.Image}} {{.Image}}' "$id")
        line="  [${#PARTS[@]}] container $name  image $ref ${img:7:12}"
        # Only the PHP containers have php; for the others the exec fails and is skipped.
        if php=$(docker exec "$name" php -r 'echo PHP_VERSION, "  opcache ",
                extension_loaded("Zend OPcache") ? "on" : "off", "  xdebug ",
                extension_loaded("xdebug") ? "on" : "off";' 2>/dev/null); then
            line+="  php $php"
            # apache-* sorts first, so this is the container that answers HTTP.
            [[ $RUNTIME == - ]] && RUNTIME="php ${php%% *}" BUILD=${img:7:12}
        fi
        echo "$line" >>"$TMP/target"
    done < <(docker ps --no-trunc --filter "name=$MEM_DOCKER" --format '{{.ID}} {{.Names}}' | sort -k2)
fi
for cg in $MEM_CGROUP; do
    if [[ ! -r $cg/memory.current || ! -r $cg/cpu.stat ]]; then
        echo "no readable cgroup at $cg" >&2
        exit 1
    fi
    PARTS+=("$cg")
    line="  [${#PARTS[@]}] cgroup ${cg#/sys/fs/cgroup/}"
    # The service's process: its program and the commit of the code it runs.
    if pid=$(head -1 "$cg/cgroup.procs" 2>/dev/null) && [[ -n $pid ]]; then
        exe=$(readlink "/proc/$pid/exe")
        ver=$("$exe" --version 2>&1 | head -1)
        cwd=$(readlink "/proc/$pid/cwd")
        rev=$(code_rev "$cwd")
        line+="  pid $pid  $exe ($ver)  cwd $cwd  code $rev"
        [[ $RUNTIME == - ]] && RUNTIME=$ver BUILD=$rev
    fi
    echo "$line" >>"$TMP/target"
done
if ((${#PARTS[@]} == 0)); then
    echo "nothing to measure: no container matches '$MEM_DOCKER', no cgroup in '$MEM_CGROUP'" >&2
    exit 1
fi

# ---- RAM and CPU sampler ------------------------------------------------------------
# Runs in the background while a level runs. On SIGTERM it writes four lines:
#   1. "<peak MiB> <mean MiB> <samples> <failed reads>" of the sum of all parts
#   2. each part's peak MiB
#   3. each part's mean MiB
#   4. each part's CPU time in µs between start and stop (cpu.stat usage_usec)
# in the order of PARTS ([1], [2], … in the report). Memory is memory.current
# minus inactive_file, the figure `docker stats` shows. A failed read means a
# part went away during the run; that sample's sum is then too low, so the
# report shows the count.
cat >"$TMP/sampler.py" <<'PY'
import signal, sys, time
interval, out, parts = float(sys.argv[1]), sys.argv[2], sys.argv[3:]
failed = 0

def mib(cg):
    global failed
    try:
        used = int(open(f'{cg}/memory.current').read())
        for line in open(f'{cg}/memory.stat'):
            if line.startswith('inactive_file '):
                used -= int(line.split()[1])
                break
        return used / 2**20
    except OSError:
        failed += 1
        return 0.0

def cpu_usec(cg):
    try:
        for line in open(f'{cg}/cpu.stat'):
            if line.startswith('usage_usec '):
                return int(line.split()[1])
    except OSError:
        pass
    return 0

stop = False
def on_term(*_):
    global stop
    stop = True
signal.signal(signal.SIGTERM, on_term)

cpu_start = [cpu_usec(p) for p in parts]
totals, peaks, sums = [], [0.0] * len(parts), [0.0] * len(parts)
while True:
    vals = [mib(p) for p in parts]
    totals.append(sum(vals))
    peaks = [max(a, b) for a, b in zip(peaks, vals)]
    sums = [a + b for a, b in zip(sums, vals)]
    if stop:
        break
    time.sleep(interval)
cpu = [cpu_usec(p) - s for p, s in zip(parts, cpu_start)]
with open(out, 'w') as f:
    f.write(f'{max(totals):.1f} {sum(totals) / len(totals):.1f} {len(totals)} {failed}\n')
    f.write(' '.join(f'{v:.1f}' for v in peaks) + '\n')
    f.write(' '.join(f'{v / len(totals):.1f}' for v in sums) + '\n')
    f.write(' '.join(str(v) for v in cpu) + '\n')
PY

sampler_start() { python3 "$TMP/sampler.py" "$SAMPLE" "$TMP/mem" "${PARTS[@]}" & SAMPLER=$!; }
sampler_stop()  { kill "$SAMPLER"; wait "$SAMPLER" 2>/dev/null; SAMPLER=; }

# ---- curl's settings ------------------------------------------------------------------
# One file, read with -K: the N requests of one level, the headers, and what
# curl writes per request. The token sits in this file, not on the command line.
# "Connection: close": a new connection for every request, as Quart and nginx do.
# No "silent": curl's own error messages (a timeout, a refused connection) go
# into the log; --no-progress-meter on the command line keeps the rest quiet.
{
    echo 'max-time = 120'
    echo 'header = "Connection: close"'
    echo 'write-out = "%{http_code} %{time_total}\n"'
    if [[ $ENDPOINT == session ]]; then
        echo "header = \"Authorization: Bearer $TOK\""
    else
        echo 'header = "Content-Type: application/x-www-form-urlencoded"'
        echo "data-binary = \"@$TMP/login.body\""
    fi
    for ((i = 0; i < N; i++)); do
        echo "url = \"$URL\""
        echo 'output = "/dev/null"'
    done
} >"$TMP/curl.cfg"

# ---- one level ---------------------------------------------------------------------------
# parse.py turns the client's output and the sampler's file into one row:
# c n complete ok errors rps mean p50 p95 p99 littles_c ram_peak ram_parts_peak
# cpu_ms_per_req cpu_parts_ms samples failed_reads client_exit
#   rps        successful answers (status 200) per second
#   p50…p99    curl: nearest rank over the successful requests, as in perf-baseline.sh
#              wrk: wrk's own percentiles over all completed requests
#   littles_c  rps x mean: should come out close to c (Little's law), a check
#   cpu_ms_per_req  CPU time of all parts together, per successful answer
cat >"$TMP/parse.py" <<'PY'
import math, sys
client, out, mem, c, n, wall_ns, rc = sys.argv[1:8]
lines = open(mem).read().splitlines()
peak, _, samples, failed = lines[0].split()
cpu = [int(v) for v in lines[3].split()]

if client == 'curl':
    rows = [l.split() for l in open(out) if l.strip()]
    ok = sorted(float(t) * 1000 for s, t in rows if s == '200')
    complete = sum(1 for s, _ in rows if s != '000')
    errors = len(rows) - len(ok) + max(0, int(n) - len(rows))  # missing lines count as errors
    seconds = int(wall_ns) / 1e9
    pct = lambda p: ok[max(0, math.ceil(p / 100 * len(ok)) - 1)] if ok else float('nan')
    mean = sum(ok) / len(ok) if ok else float('nan')
    p50, p95, p99 = pct(50), pct(95), pct(99)
    n_ok, n_sent = len(ok), n
else:
    # perf-load.lua's done(): requests duration_us connect read write status timeout mean p50 p95 p99 (ms)
    v = open(out).read().split()
    requests, duration_us = int(v[0]), int(v[1])
    connect, read, write, status, timeout = (int(x) for x in v[2:7])
    mean, p50, p95, p99 = (float(x) for x in v[7:11])
    n_ok = requests - status
    errors = status + connect + read + write + timeout
    complete, n_sent = requests, str(requests)
    seconds = duration_us / 1e6

rps = n_ok / seconds if seconds > 0 else float('nan')
cpu_ms = sum(cpu) / 1000 / n_ok if n_ok else float('nan')
cpu_parts = ','.join(f'{v / 1000 / n_ok:.2f}' if n_ok else '-' for v in cpu)
f = lambda x: '-' if x != x else f'{x:.1f}'   # x != x: not a number
print('\t'.join([c, n_sent, str(complete), str(n_ok), str(errors), f(rps), f(mean),
                 f(p50), f(p95), f(p99), f(rps * mean / 1000), peak,
                 ','.join(lines[1].split()), f'{cpu_ms:.2f}' if n_ok else '-', cpu_parts,
                 samples, failed, rc]))
PY

# level <c> -> one row in $TMP/rows, the client's output in $TMP/raw
level() {
    local c=$1 rc t0 t1 threads
    sampler_start
    t0=$(date +%s%N)
    if [[ $CLIENT == curl ]]; then
        # -Z: in parallel, --parallel-max: c at a time, --parallel-immediate:
        # open the c connections at once instead of waiting for the first one.
        # --no-progress-meter: in parallel mode curl 7.88 draws its progress
        # table even with -s; this option is the one that turns it off.
        curl --no-progress-meter -K "$TMP/curl.cfg" -Z --parallel-immediate --parallel-max "$c" \
            >"$TMP/client.out" 2>"$TMP/client.err"
        rc=$?
    else
        # wrk: c connections, spread over up to 4 threads; a request may take 60 s.
        threads=$((c < 4 ? c : 4))
        rm -f "$TMP/wrk.res"
        PERF_METHOD=$([[ $ENDPOINT == session ]] && echo GET || echo POST) \
        PERF_TOKEN=$([[ $ENDPOINT == session ]] && echo "$TOK") \
        PERF_BODY_FILE=$([[ $ENDPOINT == login ]] && echo "$TMP/login.body") \
        PERF_OUT="$TMP/wrk.res" \
            wrk -t "$threads" -c "$c" -d "${DURATION}s" --timeout 60s -s "$LUA" "$URL" \
            >"$TMP/client.err" 2>&1
        rc=$?
        cp "$TMP/wrk.res" "$TMP/client.out" 2>/dev/null || : >"$TMP/client.out"
    fi
    t1=$(date +%s%N)
    sampler_stop
    { echo "### $CLIENT  $ENDPOINT  c=$c  exit $rc"; cat "$TMP/client.err"; echo; } >>"$TMP/raw"
    if [[ ! -s $TMP/client.out ]]; then
        echo "  c=$c: $CLIENT wrote no result (exit $rc), see the log" >&2
        printf '%s\t' "$c" "$N" 0 0 "$N" - - - - - - - - - - - - "$rc" | sed 's/\t$/\n/' >>"$TMP/rows"
    else
        python3 "$TMP/parse.py" "$CLIENT" "$TMP/client.out" "$TMP/mem" "$c" "$N" \
            "$((t1 - t0))" "$rc" >>"$TMP/rows"
    fi
    [[ $CLIENT == curl ]] && sed "s/^/$c /" "$TMP/client.out" >>"$TMP/samples"
    sleep "$SETTLE"
}

# ---- run ------------------------------------------------------------------------------

STARTED=$(date '+%Y-%m-%d %H:%M:%S %Z')
STARTED_UTC=$(date -u '+%Y-%m-%d %H:%M:%S')
T0=$(date +%s)
HOST_BEFORE=$(host_state)
: >"$TMP/rows" ; : >"$TMP/raw" ; : >"$TMP/samples"

what=$([[ $CLIENT == curl ]] && echo "$N requests" || echo "${DURATION}s")
echo "measuring $ENDPOINT on $BASE with $CLIENT: levels $LEVELS, $what each" >&2

echo "  RAM at rest, ${IDLE} s" >&2
sampler_start; sleep "$IDLE"; sampler_stop
read -r _ REST_MIB REST_N REST_FAILED <"$TMP/mem"
REST_PARTS=$(sed -n 3p "$TMP/mem")

# Untimed warm-up of this endpoint only: opens the DB connections, fills caches.
# Only this endpoint, so a session block's RAM holds no login's memory but the first one's.
if [[ $ENDPOINT == session ]]; then
    for ((i = 0; i < 20; i++)); do
        curl -s -o /dev/null -K <(grep -E '^header' "$TMP/curl.cfg") "$URL"
    done
else
    for ((i = 0; i < 5; i++)); do
        curl -s -o /dev/null -K <(grep -E '^(header|data-binary)' "$TMP/curl.cfg") "$URL"
    done
fi

for c in $LEVELS; do
    printf '\r  %s %s c=%-3s ' "$CLIENT" "$ENDPOINT" "$c" >&2
    level "$c"
done
echo >&2

echo "  RAM after, ${IDLE} s" >&2
sampler_start; sleep "$IDLE"; sampler_stop
read -r _ AFTER_MIB AFTER_N AFTER_FAILED <"$TMP/mem"
AFTER_PARTS=$(sed -n 3p "$TMP/mem")

FINISHED_UTC=$(date -u '+%Y-%m-%d %H:%M:%S')
DURATION_RUN=$(($(date +%s) - T0))
HOST_AFTER=$(host_state)
nlev=$(wc -w <<<"$LEVELS")
if [[ $ENDPOINT == session ]]; then
    LOGINS=1                                    # the one for the token
elif [[ $CLIENT == curl ]]; then
    LOGINS=$((nlev * N_LOGIN + 6))
else
    LOGINS="$(awk -F'\t' '{s += $3} END {print s + 6}' "$TMP/rows") (wrk: as many as it managed)"
fi

# ---- the table ----------------------------------------------------------------------------
table() {
    awk -F'\t' 'BEGIN {
            printf "%4s %6s %6s %8s %8s %8s %8s %8s %6s %9s %8s\n",
                   "c", "ok", "errors", "req/s", "mean", "p50", "p95", "p99", "c est", "RAM peak", "CPU/req"
        }
        {
            printf "%4s %6s %6s %8s %8s %8s %8s %8s %6s %9s %8s\n",
                   $1, $4, $5, $6, $7, $8, $9, $10, $11, $12, $14
        }
        END {
            print "(times in ms, RAM in MiB since the fresh start, CPU ms per answer, all parts;"
            print " c est = req/s x mean, should be close to c)"
        }' "$TMP/rows"
}

# ---- report and logs ------------------------------------------------------------------------

safe() { local s=${1//[^A-Za-z0-9._-]/-}; echo "${s,,}"; }
NAME=
for part in "$RUNTIME" "$ENDPOINT" "$CLIENT" "$LABEL"; do
    [[ -n $part && $part != - ]] && NAME+="_$(safe "$part")"
done
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/$(date -d "@$T0" +%Y-%m-%d_%H%M%S)$NAME.log"
per_part() { awk '{for (i = 1; i <= NF; i++) printf "[%d] %s  ", i, $i}' <<<"$1"; }

{
    echo "perf-load  $STARTED  $TARGET $ENDPOINT  BASE=$BASE  client $CLIENT${SERIES:+  series=$SERIES}${LABEL:+  label=$LABEL}"
    if [[ $CLIENT == curl ]]; then
        echo "levels  $LEVELS  $N requests per level  ($(curl --version | head -1 | cut -d' ' -f1-2), HTTP/1.1, Connection: close)"
    else
        echo "levels  $LEVELS  ${DURATION}s per level  ($(wrk -v 2>&1 | head -1 | cut -d' ' -f1-2), HTTP/1.1, Connection: close)"
    fi
    echo "host    $(hostname)  kernel $(uname -r)  $(nproc) CPUs  run took ${DURATION_RUN}s"
    echo "before  $HOST_BEFORE"
    echo "after   $HOST_AFTER"
    echo "target"
    cat "$TMP/target"
    if [[ $FRESH == 1 ]]; then
        echo "fresh start  backend and database restarted at $FRESH_AT, login worked after ${waited}s"
    else
        echo "fresh start  no (FRESH=0): measured as it was running"
    fi
    echo "RAM at rest  $REST_MIB MiB (mean of $REST_N samples over ${IDLE}s, $REST_FAILED failed reads)"
    echo "  per part   $(per_part "$REST_PARTS")"
    echo "RAM after    $AFTER_MIB MiB (mean of $AFTER_N samples over ${IDLE}s after the last level, $AFTER_FAILED failed reads)"
    echo "  per part   $(per_part "$AFTER_PARTS")"
    echo "logins sent  $LOGINS, from $STARTED_UTC to $FINISHED_UTC UTC (to find their activity_log rows)"
    echo
    table
} | tee "$LOG"

{
    echo
    echo "# every level: c n complete ok errors req/s mean p50 p95 p99 c_est ram_peak ram_parts_peak cpu_ms_per_req cpu_parts_ms samples failed_reads client_exit"
    cat "$TMP/rows"
    echo
    echo "# the client's messages per level"
    cat "$TMP/raw"
    if [[ $CLIENT == curl ]]; then
        echo
        echo "# every request: <level> <http status> <seconds>"
        cat "$TMP/samples"
    else
        echo
        echo "# wrk prints no single requests; its summary per level is in the rows above"
    fi
} >>"$LOG"

# runs.tsv across all calls. The first columns name the call, so PHP and Python,
# curl and wrk, lines can stand in one file.
if [[ ! -f $TSV ]]; then
    tsv_header >"$TSV"
fi
awk -v OFS='\t' -v s="$STARTED" -v l="${LABEL:--}" -v se="${SERIES:--}" -v cl="$CLIENT" \
    -v t="$TARGET" -v r="$RUNTIME" -v d="$BUILD" -v f="$FRESH" -v e="$ENDPOINT" \
    -v rest="$REST_MIB" -v after="$AFTER_MIB" \
    '{print s, l, se, cl, t, r, d, f, e, $0, rest, after}' "$TMP/rows" >>"$TSV"

echo "log: $LOG" >&2
echo "all calls: column -t -s\$'\\t' $TSV" >&2
