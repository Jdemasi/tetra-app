-- View only login (role 'viewer') for owners: sees every job and number, changes nothing.
-- Safe to run twice. Admin and PM access is not changed.
begin;

alter table public.app_users drop constraint if exists app_users_role_check;
alter table public.app_users add constraint app_users_role_check check (role in ('admin','pm','viewer'));

create or replace function public.tetra_is_viewer() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from app_users where user_id = auth.uid() and active and role = 'viewer');
$$;

-- Every app table: a viewer can read it, and no other rule can let a viewer write to it.
do $$
declare t text;
begin
  for t in select c.relname from pg_class c
           where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and c.relrowsecurity
             and c.relname not in ('po_counter') and c.relname not like '%backup%' loop
    execute format('drop policy if exists tetra_viewer_select on public.%I', t);
    execute format('drop policy if exists tetra_viewer_no_insert on public.%I', t);
    execute format('drop policy if exists tetra_viewer_no_update on public.%I', t);
    execute format('drop policy if exists tetra_viewer_no_delete on public.%I', t);
    execute format('create policy tetra_viewer_select on public.%I for select to authenticated using (public.tetra_is_viewer())', t);
    execute format('create policy tetra_viewer_no_insert on public.%I as restrictive for insert to authenticated with check (not public.tetra_is_viewer())', t);
    execute format('create policy tetra_viewer_no_update on public.%I as restrictive for update to authenticated using (not public.tetra_is_viewer())', t);
    execute format('create policy tetra_viewer_no_delete on public.%I as restrictive for delete to authenticated using (not public.tetra_is_viewer())', t);
  end loop;
end $$;

-- Files: a viewer can open them, but not add, replace or delete, and can't fetch Joe's signature.
drop policy if exists tetra_viewer_files_no_insert on storage.objects;
drop policy if exists tetra_viewer_files_no_update on storage.objects;
drop policy if exists tetra_viewer_files_no_delete on storage.objects;
drop policy if exists tetra_viewer_files_no_signature on storage.objects;
create policy tetra_viewer_files_no_insert on storage.objects as restrictive for insert to authenticated with check (not public.tetra_is_viewer());
create policy tetra_viewer_files_no_update on storage.objects as restrictive for update to authenticated using (not public.tetra_is_viewer());
create policy tetra_viewer_files_no_delete on storage.objects as restrictive for delete to authenticated using (not public.tetra_is_viewer());
create policy tetra_viewer_files_no_signature on storage.objects as restrictive for select to authenticated using (not public.tetra_is_viewer() or name not like '\_company/%');

-- Functions that change data. These run with full rights, so table rules don't cover them.
create or replace function public.tetra_next_po_number() returns text
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.tetra_is_user() or public.tetra_is_viewer() then raise exception 'not authorized'; end if;
  update po_counter set last_no = greatest(last_no, coalesce((select max(po_number::int) from purchase_orders where po_number ~ '^\d{1,9}$'), 0)) + 1
   where id = 1 returning last_no into n;
  return n::text;
end $$;

-- tetra_delete_pay_app treated "nobody signed in" as allowed, so it could be called without a login.
do $$
declare f regprocedure;
begin
  for f in select oid::regprocedure from pg_proc where pronamespace = 'public'::regnamespace
            and proname in ('tetra_delete_pay_app','tetra_next_po_number') loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
  for f in select oid::regprocedure from pg_proc where pronamespace = 'public'::regnamespace and proname = 'tetra_recalc_po' loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
end $$;

commit;
