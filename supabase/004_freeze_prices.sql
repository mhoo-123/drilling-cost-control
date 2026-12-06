-- Price freezing (review bug 1): past daily reports keep the rate they were entered at,
-- and an approved AFE can be locked so rate or plan changes no longer move it.
-- Safe to run on the live project once: adds three nullable columns, backfills report line rates
-- from today's rate card (so today's figures do not change), and replaces the two snapshot functions.
-- Grants on public.cost_get_snapshot are kept by "create or replace".

alter table cost.wells add column if not exists afe_lock jsonb;
alter table cost.afe_lines add column if not exists rate numeric;
alter table cost.report_lines add column if not exists rate numeric;

update cost.report_lines l set rate = c.rate
  from cost.contracts c where c.id = l.contract_id and l.rate is null;

-- read everything the app shows, in the app's own JSON shape
create or replace function public.cost_get_snapshot() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s jsonb;
begin
  if public.cost_role() is null then raise exception 'not_member' using errcode = '42501'; end if;
  select jsonb_build_object(
    'v', 3,
    'version', coalesce((select (value->>'n')::int from cost.settings where key = 'version'), 0),
    'currency', coalesce((select value->>'v' from cost.settings where key = 'currency'), 'USD'),
    'gap', coalesce((select (value->>'v')::numeric from cost.settings where key = 'gap'), 2),
    'scenSel', coalesce((select (value->>'v')::int from cost.settings where key = 'scenSel'), 0),
    'mon', (select value from cost.settings where key = 'mon'),
    'contracts', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', id, 'item', item, 'vendor', vendor, 'cno', contract_no,
        'cat', category, 'unit', unit, 'rate', rate, 'code', code)) order by sort) from cost.contracts), '[]'::jsonb),
    'wells', coalesce((select jsonb_agg(jsonb_build_object(
        'id', w.id, 'name', w.name, 'afeNo', coalesce(w.afe_no, ''), 'rig', coalesce(w.rig, ''),
        'spud', coalesce(w.spud::text, ''), 'status', w.status, 'afeLock', w.afe_lock,
        'plan', coalesce((select jsonb_agg(jsonb_build_object('t', p.t, 'd', p.depth, 'a', coalesce(p.activity, '')) order by p.seq)
            from cost.plan_points p where p.well_id = w.id), '[]'::jsonb),
        'afe', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('cat', a.category, 'b', a.basis, 'c', a.contract_id,
            'q', a.qty, 'amt', a.amount, 'd', a.description, 'x', case when a.drop_forecast then true end, 'r', a.rate)) order by a.seq)
            from cost.afe_lines a where a.well_id = w.id), '[]'::jsonb),
        'ddr', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('date', r.report_date::text, 'depth', coalesce(r.depth, 0),
            'npt', coalesce(r.npt_hours, 0), 'ops', coalesce(r.operations, ''), 'src', r.source,
            'time', (select jsonb_agg(jsonb_build_object('code', tt.code, 'h', tt.hours, 'np', tt.npt, 'txt', coalesce(tt.txt, '')) order by tt.seq)
                from cost.report_time tt where tt.well_id = r.well_id and tt.report_date = r.report_date),
            'lines', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('c', l.contract_id, 'q', l.qty, 'cat', l.category,
                'd', l.description, 'amt', l.amount, 'ref', l.ref_contract_id, 'r', l.rate)) order by l.seq)
                from cost.report_lines l where l.well_id = r.well_id and l.report_date = r.report_date), '[]'::jsonb)
            )) order by r.report_date)
            from cost.daily_reports r where r.well_id = w.id), '[]'::jsonb)
      ) order by w.sort) from cost.wells w), '[]'::jsonb),
    'campaign', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('grp', grp, 'name', name, 'well', well_id,
        'afe', afe_mm, 'act', act_mm, 'st', status, 'ps', planned_start::text, 'as', actual_start::text,
        'ad', afe_days, 'fd', fc_days, 'rem', remark)) order by seq) from cost.campaign_rows), '[]'::jsonb),
    'scen', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'item', item, 'cost', cost_mm) order by seq)
        from cost.scenarios), '[]'::jsonb)
  ) into s;
  return s;
end $$;

-- replace all app data from one JSON snapshot (internal; not callable by app users)
create or replace function cost.load_snapshot(p_state jsonb) returns void
language plpgsql set search_path = '' as $$
declare w jsonb; wo bigint; r jsonb;
begin

  delete from cost.campaign_rows; delete from cost.scenarios; delete from cost.wells; delete from cost.contracts;

  insert into cost.contracts (id, item, vendor, contract_no, category, unit, rate, code, sort)
    select x->>'id', coalesce(x->>'item', ''), x->>'vendor', x->>'cno', x->>'cat', coalesce(x->>'unit', 'day'),
           coalesce(cost.n(x->>'rate'), 0), x->>'code', o
    from jsonb_array_elements(coalesce(p_state->'contracts', '[]')) with ordinality t(x, o);

  for w, wo in select x, o from jsonb_array_elements(coalesce(p_state->'wells', '[]')) with ordinality t(x, o) loop
    insert into cost.wells (id, name, afe_no, rig, spud, status, sort, afe_lock)
      values (w->>'id', w->>'name', w->>'afeNo', w->>'rig', cost.dt(w->>'spud'), coalesce(w->>'status', 'Planned'), wo,
              nullif(w->'afeLock', 'null'::jsonb));
    insert into cost.plan_points (well_id, seq, t, depth, activity)
      select w->>'id', o, coalesce(cost.n(x->>'t'), 0), coalesce(cost.n(x->>'d'), 0), x->>'a'
      from jsonb_array_elements(coalesce(w->'plan', '[]')) with ordinality t(x, o);
    insert into cost.afe_lines (well_id, seq, category, basis, contract_id, qty, amount, description, drop_forecast, rate)
      select w->>'id', o, x->>'cat', coalesce(x->>'b', 'fixed'), x->>'c', cost.n(x->>'q'), cost.n(x->>'amt'), x->>'d',
             coalesce((x->>'x')::boolean, false), cost.n(x->>'r')
      from jsonb_array_elements(coalesce(w->'afe', '[]')) with ordinality t(x, o);
    for r in select x from jsonb_array_elements(coalesce(w->'ddr', '[]')) t(x) loop
      continue when cost.dt(r->>'date') is null;
      insert into cost.daily_reports (well_id, report_date, depth, npt_hours, operations, source)
        values (w->>'id', cost.dt(r->>'date'), cost.n(r->>'depth'), cost.n(r->>'npt'), r->>'ops', r->>'src')
        on conflict (well_id, report_date) do nothing;
      insert into cost.report_time (well_id, report_date, seq, code, hours, npt, txt)
        select w->>'id', cost.dt(r->>'date'), o, x->>'code', coalesce(cost.n(x->>'h'), 0), coalesce((x->>'np')::boolean, false), x->>'txt'
        from jsonb_array_elements(coalesce(r->'time', '[]')) with ordinality t(x, o)
        on conflict do nothing;
      -- a contract line keeps the rate it was entered at; a line saved without one takes today's rate once
      insert into cost.report_lines (well_id, report_date, seq, contract_id, qty, category, description, amount, ref_contract_id, rate)
        select w->>'id', cost.dt(r->>'date'), o, x->>'c', cost.n(x->>'q'), x->>'cat', x->>'d', cost.n(x->>'amt'), x->>'ref',
               coalesce(cost.n(x->>'r'), (select c.rate from cost.contracts c where c.id = x->>'c'))
        from jsonb_array_elements(coalesce(r->'lines', '[]')) with ordinality t(x, o)
        on conflict do nothing;
    end loop;
  end loop;

  insert into cost.campaign_rows (seq, grp, name, well_id, afe_mm, act_mm, status, planned_start, actual_start, afe_days, fc_days, remark)
    select o, x->>'grp', coalesce(x->>'name', ''), x->>'well', cost.n(x->>'afe'), cost.n(x->>'act'), x->>'st',
           cost.dt(x->>'ps'), cost.dt(x->>'as'), cost.n(x->>'ad'), cost.n(x->>'fd'), x->>'rem'
    from jsonb_array_elements(coalesce(p_state->'campaign', '[]')) with ordinality t(x, o);
  insert into cost.scenarios (seq, name, item, cost_mm)
    select o, coalesce(x->>'name', ''), x->>'item', cost.n(x->>'cost')
    from jsonb_array_elements(coalesce(p_state->'scen', '[]')) with ordinality t(x, o);

  insert into cost.settings (key, value) values
    ('currency', jsonb_build_object('v', coalesce(p_state->>'currency', 'USD'))),
    ('gap', jsonb_build_object('v', coalesce(cost.n(p_state->>'gap'), 2))),
    ('scenSel', jsonb_build_object('v', coalesce(cost.n(p_state->>'scenSel'), 0))),
    ('mon', coalesce(p_state->'mon', '{}'::jsonb))
  on conflict (key) do update set value = excluded.value;
end $$;
revoke all on function cost.load_snapshot(jsonb) from public, anon, authenticated;
