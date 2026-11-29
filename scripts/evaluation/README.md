# Evaluation Scripts and Results

Contract-verification and load-testing scripts used in Chapter 4 (Section 4.4) and Chapter 5 (Sections 5.1 and 5.4) of the bachelor's thesis.

For publication, hard-coded host paths and target addresses from the measurement VM were extracted into required environment variables (`${VAR:?...}`) so missing or invalid paths fail immediately; all HTTP checks, load-generation logic, and cgroup sampling code are unchanged from the measurement runs (2026-11-09 and 2026-11-12). The files in `results/` and `perf-load.lua` are byte-for-byte unchanged.

## Scripts and Required Parameters

- `contract-suite.sh` — Runs the API contract checks against the legacy PHP backend (`:5002`, `TARGET=php`) or the Python service (`:5003`, `TARGET=rewrite`).
  ```bash
  AUTH_TOML=/path/to/design-daas/src/config/auth.toml BASE=http://127.0.0.1:5002 ./contract-suite.sh
  AUTH_TOML=/path/to/design-daas/src/config/auth.toml BASE=http://127.0.0.1:5003 ./contract-suite.sh
  ```

- `perf-load.sh` — Closed-loop parallel benchmark (`c = 1, 2, 4, 8, 16, 32, 64`) for `GET /oauth2/user/session` (2,000 requests/step) and `POST /oauth2/user/token` (500 requests/step), sampling peak RAM every `0.2 s` (`memory.current` minus `inactive_file`) and reading CPU time from cgroup `cpu.stat`.
  ```bash
  PY_REPO=/path/to/daas-auth-python AUTH_TOML=/path/to/auth.toml LOG_DIR=./out \
    TARGET=python ENDPOINT=session bash perf-load.sh

  PHP_REPO=/path/to/design-daas-application-backend AUTH_TOML=/path/to/auth.toml LOG_DIR=./out \
    TARGET=php ENDPOINT=login bash perf-load.sh
  ```

- `perf-load.lua` — `wrk` helper script loaded by `perf-load.sh` from its own directory.

- `perf-compare.sh` — Executes randomized interleaved rounds across `{PHP, Python} × {session, login}` with `curl` and `wrk`, restarting the target backend and database before each block.
  ```bash
  PY_REPO=/path/to/daas-auth-python PHP_REPO=/path/to/design-daas-application-backend \
    AUTH_TOML=/path/to/auth.toml LOG_DIR=./out bash perf-compare.sh
  ```

## Host Requirements and Credentials

- Requires Linux with cgroup v2, `bash`, `curl`, `jq`, `python3` (>= 3.11), `wrk`, `docker`, and `sudo`.
- The synthetic password literal in `contract-suite.sh` (`Mango-Velvet-Quartz-42!`) is used exclusively for temporary `contract-*` accounts created and deleted during the run; admin credentials are read at runtime from `AUTH_TOML` and never printed.

## Measured Versions

- **Python service:** `v1.0.1` (commit `7553012`), Python `3.13.16`, MariaDB `10.11`
- **PHP legacy component:** commit `f743701`, PHP `8.2.35` (release container image `7ee927f79477` with OPcache enabled and Xdebug disabled for load tests; dev container via `make up` for the contract run)
- **Orchestrator on the host:** fork commit `823959a`

## Result Files (`results/`)

- `contract-suite-php-2026-11-12.txt` (`35 ok, 0 failed`) and `contract-suite-python-v1.0.1.txt` (`39 ok, 0 failed`, raw terminal output including ANSI color escapes) — support **Section 4.4** and **Section 5.1, Table 5.2 (`tab:Bew_Vertrag`)**.
- `perf-load-run2/compare.tsv`, `perf-load-run2/runs.tsv`, `perf-load-run2/compare-2026-11-09_133652.log`, and the 32 per-block `.log` files in `perf-load-run2/` (series `compare-2026-11-09_133652`, 4 interleaved rounds per tool, 32 blocks / 224 steps, 0 errors) — support **Section 5.4** and **Figures 5.1–5.3 (`fig:Bew_DurchsatzSitzung`, `fig:Bew_DurchsatzAnmeldung`, `fig:Bew_Speicher`)**.
- Redacted `.har` browser recordings (Appendix A, Table A.4) and logs from earlier calibration/discarded runs are available from the author on request.
