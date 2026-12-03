-- Roll back 20261203000000_version_detach_shared_lecture_member: restore the patched live functions, drop the detach API, helper and facts table.
-- Detached members rejoin their global shared lecture (detach facts are discarded).
BEGIN;
-- Only where the version delivery facts exist (skipped on a bare replayed schema).
DO $mig$
BEGIN
  IF to_regclass('schedule_version_delivery_private.shared_link_facts') IS NULL
     OR to_regprocedure('public.operational_delivery_group(uuid,uuid)') IS NULL THEN
    RAISE NOTICE 'version delivery facts not present; 20261203000000_version_detach_shared_lecture_member (rollback) skipped';
    RETURN;
  END IF;
  EXECUTE $body$
CREATE FUNCTION pg_temp.patch_fn(p_sig text, p_from text, p_to text)
RETURNS void LANGUAGE plpgsql AS $patch$
DECLARE d text; n integer;
BEGIN
  d := pg_catalog.pg_get_functiondef(p_sig::regprocedure);
  n := (length(d) - length(replace(d, p_from, ''))) / length(p_from);
  IF n <> 1 THEN RAISE EXCEPTION 'LIVE_FUNCTION_DRIFT % (% matches)', p_sig, n; END IF;
  EXECUTE replace(d, p_from, p_to);
END $patch$;

CREATE FUNCTION pg_temp.unpatch_fn(p_sig text, p_from text, p_to text) RETURNS void LANGUAGE sql AS $u$ SELECT pg_temp.patch_fn(p_sig, p_to, p_from) $u$;
SELECT pg_temp.unpatch_fn('public.ensure_ta_college()',
  'IF COALESCE(dg_obsolete, false) AND COALESCE(NEW.is_active, true) THEN',
  'IF COALESCE(dg_obsolete, false) AND COALESCE(NEW.is_active, true)
       AND NOT public.group_detached_in_version(NEW.scope_version_id, NEW.delivery_group_id) THEN');
SELECT pg_temp.unpatch_fn('public.ensure_ta_college()',
  'IF COALESCE(dg_active, true) = false AND COALESCE(NEW.is_active, true) THEN',
  'IF COALESCE(dg_active, true) = false AND COALESCE(NEW.is_active, true)
       AND NOT public.group_detached_in_version(NEW.scope_version_id, NEW.delivery_group_id) THEN');

-- (2) Operational group of a version: the detached member is an ordinary
-- group again and its anchor loses the member's students.
SELECT pg_temp.unpatch_fn('public.operational_delivery_group(uuid,uuid)',
  'IF NOT EXISTS (SELECT 1 FROM schedule_version_delivery_private.scope s',
  'IF EXISTS (SELECT 1 FROM schedule_version_delivery_private.shared_link_detach_facts x
             WHERE x.version_id=p_version AND (x.member_group_id=p_group OR x.anchor_group_id=p_group)) THEN
    IF EXISTS (SELECT 1 FROM schedule_version_delivery_private.shared_link_detach_facts x
               WHERE x.version_id=p_version AND x.anchor_group_id=p_group) THEN
      SELECT g.expected_students + coalesce(sum(m.expected_students),0)::integer INTO g.expected_students
      FROM public.delivery_groups m
      WHERE m.id IN (SELECT l.member_group_id FROM public.shared_lecture_links l
        WHERE l.anchor_group_id=p_group AND NOT EXISTS (
          SELECT 1 FROM schedule_version_delivery_private.shared_link_detach_facts y
          WHERE y.version_id=p_version AND y.member_group_id=l.member_group_id));
    END IF;
    RETURN g;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM schedule_version_delivery_private.scope s');

-- (3) Student memberships: the anchor lecture no longer lists a detached member.
SELECT pg_temp.unpatch_fn('public.schedule_version_student_memberships(uuid,uuid[])',
  E'JOIN requested r ON r.id=l.anchor_group_id\n    WHERE NOT EXISTS (',
  E'JOIN requested r ON r.id=l.anchor_group_id\n    WHERE NOT EXISTS (\n      SELECT 1 FROM schedule_version_delivery_private.shared_link_detach_facts dx\n      WHERE dx.version_id=p_version AND dx.member_group_id=l.member_group_id\n    ) AND NOT EXISTS (');
SELECT pg_temp.unpatch_fn('public.schedule_version_student_memberships(uuid,uuid[])',
  '(public.operational_delivery_group(r.id)).expected_students',
  '(public.operational_delivery_group(p_version,r.id)).expected_students');

-- (4) Builder work items list the detached member of the draft.
SELECT pg_temp.unpatch_fn('public.list_schedule_builder_v2_work_items(uuid,uuid,uuid,uuid,text,text,uuid,text)',
  'AND NOT EXISTS(SELECT 1 FROM public.shared_lecture_links WHERE member_group_id=dg.id)',
  'AND (public.group_detached_in_version(p_schedule_version_id,dg.id)
        OR NOT EXISTS(SELECT 1 FROM public.shared_lecture_links WHERE member_group_id=dg.id))');

-- (5) A clone of the draft keeps the detachment.
SELECT pg_temp.unpatch_fn('public.clone_schedule_version_current(uuid,uuid,uuid,text,text,boolean,boolean)',
  'INSERT INTO schedule_version_delivery_private.partner_partition_facts(cohort_id,group_id,headcount,partition_id,version_id)',
  'INSERT INTO schedule_version_delivery_private.shared_link_detach_facts(version_id,member_group_id,anchor_group_id,college_id,created_by)
 SELECT v_id,member_group_id,anchor_group_id,college_id,created_by FROM schedule_version_delivery_private.shared_link_detach_facts
 WHERE version_id=p_source_version_id;
 INSERT INTO schedule_version_delivery_private.partner_partition_facts(cohort_id,group_id,headcount,partition_id,version_id)');
DROP FUNCTION public.create_detached_member_assignment(uuid, uuid, uuid, numeric);
DROP FUNCTION public.reattach_version_shared_lecture_member(uuid, uuid, text);
DROP FUNCTION public.detach_version_shared_lecture_member(uuid, uuid, text);
DROP FUNCTION public.group_detached_in_version(uuid, uuid);
DROP TABLE schedule_version_delivery_private.shared_link_detach_facts;
  $body$;
END $mig$;
COMMIT;
