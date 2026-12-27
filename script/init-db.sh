#!/bin/sh
set -eu
export PGHOST=/var/run/postgresql PGUSER="$POSTGRES_USER" PGDATABASE="$POSTGRES_DB"
exec /opt/gatewong/script/db.sh up
