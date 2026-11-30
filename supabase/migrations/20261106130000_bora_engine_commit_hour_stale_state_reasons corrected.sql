-- ============================================================================
-- Migration: 20261106130000_bora_engine_commit_hour_stale_state_reasons.sql
-- Description: Preserve the deployed hourly-commit contract and validations,
-- while returning the exact stale-state comparison that failed.
--
-- IMPORTANT:
-- - Retains the 144-slot VOTES + SEED coverage contract from migration 0038.
-- - Does not restore hourly YOUTUBE / SPOTIFY / BOOMPLAY coverage.
-- - Rewrites the deployed function definition in place, preserving its other
--   transaction checks instead of replacing it with an older copied body.
-- ============================================================================

do $migration$
declare
  v_oid oid;
  v_definition text;
  v_updated text;
begin
  v_oid := 'public.bora_engine_commit_hour(bigint,uuid,bigint,jsonb,jsonb,jsonb,jsonb)'::regprocedure;
  v_definition := pg_get_functiondef(v_oid);

  -- Keep the existing function body and split the combined state-head guard
  -- into independently diagnosable stale-state results.
  v_updated := replace(
    v_definition,
    $old$if not found
    or v_head.reference_hour <> p_closed_hour
    or v_head.revision <> p_expected_state_revision then
    return jsonb_build_object('status', 'stale-state');
  end if;$old$,
    $new$if not found then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'state-head-missing'
    );
  end if;

  if v_head.reference_hour <> p_closed_hour then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'state-head-reference-hour-mismatch'
    );
  end if;

  if v_head.revision <> p_expected_state_revision then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'state-head-revision-changed'
    );
  end if;$new$
  );

  if v_updated = v_definition then
    raise exception 'BORA_ENGINE_STATE_HEAD_GUARD_REWRITE_FAILED';
  end if;

  v_definition := v_updated;

  -- Split the snapshot comparison into distinct reasons. Keep the current
  -- snapshot, coverage, and transaction logic otherwise unchanged.
  v_updated := replace(
    v_definition,
    $old$if v_snapshot ->> 'status' <> 'ready'
    or (v_snapshot ->> 'stateRevision')::bigint
      <> p_expected_state_revision
    or v_snapshot -> 'state' <> p_expected_state
    or v_snapshot -> 'coverage' <> p_expected_coverage then
    return jsonb_build_object('status', 'stale-state');
  end if;$old$,
    $new$if v_snapshot ->> 'status' <> 'ready' then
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

  if v_snapshot -> 'state' <> p_expected_state then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'engine-state-changed'
    );
  end if;

  if v_snapshot -> 'coverage' <> p_expected_coverage then
    return jsonb_build_object(
      'status', 'stale-state',
      'reason', 'coverage-evidence-changed'
    );
  end if;$new$
  );

  if v_updated = v_definition then
    raise exception 'BORA_ENGINE_SNAPSHOT_GUARD_REWRITE_FAILED';
  end if;

  -- Fail closed if this migration is run against a different function
  -- contract. Never deploy the superseded 648-slot/hourly-platform predicate.
  if position('v_active_count * 144' in v_updated) = 0
    or position('v_step_count <> v_active_count' in v_updated) = 0
    or position('p_closed_hour - 167' in v_updated) > 0
    or position('v_active_count * 648' in v_updated) > 0
    or position('state-head-revision-changed' in v_updated) = 0
    or position('coverage-evidence-changed' in v_updated) = 0 then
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
