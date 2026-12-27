BEGIN;
CREATE TABLE gatewong.legacy_ids (
    entity text NOT NULL,
    old_id text NOT NULL,
    new_id text NOT NULL,
    CONSTRAINT pk_legacy_ids PRIMARY KEY (entity, old_id),
    CONSTRAINT uni_legacy_ids_target UNIQUE (entity, new_id)
);
COMMENT ON TABLE gatewong.legacy_ids IS '系统域_早期文本主键对照，仅供迁移和历史追溯';
COMMENT ON COLUMN gatewong.legacy_ids.entity IS '原业务表名';
COMMENT ON COLUMN gatewong.legacy_ids.old_id IS '原文本主键';
COMMENT ON COLUMN gatewong.legacy_ids.new_id IS '现行主键的文本表示';
COMMIT;
