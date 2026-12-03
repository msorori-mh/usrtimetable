BEGIN;
-- Only where the version delivery facts exist (skipped on a bare replayed schema).
DO $mig$
BEGIN
  IF to_regclass('schedule_version_delivery_private.shared_link_facts') IS NULL
     OR to_regprocedure('public.operational_delivery_group(uuid,uuid)') IS NULL THEN
    RAISE NOTICE 'version delivery facts not present; 20261203000000_version_detach_shared_lecture_member skipped';
    RETURN;
  END IF;
  EXECUTE $body$
-- Detach one member of a GLOBAL shared lecture inside one draft timetable.
--
-- shared_lecture_links is global: a member group is an "obsolete" copy of its
-- anchor everywhere, so it can neither receive an assignment nor a session of
-- its own, and the link cannot be removed while the anchor has a session in any
-- version (published or archived included). A college that has to split one
-- merged cohort off a lecture in a new draft (for example a cohort whose
-- students asked to attend on another day) therefore had no supported path.
--
-- This migration adds a draft-only, version-level exception and nothing else:
--   * schedule_version_delivery_private.shared_link_detach_facts records
--     "in version V, member M no longer attends the lecture of anchor A".
--   * detach_version_shared_lecture_member / reattach_version_shared_lecture_member
--     write and remove that fact (draft only, with an audit row).
--   * create_detached_member_assignment gives the detached member its own
--     version-scoped assignment, through the same scope table, approved
--     faculty request and allocation checks as a version-scoped replacement.
--   * operational_delivery_group(version, group), the student memberships of a
--     version, the ensure_ta_college assignment guard and the builder work
--     items read the fact. The anchor then keeps only the cohorts still linked.
-- shared_lecture_links, delivery groups, headcounts, published and archived
-- versions are untouched. A clone of the draft copies the fact. Regression
-- checks: tests/version-detach-shared-lecture-member.sql.

CREATE TABLE schedule_version_delivery_private.shared_link_detach_facts(
  version_id uuid NOT NULL REFERENCES public.schedule_versions(id) ON DELETE CASCADE,
  member_group_id uuid NOT NULL,
  anchor_group_id uuid NOT NULL,
  college_id uuid NOT NULL,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (version_id, member_group_id)
);
REVOKE ALL ON TABLE schedule_version_delivery_private.shared_link_detach_facts FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.group_detached_in_version(p_version uuid, p_group uuid)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'schedule_version_delivery_private', 'pg_temp'
AS $function$
  SELECT p_version IS NOT NULL AND EXISTS (
    SELECT 1 FROM schedule_version_delivery_private.shared_link_detach_facts f
    WHERE f.version_id = p_version AND f.member_group_id = p_group)
$function$;
REVOKE ALL ON FUNCTION public.group_detached_in_version(uuid, uuid) FROM PUBLIC, anon, authenticated;

-- Exact-once live-function patcher. It fails closed when a function drifted.
CREATE FUNCTION pg_temp.patch_fn(p_sig text, p_from text, p_to text)
RETURNS void LANGUAGE plpgsql AS $patch$
DECLARE d text; n integer;
BEGIN
  d := pg_catalog.pg_get_functiondef(p_sig::regprocedure);
  n := (length(d) - length(replace(d, p_from, ''))) / length(p_from);
  IF n <> 1 THEN RAISE EXCEPTION 'LIVE_FUNCTION_DRIFT % (% matches)', p_sig, n; END IF;
  EXECUTE replace(d, p_from, p_to);
END $patch$;

-- (1) Assignment guard: a detached member of this draft may be assigned.
SELECT pg_temp.patch_fn('public.ensure_ta_college()',
  'IF COALESCE(dg_obsolete, false) AND COALESCE(NEW.is_active, true) THEN',
  'IF COALESCE(dg_obsolete, false) AND COALESCE(NEW.is_active, true)
       AND NOT public.group_detached_in_version(NEW.scope_version_id, NEW.delivery_group_id) THEN');
SELECT pg_temp.patch_fn('public.ensure_ta_college()',
  'IF COALESCE(dg_active, true) = false AND COALESCE(NEW.is_active, true) THEN',
  'IF COALESCE(dg_active, true) = false AND COALESCE(NEW.is_active, true)
       AND NOT public.group_detached_in_version(NEW.scope_version_id, NEW.delivery_group_id) THEN');

-- (2) Operational group of a version: the detached member is an ordinary
-- group again and its anchor loses the member's students.
SELECT pg_temp.patch_fn('public.operational_delivery_group(uuid,uuid)',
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
SELECT pg_temp.patch_fn('public.schedule_version_student_memberships(uuid,uuid[])',
  E'JOIN requested r ON r.id=l.anchor_group_id\n    WHERE NOT EXISTS (',
  E'JOIN requested r ON r.id=l.anchor_group_id\n    WHERE NOT EXISTS (\n      SELECT 1 FROM schedule_version_delivery_private.shared_link_detach_facts dx\n      WHERE dx.version_id=p_version AND dx.member_group_id=l.member_group_id\n    ) AND NOT EXISTS (');
SELECT pg_temp.patch_fn('public.schedule_version_student_memberships(uuid,uuid[])',
  '(public.operational_delivery_group(r.id)).expected_students',
  '(public.operational_delivery_group(p_version,r.id)).expected_students');

-- (4) Builder work items list the detached member of the draft.
SELECT pg_temp.patch_fn('public.list_schedule_builder_v2_work_items(uuid,uuid,uuid,uuid,text,text,uuid,text)',
  'AND NOT EXISTS(SELECT 1 FROM public.shared_lecture_links WHERE member_group_id=dg.id)',
  'AND (public.group_detached_in_version(p_schedule_version_id,dg.id)
        OR NOT EXISTS(SELECT 1 FROM public.shared_lecture_links WHERE member_group_id=dg.id))');

-- (5) A clone of the draft keeps the detachment.
SELECT pg_temp.patch_fn('public.clone_schedule_version_current(uuid,uuid,uuid,text,text,boolean,boolean)',
  'INSERT INTO schedule_version_delivery_private.partner_partition_facts(cohort_id,group_id,headcount,partition_id,version_id)',
  'INSERT INTO schedule_version_delivery_private.shared_link_detach_facts(version_id,member_group_id,anchor_group_id,college_id,created_by)
 SELECT v_id,member_group_id,anchor_group_id,college_id,created_by FROM schedule_version_delivery_private.shared_link_detach_facts
 WHERE version_id=p_source_version_id;
 INSERT INTO schedule_version_delivery_private.partner_partition_facts(cohort_id,group_id,headcount,partition_id,version_id)');

CREATE FUNCTION public.detach_version_shared_lecture_member(
  p_version_id uuid, p_member_group_id uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE v_uid uuid := auth.uid(); v public.schedule_versions%ROWTYPE; l public.shared_lecture_links%ROWTYPE;
  m public.delivery_groups%ROWTYPE; c public.academic_cohorts%ROWTYPE; v_added integer;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'insufficient_privilege' USING ERRCODE = '42501'; END IF;
  IF length(btrim(coalesce(p_reason, ''))) < 10 THEN RAISE EXCEPTION 'VERSION_DETACH_REASON_REQUIRED' USING ERRCODE = '22023'; END IF;
  SELECT * INTO v FROM public.schedule_versions WHERE id = p_version_id FOR UPDATE;
  IF NOT FOUND OR NOT public.can_manage_college(v_uid, v.college_id) THEN RAISE EXCEPTION 'insufficient_privilege' USING ERRCODE = '42501'; END IF;
  IF v.status IS DISTINCT FROM 'draft' THEN RAISE EXCEPTION 'VERSION_DETACH_DRAFT_ONLY' USING ERRCODE = '23514'; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(9262, 1);
  SELECT * INTO l FROM public.shared_lecture_links WHERE member_group_id = p_member_group_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_DETACH_NOT_GLOBALLY_LINKED' USING ERRCODE = '23514'; END IF;
  SELECT * INTO m FROM public.delivery_groups WHERE id = p_member_group_id;
  SELECT * INTO c FROM public.academic_cohorts WHERE id = m.cohort_id;
  IF m.college_id IS DISTINCT FROM v.college_id OR c.term_id IS DISTINCT FROM v.academic_term_id THEN
    RAISE EXCEPTION 'VERSION_DETACH_GROUP_SCOPE' USING ERRCODE = '23514'; END IF;
  IF EXISTS (SELECT 1 FROM schedule_version_delivery_private.scope s
             WHERE s.version_id = p_version_id AND s.cohort_id IN (m.cohort_id, (SELECT g.cohort_id FROM public.delivery_groups g WHERE g.id = l.anchor_group_id)))
     OR EXISTS (SELECT 1 FROM schedule_version_delivery_private.shared_link_facts f
                WHERE f.version_id = p_version_id AND (f.member_group_id IN (p_member_group_id, l.anchor_group_id)
                  OR f.anchor_group_id IN (p_member_group_id, l.anchor_group_id))) THEN
    RAISE EXCEPTION 'VERSION_DETACH_VERSION_MODEL_UNSUPPORTED' USING ERRCODE = '23514'; END IF;
  IF EXISTS (SELECT 1 FROM public.schedule_sessions s WHERE s.schedule_version_id = p_version_id
             AND s.delivery_group_id = p_member_group_id AND NOT coalesce(s.replaced_by_split, false)) THEN
    RAISE EXCEPTION 'VERSION_DETACH_MEMBER_SCHEDULED' USING ERRCODE = '23514'; END IF;
  INSERT INTO schedule_version_delivery_private.shared_link_detach_facts(version_id, member_group_id, anchor_group_id, college_id, created_by)
  VALUES (p_version_id, p_member_group_id, l.anchor_group_id, v.college_id, v_uid) ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_added = ROW_COUNT;
  IF v_added > 0 THEN
    INSERT INTO public.audit_logs(actor_id, action, entity, entity_id, college_id, details)
    VALUES (v_uid, 'detach_version_shared_lecture_member', 'schedule_versions', p_version_id, v.college_id,
      jsonb_build_object('anchor_group_id', l.anchor_group_id, 'member_group_id', p_member_group_id, 'reason', btrim(p_reason)));
  END IF;
  RETURN jsonb_build_object('ok', true, 'version_id', p_version_id, 'anchor_group_id', l.anchor_group_id,
    'member_group_id', p_member_group_id, 'added', v_added);
END;
$function$;

CREATE FUNCTION public.reattach_version_shared_lecture_member(
  p_version_id uuid, p_member_group_id uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE v_uid uuid := auth.uid(); v public.schedule_versions%ROWTYPE; f schedule_version_delivery_private.shared_link_detach_facts%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'insufficient_privilege' USING ERRCODE = '42501'; END IF;
  IF length(btrim(coalesce(p_reason, ''))) < 10 THEN RAISE EXCEPTION 'VERSION_DETACH_REASON_REQUIRED' USING ERRCODE = '22023'; END IF;
  SELECT * INTO v FROM public.schedule_versions WHERE id = p_version_id FOR UPDATE;
  IF NOT FOUND OR NOT public.can_manage_college(v_uid, v.college_id) THEN RAISE EXCEPTION 'insufficient_privilege' USING ERRCODE = '42501'; END IF;
  IF v.status IS DISTINCT FROM 'draft' THEN RAISE EXCEPTION 'VERSION_DETACH_DRAFT_ONLY' USING ERRCODE = '23514'; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(9262, 1);
  SELECT * INTO f FROM schedule_version_delivery_private.shared_link_detach_facts
  WHERE version_id = p_version_id AND member_group_id = p_member_group_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_DETACH_NOT_DETACHED' USING ERRCODE = '23514'; END IF;
  IF EXISTS (SELECT 1 FROM public.schedule_sessions s WHERE s.schedule_version_id = p_version_id
             AND s.delivery_group_id = p_member_group_id AND NOT coalesce(s.replaced_by_split, false))
     OR EXISTS (SELECT 1 FROM public.teaching_assignments ta WHERE ta.scope_version_id = p_version_id
                AND ta.delivery_group_id = p_member_group_id AND ta.is_active) THEN
    RAISE EXCEPTION 'VERSION_DETACH_MEMBER_IN_USE' USING ERRCODE = '23514'; END IF;
  DELETE FROM schedule_version_delivery_private.shared_link_detach_facts
  WHERE version_id = p_version_id AND member_group_id = p_member_group_id;
  INSERT INTO public.audit_logs(actor_id, action, entity, entity_id, college_id, details)
  VALUES (v_uid, 'reattach_version_shared_lecture_member', 'schedule_versions', p_version_id, v.college_id,
    jsonb_build_object('anchor_group_id', f.anchor_group_id, 'member_group_id', p_member_group_id, 'reason', btrim(p_reason)));
  RETURN jsonb_build_object('ok', true, 'version_id', p_version_id, 'member_group_id', p_member_group_id);
END;
$function$;

CREATE FUNCTION public.create_detached_member_assignment(
  p_version_id uuid, p_member_group_id uuid, p_instructor_id uuid, p_hours numeric)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_uid uuid := auth.uid(); v public.schedule_versions%ROWTYPE; g public.delivery_groups%ROWTYPE;
  t public.teaching_assignments%ROWTYPE; i record; h record; v_component numeric; v_term uuid;
  v_new uuid := gen_random_uuid(); v_req uuid;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'insufficient_privilege' USING ERRCODE = '42501'; END IF;
  SELECT * INTO v FROM public.schedule_versions WHERE id = p_version_id FOR UPDATE;
  IF NOT FOUND OR NOT public.can_manage_college(v_uid, v.college_id) THEN RAISE EXCEPTION 'insufficient_privilege' USING ERRCODE = '42501'; END IF;
  IF v.status IS DISTINCT FROM 'draft' THEN RAISE EXCEPTION 'VERSION_DETACH_DRAFT_ONLY' USING ERRCODE = '23514'; END IF;
  IF NOT public.group_detached_in_version(p_version_id, p_member_group_id) THEN
    RAISE EXCEPTION 'VERSION_DETACH_NOT_DETACHED' USING ERRCODE = '23514'; END IF;
  SELECT * INTO g FROM public.delivery_groups WHERE id = p_member_group_id;
  SELECT pcc.weekly_contact_hours INTO v_component FROM public.plan_course_components pcc WHERE pcc.id = g.component_id;
  SELECT c.term_id INTO v_term FROM public.academic_cohorts c WHERE c.id = g.cohort_id;
  IF p_hours IS NULL OR p_hours <= 0 OR v_component IS NULL OR p_hours > v_component THEN
    RAISE EXCEPTION 'ASSIGNED_HOURS_INVALID' USING ERRCODE = 'check_violation'; END IF;
  SELECT college_id, is_active, availability_status INTO i FROM public.instructors WHERE id = p_instructor_id;
  IF NOT FOUND OR NOT i.is_active OR i.availability_status <> 'available' THEN
    RAISE EXCEPTION 'INSTRUCTOR_NOT_AVAILABLE' USING ERRCODE = 'check_violation'; END IF;
  -- Template: the newest assignment ever made for the member group gives the offering and component.
  SELECT * INTO t FROM public.teaching_assignments WHERE delivery_group_id = p_member_group_id
  ORDER BY is_active DESC, created_at DESC LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_DETACH_NO_TEMPLATE_ASSIGNMENT' USING ERRCODE = '23514'; END IF;
  IF EXISTS (SELECT 1 FROM assignment_version_private.scope s WHERE s.version_id = p_version_id AND s.replaces_assignment_id = t.id) THEN
    RAISE EXCEPTION 'VERSION_DETACH_ALREADY_ASSIGNED' USING ERRCODE = 'unique_violation'; END IF;
  SELECT hp.* INTO h FROM faculty_private.home_profiles hp
  JOIN public.faculty_identity_links l ON l.identity_id = hp.identity_id
  WHERE l.instructor_id = p_instructor_id AND hp.is_active;
  IF h.home_college_id IS NULL THEN RAISE EXCEPTION 'FACULTY_HOME_REVIEW_REQUIRED' USING ERRCODE = 'check_violation'; END IF;
  IF h.home_college_id IS DISTINCT FROM v.college_id THEN
    -- Same direct approval as faculty_private.submit_request gives a super admin.
    IF NOT public.is_super_admin(v_uid) THEN
      RAISE EXCEPTION 'CROSS_COLLEGE_REQUIRES_HOME_DECISION' USING ERRCODE = 'check_violation'; END IF;
    INSERT INTO public.faculty_teaching_requests(identity_id, instructor_id, home_college_id, college_id,
      delivery_group_id, term_id, component_hours, assigned_hours, notes, requested_by)
    VALUES (h.identity_id, h.source_instructor_id, h.home_college_id, v.college_id, p_member_group_id, v_term,
      v_component, p_hours, 'اعتماد مباشر بواسطة الأدمن — مجموعة مفصولة عن محاضرة مدمجة في المسودة ' || p_version_id, v_uid)
    RETURNING id INTO v_req;
    UPDATE public.faculty_teaching_requests SET status = 'approved', decided_by = v_uid, decided_at = now() WHERE id = v_req;
  END IF;
  INSERT INTO assignment_version_private.scope(assignment_id, version_id, replaces_assignment_id, request_id, created_by)
  VALUES (v_new, p_version_id, t.id, v_req, v_uid);
  PERFORM set_config('app.version_scoped_pending_assignment', v_new::text, true);
  INSERT INTO public.teaching_assignments
    (id, college_id, course_offering_id, instructor_id, section_number, session_type,
     weekly_hours, required_room_type, notes, expected_students, section_id, cohort_id,
     plan_course_component_id, delivery_group_id, assigned_component_hours, is_active)
  VALUES (v_new, g.college_id, t.course_offering_id, p_instructor_id, t.section_number, t.session_type,
     t.weekly_hours, t.required_room_type, '[version-scoped detached member ' || p_version_id || ']',
     g.expected_students, t.section_id, g.cohort_id, g.component_id, g.id, p_hours, true);
  PERFORM set_config('app.version_scoped_pending_assignment', '', true);
  IF v_req IS NOT NULL THEN
    UPDATE public.faculty_teaching_requests SET assignment_id = v_new WHERE id = v_req;
  END IF;
  PERFORM public.validate_version_assignment_allocation(p_version_id, p_member_group_id, v_component);
  PERFORM assignment_version_private.assert_projected_load(p_version_id);
  INSERT INTO public.audit_logs(actor_id, action, entity, entity_id, college_id, details)
  VALUES (v_uid, 'create_detached_member_assignment', 'teaching_assignments', v_new, v.college_id,
    jsonb_build_object('version_id', p_version_id, 'member_group_id', p_member_group_id,
      'instructor_id', p_instructor_id, 'hours', p_hours, 'request_id', v_req, 'template_assignment_id', t.id));
  RETURN jsonb_build_object('ok', true, 'assignment_id', v_new, 'version_id', p_version_id,
    'member_group_id', p_member_group_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.detach_version_shared_lecture_member(uuid, uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.reattach_version_shared_lecture_member(uuid, uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_detached_member_assignment(uuid, uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.detach_version_shared_lecture_member(uuid, uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reattach_version_shared_lecture_member(uuid, uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_detached_member_assignment(uuid, uuid, uuid, numeric) TO authenticated;
  $body$;
END $mig$;
COMMIT;
