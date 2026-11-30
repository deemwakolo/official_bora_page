-- ============================================================================
-- Migration: 20261129000000_bora_engine_commit_hour_persistent_kura_tolerance.sql
-- Description: Makes bora_engine_commit_hour's engine-state-changed check
--              precision-safe for persistentKura, which loses decimal
--              precision when PostgreSQL numeric values round-trip through
--              JavaScript Number (IEEE 754 double precision).
--
-- Production examples of the mismatch:
--   17.1080013601579127 (PG) -> 17.108001360157914 (JS)
--   4.2468846169784871  (PG) -> 4.2468846169784875  (JS)
--   24.3981165480571094 (PG) -> 24.39811654805711   (JS)
--   4.2469974748064907  (PG) -> 4.2469974748064905  (JS)
--
-- Approach: replace the single JSONB exact comparison of the entire state
-- object with a field-by-field comparison. Every field except persistentKura
-- is compared exactly (songId, lifecycle, k, buckets, seedHours, platform).
-- persistentKura is compared with an absolute tolerance of 1e-12, which is
-- ~1000x the maximum JS rounding error (~1e-15 for values near 17) and
-- ~1,000,000x smaller than any meaningful Kura change (decay rate is
-- 0.0025, fresh injection is typically > 0).
--
-- Preserves all existing contract checks:
--   * state-head-missing, snapshot-state-revision-changed,
--     engine-state-changed, coverage-evidence-changed
--   * 144-slot-per-input-type coverage contract (v_active_count * 648)
--   * active-song step-count validation (v_step_count = v_active_count)
--   * state-head revision checks, lease validation, coverage evidence
--   * rollover trace validation, transactional commit behavior
-- ============================================================================

do $migration$
declare
  v_oid oid;
  v_definition text;
  v_updated text;
  v_old_block text;
  v_new_block text;
begin
  v_oid := 'public.bora_engine_commit_hour(bigint,uuid,bigint,jsonb,jsonb,jsonb,jsonb)'::regprocedure;
  v_definition := pg_get_functiondef(v_oid);

  -- Preflight: confirm the function carries the deployed stale-state reasons
  -- and the exact JSONB state comparison we are about to replace.
  if position('engine-state-changed' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_ENGINE_STATE_CHANGED';
  end if;
  if position('coverage-evidence-changed' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_COVERAGE_EVIDENCE_CHANGED';
  end if;
  if position('v_active_count * 648' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_648_SLOT_COVERAGE';
  end if;
  if position('v_step_count <> v_active_count' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_STEP_COUNT';
  end if;
  if position('v_snapshot -> ''state'' <> p_expected_state' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_EXACT_STATE_COMPARISON';
  end if;
  if position('p_closed_hour - 167' in v_definition) > 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_RESTORED_OBSOLETE_PLATFORM_PREDICATE';
  end if;

  v_old_block := $old$  if v_snapshot ->> 'status' <> 'ready'
    or (v_snapshot ->> 'stateRevision')::bigint
      <> p_expected_state_revision
    or v_snapshot -> 'state' <> p_expected_state
    or v_snapshot -> 'coverage' <> p_expected_coverage then
    return jsonb_build_object('status', 'stale-state');
  end if;$old$;

  v_new_block := $new$  if v_snapshot ->> 'status' <> 'ready' then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'snapshot-not-ready'
    );
  end if;

  if (v_snapshot ->> 'stateRevision')::bigint
    <> p_expected_state_revision then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'snapshot-state-revision-changed'
    );
  end if;

  -- engine-state-changed: compare the state field by field with tolerance
  -- for persistentKura only. PostgreSQL numeric values lose decimal
  -- precision when round-tripped through JavaScript Number, so exact JSONB
  -- equality on persistentKura produces false stale-state failures.
  declare
    v_state_match boolean;
  begin
    select (
      jsonb_array_length(v_snapshot -> 'state' -> 'songs')
      = jsonb_array_length(p_expected_state -> 'songs')
    )
    into v_state_match;

    if v_state_match then
      select bool_and(
        (s.value ->> 'songId') = (e.value ->> 'songId')
        and (s.value ->> 'lifecycle') = (e.value ->> 'lifecycle')
        and (s.value ->> 'k')::numeric = (e.value ->> 'k')::numeric
        and (s.value -> 'buckets') = (e.value -> 'buckets')
        and (s.value -> 'seedHours') = (e.value -> 'seedHours')
        and (s.value -> 'platform') = (e.value -> 'platform')
        and abs(
          ((s.value ->> 'persistentKura')::numeric)
          - ((e.value ->> 'persistentKura')::numeric)
        ) < 1e-12
      )
      into v_state_match
      from jsonb_array_elements(v_snapshot -> 'state' -> 'songs')
           with ordinality as s(value, ord)
      join jsonb_array_elements(p_expected_state -> 'songs')
           with ordinality as e(value, ord)
        on s.ord = e.ord;
    end if;

    if not v_state_match then
      return jsonb_build_object(
        'status', 'stale-state',
        'reason', 'engine-state-changed'
      );
    end if;
  end;

  if v_snapshot -> 'coverage' <> p_expected_coverage then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'coverage-evidence-changed'
    );
  end if;$new$;

  v_updated := replace(v_definition, v_old_block, v_new_block);

  if v_updated = v_definition then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_STATE_COMPARISON_REWRITE_FAILED';
  end if;

  -- Post-apply verification: confirm the tolerance block is present and the
  -- exact comparison is gone, while all other contract checks remain.
  if position('abs(' in v_updated) = 0
     or position('1e-12' in v_updated) = 0
     or position('persistentKura' in v_updated) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_TOLERANCE_BLOCK_MISSING';
  end if;
  if position('v_snapshot -> ''state'' <> p_expected_state' in v_updated) > 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_EXACT_COMPARISON_STILL_PRESENT';
  end if;
  if position('state-head-revision-changed' in v_updated) = 0
     or position('coverage-evidence-changed' in v_updated) = 0
     or position('snapshot-state-revision-changed' in v_updated) = 0
     or position('snapshot-not-ready' in v_updated) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_CONTRACT_CHECK_FAILED';
  end if;

  execute v_updated;
end;
$migration$;

revoke all on function public.bora_engine_commit_hour(
  bigint, uuid, bigint, jsonb, jsonb, jsonb, jsonb
) from public, anon, authenticated;

grant execute on function public.bora_engine_commit_hour(
  bigint, uuid, bigint, jsonb, jsonb, jsonb, jsonb
) to service_role;

-- Post-apply verification queries (safe to run independently):
-- select pg_get_functiondef('public.bora_engine_commit_hour(bigint,uuid,bigint,jsonb,jsonb,jsonb,jsonb)'::regprocedure)
--   like '%1e-12%' as has_tolerance,
--   pg_get_functiondef('public.bora_engine_commit_hour(bigint,uuid,bigint,jsonb,jsonb,jsonb,jsonb)'::regprocedure)
--   not like '%v_snapshot -> ''state'' <> p_expected_state%' as exact_comparison_removed;