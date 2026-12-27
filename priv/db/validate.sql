-- 已应用的版本必须恰好是本地清单的连续前缀。缺行、改名、改写和超前版本均拒绝。
DO $check$
DECLARE bad integer;
BEGIN
    SELECT h.version INTO bad FROM gatewong.schema_migrations h
    LEFT JOIN manifest m USING(version)
    WHERE m.version IS NULL OR h.filename<>m.filename OR h.checksum<>m.checksum
    ORDER BY h.version LIMIT 1;
    IF bad IS NOT NULL THEN
        RAISE EXCEPTION 'unknown or modified migration %',bad;
    END IF;
    IF (SELECT count(*) <> coalesce(max(version),0) FROM gatewong.schema_migrations) THEN
        RAISE EXCEPTION 'migration history contains gaps';
    END IF;
END $check$;
