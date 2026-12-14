alter table public.member_profiles
  add column if not exists must_change_password boolean not null default false;

create or replace function public.complete_member_password_change()
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;

  update public.member_profiles
  set must_change_password = false
  where id = auth.uid();

  return found;
end;
$$;

revoke all on function public.complete_member_password_change() from public;
grant execute on function public.complete_member_password_change() to authenticated;
