-- Drilling Cost Control: database schema for Supabase (Postgres 15+).
-- Everything lives in its own "cost" schema. The browser never touches the
-- tables directly: it calls the public.cost_* functions below, which check the
-- caller's role in cost.members. RLS is on with no policies, and the schema is
-- not granted to anon/authenticated, so direct table access is denied.

create schema if not exists cost;
revoke all on schema cost from public, anon, authenticated;

-- helpers: tolerant casts for values coming from the app's JSON
create or replace function cost.n(v text) returns numeric language plpgsql immutable set search_path = '' as $$
begin return nullif(trim(v), '')::numeric; exception when others then return null; end $$;
create or replace function cost.dt(v text) returns date language plpgsql immutable set search_path = '' as $$
begin return nullif(trim(v), '')::date; exception when others then return null; end $$;

create table if not exists cost.members (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  role text not null check (role in ('viewer', 'engineer', 'admin')),
  added_at timestamptz not null default now()
);
create table if not exists cost.settings (key text primary key, value jsonb not null);
create table if not exists cost.contracts (
  id text primary key, item text not null, vendor text, contract_no text, category text,
  unit text not null default 'day', rate numeric not null default 0, code text, sort int not null default 0
);
create table if not exists cost.wells (
  id text primary key, name text not null unique, afe_no text, rig text, spud date,
  status text not null default 'Planned', sort int not null default 0, afe_lock jsonb
);
create table if not exists cost.plan_points (
  well_id text not null references cost.wells(id) on delete cascade, seq int not null,
  t numeric not null default 0, depth numeric not null default 0, activity text,
  primary key (well_id, seq)
);
create table if not exists cost.afe_lines (
  well_id text not null references cost.wells(id) on delete cascade, seq int not null,
  category text, basis text not null check (basis in ('day', 'qty', 'fixed')), contract_id text,
  qty numeric, amount numeric, description text, drop_forecast boolean not null default false, rate numeric,
  primary key (well_id, seq)
);
create table if not exists cost.daily_reports (
  well_id text not null references cost.wells(id) on delete cascade, report_date date not null,
  depth numeric, npt_hours numeric, operations text, source text,
  primary key (well_id, report_date)
);
create table if not exists cost.report_time (
  well_id text not null, report_date date not null, seq int not null,
  code text, hours numeric not null default 0, npt boolean not null default false, txt text,
  primary key (well_id, report_date, seq),
  foreign key (well_id, report_date) references cost.daily_reports(well_id, report_date) on delete cascade
);
create table if not exists cost.report_lines (
  well_id text not null, report_date date not null, seq int not null,
  contract_id text, qty numeric, category text, description text, amount numeric, ref_contract_id text, rate numeric,
  primary key (well_id, report_date, seq),
  foreign key (well_id, report_date) references cost.daily_reports(well_id, report_date) on delete cascade
);
create table if not exists cost.campaign_rows (
  seq int primary key, grp text, name text not null, well_id text, afe_mm numeric, act_mm numeric,
  status text, planned_start date, actual_start date, afe_days numeric, fc_days numeric, remark text
);
create table if not exists cost.scenarios (seq int primary key, name text not null, item text, cost_mm numeric);
create table if not exists cost.audit_log (
  id bigserial primary key, at timestamptz not null default now(), user_id uuid, email text,
  action text not null, detail jsonb
);

do $$ declare t text; begin
  foreach t in array array['members','settings','contracts','wells','plan_points','afe_lines','daily_reports',
    'report_time','report_lines','campaign_rows','scenarios','audit_log'] loop
    execute format('alter table cost.%I enable row level security', t);
    execute format('revoke all on cost.%I from public, anon, authenticated', t);
  end loop;
end $$;

-- who am I in the cost app
create or replace function public.cost_role() returns text
language sql stable security definer set search_path = '' as $$
  select role from cost.members where user_id = auth.uid()
$$;

create or replace function public.cost_whoami() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'role', (select role from cost.members where user_id = auth.uid()),
    'email', (select email from auth.users where id = auth.uid()),
    'has_admin', exists (select 1 from cost.members where role = 'admin'))
$$;

-- the first signed-in user becomes admin; afterwards admins add people
create or replace function public.cost_claim_admin() returns text
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'not_signed_in' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('cost_claim_admin'));
  if exists (select 1 from cost.members where role = 'admin') then
    raise exception 'admin_exists' using errcode = '42501';
  end if;
  insert into cost.members (user_id, email, role)
    select id, email, 'admin' from auth.users where id = auth.uid()
    on conflict (user_id) do update set role = 'admin';
  insert into cost.audit_log (user_id, email, action)
    select auth.uid(), (select email from auth.users where id = auth.uid()), 'claim_admin';
  return 'admin';
end $$;

create or replace function public.cost_members() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if public.cost_role() is distinct from 'admin' then raise exception 'not_allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', user_id, 'email', email, 'role', role) order by email)
    from cost.members), '[]'::jsonb);
end $$;

-- add, change or remove (p_role = 'remove') a member; the person must have signed up first
create or replace function public.cost_set_member(p_email text, p_role text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid; v_email text;
begin
  if public.cost_role() is distinct from 'admin' then raise exception 'not_allowed' using errcode = '42501'; end if;
  select id, email into v_uid, v_email from auth.users where lower(email) = lower(trim(p_email)) limit 1;
  if v_uid is null then raise exception 'no_user: % has not signed up yet', p_email using errcode = 'P0002'; end if;
  if v_uid = auth.uid() then raise exception 'cannot_change_self' using errcode = '42501'; end if;
  if p_role = 'remove' then
    delete from cost.members where user_id = v_uid;
  elsif p_role in ('viewer', 'engineer', 'admin') then
    insert into cost.members (user_id, email, role) values (v_uid, v_email, p_role)
      on conflict (user_id) do update set role = excluded.role;
  else
    raise exception 'bad_role' using errcode = '22023';
  end if;
  insert into cost.audit_log (user_id, action, detail) values (auth.uid(), 'set_member', jsonb_build_object('email', v_email, 'role', p_role));
  return public.cost_members();
end $$;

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

-- save everything in one transaction; p_version must match, or someone else saved first
create or replace function public.cost_save_snapshot(p_state jsonb, p_version int) returns int
language plpgsql security definer set search_path = '' as $$
declare v_cur int;
begin
  if public.cost_role() is null or public.cost_role() not in ('engineer', 'admin') then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  insert into cost.settings (key, value) values ('version', '{"n":0}') on conflict (key) do nothing;
  select (value->>'n')::int into v_cur from cost.settings where key = 'version' for update;
  if p_version is distinct from v_cur then raise exception 'conflict' using errcode = '40001'; end if;
  perform cost.load_snapshot(p_state);
  update cost.settings set value = jsonb_build_object('n', v_cur + 1) where key = 'version';

  insert into cost.audit_log (user_id, email, action, detail)
    select auth.uid(), (select email from auth.users where id = auth.uid()), 'save',
      jsonb_build_object('version', v_cur + 1, 'wells', jsonb_array_length(coalesce(p_state->'wells', '[]')),
        'reports', (select count(*) from cost.daily_reports));
  return v_cur + 1;
end $$;

revoke all on function public.cost_role(), public.cost_whoami(), public.cost_claim_admin(), public.cost_members(),
  public.cost_set_member(text, text), public.cost_get_snapshot(), public.cost_save_snapshot(jsonb, int) from public, anon;
grant execute on function public.cost_role(), public.cost_whoami(), public.cost_claim_admin(), public.cost_members(),
  public.cost_set_member(text, text), public.cost_get_snapshot(), public.cost_save_snapshot(jsonb, int) to authenticated;
