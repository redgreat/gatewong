CREATE SCHEMA eadm_fixture;
CREATE TABLE eadm_fixture.eadm_user (
    id char(12) PRIMARY KEY,
    tenantid char(12) NOT NULL,
    loginname varchar(50) NOT NULL,
    username varchar(50) NOT NULL,
    passwd varchar(50) NOT NULL,
    userstatus smallint NOT NULL DEFAULT 0,
    deleted boolean NOT NULL DEFAULT false
);
CREATE TABLE eadm_fixture.eadm_role (
    id char(12) PRIMARY KEY,
    rolepermission json,
    rolestatus smallint NOT NULL DEFAULT 0,
    deleted boolean NOT NULL DEFAULT false
);
CREATE TABLE eadm_fixture.eadm_userrole (
    id serial PRIMARY KEY,
    userid char(12) NOT NULL REFERENCES eadm_fixture.eadm_user(id),
    roleid char(12) NOT NULL REFERENCES eadm_fixture.eadm_role(id),
    deleted boolean NOT NULL DEFAULT false
);

INSERT INTO eadm_fixture.eadm_user (id, tenantid, loginname, username, passwd)
SELECT id, tenant, login, login,
       encode(sha256(convert_to('fixture-secret' || pwd, 'UTF8')), 'base64')
FROM (VALUES
    ('eu0000000001', 'et0000000001', 'alice', 'test-password'),
    ('eu0000000002', 'et0000000002', 'alice', 'other-tenant'),
    ('eu0000000003', 'et0000000001', 'duplicate', 'test-password'),
    ('eu0000000004', 'et0000000001', 'duplicate', 'test-password'),
    ('eu0000000005', 'et0000000001', 'unmapped', 'test-password')
) AS fixture(id, tenant, login, pwd);
INSERT INTO eadm_fixture.eadm_role (id, rolepermission) VALUES
    ('er0000000001', '{}'), ('er0000000002', '{}'), ('er0000000003', '{"usermanage":true}');
INSERT INTO eadm_fixture.eadm_userrole (userid, roleid) VALUES
    ('eu0000000001', 'er0000000001'), ('eu0000000001', 'er0000000002'),
    ('eu0000000005', 'er0000000003');

GRANT USAGE ON SCHEMA eadm_fixture TO gatewong_test_reader;
GRANT SELECT (id, tenantid, loginname, username, passwd, userstatus, deleted)
    ON eadm_fixture.eadm_user TO gatewong_test_reader;
GRANT SELECT (id, rolestatus, deleted)
    ON eadm_fixture.eadm_role TO gatewong_test_reader;
GRANT SELECT (userid, roleid, deleted)
    ON eadm_fixture.eadm_userrole TO gatewong_test_reader;
GRANT SELECT, INSERT, DELETE ON gatewong.admin_sessions TO gatewong_test_reader;
