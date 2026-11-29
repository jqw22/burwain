-- Email the Login activity viewers (James, for now) each time someone else signs in.
-- record_sign_in() now also returns who to tell and the name of the person who signed in.
alter table login_activity_viewers add column email_on_sign_in boolean not null default true;

drop function record_sign_in(text, text);
create function record_sign_in(p_method text, p_device text default null)
returns table (notify_email text, signed_in_name text)
language plpgsql security definer set search_path = public as $$
declare
  me uuid;
  my_email text := lower(nullif(auth.jwt() ->> 'email', ''));
begin
  if auth.uid() is null then raise exception 'Not logged in'; end if;
  if p_method not in ('code', 'link') then raise exception 'Unknown sign-in method'; end if;
  me := link_my_account();
  insert into login_activity (auth_user_id, person_id, email, method, device)
  values (auth.uid(), me, my_email, p_method, left(p_device, 80));
  delete from login_activity where signed_in_at < now() - interval '12 months';

  return query
    select v.email, coalesce((select s.first_name || ' ' || s.last_name from people s where s.id = me), my_email)
      from login_activity_viewers lv
      join people v on v.id = lv.person_id
     where lv.email_on_sign_in
       and v.email is not null
       and lv.person_id is distinct from me;   -- no email about your own sign-in
end $$;
revoke execute on function record_sign_in(text, text) from public, anon;
grant execute on function record_sign_in(text, text) to authenticated;
