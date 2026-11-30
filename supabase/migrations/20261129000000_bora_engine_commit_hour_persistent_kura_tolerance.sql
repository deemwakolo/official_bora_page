-- ============================================================================
-- Migration: 20261129000000_bora_engine_commit_hour_persistent_kura_tolerance.sql
-- Description: Makes bora_engine_commit_hour's engine-state-changed check
--              precision-safe for persistentKura, which loses decimal
--              precision when PostgreSQL numeric values round-trip through
--              JavaScript Number (IEEE 754 double precision).
--
-- Approach: replace only the standalone engine-state-changed comparison block
-- with a field-by-field comparison. Every field except persistentKura is
-- compared exactly (songId, lifecycle, k, buckets, seedHours, platform).
-- persistentKura is compared with an absolute tolerance of 1e-12 using
-- PostgreSQL numeric arithmetic.
--
-- Preserves all existing contract checks:
--   * state-head-missing, state-head-reference-hour-mismatch,
--     state-head-revision-changed, snapshot-not-ready,
--     snapshot-state-revision-changed, engine-state-changed,
--     coverage-evidence-changed
--   * 144-slot VOTES + SEED coverage contract (v_active_count * 144)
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

  -- Preflight: confirm the deployed function carries the stale-state reasons
  -- and the exact standalone comparison block we are about to replace.
  if position('engine-state-changed' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_ENGINE_STATE_CHANGED';
  end if;
  if position('coverage-evidence-changed' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_COVERAGE_EVIDENCE_CHANGED';
  end if;
  if position('state-head-missing' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_STATE_HEAD_MISSING';
  end if;
  if position('state-head-reference-hour-mismatch' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_STATE_HEAD_REFERENCE_HOUR_MISMATCH';
  end if;
  if position('v_active_count * 144' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_144_SLOT_COVERAGE';
  end if;
  if position('v_step_count <> v_active_count' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_STEP_COUNT';
  end if;
  if position('v_snapshot -> ''state'' <> p_expected_state' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_EXACT_STATE_COMPARISON';
  end if;
  if position('snapshot-not-ready' in v_definition) = 0
     or position('snapshot-state-revision-changed' in v_definition) = 0
     or position('state-head-revision-changed' in v_definition) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_MISSING_STALE_STATE_REASONS';
  end if;
  if position('v_active_count * 648' in v_definition) > 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_RESTORED_OBSOLETE_648_SLOT_COVERAGE';
  end if;
  if position('p_closed_hour - 167' in v_definition) > 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_RESTORED_OBSOLETE_PLATFORM_PREDICATE';
  end if;

  v_old_block := $old$  if v_snapshot -> 'state' <> p_expected_state then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'engine-state-changed'
    );
  end if;$old$;

  -- The target block must appear exactly once in the deployed function.
  if (char_length(v_definition) - char_length(replace(v_definition, v_old_block, '')))
      / char_length(v_old_block) <> 1 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_STATE_COMPARISON_BLOCK_COUNT_INVALID';
  end if;

  v_new_block := $new$  -- engine-state-changed: field-by-field comparison. Only
  -- persistentKura uses numeric tolerance; all other fields are exact.
  declare
    v_state_match boolean := false;
    v_snapshot_state jsonb := v_snapshot -> 'state';
    v_expected_state jsonb := p_expected_state;
    v_snapshot_songs jsonb := v_snapshot -> 'state' -> 'songs';
    v_expected_songs jsonb := p_expected_state -> 'songs';
    v_snapshot_len integer;
    v_expected_len integer;
    v_compared_count integer := 0;
  begin
    if jsonb_typeof(v_snapshot_state) is distinct from 'object'
       or jsonb_typeof(v_expected_state) is distinct from 'object' then
      v_state_match := false;
    elsif jsonb_typeof(v_snapshot_songs) is distinct from 'array'
       or jsonb_typeof(v_expected_songs) is distinct from 'array' then
      v_state_match := false;
    else
      v_snapshot_len := jsonb_array_length(v_snapshot_songs);
      v_expected_len := jsonb_array_length(v_expected_songs);
      if v_snapshot_len is distinct from v_expected_len then
        v_state_match := false;
      else
        select count(*) into v_compared_count
        from jsonb_array_elements(v_snapshot_songs) with ordinality as s(value, ord)
        join jsonb_array_elements(v_expected_songs) with ordinality as e(value, ord)
          on s.ord = e.ord
        where jsonb_typeof(s.value) = 'object'
          and jsonb_typeof(e.value) = 'object'
          and s.value ? 'songId'
          and e.value ? 'songId'
          and s.value ? 'lifecycle'
          and e.value ? 'lifecycle'
          and s.value ? 'k'
          and e.value ? 'k'
          and s.value ? 'buckets'
          and e.value ? 'buckets'
          and s.value ? 'seedHours'
          and e.value ? 'seedHours'
          and s.value ? 'platform'
          and e.value ? 'platform'
          and s.value ? 'persistentKura'
          and e.value ? 'persistentKura'
          and jsonb_typeof(s.value -> 'songId') = 'string'
          and jsonb_typeof(e.value -> 'songId') = 'string'
          and jsonb_typeof(s.value -> 'lifecycle') = 'string'
          and jsonb_typeof(e.value -> 'lifecycle') = 'string'
          and jsonb_typeof(s.value -> 'k') = 'number'
          and jsonb_typeof(e.value -> 'k') = 'number'
          and jsonb_typeof(s.value -> 'buckets') = 'array'
          and jsonb_typeof(e.value -> 'buckets') = 'array'
          and jsonb_typeof(s.value -> 'seedHours') = 'array'
          and jsonb_typeof(e.value -> 'seedHours') = 'array'
          and jsonb_typeof(s.value -> 'platform') = 'object'
          and jsonb_typeof(e.value -> 'platform') = 'object'
          and jsonb_typeof(s.value -> 'persistentKura') = 'number'
          and jsonb_typeof(e.value -> 'persistentKura') = 'number'
          and (s.value ->> 'songId') = (e.value ->> 'songId')
          and (s.value ->> 'lifecycle') = (e.value ->> 'lifecycle')
          and (s.value ->> 'k')::numeric = (e.value ->> 'k')::numeric
          and (s.value -> 'buckets') = (e.value -> 'buckets')
          and (s.value -> 'seedHours') = (e.value -> 'seedHours')
          and (s.value -> 'platform') = (e.value -> 'platform')
          and abs(
                ((s.value ->> 'persistentKura')::numeric)
                - ((e.value ->> 'persistentKura')::numeric)
              ) <= 1e-12;

        v_state_match := (v_compared_count = v_snapshot_len);
      end if;
    end if;

    if not v_state_match then
      return jsonb_build_object(
        'status', 'stale-state',
        'reason', 'engine-state-changed'
      );
    end if;
  end;$new$;

  v_updated := replace(v_definition, v_old_block, v_new_block);

  if v_updated = v_definition then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_STATE_COMPARISON_REWRITE_FAILED';
  end if;

  -- The old block must be gone and the new block present exactly once.
  if position(v_old_block in v_updated) > 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_STATE_COMPARISON_REWRITE_FAILED';
  end if;
  if (char_length(v_updated) - char_length(replace(v_updated, v_new_block, '')))
      / char_length(v_new_block) <> 1 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_STATE_COMPARISON_REWRITE_FAILED';
  end if;

  -- Post-apply verification: tolerance block present, exact comparison gone,
  -- and all contract checks remain.
  if position('abs(' in v_updated) = 0
     or position('1e-12' in v_updated) = 0
     or position('persistentKura' in v_updated) = 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_TOLERANCE_BLOCK_MISSING';
  end if;
  if position('v_snapshot -> ''state'' <> p_expected_state' in v_updated) > 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_EXACT_COMPARISON_STILL_PRESENT';
  end if;
  if position('v_active_count * 144' in v_updated) = 0
     or position('v_step_count <> v_active_count' in v_updated) = 0
     or position('v_active_count * 648' in v_updated) > 0
     or position('p_closed_hour - 167' in v_updated) > 0 then
    raise exception 'BORA_ENGINE_COMMIT_HOUR_CONTRACT_CHECK_FAILED';
  end if;
  if position('state-head-missing' in v_updated) = 0
     or position('state-head-reference-hour-mismatch' in v_updated) = 0
     or position('state-head-revision-changed' in v_updated) = 0
     or position('coverage-evidence-changed' in v_updated) = 0
     or position('snapshot-state-revision-changed' in v_updated) = 0
     or position('snapshot-not-ready' in v_updated) = 0
     or position('engine-state-changed' in v_updated) = 0 then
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
