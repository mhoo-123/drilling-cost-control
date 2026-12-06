-- Vendor invoice pre-approval.
-- Contractors and suppliers sign in on vendor.html, submit invoices against their own
-- contracts and follow the approval status. The contract holder checks each invoice
-- against contract rates and daily-report actuals, then approves, returns or rejects it.
-- Approved invoices are sent to finance and marked paid.
--
-- Run in the Supabase SQL editor after 001 and 003 (and 004, if you have it). Safe to run again.
--
-- Security model (same as the rest of the app):
--   * New tables live in the private "cost" schema with RLS on and no grants, so nothing
--     is readable through the REST API.
--   * Vendors are NOT rows in cost.members, so every existing cost_* function already
--     refuses them (cost_role() is null for a vendor).
--   * Vendors reach data only through the cost_vendor_* functions below, which look up
--     the caller's own vendor from cost.vendor_users and only ever return that vendor's
--     invoices and contract item names. No rates, amounts from the cost sheet, other
--     vendors, wells' costs or internal notes are returned to a vendor.
--   * A person is either a team member or a vendor user, never both.

-- Vendors (contractors and suppliers) and the contracts each one may invoice against.
create table if not exists cost.vendors (
  id bigserial primary key,
  name text not null unique,          -- matched to the Contractor column on the Contract rates tab
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create table if not exists cost.vendor_contracts (
  vendor_id bigint not null references cost.vendors(id) on delete cascade,
  contract_no text not null,
  holder_id uuid references auth.users(id) on delete set null,   -- contract holder who pre-approves
  primary key (vendor_id, contract_no)
);
create table if not exists cost.vendor_users (
  user_id uuid primary key references auth.users(id) on delete cascade,
  vendor_id bigint not null references cost.vendors(id) on delete cascade,
  email text not null,
  added_at timestamptz not null default now()
);

-- Invoices. well_id and contract item ids are kept as text with no foreign key, because
-- Save rewrites the wells and contracts tables from the app's snapshot.
create table if not exists cost.invoices (
  id bigserial primary key,
  vendor_id bigint not null references cost.vendors(id),
  contract_no text not null,
  invoice_no text not null,
  invoice_date date not null,
  well_id text,
  well_name text,
  period_from date,
  period_to date,
  currency text not null default 'USD',
  amount numeric not null default 0,
  vendor_note text,
  status text not null default 'submitted'
    check (status in ('submitted', 'returned', 'rejected', 'approved', 'finance', 'paid')),
  note_to_vendor text,                -- reason shown to the vendor on return/reject
  internal_note text,                 -- staff only
  check_result jsonb,                 -- staff only: rate and daily-report check at decision time
  submitted_by uuid, submitted_at timestamptz not null default now(),
  decided_by uuid, decided_at timestamptz,
  updated_at timestamptz not null default now(),
  unique (vendor_id, invoice_no),
  check (period_from is null or period_to is null or period_from <= period_to)
);
create table if not exists cost.invoice_lines (
  invoice_id bigint not null references cost.invoices(id) on delete cascade,
  seq int not null,
  contract_id text,                   -- contract item (cost.contracts.id) the line bills
  description text,
  qty numeric,
  unit text,
  unit_rate numeric,
  amount numeric not null default 0,
  primary key (invoice_id, seq)
);
create table if not exists cost.invoice_events (
  id bigserial primary key,
  invoice_id bigint not null references cost.invoices(id) on delete cascade,
  at timestamptz not null default now(),
  user_id uuid,
  email text,
  action text not null,
  status text not null,
  note text                           -- the note the vendor sees (never the internal note)
);
create index if not exists invoices_vendor_idx on cost.invoices (vendor_id, submitted_at desc);
create index if not exists invoices_status_idx on cost.invoices (status, submitted_at desc);
create index if not exists invoice_events_inv_idx on cost.invoice_events (invoice_id, at);

do $$ declare t text; begin
  foreach t in array array['vendors','vendor_contracts','vendor_users','invoices','invoice_lines','invoice_events'] loop
    execute format('alter table cost.%I enable row level security', t);
    execute format('revoke all on cost.%I from public, anon, authenticated', t);
  end loop;
end $$;
revoke all on all sequences in schema cost from public, anon, authenticated;

-- ---------------------------------------------------------------- helpers (internal)

create or replace function cost.my_vendor() returns bigint
language sql stable security definer set search_path = '' as $$
  select vu.vendor_id from cost.vendor_users vu join cost.vendors v on v.id = vu.vendor_id
  where vu.user_id = auth.uid() and v.active
$$;
revoke all on function cost.my_vendor() from public, anon, authenticated;

-- an invoice as the vendor may see it: no internal note, no check, no staff identities
create or replace function cost.invoice_vendor_json(p_id bigint) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', i.id, 'contract_no', i.contract_no, 'invoice_no', i.invoice_no, 'invoice_date', i.invoice_date,
    'well_id', i.well_id, 'well_name', i.well_name, 'period_from', i.period_from, 'period_to', i.period_to,
    'currency', i.currency, 'amount', i.amount, 'vendor_note', i.vendor_note, 'status', i.status,
    'note_to_vendor', i.note_to_vendor, 'submitted_at', i.submitted_at, 'decided_at', i.decided_at,
    'updated_at', i.updated_at,
    'lines', coalesce((select jsonb_agg(jsonb_build_object('contract_id', l.contract_id, 'description', l.description,
        'qty', l.qty, 'unit', l.unit, 'unit_rate', l.unit_rate, 'amount', l.amount) order by l.seq)
        from cost.invoice_lines l where l.invoice_id = i.id), '[]'::jsonb),
    'events', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'action', e.action, 'status', e.status, 'note', e.note) order by e.at, e.id)
        from cost.invoice_events e where e.invoice_id = i.id), '[]'::jsonb))
  from cost.invoices i where i.id = p_id
$$;
revoke all on function cost.invoice_vendor_json(bigint) from public, anon, authenticated;

-- may the caller decide (approve/return/reject/send to finance) this invoice?
-- the contract holder, or an admin; if no holder is set, any engineer or admin
create or replace function cost.can_decide(p_id bigint) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(public.cost_role() = 'admin', false) or exists (
    select 1 from cost.invoices i
    left join cost.vendor_contracts vc on vc.vendor_id = i.vendor_id and vc.contract_no = i.contract_no
    where i.id = p_id and (vc.holder_id = auth.uid() or (vc.holder_id is null and public.cost_role() = 'engineer')))
$$;
revoke all on function cost.can_decide(bigint) from public, anon, authenticated;

-- ---------------------------------------------------------------- who am I (adds vendor)

create or replace function public.cost_whoami() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'role', (select role from cost.members where user_id = auth.uid()),
    'email', (select email from auth.users where id = auth.uid()),
    'has_admin', exists (select 1 from cost.members where role = 'admin'),
    'vendor', (select v.name from cost.vendor_users vu join cost.vendors v on v.id = vu.vendor_id
               where vu.user_id = auth.uid() and v.active))
$$;

-- a vendor account can never claim admin
create or replace function public.cost_claim_admin() returns text
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'not_signed_in' using errcode = '42501'; end if;
  if exists (select 1 from cost.vendor_users where user_id = auth.uid()) then
    raise exception 'vendor_account' using errcode = '42501';
  end if;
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

-- a vendor user cannot be added to the team (remove them from their vendor first)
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
    if exists (select 1 from cost.vendor_users where user_id = v_uid) then
      raise exception 'is_vendor: % is a vendor login', v_email using errcode = '42501';
    end if;
    insert into cost.members (user_id, email, role) values (v_uid, v_email, p_role)
      on conflict (user_id) do update set role = excluded.role;
  else
    raise exception 'bad_role' using errcode = '22023';
  end if;
  insert into cost.audit_log (user_id, action, detail) values (auth.uid(), 'set_member', jsonb_build_object('email', v_email, 'role', p_role));
  return public.cost_members();
end $$;

-- ---------------------------------------------------------------- vendor side

-- the vendor's own name, contracts (contract numbers and item names, no rates) and well names
create or replace function public.cost_vendor_me() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v bigint := cost.my_vendor();
begin
  if v is null then raise exception 'not_vendor' using errcode = '42501'; end if;
  return jsonb_build_object(
    'vendor', (select name from cost.vendors where id = v),
    'email', (select email from auth.users where id = auth.uid()),
    'currency', coalesce((select value->>'v' from cost.settings where key = 'currency'), 'USD'),
    'contracts', coalesce((select jsonb_agg(jsonb_build_object('contract_no', vc.contract_no,
        'items', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'item', c.item, 'unit', c.unit) order by c.sort)
            from cost.contracts c where c.contract_no = vc.contract_no), '[]'::jsonb)) order by vc.contract_no)
        from cost.vendor_contracts vc where vc.vendor_id = v), '[]'::jsonb),
    'wells', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'name', w.name) order by w.sort)
        from cost.wells w), '[]'::jsonb));
end $$;

create or replace function public.cost_vendor_invoices() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v bigint := cost.my_vendor();
begin
  if v is null then raise exception 'not_vendor' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(cost.invoice_vendor_json(i.id) order by i.submitted_at desc, i.id desc)
    from cost.invoices i where i.vendor_id = v), '[]'::jsonb);
end $$;

-- submit a new invoice, or resubmit one that was returned (p_inv.id set).
-- p_inv: {id?, contract_no, invoice_no, invoice_date, well_id?, period_from?, period_to?, note?,
--         lines: [{contract_id?, description, qty?, unit?, unit_rate?, amount?}], amount? (used if no lines)}
create or replace function public.cost_vendor_submit(p_inv jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v bigint := cost.my_vendor();
  v_id bigint := cost.n(p_inv->>'id')::bigint;
  v_cno text := nullif(trim(p_inv->>'contract_no'), '');
  v_no text := nullif(trim(p_inv->>'invoice_no'), '');
  v_date date := cost.dt(p_inv->>'invoice_date');
  v_from date := cost.dt(p_inv->>'period_from');
  v_to date := cost.dt(p_inv->>'period_to');
  v_well text := nullif(trim(p_inv->>'well_id'), '');
  v_wname text;
  v_lines jsonb := coalesce(p_inv->'lines', '[]'::jsonb);
  v_amt numeric;
  v_bad text;
  v_status text;
begin
  if v is null then raise exception 'not_vendor' using errcode = '42501'; end if;
  if v_cno is null or not exists (select 1 from cost.vendor_contracts where vendor_id = v and contract_no = v_cno) then
    raise exception 'bad_contract: choose one of your contracts' using errcode = '22023';
  end if;
  if v_no is null or length(v_no) > 60 then raise exception 'bad_invoice_no: enter your invoice number' using errcode = '22023'; end if;
  if v_date is null then raise exception 'bad_date: enter the invoice date' using errcode = '22023'; end if;
  if v_from is not null and v_to is not null and v_from > v_to then
    raise exception 'bad_period: the period ends before it starts' using errcode = '22023';
  end if;
  if v_well is not null then
    select name into v_wname from cost.wells where id = v_well;
    if v_wname is null then raise exception 'bad_well' using errcode = '22023'; end if;
  end if;
  if jsonb_typeof(v_lines) <> 'array' or jsonb_array_length(v_lines) > 200 then
    raise exception 'bad_lines' using errcode = '22023';
  end if;
  -- every line that names a contract item must be an item of this contract
  select x->>'contract_id' into v_bad from jsonb_array_elements(v_lines) x
    where nullif(x->>'contract_id', '') is not null
      and not exists (select 1 from cost.contracts c where c.id = x->>'contract_id' and c.contract_no = v_cno)
    limit 1;
  if found then raise exception 'bad_item: % is not on contract %', v_bad, v_cno using errcode = '22023'; end if;
  if exists (select 1 from jsonb_array_elements(v_lines) x
      where coalesce(cost.n(x->>'amount'), cost.n(x->>'qty') * cost.n(x->>'unit_rate')) is null) then
    raise exception 'bad_amount: every line needs an amount' using errcode = '22023';
  end if;

  v_amt := case when jsonb_array_length(v_lines) > 0
    then (select sum(coalesce(cost.n(x->>'amount'), cost.n(x->>'qty') * cost.n(x->>'unit_rate'))) from jsonb_array_elements(v_lines) x)
    else cost.n(p_inv->>'amount') end;
  if v_amt is null or v_amt <= 0 then raise exception 'bad_amount: the invoice total must be more than zero' using errcode = '22023'; end if;

  if v_id is null then
    if exists (select 1 from cost.invoices where vendor_id = v and lower(invoice_no) = lower(v_no)) then
      raise exception 'duplicate: invoice % was already submitted', v_no using errcode = '23505';
    end if;
    insert into cost.invoices (vendor_id, contract_no, invoice_no, invoice_date, well_id, well_name, period_from, period_to,
        currency, amount, vendor_note, status, submitted_by)
      values (v, v_cno, v_no, v_date, v_well, v_wname, v_from, v_to,
        coalesce((select value->>'v' from cost.settings where key = 'currency'), 'USD'), v_amt,
        left(p_inv->>'note', 2000), 'submitted', auth.uid())
      returning id into v_id;
  else
    select status into v_status from cost.invoices where id = v_id and vendor_id = v for update;
    if v_status is null then raise exception 'not_found' using errcode = 'P0002'; end if;
    if v_status <> 'returned' then raise exception 'locked: only a returned invoice can be changed' using errcode = '42501'; end if;
    if exists (select 1 from cost.invoices where vendor_id = v and lower(invoice_no) = lower(v_no) and id <> v_id) then
      raise exception 'duplicate: invoice % was already submitted', v_no using errcode = '23505';
    end if;
    update cost.invoices set contract_no = v_cno, invoice_no = v_no, invoice_date = v_date, well_id = v_well, well_name = v_wname,
        period_from = v_from, period_to = v_to, amount = v_amt, vendor_note = left(p_inv->>'note', 2000),
        status = 'submitted', submitted_by = auth.uid(), submitted_at = now(), updated_at = now(),
        decided_by = null, decided_at = null, check_result = null
      where id = v_id;
    delete from cost.invoice_lines where invoice_id = v_id;
  end if;

  insert into cost.invoice_lines (invoice_id, seq, contract_id, description, qty, unit, unit_rate, amount)
    select v_id, o, nullif(x->>'contract_id', ''), left(x->>'description', 500), cost.n(x->>'qty'), left(x->>'unit', 20),
           cost.n(x->>'unit_rate'), coalesce(cost.n(x->>'amount'), cost.n(x->>'qty') * cost.n(x->>'unit_rate'))
    from jsonb_array_elements(v_lines) with ordinality t(x, o);
  insert into cost.invoice_events (invoice_id, user_id, email, action, status, note)
    values (v_id, auth.uid(), (select email from auth.users where id = auth.uid()),
            case when cost.n(p_inv->>'id') is null then 'submitted' else 'resubmitted' end, 'submitted', null);
  return cost.invoice_vendor_json(v_id);
end $$;

-- ---------------------------------------------------------------- contract holder / team side

-- all invoices, for team members (any role can look)
create or replace function public.cost_invoices() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if public.cost_role() is null then raise exception 'not_member' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(cost.invoice_vendor_json(i.id) || jsonb_build_object(
      'vendor', v.name, 'vendor_id', v.id,
      'holder', (select u.email from cost.vendor_contracts vc join auth.users u on u.id = vc.holder_id
                 where vc.vendor_id = i.vendor_id and vc.contract_no = i.contract_no),
      'can_decide', cost.can_decide(i.id),
      'internal_note', i.internal_note, 'check', i.check_result,
      'decided_by', (select email from auth.users where id = i.decided_by),
      'events', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'action', e.action, 'status', e.status, 'note', e.note, 'email', e.email) order by e.at, e.id)
          from cost.invoice_events e where e.invoice_id = i.id), '[]'::jsonb))
    order by i.submitted_at desc, i.id desc)
    from cost.invoices i join cost.vendors v on v.id = i.vendor_id), '[]'::jsonb);
end $$;

-- p_action: approve | return | reject (from submitted), finance (from approved), paid (from finance, admin only)
create or replace function public.cost_invoice_decide(p_id bigint, p_action text, p_note text default null,
    p_internal text default null, p_check jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_status text; v_new text;
begin
  if public.cost_role() is null or public.cost_role() not in ('engineer', 'admin') then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  select status into v_status from cost.invoices where id = p_id for update;
  if v_status is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  v_new := case
    when p_action = 'approve' and v_status = 'submitted' then 'approved'
    when p_action = 'return'  and v_status = 'submitted' then 'returned'
    when p_action = 'reject'  and v_status = 'submitted' then 'rejected'
    when p_action = 'finance' and v_status = 'approved'  then 'finance'
    when p_action = 'paid'    and v_status = 'finance'   then 'paid' end;
  if v_new is null then raise exception 'bad_step: cannot % an invoice that is %', p_action, v_status using errcode = '22023'; end if;
  if p_action = 'paid' then
    if public.cost_role() <> 'admin' then raise exception 'not_allowed: only an admin marks invoices paid' using errcode = '42501'; end if;
  elsif not cost.can_decide(p_id) then
    raise exception 'not_holder: only the contract holder or an admin can do this' using errcode = '42501';
  end if;
  if p_action in ('return', 'reject') and nullif(trim(p_note), '') is null then
    raise exception 'need_reason: tell the vendor why' using errcode = '22023';
  end if;

  update cost.invoices set status = v_new, updated_at = now(),
      note_to_vendor = case when p_action in ('approve', 'return', 'reject') then nullif(trim(p_note), '') else note_to_vendor end,
      internal_note = coalesce(nullif(trim(p_internal), ''), internal_note),
      check_result = coalesce(p_check, check_result),
      decided_by = case when p_action in ('approve', 'return', 'reject') then auth.uid() else decided_by end,
      decided_at = case when p_action in ('approve', 'return', 'reject') then now() else decided_at end
    where id = p_id;
  insert into cost.invoice_events (invoice_id, user_id, email, action, status, note)
    values (p_id, auth.uid(), (select email from auth.users where id = auth.uid()), p_action, v_new, left(nullif(trim(p_note), ''), 2000));
  insert into cost.audit_log (user_id, email, action, detail)
    values (auth.uid(), (select email from auth.users where id = auth.uid()), 'invoice_' || p_action,
            jsonb_build_object('invoice_id', p_id, 'status', v_new));
  return jsonb_build_object('id', p_id, 'status', v_new);
end $$;

-- vendor list for the admin: contracts, holders and vendor logins
create or replace function public.cost_vendors() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if public.cost_role() is null then raise exception 'not_member' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name, 'active', v.active,
      'contracts', coalesce((select jsonb_agg(jsonb_build_object('contract_no', vc.contract_no,
          'holder', (select email from auth.users where id = vc.holder_id)) order by vc.contract_no)
          from cost.vendor_contracts vc where vc.vendor_id = v.id), '[]'::jsonb),
      'users', case when public.cost_role() = 'admin' then coalesce((select jsonb_agg(vu.email order by vu.email)
          from cost.vendor_users vu where vu.vendor_id = v.id), '[]'::jsonb) else '[]'::jsonb end) order by v.name)
    from cost.vendors v), '[]'::jsonb);
end $$;

-- add or change a vendor. p: {id?, name, active?, contracts: [{contract_no, holder (email or empty)}]}
create or replace function public.cost_vendor_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_id bigint := cost.n(p->>'id')::bigint; v_name text := nullif(trim(p->>'name'), ''); x jsonb; v_holder uuid; v_he text;
begin
  if public.cost_role() is distinct from 'admin' then raise exception 'not_allowed' using errcode = '42501'; end if;
  if v_name is null then raise exception 'need_name' using errcode = '22023'; end if;
  if v_id is null then
    insert into cost.vendors (name, active) values (v_name, coalesce((p->>'active')::boolean, true)) returning id into v_id;
  else
    update cost.vendors set name = v_name, active = coalesce((p->>'active')::boolean, active) where id = v_id;
    if not found then raise exception 'not_found' using errcode = 'P0002'; end if;
  end if;
  if p ? 'contracts' then
    delete from cost.vendor_contracts where vendor_id = v_id
      and contract_no not in (select trim(y->>'contract_no') from jsonb_array_elements(p->'contracts') y);
    for x in select y from jsonb_array_elements(p->'contracts') y loop
      continue when nullif(trim(x->>'contract_no'), '') is null;
      v_he := nullif(trim(x->>'holder'), ''); v_holder := null;
      if v_he is not null then
        select m.user_id into v_holder from cost.members m where lower(m.email) = lower(v_he) and m.role in ('engineer', 'admin');
        if v_holder is null then raise exception 'bad_holder: % is not an engineer or admin on the team', v_he using errcode = '22023'; end if;
      end if;
      insert into cost.vendor_contracts (vendor_id, contract_no, holder_id) values (v_id, trim(x->>'contract_no'), v_holder)
        on conflict (vendor_id, contract_no) do update set holder_id = excluded.holder_id;
    end loop;
  end if;
  insert into cost.audit_log (user_id, email, action, detail)
    values (auth.uid(), (select email from auth.users where id = auth.uid()), 'vendor_save', jsonb_build_object('vendor_id', v_id, 'name', v_name));
  return public.cost_vendors();
end $$;

-- give a signed-up person a vendor login, or take it away (p_remove)
create or replace function public.cost_vendor_user(p_vendor_id bigint, p_email text, p_remove boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid; v_email text;
begin
  if public.cost_role() is distinct from 'admin' then raise exception 'not_allowed' using errcode = '42501'; end if;
  select id, email into v_uid, v_email from auth.users where lower(email) = lower(trim(p_email)) limit 1;
  if v_uid is null then raise exception 'no_user: % has not signed up yet', p_email using errcode = 'P0002'; end if;
  if p_remove then
    delete from cost.vendor_users where user_id = v_uid and vendor_id = p_vendor_id;
  else
    if exists (select 1 from cost.members where user_id = v_uid) then
      raise exception 'is_member: % is on the team; remove them from the team first', v_email using errcode = '42501';
    end if;
    if not exists (select 1 from cost.vendors where id = p_vendor_id) then raise exception 'not_found' using errcode = 'P0002'; end if;
    insert into cost.vendor_users (user_id, vendor_id, email) values (v_uid, p_vendor_id, v_email)
      on conflict (user_id) do update set vendor_id = excluded.vendor_id, email = excluded.email;
  end if;
  insert into cost.audit_log (user_id, email, action, detail)
    values (auth.uid(), (select email from auth.users where id = auth.uid()), 'vendor_user',
            jsonb_build_object('vendor_id', p_vendor_id, 'email', v_email, 'remove', p_remove));
  return public.cost_vendors();
end $$;

-- ---------------------------------------------------------------- grants

revoke all on function public.cost_whoami(), public.cost_claim_admin(), public.cost_set_member(text, text),
  public.cost_vendor_me(), public.cost_vendor_invoices(), public.cost_vendor_submit(jsonb),
  public.cost_invoices(), public.cost_invoice_decide(bigint, text, text, text, jsonb),
  public.cost_vendors(), public.cost_vendor_save(jsonb), public.cost_vendor_user(bigint, text, boolean)
  from public, anon;
grant execute on function public.cost_whoami(), public.cost_claim_admin(), public.cost_set_member(text, text),
  public.cost_vendor_me(), public.cost_vendor_invoices(), public.cost_vendor_submit(jsonb),
  public.cost_invoices(), public.cost_invoice_decide(bigint, text, text, text, jsonb),
  public.cost_vendors(), public.cost_vendor_save(jsonb), public.cost_vendor_user(bigint, text, boolean)
  to authenticated;
