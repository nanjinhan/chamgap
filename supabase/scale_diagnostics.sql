-- Apply after schema.sql. Uses the existing 5-second reading stream.
begin;

create or replace function private.diagnose_scale() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  reading record;
  reason text;
  previous_reason text;
  first_at timestamptz := new.created_at;
  first_id bigint := new.id;
  newer_ms bigint := new.ms;
  sample_count integer := 1;
  active public.diagnostics;
  title_text text;
  detail_text text;
  evidence jsonb;
  detected_at timestamptz;
  required_seconds integer;
begin
  if new.hx_ok is null then
    return null;
  end if;

  -- The existing readings_touch_node trigger locks this node before this trigger runs.
  if exists (
    select 1 from public.readings r
    where r.node = new.node and (r.created_at, r.id) > (new.created_at, new.id)
  ) then
    return null;
  end if;

  insert into public.service_status as service (name, updated_at)
    values ('scale_diagnostics', clock_timestamp())
  on conflict (name) do update set updated_at = excluded.updated_at
    where service.updated_at < excluded.updated_at - interval '30 seconds';

  reason := case
    when new.hx_ok = 0 then 'no_response'
    when new.hx_ok = 1 and new.weight_raw in (0, -1) then 'raw_stuck'
    when new.hx_ok = 1 and new.weight_raw is not null then 'healthy'
  end;
  if reason is null then
    return null;
  end if;

  select * into active from public.diagnostics
   where node = new.node and code = 'LC_SIGNAL' and sensor = 'scale';
  if reason = 'healthy' and active.node is null
    or reason <> 'healthy' and active.node is not null then
    return null;
  end if;

  required_seconds := case when reason = 'healthy' then 10 else 15 end;
  for reading in
    select r.id, r.created_at, r.ms, r.hx_ok, r.weight_raw
      from public.readings r
     where r.node = new.node and (r.created_at, r.id) < (new.created_at, new.id)
       and r.created_at >= new.created_at - interval '60 seconds'
       and (active.node is null or r.created_at > (active."values"->>'decision_reading_at')::timestamptz)
     order by r.created_at desc, r.id desc
  loop
    previous_reason := case
      when reading.hx_ok = 0 then 'no_response'
      when reading.hx_ok = 1 and reading.weight_raw in (0, -1) then 'raw_stuck'
      when reading.hx_ok = 1 and reading.weight_raw is not null then 'healthy'
    end;
    exit when previous_reason is distinct from reason
      or (reason = 'raw_stuck' and reading.weight_raw is distinct from new.weight_raw)
      or first_at - reading.created_at > interval '12 seconds'
      or (reading.ms is not null and newer_ms is not null and reading.ms >= newer_ms);
    first_at := reading.created_at;
    first_id := reading.id;
    newer_ms := reading.ms;
    sample_count := sample_count + 1;
  end loop;
  if sample_count < 3 or new.created_at - first_at < make_interval(secs => required_seconds) then
    return null;
  end if;

  detected_at := clock_timestamp();
  evidence := jsonb_build_object(
    'scale_ok', reason = 'healthy',
    'reason', reason,
    'first_reading_at', first_at,
    'first_reading_id', first_id,
    'decision_reading_at', new.created_at,
    'decision_reading_id', new.id,
    'detected_at', detected_at,
    'sample_count', sample_count,
    'hx_ok', new.hx_ok,
    'weight_raw', new.weight_raw
  );

  if reason = 'healthy' then
    delete from public.diagnostics
     where node = new.node and code = 'LC_SIGNAL' and sensor = 'scale';
    insert into public.events (node, t, ev, payload)
    values (new.node, 'diag_off', 'LC_SIGNAL', evidence || jsonb_build_object('title', active.title));
  else
    title_text := case when reason = 'no_response' then '로드셀 응답 없음' else '로드셀 원시값 고정' end;
    detail_text := case when reason = 'no_response' then 'HX711 응답 실패가 15초 이상 이어졌어요.'
      else format('로드셀 원시값 %s이(가) 15초 이상 똑같이 들어왔어요.', new.weight_raw) end;
    insert into public.diagnostics
      (node, code, sensor, severity, title, detail, checks, since, updated_at, "values")
    values (new.node, 'LC_SIGNAL', 'scale', 'fault', title_text, detail_text,
      jsonb_build_array('HX711 전원과 DT·SCK 신호선을 확인하세요.'), first_at, detected_at, evidence);
    insert into public.events (node, t, ev, payload)
    values (new.node, 'diag_on', 'LC_SIGNAL',
      evidence || jsonb_build_object('title', title_text, 'detail', detail_text));
  end if;
  return null;
end $$;

revoke all on function private.diagnose_scale() from public, anon, authenticated;
drop trigger if exists readings_z_scale_diagnostics on public.readings;
create trigger readings_z_scale_diagnostics
  after insert on public.readings for each row execute function private.diagnose_scale();

commit;
