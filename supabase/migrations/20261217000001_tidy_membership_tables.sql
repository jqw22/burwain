-- Tidy up the membership tables: remove leftovers from earlier designs (James, 2026-12-16).
--
-- 1. club_years: since membership types got their own start and end dates (PR #34) it was only an
--    automatic label (the year a type starts). That label is now worked out from the type's start date.
-- 2. activities + membership_type_activities: set up on day one, never used by any screen.
-- 3. Membership statuses 'pending_approval' (approval was removed in PR #30) and 'lapsed' (worked out
--    from dates instead). Existing rows are moved to the status they really mean, and a check stops
--    them being used again. memberships.approved_by/approved_at and approve_membership() go too.
--
-- Safe to run once in the Supabase SQL Editor. Nothing a member or admin sees changes.

begin;

-- ---------------------------------------------------------------------------------------------
-- 3a. Statuses: move any rows still using the old statuses, then stop them being used.
update memberships set status = 'active' where status = 'lapsed';
update memberships set status = 'awaiting_payment' where status = 'pending_approval';
update boat_storages set status = 'active' where status = 'lapsed';
update boat_storages set status = 'awaiting_payment' where status = 'pending_approval';
alter table memberships add constraint memberships_status_in_use check (status in ('awaiting_payment', 'active', 'cancelled'));
alter table boat_storages add constraint boat_storages_status_in_use check (status in ('awaiting_payment', 'active', 'cancelled'));

drop function approve_membership(uuid);
alter table memberships drop column approved_by, drop column approved_at;

CREATE OR REPLACE FUNCTION public.cancel_my_membership(p_membership uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  update memberships set status = 'cancelled'
   where id = p_membership
     and payer_person_id = current_person_id()
     and status = 'awaiting_payment'
     and not exists (select 1 from member_receipt_lines where membership_id = p_membership);
  if not found then raise exception 'Only an unpaid membership you took out can be cancelled'; end if;
end $function$;

CREATE OR REPLACE FUNCTION public.group_email_recipients()
 RETURNS TABLE(person_id uuid, first_name text, last_name text, email text, status text, unsubscribed_at timestamp with time zone)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not has_role('admin') then raise exception 'Admins only'; end if;
  return query
  with held as (
    select mp.person_id,
           bool_or(t.starts_on <= club_today() and t.ends_on >= club_today()) as is_current,
           bool_or(t.starts_on > club_today()) as is_future
      from membership_people mp
      join memberships m on m.id = mp.membership_id
      join membership_types t on t.id = m.membership_type_id
     where m.status <> 'cancelled'
     group by mp.person_id
  )
  select p.id, p.first_name, p.last_name, p.email,
         case when h.is_current then 'current'
              when h.is_future then 'future'
              when h.person_id is not null then 'lapsed'
              else 'contact' end,
         p.emails_unsubscribed_at
    from people p
    left join held h on h.person_id = p.id
   where p.archived_at is null
     and nullif(trim(p.email), '') is not null
     and (p.date_of_birth is null or p.date_of_birth <= club_today() - interval '18 years')
     and (h.person_id is not null or p.is_contact)
   order by p.last_name, p.first_name;
end $function$;

CREATE OR REPLACE FUNCTION public.my_renewals()
 RETURNS TABLE(person_id uuid, membership_id uuid, type_id uuid, code text, starts_on date, ends_on date, renewed boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select distinct on (mp.person_id, m.id) mp.person_id, m.id, t.id, t.code, t.starts_on, t.ends_on,
         exists (select 1 from membership_people x
                   join memberships y on y.id = x.membership_id
                   join membership_types u on u.id = y.membership_type_id
                  where x.person_id = mp.person_id and y.status <> 'cancelled' and u.starts_on > t.starts_on)
    from memberships m
    join membership_types t on t.id = m.membership_type_id
    join membership_people mp on mp.membership_id = m.id
    join people p on p.id = mp.person_id and p.archived_at is null
   where m.status in ('active', 'awaiting_payment')
     and (m.payer_person_id = current_person_id() or (m.household_id is not null and is_household_lead(m.household_id)))
     and (
       club_today() between t.ends_on - renewal_notice_days() and t.ends_on
       or (
         t.ends_on < club_today()
         and not exists (select 1 from membership_people x
                           join memberships y on y.id = x.membership_id
                           join membership_types u on u.id = y.membership_type_id
                          where x.person_id = mp.person_id and y.status <> 'cancelled' and y.id <> m.id
                            and u.starts_on >= t.starts_on)
       )
     )
$function$;

CREATE OR REPLACE FUNCTION public.renewal_reminder_recipients(p_template_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(person_id uuid, first_name text, last_name text, email text, membership_types text, renewal_price_pence integer, last_reminded_at timestamp with time zone)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not (has_role('admin') or has_role('finance')) then raise exception 'Admins and finance only'; end if;
  return query
  with due as (
    select m.id, m.membership_type_id, t.ends_on,
           coalesce(h.lead_person_id, m.payer_person_id) as renewer
      from memberships m
      join membership_types t on t.id = m.membership_type_id
      left join households h on h.id = m.household_id
     where m.status in ('active', 'awaiting_payment')
       -- From the renewal notice before it ends until 90 days after it ended (lapsed members,
       -- matching the Members list's Renewal column).
       and club_today() <= t.ends_on + 90
       and club_today() >= t.ends_on - renewal_notice_days()
       and exists (select 1 from membership_people mp join people p on p.id = mp.person_id
                    where mp.membership_id = m.id and p.archived_at is null
                      and not exists (select 1 from membership_people x
                                        join memberships y on y.id = x.membership_id
                                        join membership_types u on u.id = y.membership_type_id
                                       where x.person_id = mp.person_id and y.status <> 'cancelled'
                                         and u.starts_on > t.starts_on))
  )
  select p.id, p.first_name, p.last_name, p.email,
         string_agg(t.name, ', ' order by t.sort_order),
         sum(coalesce((select nt.annual_price_pence from membership_types nt
                        where nt.code = t.code and nt.is_open and nt.starts_on > t.ends_on
                        order by nt.starts_on limit 1), t.annual_price_pence))::int,
         (select max(r.sent_at) from email_recipients r join email_campaigns c on c.id = r.campaign_id
           where r.person_id = p.id and r.status = 'sent' and c.purpose = 'renewal_reminder'
             and (p_template_id is null or c.template_id = p_template_id)
             and r.sent_at >= min(d.ends_on) - renewal_notice_days())
    from due d
    join people p on p.id = d.renewer and p.archived_at is null
    join membership_types t on t.id = d.membership_type_id
   group by p.id, p.first_name, p.last_name, p.email
   order by p.last_name, p.first_name;
end $function$;

-- ---------------------------------------------------------------------------------------------
-- 2. Activities: never used.
CREATE OR REPLACE FUNCTION public.copy_membership_type(p_type_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  t membership_types;
  new_id uuid;
begin
  if not has_role('admin') then raise exception 'Only club admins can set up membership types'; end if;
  select * into t from membership_types where id = p_type_id;
  if not found then raise exception 'That membership type could not be found'; end if;
  if exists (select 1 from membership_types x
              where x.code = t.code and x.starts_on = (t.starts_on + interval '1 year')::date) then
    raise exception 'There is already a % type starting on %', t.code, to_char(t.starts_on + interval '1 year', 'DD/MM/YYYY');
  end if;
  insert into membership_types (starts_on, ends_on, code, name, description, category, cover, annual_price_pence,
                                max_age, requires_adult_member, sibling_order, is_open, sort_order)
  values ((t.starts_on + interval '1 year')::date, (t.ends_on + interval '1 year')::date, t.code, t.name, t.description,
          t.category, t.cover, t.annual_price_pence, t.max_age, t.requires_adult_member, t.sibling_order, true, t.sort_order)
  returning id into new_id;
  return new_id;
end $function$;

drop table membership_type_activities;
drop table activities;

-- ---------------------------------------------------------------------------------------------
-- 1. Club years: the year label now comes from the membership type's start date.
CREATE OR REPLACE FUNCTION public.record_manual_payment(p_membership_ids uuid[], p_method payment_method, p_paid_on date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  pay_id uuid;
  total  integer;
  payer  uuid;
begin
  if not has_role('finance') then raise exception 'Only finance can record payments'; end if;
  if p_method not in ('cash', 'cheque', 'bank_transfer') then
    raise exception 'Card and Direct Debit payments are recorded automatically';
  end if;
  if p_paid_on is null or p_paid_on > current_date then raise exception 'Give the date the payment was received'; end if;
  if coalesce(cardinality(p_membership_ids), 0) = 0 then raise exception 'Choose at least one membership'; end if;
  if exists (select 1 from memberships where id = any(p_membership_ids) and status <> 'awaiting_payment')
     or (select count(*) from memberships where id = any(p_membership_ids)) <> cardinality(p_membership_ids) then
    raise exception 'Only memberships awaiting payment can be marked as paid';
  end if;

  select sum(price_pence), min(payer_person_id::text)::uuid into total, payer
    from memberships where id = any(p_membership_ids);

  insert into member_receipts (payer_person_id, amount_pence, method, status, paid_on, recorded_by)
  values (payer, total, p_method, 'pending', p_paid_on, current_person_id())
  returning id into pay_id;

  insert into member_receipt_lines (receipt_id, membership_id, description, amount_pence)
  select pay_id, m.id, t.name || ' ' || extract(year from t.starts_on), m.price_pence
    from memberships m
    join membership_types t on t.id = m.membership_type_id
   where m.id = any(p_membership_ids);

  update member_receipts set status = 'paid' where id = pay_id;   -- trigger activates and posts income
  return pay_id;
end $function$;

CREATE OR REPLACE FUNCTION public.record_test_receipt(p_payer uuid, p_membership_ids uuid[], p_method payment_method, p_paid_on date, p_storage_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  pay_id uuid;
begin
  insert into member_receipts (payer_person_id, amount_pence, method, status, paid_on)
  values (p_payer,
          coalesce((select sum(price_pence) from memberships where id = any(p_membership_ids)), 0)
          + coalesce((select sum(price_pence) from boat_storages where id = any(p_storage_ids)), 0),
          p_method, 'pending', p_paid_on)
  returning id into pay_id;

  insert into member_receipt_lines (receipt_id, membership_id, description, amount_pence)
  select pay_id, m.id, t.name || ' ' || extract(year from t.starts_on), m.price_pence
    from memberships m
    join membership_types t on t.id = m.membership_type_id
   where m.id = any(p_membership_ids);
  insert into member_receipt_lines (receipt_id, boat_storage_id, description, amount_pence)
  select pay_id, bs.id, boat_storage_label(bs.id), bs.price_pence
    from boat_storages bs where bs.id = any(p_storage_ids);

  update member_receipts set status = 'paid' where id = pay_id;   -- trigger activates and posts income
  return pay_id;
end $function$;

CREATE OR REPLACE FUNCTION public.start_my_card_payment(p_membership_ids uuid[], p_boats jsonb DEFAULT '[]'::jsonb, p_storage_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS TABLE(receipt_id uuid, amount_pence integer, payer_email text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me     uuid := current_person_id();
  hh     uuid := my_household_id();
  mids   uuid[] := coalesce(p_membership_ids, '{}');
  sids   uuid[] := coalesce(p_storage_ids, '{}');
  per    record;
  pay_id uuid;
begin
  if me is null then raise exception 'Please log in'; end if;
  if (select count(*) from memberships m
       where m.id = any(mids) and m.status = 'awaiting_payment'
         and ((hh is not null and m.household_id = hh) or m.payer_person_id = me)) <> cardinality(mids) then
    raise exception 'Only your own memberships awaiting payment can be paid';
  end if;
  if (select count(*) from boat_storages bs
       where bs.id = any(sids) and bs.status = 'awaiting_payment'
         and ((hh is not null and bs.household_id = hh) or bs.person_id = me)) <> cardinality(sids) then
    raise exception 'Only your own boat storage awaiting payment can be paid';
  end if;
  if jsonb_array_length(coalesce(p_boats, '[]'::jsonb)) > 0 then
    -- Stored for the dates of the membership being paid for (the latest, if more than one).
    -- They wait for payment; if the member doesn't pay now, they're on the order next time.
    select m.id, t.starts_on, t.ends_on into per
      from memberships m join membership_types t on t.id = m.membership_type_id
     where m.id = any(mids) order by t.starts_on desc limit 1;
    if not found then raise exception 'Boats can only be added with a membership'; end if;
    sids := sids || create_boat_storages(me, true, per.starts_on, per.ends_on, p_boats, per.id);
  end if;
  if cardinality(mids) + cardinality(sids) = 0 then raise exception 'Nothing to pay'; end if;

  -- An earlier card payment for any of these that was started but not finished is given up.
  update member_receipts r set status = 'failed'
   where r.status = 'pending' and r.method = 'card'
     and exists (select 1 from member_receipt_lines rl
                  where rl.receipt_id = r.id and (rl.membership_id = any(mids) or rl.boat_storage_id = any(sids)));

  insert into member_receipts (payer_person_id, amount_pence, method, status)
  values (me,
          coalesce((select sum(price_pence) from memberships where id = any(mids)), 0)
          + coalesce((select sum(price_pence) from boat_storages where id = any(sids)), 0),
          'card', 'pending')
  returning id into pay_id;
  insert into member_receipt_lines (receipt_id, membership_id, description, amount_pence)
  select pay_id, m.id, t.name || ' ' || extract(year from t.starts_on), m.price_pence
    from memberships m
    join membership_types t on t.id = m.membership_type_id
   where m.id = any(mids);
  insert into member_receipt_lines (receipt_id, boat_storage_id, description, amount_pence)
  select pay_id, bs.id, boat_storage_label(bs.id), bs.price_pence
    from boat_storages bs where bs.id = any(sids);

  return query select r.id, r.amount_pence, (select email from people where id = me)
                 from member_receipts r where r.id = pay_id;
end $function$;

CREATE OR REPLACE FUNCTION public.boat_storage_label(p_id uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select 'Boat storage ' || coalesce(extract(year from bs.starts_on) || ': ', ': ') || concat_ws(' ', bs.boat_class, bs.sail_number)
         || case when o.members_rate then '' else ' (non-members rate)' end
    from boat_storages bs
    join boat_storage_options o on o.id = bs.option_id
   where bs.id = p_id
$function$;

-- These return a "year" column instead of "club_year".
drop function finance_member_status();
create function finance_member_status()
returns table (person_id uuid, first_name text, last_name text, year text, membership_code text, membership_type text,
               status membership_status, price_pence integer)
language sql stable security definer set search_path = public as $$
  select p.id, p.first_name, p.last_name, extract(year from t.starts_on)::text, t.code, t.name, m.status, m.price_pence
    from memberships m
    join membership_types t on t.id = m.membership_type_id
    join membership_people mp on mp.membership_id = m.id
    join people p on p.id = mp.person_id
   where has_role('finance') or has_role('admin')
$$;

drop function membership_history();
create function membership_history()
returns table (person_id uuid, year text, starts_on date, code text, membership_type text, status membership_status,
               price_pence integer, paid_on date, method payment_method, transaction_id uuid)
language sql stable security definer set search_path = public as $$
  select mp.person_id, extract(year from t.starts_on)::text, t.starts_on, t.code, t.name,
         m.status, m.price_pence, pay.paid_on, pay.method, tx.id
    from membership_people mp
    join memberships m on m.id = mp.membership_id
    join membership_types t on t.id = m.membership_type_id
    left join member_receipt_lines pl on pl.membership_id = m.id
    left join member_receipts pay on pay.id = pl.receipt_id and pay.status = 'paid'
    left join transactions tx on tx.receipt_line_id = pl.id
   where mp.person_id = current_person_id()
      or mp.person_id in (select id from people where household_id = my_household_id())
      or has_role('finance') or has_role('admin')
$$;

-- Grouped by calendar year.
drop function income_statement();
create function income_statement()
returns table (year text, direction txn_direction, category text, membership_code text, total_pence bigint, entries bigint)
language sql stable security definer set search_path = public as $$
  select to_char(tx.occurred_on, 'YYYY'), tx.direction, coalesce(c.name, 'Uncategorised'), t.code,
         sum(tx.amount_pence), count(*)
    from transactions tx
    left join transaction_categories c on c.id = tx.category_id
    left join membership_types t on t.id = tx.membership_type_id
   where has_role('finance') or has_role('admin')
   group by 1, tx.direction, coalesce(c.name, 'Uncategorised'), t.code
$$;

-- Every membership (the Income screen picks out those awaiting payment), not one club year's.
drop function club_memberships(uuid);
create function club_memberships()
returns table (id uuid, membership_code text, membership_type text, status membership_status, price_pence integer,
               prorata_months integer, payer_name text, people text, created_at timestamptz, paid_on date, method payment_method)
language sql stable security definer set search_path = public as $$
  select m.id, t.code, t.name, m.status, m.price_pence, m.prorata_months,
         payer.first_name || ' ' || payer.last_name,
         (select string_agg(p.first_name || ' ' || p.last_name, ', ' order by p.date_of_birth nulls first)
            from membership_people mp join people p on p.id = mp.person_id where mp.membership_id = m.id),
         m.created_at, pay.paid_on, pay.method
    from memberships m
    join membership_types t on t.id = m.membership_type_id
    join people payer on payer.id = m.payer_person_id
    left join lateral (
      select py.paid_on, py.method from member_receipt_lines pl join member_receipts py on py.id = pl.receipt_id
       where pl.membership_id = m.id and py.status = 'paid' order by py.paid_on desc limit 1
    ) pay on true
   where has_role('finance') or has_role('admin')
   order by t.starts_on, payer.last_name, payer.first_name, t.sort_order
$$;

-- Import takes the year the membership types start in, instead of a club year.
drop function import_members(jsonb, uuid, boolean);
CREATE FUNCTION public.import_members(p_rows jsonb, p_year integer, p_mark_paid boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  r         jsonb;
  hh_key    text;
  hh_id     uuid;
  person    uuid;
  t_id      uuid;
  t_code    text;
  t_price   integer;
  m_id      uuid;
  households_made int := 0;
  people_made     int := 0;
  people_skipped  int := 0;
  memberships_made int := 0;
  joined_filled   int := 0;
  joined          date;
  bad text;
begin
  if not has_role('admin') then raise exception 'Admins only'; end if;
  if not exists (select 1 from membership_types where extract(year from starts_on) = p_year) then
    raise exception 'No membership types start in %', p_year;
  end if;

  -- Each member class is the type with that code starting in the chosen year (the earliest, if several).
  drop table if exists pg_temp.import_types;
  create temp table import_types on commit drop as
  select distinct on (t.code) t.code, t.id
    from membership_types t
   where extract(year from t.starts_on) = p_year
   order by t.code, t.starts_on;

  select string_agg(distinct coalesce(x->>'member_class', '(blank)'), ', ') into bad
    from jsonb_array_elements(p_rows) x
   where not exists (select 1 from import_types it where it.code = upper(x->>'member_class'));
  if bad is not null then raise exception 'Unknown member class: %', bad; end if;

  drop table if exists pg_temp.import_people;
  create temp table import_people (household_key text, person_id uuid, code text, is_new boolean) on commit drop;

  for r in select * from jsonb_array_elements(p_rows) loop
    joined := nullif(r->>'first_joined_on', '')::date;
    select p.id into person from people p
     where (lower(p.first_name) = lower(r->>'first_name') and lower(p.last_name) = lower(r->>'last_name')
            and p.date_of_birth is not distinct from (r->>'date_of_birth')::date)
        or (nullif(r->>'email', '') is not null and lower(p.email) = lower(r->>'email')
            and lower(p.first_name) = lower(r->>'first_name'))
     limit 1;
    if found and (exists (select 1 from people p where p.id = person and p.household_id is not null)
                  or exists (select 1 from membership_people mp join memberships m on m.id = mp.membership_id
                              where mp.person_id = person and m.status <> 'cancelled')) then
      people_skipped := people_skipped + 1;
      -- Fill in a blank first joined date, so the spreadsheet can be uploaded again just for that.
      update people set first_joined_on = joined where id = person and first_joined_on is null and joined is not null;
      if found then joined_filled := joined_filled + 1; end if;
      insert into import_people values (r->>'household_key', person, upper(r->>'member_class'), false);
      continue;
    end if;

    hh_key := r->>'household_key';
    select ip_hh.household_id into hh_id
      from import_people ip join people ip_hh on ip_hh.id = ip.person_id
     where ip.household_key = hh_key and ip_hh.household_id is not null limit 1;
    if hh_id is null then
      insert into households (address_line1, address_line2, address_line3, address_line4, postcode)
      values (nullif(r->>'address_line1', ''), nullif(r->>'address_line2', ''), nullif(r->>'address_line3', ''),
              nullif(r->>'address_line4', ''), nullif(upper(r->>'postcode'), ''))
      returning id into hh_id;
      households_made := households_made + 1;
    end if;

    if person is not null then
      -- Already in the app with no family or membership: join this family.
      update people set household_id = hh_id, first_joined_on = coalesce(first_joined_on, joined) where id = person;
      people_made := people_made + 1;
      insert into import_people values (hh_key, person, upper(r->>'member_class'), true);
      continue;
    end if;

    insert into people (household_id, title, first_name, last_name, date_of_birth, email, mobile, whatsapp,
                        emergency_contact_name, emergency_contact_mobile, first_joined_on)
    values (hh_id, nullif(r->>'title', ''), r->>'first_name', r->>'last_name', (r->>'date_of_birth')::date,
            nullif(lower(r->>'email'), ''), nullif(r->>'mobile', ''), coalesce((r->>'whatsapp')::boolean, false),
            nullif(r->>'emergency_contact_name', ''), nullif(r->>'emergency_contact_mobile', ''), joined)
    returning id into person;
    people_made := people_made + 1;
    insert into import_people values (hh_key, person, upper(r->>'member_class'), true);
  end loop;

  -- Main contact: oldest adult in each new family (people with no date of birth count as adults).
  update households h set lead_person_id = (
           select p.id from people p where p.household_id = h.id
            order by coalesce(p.date_of_birth > current_date - interval '18 years', false), p.date_of_birth nulls last limit 1)
   where h.lead_person_id is null
     and h.id in (select p.household_id from import_people ip join people p on p.id = ip.person_id where ip.is_new);

  -- Memberships for new people only, so a re-run doesn't double up.
  for hh_key, t_id, t_code, t_price in
    select distinct ip.household_key, t.id, t.code, t.annual_price_pence
      from import_people ip join import_types it on it.code = ip.code join membership_types t on t.id = it.id
     where ip.is_new and t.cover in ('family', 'dual')
  loop
    insert into memberships (membership_type_id, payer_person_id, household_id, status, price_pence)
    select t_id, min(ip.person_id::text)::uuid, min(p.household_id::text)::uuid,
           case when p_mark_paid then 'active' else 'awaiting_payment' end::membership_status, t_price
      from import_people ip join people p on p.id = ip.person_id
     where ip.household_key = hh_key and ip.code = t_code and ip.is_new
    returning id into m_id;
    insert into membership_people (membership_id, person_id)
    select m_id, person_id from import_people where household_key = hh_key and code = t_code and is_new;
    update memberships m set payer_person_id = h.lead_person_id
      from households h where m.id = m_id and h.id = m.household_id and h.lead_person_id is not null;
    memberships_made := memberships_made + 1;
  end loop;

  for person, t_id, t_price in
    select ip.person_id, t.id, t.annual_price_pence from import_people ip join import_types it on it.code = ip.code join membership_types t on t.id = it.id
     where ip.is_new and t.cover not in ('family', 'dual')
  loop
    insert into memberships (membership_type_id, payer_person_id, household_id, status, price_pence)
    select t_id, coalesce(h.lead_person_id, p.id), p.household_id,
           case when p_mark_paid then 'active' else 'awaiting_payment' end::membership_status, t_price
      from people p left join households h on h.id = p.household_id where p.id = person
    returning id into m_id;
    insert into membership_people values (m_id, person);
    memberships_made := memberships_made + 1;
  end loop;

  return jsonb_build_object('households', households_made, 'people', people_made,
                            'skipped', people_skipped, 'memberships', memberships_made,
                            'joined_filled', joined_filled);
end $function$;

revoke execute on function finance_member_status(), membership_history(), income_statement(), club_memberships(),
  import_members(jsonb, integer, boolean) from public, anon;
grant execute on function finance_member_status(), membership_history(), income_statement(), club_memberships(),
  import_members(jsonb, integer, boolean) to authenticated;

drop trigger membership_year_label on memberships;
drop trigger membership_type_moved on membership_types;
drop trigger boat_storage_year on boat_storages;
drop function membership_year_label();
drop function membership_type_moved();
drop function boat_storage_year();
drop function ensure_club_year(integer);
drop function current_club_year_id();

alter table memberships drop column club_year_id;
alter table boat_storages drop column club_year_id;
alter table email_campaigns drop column club_year_id;
drop table club_years;

commit;
