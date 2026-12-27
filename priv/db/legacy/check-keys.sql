-- Only ciphertext and IDs cross the client boundary. Preflight also tests the destination key.
CREATE TEMP TABLE tested_channels (id text, ciphertext text, nonce text, version integer) ON COMMIT DROP;
\if :converted
\copy (SELECT encode(convert_to(id,'UTF8'),'hex'),'check',encode(secret_ciphertext,'hex'),encode(secret_nonce,'hex'),secret_key_version FROM gatewong.channels) TO 'channels.in'
\else
\copy (SELECT encode(convert_to(id,'UTF8'),'hex'),'CH0000000000',encode(secret_ciphertext,'hex'),encode(secret_nonce,'hex'),secret_key_version FROM gatewong.channels) TO 'channels.in'
\endif
\! escript "$GW_REKEY_SCRIPT" "$GW_REKEY_BEAMS"
\copy tested_channels FROM 'channels.out'
DO $$ BEGIN
    IF (SELECT count(*) FROM tested_channels)<>(SELECT count(*) FROM gatewong.channels)
        THEN RAISE EXCEPTION 'incomplete channel key check'; END IF;
END $$;
SELECT secret_key_version,count(*) AS verified_channels FROM gatewong.channels GROUP BY secret_key_version;
