-- 在同一个 PG 实例上比较，避免跨大版本的 SQL 反解析格式差异。
CREATE FUNCTION pg_temp.gw_objects(ns text) RETURNS TABLE (object_name text, definition text)
LANGUAGE sql AS $$
    WITH objects AS (
        SELECT oid,relname,relkind FROM pg_class WHERE relnamespace=ns::regnamespace
            AND relname <> 'schema_migrations' AND relkind IN ('r','v','S','p','m')
    ), definitions AS (
        SELECT relname::text AS name,relkind::text AS def FROM objects
        UNION ALL
        SELECT relname||'.'||attname,concat_ws(':',format_type(atttypid,atttypmod),
            attnotnull,attidentity,attgenerated,pg_get_expr(adbin,adrelid))
        FROM objects o JOIN pg_attribute a ON a.attrelid=o.oid
        LEFT JOIN pg_attrdef d ON d.adrelid=o.oid AND d.adnum=a.attnum
        WHERE attnum>0 AND NOT attisdropped
        UNION ALL
        SELECT relname||'.constraint.'||conname,pg_get_constraintdef(c.oid)
        FROM objects o JOIN pg_constraint c ON c.conrelid=o.oid
        UNION ALL
        SELECT relname||'.index.'||i.indexrelid::regclass::text,pg_get_indexdef(i.indexrelid)
        FROM objects o JOIN pg_index i ON i.indrelid=o.oid WHERE indisvalid
        UNION ALL
        SELECT relname||'.trigger.'||tgname,tgenabled::text||pg_get_triggerdef(t.oid)
        FROM objects o JOIN pg_trigger t ON t.tgrelid=o.oid WHERE NOT tgisinternal
            AND NOT (tgname='gw_cutover_stop' AND tgenabled='A' AND EXISTS (
                SELECT FROM pg_proc f WHERE f.oid=tgfoid AND f.proname='stop_write'
                  AND f.pronamespace=to_regnamespace('gw_cutover')))
        UNION ALL
        SELECT relname||'.view',pg_get_viewdef(oid) FROM objects WHERE relkind IN ('v','m')
        UNION ALL
        SELECT relname||'.sequence',concat_ws(':',seqstart,seqincrement,seqmin,seqmax,seqcache,seqcycle)
        FROM objects o JOIN pg_sequence s ON s.seqrelid=o.oid
        UNION ALL
        SELECT 'function.'||proname,pg_get_functiondef(oid) FROM pg_proc WHERE pronamespace=ns::regnamespace
    )
    SELECT replace(name,ns||'.','gatewong.'),replace(def,ns||'.','gatewong.') FROM definitions;
$$;
DO $check$
DECLARE mismatch text;
BEGIN
    WITH expected AS (SELECT * FROM pg_temp.gw_objects('gw_expected')),
         actual AS (SELECT * FROM pg_temp.gw_objects('gatewong')),
         diff AS ((TABLE expected EXCEPT ALL TABLE actual) UNION ALL (TABLE actual EXCEPT ALL TABLE expected))
    SELECT object_name INTO mismatch FROM diff ORDER BY object_name LIMIT 1;
    IF mismatch IS NOT NULL THEN
        RAISE EXCEPTION 'schema mismatch at %; verify baseline version and ID format',mismatch;
    END IF;
END $check$;
ROLLBACK TO SAVEPOINT expected_schema;
