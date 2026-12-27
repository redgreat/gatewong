CREATE FUNCTION pg_temp.audit_entity(action text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
SELECT CASE
    WHEN action IN ('reconcile','repair_attempt','import_statement') THEN 'requests'
    WHEN action IN ('new_policy','publish_price') THEN 'price_policies'
    WHEN action IN ('new_model','purchase_policy','token_bounds') THEN 'channel_models'
    WHEN action IN ('new_alias','publish_alias','disable_alias','rollback_alias','replace_routes','reference_policy') THEN 'aliases'
    WHEN action IN ('new_key','rotate_key','revoke_key','key_aliases','set_limits','set_budget') THEN 'api_keys'
    WHEN action='new_provider' THEN 'providers'
    WHEN action IN ('new_channel','edit_channel','test_channel','activate_channel','disable_channel','delete_channel')
        THEN 'channels' END;
$$;
