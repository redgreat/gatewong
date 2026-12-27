CREATE TEMP TABLE operator_role AS SELECT oid,rolname FROM pg_roles WHERE oid=:runtime_oid;
DO $$
DECLARE runtime_role oid;
BEGIN
    SELECT oid INTO STRICT runtime_role FROM operator_role;
    IF pg_has_role(runtime_role,current_user,'USAGE') OR EXISTS (
        SELECT FROM pg_roles WHERE oid=runtime_role AND (rolsuper OR NOT rolcanlogin))
    THEN RAISE EXCEPTION 'separate runtime login required'; END IF;
    IF EXISTS (SELECT FROM pg_stat_activity WHERE datname=current_database() AND usesysid=runtime_role)
    THEN RAISE EXCEPTION 'stop runtime connections before switching'; END IF;
END $$;
