# Two contradictory historical edits. The live endpoint and the verified version stay intact.
query <<'SQL'
INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)
SELECT 'EU0000000001','edit_channel',id,
    jsonb_set(to_jsonb(c),'{config_version}',to_jsonb(config_version-1))
    ||jsonb_build_object('previous',to_jsonb(c),'rotation_digest',null)
FROM gatewong.channel_details c WHERE id='CH0000000001';
INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)
SELECT 'EU0000000001','edit_channel',id,to_jsonb(c)||jsonb_build_object(
    'previous',jsonb_set(to_jsonb(c),'{name}','"contradictory"'),'rotation_digest',null)
FROM gatewong.channel_details c WHERE id='CH0000000002';
SQL
review_log="$PGHOST/conflicts.log"
evidence_report="$PGHOST/conflicts.tsv"
"$db" review-delta "$evidence_report" > "$review_log"
grep -Fq 'version_regression' "$review_log"
grep -Fq 'same_version_conflict' "$review_log"
one=CH0000000001
two=CH0000000002
a=$(review_hash "$one" audit_conflict)
b=$(review_hash "$two" audit_conflict)
test "${#a}" = 64
test "${#b}" = 64
reject 'external channel evidence required' "$db" recover-delta "$evidence_report"
reject 'external channel evidence required' "$db" confirm-delta "$evidence_report" "$one" "$a" R-1
file_a="$PGHOST/provider-a"
file_b="$PGHOST/provider-b"
printf 'mock supplier confirmation A\n' > "$file_a"
printf 'mock supplier confirmation B\n' > "$file_b"
fingerprint > "$PGHOST/evidence-live"
submit_a() { "$db" evidence-delta "$evidence_report" "$one" "$a" EXT-1 "$file_a" >/dev/null; }
submit_a
submit_a
test "$(query -c 'SELECT count(*) FROM gw_cutover.channel_evidence')" = 1
reject 'invalid channel' "$db" confirm-delta "$evidence_report" "$one" "$a" R-1
reject 'stale evidence fingerprint' "$db" evidence-delta "$evidence_report" "$two" "$a" EXT-2 "$file_b"
"$db" evidence-delta "$evidence_report" "$two" "$b" EXT-2 "$file_b" >/dev/null
"$db" review-delta "$PGHOST/evidence1.tsv" > "$review_log"
a=$(review_hash "$one" audit_conflict)
b=$(review_hash "$two" audit_conflict)
"$db" confirm-delta "$evidence_report" "$one" "$a" R-1 >/dev/null
reject 'manual channel review required' "$db" recover-delta "$evidence_report"
"$db" confirm-delta "$evidence_report" "$two" "$b" R-2 >/dev/null
"$db" check-delta >/dev/null
printf 'revised\n' >> "$file_a"
submit_a
reject 'manual channel review required' "$db" recover-delta "$evidence_report"
reject 'invalid channel' "$db" confirm-delta "$evidence_report" "$one" "$a" R-1
"$db" review-delta "$PGHOST/evidence2.tsv" > "$review_log"
test "$(review_hash "$two" audit_conflict)" = "$b"
a=$(review_hash "$one" audit_conflict)
"$db" confirm-delta "$evidence_report" "$one" "$a" R-3 >/dev/null
test "$(query -c 'SELECT count(*) FROM gw_cutover.channel_evidence')" = 3
if grep -Eq 'mock supplier|rotated-channel-key|http://' "$review_log" "$evidence_report"; then exit 1; fi
reject 'recover-delta required' "$db" rollback-released "$evidence_report"
query -c "ALTER TABLE gw_cutover.channel_reviews ADD CONSTRAINT inject_evidence CHECK(ticket<>'R-3' OR applied_at IS NULL)"
reject 'inject_evidence' "$db" recover-delta "$evidence_report"
test "$(query -c "SELECT count(*) FROM gw_cutover.channel_reviews WHERE ticket IN ('R-2','R-3') AND applied_at IS NULL")" = 2
test "$(legacy_cipher)" = "$multi_secret"
reject 'writes frozen' query -c 'DELETE FROM gw_old.channels WHERE false'
query -c 'ALTER TABLE gw_cutover.channel_reviews DROP CONSTRAINT inject_evidence'
"$db" recover-delta "$evidence_report" >/dev/null
"$db" recover-delta "$evidence_report" >/dev/null
test "$(query -c "SELECT count(*) FROM gw_cutover.channel_reviews WHERE ticket IN ('R-2','R-3') AND applied_at IS NOT NULL")" = 2
test "$(query -c "SELECT count(*) FROM gw_cutover.channel_reviews WHERE ticket='R-1' AND applied_at IS NULL")" = 1
test "$(legacy_cipher)" = "$multi_secret"
fingerprint > "$PGHOST/evidence-after"
cmp "$PGHOST/evidence-live" "$PGHOST/evidence-after"
echo 'Isolated audit conflicts, evidence revisions, confirmation invalidation and atomic recovery passed.'
