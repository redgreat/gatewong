#!/bin/sh
# Private child of db.sh, called in its 0700 work directory under the cutover lock.
set -eu
umask 077
: "${GW_ACCEPT_ROOT:?}" "${GW_ACCEPT_RUNTIME:?}" "${GW_ACCEPT_DB:?}" "${GW_ACCEPT_ALIAS:?}"
[ "$GW_ACCEPT_DB" != "$PGDATABASE" ] || exit 1
source_db=$PGDATABASE
pg_dump --lock-wait-timeout=5s -Fc -n gatewong -f acceptance.dump
# Only the clone loses the temporary cutover guards. Keep all business triggers.
pg_restore -l acceptance.dump > toc
awk '!/ TRIGGER gatewong [a-z_]+ gw_cutover_stop /' toc > business.toc
pg_restore --no-owner --no-privileges --exit-on-error -L business.toc -f clone.sql acceptance.dump
export PGDATABASE="$GW_ACCEPT_DB"
psql -Xq -1 -v ON_ERROR_STOP=1 -v VERBOSITY=terse -v runtime="$GW_ACCEPT_RUNTIME" \
    -f clone.sql -f "$GW_ACCEPT_ROOT/priv/db/grants.sql" >/dev/null
PGUSER="$GW_ACCEPT_RUNTIME" PGPASSWORD="${GW_ACCEPT_PGPASSWORD:-}" \
    escript "$GW_ACCEPT_ROOT/script/accept.escript"
request=$(cat request.id)
case "$request" in ''|*[!0-9]*) exit 1 ;; esac
psql -Xq -1 -v ON_ERROR_STOP=1 -v VERBOSITY=terse -v converted=false -v acceptance=true \
    -v call="$request" -v model="$GW_ACCEPT_ALIAS" \
    -f "$GW_ACCEPT_ROOT/priv/db/legacy/integrity.sql" -f "$GW_ACCEPT_ROOT/priv/db/cutover/receipt.sql"
# Confirm the owner used by the clone is also active and visible to the real runtime.
owner=$(psql -XqAt -v ON_ERROR_STOP=1 -c "SELECT owner_id FROM gatewong.requests WHERE id=$request")
active=$(PGDATABASE="$source_db" PGUSER="$GW_ACCEPT_RUNTIME" PGPASSWORD="${GW_ACCEPT_PGPASSWORD:-}" \
    psql -XqAt -v ON_ERROR_STOP=1 -v identity="${GW_EADM_SCHEMA:-public}" \
    -v tenant="$GW_EADM_TENANT" -v owner="$owner" <<'SQL'
SELECT count(*) FROM :"identity".eadm_user
WHERE tenantid=:'tenant' AND id=:'owner' AND NOT deleted AND userstatus=0;
SQL
)
[ "$active" = 1 ] || { echo 'acceptance identity mismatch' >&2; exit 1; }
mv verified.tsv accepted.tsv
