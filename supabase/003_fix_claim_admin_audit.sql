-- SIT defect D-04: record the admin's email on the claim_admin audit row.
-- Safe to run on the live project: it only replaces this one function (grants are kept).
-- Also backfills the email on claim_admin rows already logged.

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

update cost.audit_log a set email = u.email from auth.users u
  where a.action = 'claim_admin' and a.email is null and u.id = a.user_id;
