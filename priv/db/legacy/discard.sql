-- RESTRICT throughout. External dependencies must abort the whole conversion.
SELECT 'DROP VIEW '||string_agg(format('gw_old.%I',viewname),',')
FROM pg_views WHERE schemaname='gw_old' \gexec
SELECT 'DROP TABLE '||string_agg(format('gw_old.%I',tablename),',')
FROM pg_tables WHERE schemaname='gw_old' \gexec
DROP FUNCTION gw_old.refresh_catalog(),gw_old.price_at(text,timestamptz),gw_old.requeue_report();
DROP SCHEMA gw_old;
