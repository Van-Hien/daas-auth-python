#!/usr/bin/env bash
#
# daas-down.sh — stop the DESIGN DaaS system cleanly.
#
#   PY_REPO=/path/to/daas-auth-python ./daas-down.sh
#
# Stops in reverse dependency order: Quart first (it asks the auth service about
# every request and creates the daas-0-* containers), then the auth service.
#
# This script is SAFE. Stopping a container keeps its Docker volume, and that is
# where the service's database lives. The command that destroys it is
# `docker compose down -v`, which is not used here.

# -u: abort on an unset variable. -o pipefail: a pipeline fails if any stage
# fails. No -e on purpose: if one step fails, the next one still runs, so as
# much as possible gets stopped.
set -uo pipefail

: "${PY_REPO:?Set PY_REPO=/path/to/daas-auth-python}"
[[ -f $PY_REPO/compose.yaml ]] || { echo "compose.yaml not found in PY_REPO=$PY_REPO" >&2; exit 1; }

# ANSI colour escapes. $'...' makes bash turn \e into a real ESC character.
GRN=$'\e[32m'; DIM=$'\e[2m'; RST=$'\e[0m'

echo
echo "Stopping DESIGN DaaS"
echo

echo "  1. Quart (daas.service)"
# Also stops the daas-0-* containers: they are AutoRemove=true, so they are
# removed when Quart exits and recreated on the next start.
# The unit stays enabled, so Quart still comes back on the next boot.
sudo systemctl stop daas.service

echo "  2. Auth service and its MariaDB"
sudo systemctl stop daas-auth-python.service
# The unit starts MariaDB again by itself, so `stop` here is safe.
docker compose -f "$PY_REPO/compose.yaml" stop mariadb

echo
echo "  ${GRN}Stopped.${RST}"
echo "  ${DIM}Your data is intact: it is in the Docker volume daas-auth_mariadb-data.${RST}"
echo "  ${DIM}Restart with daas-up.sh.${RST}"
echo
