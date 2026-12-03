import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const sql = readFileSync(
  "supabase/migrations/20261203000000_version_detach_shared_lecture_member.sql",
  "utf8",
);

test("detach facts are version-scoped, private and cascade with the version", () => {
  assert.match(sql, /shared_link_detach_facts[\s\S]*PRIMARY KEY \(version_id, member_group_id\)/);
  assert.match(sql, /REFERENCES public\.schedule_versions\(id\) ON DELETE CASCADE/);
  assert.match(
    sql,
    /REVOKE ALL ON TABLE schedule_version_delivery_private\.shared_link_detach_facts/,
  );
});

test("every live-function patch is exact-once and fails on drift", () => {
  assert.match(sql, /LIVE_FUNCTION_DRIFT/);
  for (const fn of [
    "public.ensure_ta_college()",
    "public.operational_delivery_group(uuid,uuid)",
    "public.schedule_version_student_memberships(uuid,uuid[])",
    "public.list_schedule_builder_v2_work_items",
    "public.clone_schedule_version_current",
  ]) {
    assert.ok(sql.includes(fn), `${fn} must be patched`);
  }
});

test("detach and detached assignment are draft-only, authorised and audited", () => {
  for (const code of [
    "VERSION_DETACH_DRAFT_ONLY",
    "VERSION_DETACH_REASON_REQUIRED",
    "VERSION_DETACH_NOT_GLOBALLY_LINKED",
    "VERSION_DETACH_MEMBER_SCHEDULED",
    "VERSION_DETACH_NOT_DETACHED",
  ]) {
    assert.ok(sql.includes(code), `${code} guard missing`);
  }
  assert.ok(sql.includes("can_manage_college"));
  assert.ok(sql.includes("detach_version_shared_lecture_member', 'schedule_versions'"));
  assert.ok(sql.includes("'create_detached_member_assignment'"));
  assert.match(sql, /GRANT EXECUTE ON FUNCTION public\.detach_version_shared_lecture_member/);
});

test("global shared_lecture_links are never modified", () => {
  assert.doesNotMatch(sql, /(INSERT INTO|UPDATE|DELETE FROM)\s+public\.shared_lecture_links/);
});
