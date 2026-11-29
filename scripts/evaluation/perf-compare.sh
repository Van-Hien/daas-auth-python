#!/usr/bin/env bash
#
# perf-compare.sh — PHP against Python under parallel load, in interleaved rounds.
#
# =============================================================================
# 1. WHAT IT DOES
# =============================================================================
#
# One round = 4 blocks: {PHP, Python} x {token check, login}. Each block is one
# call of perf-load.sh: a fresh restart of that backend, then all levels of
# one endpoint. Each round puts the 4 blocks in a new random order.
#
#   ROUNDS      rounds with curl (the main measurement)
#   ROUNDS_WRK  rounds with wrk afterwards (a cross-check with a second tool)
#
# At the end it puts PHP and Python side by side: per level, the median of
# all rounds and the smallest and largest value (min–max).
#
# Why mixed and shuffled: on a shared host the speed drifts (other VMs, the
# host's own work). If all PHP blocks ran first and all Python blocks after,
# a drift would look like a difference between the backends. Mixed in random
# order, it spreads over both ("randomized multiple interleaved trials",
# LOAD-TEST.md §4).
#
# While a Python block runs, PHP is stopped, so it takes no RAM or CPU from
# the host. Python is the live service and keeps running during PHP blocks.
#
# =============================================================================
# 2. HOW TO RUN
# =============================================================================
#
#   PY_REPO=/path/to/daas-auth-python PHP_REPO=/path/to/php-backend \
#   AUTH_TOML=/path/to/auth.toml LOG_DIR=./out bash perf-compare.sh
#
# It asks for your sudo password once (Python's restarts need it) and keeps
# sudo awake while it runs. It takes about 55 min (an estimate). Leave the
# host alone meanwhile. When it ends, PHP is stopped and Python is running.
#
# A quick try (~3 min), into its own folder:
#
#   PY_REPO=/path/to/daas-auth-python PHP_REPO=/path/to/php-backend \
#   AUTH_TOML=/path/to/auth.toml LOG_DIR=./out-calib \
#   ROUNDS=1 ROUNDS_WRK=0 LEVELS="1 2" N_SESSION=20 N_LOGIN=4 IDLE=1 bash perf-compare.sh
#
# =============================================================================
# 3. SETTINGS (environment variables)
# =============================================================================
#
#   ROUNDS      rounds with curl             default 4
#   ROUNDS_WRK  rounds with wrk              default 1 (0: no wrk)
#   SERIES      name of this comparison      default compare-<date>_<time>
#   PY_REPO     daas-auth-python checkout    required, no default
#   PHP_REPO    PHP backend checkout         required, no default
#   AUTH_TOML   path to Quart's auth.toml    required, no default
#   LOG_DIR     where the results go         required, no default
#
# perf-load.sh's settings (LEVELS, N_SESSION, N_LOGIN, DURATION, IDLE, SETTLE,
# SAMPLE) are passed on as they are.
#
# =============================================================================
# 4. WHAT IT LEAVES BEHIND
# =============================================================================
#
# In LOG_DIR:
#   <SERIES>.log   the order of the blocks, every block's report, the tables
#   compare.tsv    one line per series, client, endpoint, level and backend:
#                  median, min and max over the rounds
#   and what perf-load.sh writes: one log per block, its lines in runs.tsv
#
# Logins: with the defaults, about 4 x 3506 with curl and a few thousand with
# wrk, per backend. Python keeps an activity_log row for each.

set -uo pipefail

ROUNDS=${ROUNDS:-4}
ROUNDS_WRK=${ROUNDS_WRK:-1}
: "${PY_REPO:?Set PY_REPO=/path/to/daas-auth-python}"
: "${PHP_REPO:?Set PHP_REPO=/path/to/design-daas-application-backend}"
: "${AUTH_TOML:?Set AUTH_TOML=/path/to/design-daas/src/config/auth.toml}"
: "${LOG_DIR:?Set LOG_DIR=/path/to/output-dir}"
[[ -f $PY_REPO/compose.yaml ]] || { echo "compose.yaml not found in PY_REPO=$PY_REPO" >&2; exit 1; }
[[ -d $PHP_REPO ]]             || { echo "PHP_REPO not found: $PHP_REPO" >&2; exit 1; }
[[ -f $AUTH_TOML ]]            || { echo "AUTH_TOML not found: $AUTH_TOML" >&2; exit 1; }
SERIES=${SERIES:-compare-$(date +%Y-%m-%d_%H%M%S)}
export PY_REPO PHP_REPO AUTH_TOML LOG_DIR SERIES    # perf-load.sh reads these
HERE=$(dirname "$(readlink -f "$0")")

if ((ROUNDS_WRK > 0)) && ! command -v wrk >/dev/null; then
    echo "wrk not found: sudo apt install wrk, or set ROUNDS_WRK=0" >&2
    exit 1
fi

mkdir -p "$LOG_DIR"
SLOG="$LOG_DIR/$SERIES.log"
KEEP=       # later holds the process ID of the loop that keeps sudo awake
php_down() { (cd "$PHP_REPO" && make down >/dev/null 2>&1); }
trap '[[ -n $KEEP ]] && kill "$KEEP" 2>/dev/null; php_down' EXIT

# One password now; then renew sudo's timestamp every minute, without asking,
# so a Python restart in round 4 does not stop and wait for a password.
sudo -v || exit 1
( while sleep 60; do sudo -n -v 2>/dev/null || exit; done ) &
KEEP=$!

say() { echo "$*" | tee -a "$SLOG" >&2; }
say "perf-compare  series $SERIES  started $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "rounds: $ROUNDS with curl, $ROUNDS_WRK with wrk; levels ${LEVELS:-1 2 4 8 16 32 64}"

# run_round <client> <round number>: the 4 blocks in random order. A failed
# block stops the series: its numbers would be missing from the medians.
run_round() {
    local client=$1 r=$2 block target endpoint rc
    for block in $(printf '%s\n' python:session python:login php:session php:login | shuf); do
        target=${block%:*} endpoint=${block#*:}
        [[ $target == python ]] && php_down
        say ""
        say "=== round $r ($client): $target $endpoint  $(date +%H:%M:%S)"
        TARGET=$target ENDPOINT=$endpoint CLIENT=$client FRESH=1 LABEL="round-$r" \
            bash "$HERE/perf-load.sh" 2>&1 | tee -a "$SLOG"
        rc=${PIPESTATUS[0]}
        if ((rc != 0)); then
            say "block failed (exit $rc): series stopped. Check: AUTH_TOML=$AUTH_TOML bash $HERE/../platform/daas-status.sh --auth"
            exit 1
        fi
    done
}

for ((r = 1; r <= ROUNDS; r++)); do run_round curl "$r"; done
for ((r = 1; r <= ROUNDS_WRK; r++)); do run_round wrk "$r"; done
php_down

# ---- side by side -----------------------------------------------------------------------
# From runs.tsv, the lines of this series: per client, endpoint, level and
# backend the median, min and max over the rounds. Printed as one table per
# client and endpoint, and written to compare.tsv.
python3 - "$LOG_DIR/runs.tsv" "$LOG_DIR/compare.tsv" "$SERIES" <<'PY' | tee -a "$SLOG"
import csv, os, statistics, sys
runs, out, series = sys.argv[1:4]
rows = [r for r in csv.DictReader(open(runs), delimiter='\t') if r['series'] == series]
groups = {}
for r in rows:
    groups.setdefault((r['client'], r['endpoint'], int(r['c']), r['target']), []).append(r)

def nums(rs, key):
    return [float(r[key]) for r in rs if r[key] not in ('-', '')]

def med(rs, key):
    v = nums(rs, key)
    return statistics.median(v) if v else None

def rng(rs, key):
    v = nums(rs, key)
    return (min(v), max(v)) if v else (None, None)

keys = ['rps', 'p50_ms', 'p95_ms', 'p99_ms', 'ram_peak_mib', 'cpu_ms_per_req', 'ram_rest_mib', 'ram_after_mib']
new = not os.path.exists(out)
with open(out, 'a') as f:
    if new:
        f.write('\t'.join(['series', 'client', 'endpoint', 'c', 'target', 'rounds', 'errors',
                           'rps_med', 'rps_min', 'rps_max', 'p50_med', 'p95_med', 'p99_med',
                           'ram_peak_med', 'ram_peak_min', 'ram_peak_max', 'cpu_ms_med',
                           'ram_rest_med', 'ram_after_med']) + '\n')
    for (client, ep, c, target), rs in sorted(groups.items()):
        errors = sum(int(r['errors']) for r in rs if r['errors'] not in ('-', ''))
        lo, hi = rng(rs, 'rps'); rlo, rhi = rng(rs, 'ram_peak_mib')
        vals = [med(rs, 'rps'), lo, hi, med(rs, 'p50_ms'), med(rs, 'p95_ms'), med(rs, 'p99_ms'),
                med(rs, 'ram_peak_mib'), rlo, rhi, med(rs, 'cpu_ms_per_req'),
                med(rs, 'ram_rest_mib'), med(rs, 'ram_after_mib')]
        f.write('\t'.join([series, client, ep, str(c), target, str(len(rs)), str(errors)] +
                          ['-' if v is None else f'{v:.1f}' for v in vals]) + '\n')

def fmt(v, w=6):
    return f'{"-":>{w}}' if v is None else f'{v:>{w}.1f}'

def span(rs, key):
    lo, hi = rng(rs, key)
    return '      -     ' if lo is None else f'{lo:5.0f}–{hi:<5.0f}'

for client in sorted({k[0] for k in groups}):
    for ep in ('session', 'login'):
        levels = sorted({k[2] for k in groups if k[0] == client and k[1] == ep})
        if not levels:
            continue
        n = max(len(groups.get((client, ep, c, t), [])) for c in levels for t in ('php', 'python'))
        tail = 'p95'    # the tail both endpoints can carry: login has only 500 requests per level
        print()
        print(f'{client} · {ep} · median of {n} rounds, [min–max] · times ms, RAM MiB, CPU ms per answer')
        print(f'{"c":>3} | {"PHP req/s":>9} {"[min–max]":>12} | {"Py req/s":>9} {"[min–max]":>12} | '
              f'{"PHP " + tail:>8} {"Py " + tail:>8} | {"PHP RAM":>8} {"Py RAM":>8} | '
              f'{"PHP CPU":>7} {"Py CPU":>7} | errors PHP/Py')
        for c in levels:
            p = groups.get((client, ep, c, 'php'), [])
            y = groups.get((client, ep, c, 'python'), [])
            err = lambda rs: sum(int(r['errors']) for r in rs if r['errors'] not in ('-', ''))
            print(f'{c:>3} | {fmt(med(p, "rps"), 9)} {span(p, "rps"):>12} | {fmt(med(y, "rps"), 9)} '
                  f'{span(y, "rps"):>12} | {fmt(med(p, "p95_ms"), 8)} {fmt(med(y, "p95_ms"), 8)} | '
                  f'{fmt(med(p, "ram_peak_mib"), 8)} {fmt(med(y, "ram_peak_mib"), 8)} | '
                  f'{fmt(med(p, "cpu_ms_per_req"), 7)} {fmt(med(y, "cpu_ms_per_req"), 7)} | '
                  f'{err(p)}/{err(y)}')
        for t, name in (('php', 'PHP'), ('python', 'Python')):
            rs = [r for c in levels for r in groups.get((client, ep, c, t), [])]
            print(f'    {name}: RAM at rest {fmt(med(rs, "ram_rest_mib"), 0)} MiB, '
                  f'after the block {fmt(med(rs, "ram_after_mib"), 0)} MiB (medians)')
        if ep == 'login':
            print('    login p99 rests on the slowest 5 of 500 requests per level: read p95 as the tail')
PY

say ""
say "finished $(date '+%Y-%m-%d %H:%M:%S %Z'); PHP stopped, Python running"
say "log: $SLOG"
say "all levels of all series: column -t -s\$'\\t' $LOG_DIR/compare.tsv"
