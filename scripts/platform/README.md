# Platform Helper Scripts

Helper scripts used to operate and verify the single-host DESIGN DaaS lab installation in Chapter 4 (Section 4.6) of the bachelor's thesis.

For publication, host-specific file paths and LAN IP addresses were replaced with required environment variables (`${VAR:?...}`) so missing or invalid paths fail immediately; all service checks and startup/shutdown steps are identical to the versions executed on the lab host.

## Files and Required Parameters

- `daas-status.sh` — Checks all 16 layers of the single-host installation (`--auth` additionally runs an OAuth2 password, session, and Quart delegation round-trip).
  ```bash
  AUTH_TOML=/path/to/design-daas/src/config/auth.toml ./daas-status.sh [--auth]
  ```
  Optional overrides: `HOST_IP` (default `127.0.0.1` for `--resolve`), `FRONT_HOST` (`front1.cluster.local`), `CLUSTER_HOST` (`cluster.daas-design.de`), `AUTH_HOST` (`backend.application.daas-design.de`).

- `daas-up.sh` — Verifies `enable_auth_endpoint = false` in `auth.toml`, restarts `daas-auth-python.service` (`:5003`) and `daas.service` (Quart orchestrator, `:5000`) in dependency order, and runs `daas-status.sh --auth`.
  ```bash
  AUTH_TOML=/path/to/design-daas/src/config/auth.toml [LAN_IP=192.168.2.100] ./daas-up.sh
  ```

- `daas-down.sh` — Stops `daas.service`, `daas-auth-python.service`, and its MariaDB container while keeping the `daas-auth_mariadb-data` Docker volume intact.
  ```bash
  PY_REPO=/path/to/daas-auth-python ./daas-down.sh
  ```

- `daas-certs.sh` — Creates/reuses the local `DESIGN DaaS Lab CA` and issues an nginx leaf certificate (`/etc/nginx/ssl/selfsigned.crt`, max. 397 days) with `subjectAltName` entries (`IP.1 = $LAN_IP`, `IP.2 = 127.0.0.1`, plus the lab DNS names).
  ```bash
  sudo LAN_IP=192.168.2.100 ./daas-certs.sh
  ```

## Script History and Host Configurations

- The underlying `daas-status.sh` and `daas-down.sh` logic dates from 2026-11-08 (producing `16 up, 0 down` after cutover in Section 4.6.7); `daas-certs.sh` dates from 2026-10-12. `daas-up.sh` reflects the 2026-11-27 post-cutover state starting `daas-auth-python.service` instead of the legacy PHP container and enforcing the `enable_auth_endpoint = false` pre-check.
- Host-specific `nginx` virtual-host files and `systemd` unit files from the lab VMs are available from the author on request.
