-- Budget by line: every line that was bid becomes a line that is tracked, at our cost.
-- Safe to run more than once. Adds tables and empty columns. Changes no existing data.
begin;

create table if not exists public.budget_lines (
  id uuid primary key default gen_random_uuid(),
  company_id uuid references public.companies(id),
  project_id uuid not null references public.projects(id) on delete cascade,
  kind text not null check (kind in ('labor','sub','equipment','material','rental','allowance')),
  name text not null,
  vendor text,                                  -- who we carried, or who we bought from
  note text,
  bid_hours numeric(12,2) not null default 0,
  bid_amount numeric(14,2) not null default 0,  -- our cost when we bid it. No markup.
  forecast numeric(14,2),                       -- expected final cost. NULL = work it out.
  bought_out boolean not null default false,    -- true = nothing more to buy, keep the savings
  detail jsonb not null default '[]',           -- the bid items behind this line
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists budget_lines_project on public.budget_lines(project_id);

-- A copy of the budget as it was, taken each time it is replaced.
create table if not exists public.budget_snapshots (
  id uuid primary key default gen_random_uuid(),
  company_id uuid references public.companies(id),
  project_id uuid not null references public.projects(id) on delete cascade,
  reason text,
  data jsonb not null,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

alter table public.purchase_orders add column if not exists budget_line_id uuid references public.budget_lines(id) on delete set null;
alter table public.purchases       add column if not exists budget_line_id uuid references public.budget_lines(id) on delete set null;

-- Who can do what: the same rules as the other job tables.
do $$
declare t text;
begin
  foreach t in array array['budget_lines','budget_snapshots'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists tetra_admin_all on public.%I', t);
    execute format('create policy tetra_admin_all on public.%I for all to authenticated using (public.tetra_is_admin()) with check (public.tetra_is_admin())', t);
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
drop policy if exists tetra_pm_select on public.budget_lines;
create policy tetra_pm_select on public.budget_lines for select to authenticated using (public.tetra_can_project(project_id));
grant select, insert, update, delete on public.budget_lines, public.budget_snapshots to authenticated, service_role;

-- The dashboard, WIP and profit pages read project_budgets and cost_line_items. While a job has
-- budget lines, this keeps those two tables equal to the lines, so every page shows one budget.
create or replace function public.tetra_sync_budget(p_project uuid) returns void
language plpgsql security definer set search_path = public as $$
declare co uuid; c record; a record;
begin
  if not exists (select 1 from budget_lines where project_id = p_project) then return; end if;
  select company_id into co from projects where id = p_project;
  for c in select * from (values ('Labor','labor'),('Materials','material'),('Subcontractors','sub'),('Equipment','equipment'),('Rentals','rental')) v(cat, k) loop
    insert into project_budgets(project_id, company_id, category, budgeted_amount)
      values (p_project, co, c.cat, coalesce((select sum(bid_amount) from budget_lines where project_id = p_project and kind = c.k), 0))
      on conflict (project_id, category) do update set budgeted_amount = excluded.budgeted_amount;
  end loop;
  update project_budgets set budgeted_amount = 0
    where project_id = p_project and category not in ('Labor','Materials','Subcontractors','Equipment','Rentals');
  update cost_line_items i set budgeted_amount = 0
    where project_id = p_project and not exists (select 1 from budget_lines b where b.project_id = p_project and b.kind = 'allowance' and b.name = i.item_name);
  for a in select name, sum(bid_amount) amt from budget_lines where project_id = p_project and kind = 'allowance' group by name loop
    update cost_line_items set budgeted_amount = a.amt where project_id = p_project and item_name = a.name;
    if not found then
      insert into cost_line_items(project_id, company_id, item_name, budgeted_amount) values (p_project, co, a.name, a.amt);
    end if;
  end loop;
end $$;
revoke execute on function public.tetra_sync_budget(uuid) from public, anon, authenticated;

create or replace function public.tetra_budget_lines_changed() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- Runs once per statement, on whichever jobs it touched.
  perform public.tetra_sync_budget(x.project_id) from (select distinct project_id from changed) x;
  return null;
end $$;
revoke execute on function public.tetra_budget_lines_changed() from public, anon, authenticated;
drop trigger if exists tetra_budget_lines_ins on public.budget_lines;
drop trigger if exists tetra_budget_lines_upd on public.budget_lines;
drop trigger if exists tetra_budget_lines_del on public.budget_lines;
create trigger tetra_budget_lines_ins after insert on public.budget_lines referencing new table as changed for each statement execute function public.tetra_budget_lines_changed();
create trigger tetra_budget_lines_upd after update on public.budget_lines referencing new table as changed for each statement execute function public.tetra_budget_lines_changed();
create trigger tetra_budget_lines_del after delete on public.budget_lines referencing old table as changed for each statement execute function public.tetra_budget_lines_changed();

-- Swap a job's whole budget in one step: all of it is saved or none of it is.
-- p_total is what the caller showed the user. If the lines don't add up to it, nothing is saved.
create or replace function public.tetra_replace_budget(p_project uuid, p_lines jsonb, p_total numeric, p_reason text) returns int
language plpgsql security definer set search_path = public as $$
declare co uuid; n int; s numeric;
begin
  if not public.tetra_is_admin() then raise exception 'only an admin can replace a budget'; end if;
  select company_id into co from projects where id = p_project and deleted_at is null;
  if not found then raise exception 'job not found'; end if;
  if jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) = 0 then raise exception 'no budget lines to save'; end if;

  insert into budget_snapshots(company_id, project_id, reason, data) values (co, p_project, p_reason, jsonb_build_object(
    'lines',      (select coalesce(jsonb_agg(to_jsonb(b)), '[]') from budget_lines b where project_id = p_project),
    'budgets',    (select coalesce(jsonb_agg(to_jsonb(b)), '[]') from project_budgets b where project_id = p_project),
    'allowances', (select coalesce(jsonb_agg(to_jsonb(b)), '[]') from cost_line_items b where project_id = p_project)));

  -- POs and bills stay on their line when the new budget has a line with the same name.
  create temp table _links on commit drop as
    select 'po' t, o.id, b.kind, b.name from purchase_orders o join budget_lines b on b.id = o.budget_line_id where b.project_id = p_project
    union all select 'bill', u.id, b.kind, b.name from purchases u join budget_lines b on b.id = u.budget_line_id where b.project_id = p_project;
  delete from budget_lines where project_id = p_project;
  update project_budgets set forecast_cost = null where project_id = p_project;
  insert into budget_lines(company_id, project_id, kind, name, vendor, note, bid_hours, bid_amount, detail, sort_order)
    select co, p_project, l->>'kind', l->>'name', nullif(l->>'vendor',''), nullif(l->>'note',''),
           coalesce((l->>'bid_hours')::numeric, 0), round((l->>'bid_amount')::numeric, 2), coalesce(l->'detail','[]'), (o)::int
      from jsonb_array_elements(p_lines) with ordinality t(l, o);
  select count(*), sum(bid_amount) into n, s from budget_lines where project_id = p_project;
  update purchase_orders o set budget_line_id = b.id from _links k join budget_lines b on b.project_id = p_project and b.kind = k.kind and b.name = k.name where k.t = 'po' and o.id = k.id;
  update purchases u set budget_line_id = b.id from _links k join budget_lines b on b.project_id = p_project and b.kind = k.kind and b.name = k.name where k.t = 'bill' and u.id = k.id;
  drop table _links;
  if abs(s - p_total) > 1 then raise exception 'the lines add up to % but the total shown was %', s, p_total; end if;
  return n;
end $$;
revoke execute on function public.tetra_replace_budget(uuid, jsonb, numeric, text) from public, anon;
grant execute on function public.tetra_replace_budget(uuid, jsonb, numeric, text) to authenticated;

commit;
notify pgrst, 'reload schema';
