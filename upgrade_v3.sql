-- =====================================================================
-- Team Work Portal — upgrade v3
-- Adds: scope areas (firm-wide list + per engagement), engagement teams,
-- personal to-do lists, budgeted / actual hours and a start-pause timer
-- on tasks, a manager-set work sequence (P1, P2, …), and scope area on
-- timesheet entries.
--
-- Run once in Supabase → SQL Editor, AFTER upgrade_v2.sql. Safe to re-run.
-- =====================================================================

-- ---------- Scope areas: firm-wide master list ------------------------
create table if not exists public.scope_areas (
  id          uuid primary key default gen_random_uuid(),
  name        text not null unique check (length(name) between 1 and 120),
  sort        integer not null default 100,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);

insert into public.scope_areas (name, sort) values
  ('Procure To Pay', 10),
  ('Order To Cash', 20),
  ('Hire To Pay (On-roll)', 30),
  ('Hire To Pay (Off-roll)', 40),
  ('Statutory Compliance (IT, GST, TDS)', 50),
  ('Other Statutory Compliance', 60),
  ('Capital Expenditure', 70),
  ('Operational Expenditure', 80),
  ('ITGC', 90),
  ('Inventory Management', 100),
  ('Scrap Management', 110),
  ('GL/SL Review', 120),
  ('Subcontracting and Inventory Control', 130)
on conflict (name) do nothing;

-- which areas apply to which engagement
create table if not exists public.engagement_areas (
  engagement_id  uuid not null references public.engagements(id) on delete cascade,
  area_id        uuid not null references public.scope_areas(id) on delete cascade,
  primary key (engagement_id, area_id)
);

-- who works on which engagement
create table if not exists public.engagement_members (
  engagement_id  uuid not null references public.engagements(id) on delete cascade,
  user_id        uuid not null references public.profiles(id) on delete cascade,
  primary key (engagement_id, user_id)
);
create index if not exists engagement_members_user_idx on public.engagement_members(user_id);

-- ---------- Tasks: area, hours, timer, sequence -----------------------
alter table public.tasks add column if not exists area_id          uuid references public.scope_areas(id) on delete set null;
alter table public.tasks add column if not exists budget_hours     numeric(6,2);
alter table public.tasks add column if not exists actual_hours     numeric(6,2);
alter table public.tasks add column if not exists seq              integer;
alter table public.tasks add column if not exists timer_started_at timestamptz;
alter table public.tasks drop constraint if exists tasks_hours_check;
alter table public.tasks add constraint tasks_hours_check
  check ((budget_hours is null or budget_hours between 0 and 2000) and (actual_hours is null or actual_hours between 0 and 2000));

-- give existing open tasks a starting sequence (by due date) so P-numbers make sense
with ranked as (
  select id, row_number() over (partition by assignee order by due_date nulls last, created_at) * 10 as rn
  from public.tasks where seq is null
)
update public.tasks t set seq = r.rn from ranked r where t.id = r.id;

-- members may only change status, hours taken and the timer on their own tasks
create or replace function public.guard_task_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_manager() then
    if new.title is distinct from old.title or new.details is distinct from old.details
       or new.type is distinct from old.type or new.engagement_id is distinct from old.engagement_id
       or new.assignee is distinct from old.assignee or new.assigned_by is distinct from old.assigned_by
       or new.due_date is distinct from old.due_date or new.priority is distinct from old.priority
       or new.created_at is distinct from old.created_at or new.area_id is distinct from old.area_id
       or new.budget_hours is distinct from old.budget_hours or new.seq is distinct from old.seq then
      raise exception 'Only a manager can change assignment details. You can update status, hours taken and the timer.';
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- ---------- Timesheet entries: scope area + where the entry came from -
alter table public.time_entries add column if not exists area_id uuid references public.scope_areas(id) on delete set null;
alter table public.time_entries add column if not exists source  text not null default 'manual';
alter table public.time_entries drop constraint if exists time_entries_source_check;
alter table public.time_entries add constraint time_entries_source_check check (source in ('manual','timer','completion'));
-- fill area on existing entries from their task
update public.time_entries e set area_id = t.area_id from public.tasks t
 where e.task_id = t.id and e.area_id is null and t.area_id is not null;

-- ---------- Personal to-do lists --------------------------------------
create table if not exists public.todos (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title          text not null check (length(title) between 1 and 300),
  notes          text not null default '' check (length(notes) <= 4000),
  due_date       date,
  task_id        uuid references public.tasks(id) on delete set null,
  engagement_id  uuid references public.engagements(id) on delete set null,
  done_at        timestamptz,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
create index if not exists todos_user_idx on public.todos(user_id);

create or replace function public.touch_todo()
returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and new.user_id is distinct from old.user_id then
    raise exception 'A to-do cannot be moved to another person';
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists todos_touch on public.todos;
create trigger todos_touch before insert or update on public.todos
  for each row execute function public.touch_todo();

-- ---------- Row Level Security ----------------------------------------
alter table public.scope_areas        enable row level security;
alter table public.engagement_areas   enable row level security;
alter table public.engagement_members enable row level security;
alter table public.todos              enable row level security;

drop policy if exists "areas read"  on public.scope_areas;
drop policy if exists "areas write" on public.scope_areas;
create policy "areas read"  on public.scope_areas for select to authenticated using (public.is_active());
create policy "areas write" on public.scope_areas for all    to authenticated using (public.is_manager()) with check (public.is_manager());

drop policy if exists "eng areas read"  on public.engagement_areas;
drop policy if exists "eng areas write" on public.engagement_areas;
create policy "eng areas read"  on public.engagement_areas for select to authenticated using (public.is_active());
create policy "eng areas write" on public.engagement_areas for all    to authenticated using (public.is_manager()) with check (public.is_manager());

-- engagement teams: you see your own memberships; managers see and edit all
drop policy if exists "eng members read"  on public.engagement_members;
drop policy if exists "eng members write" on public.engagement_members;
create policy "eng members read"  on public.engagement_members for select to authenticated using ((user_id = auth.uid() and public.is_active()) or public.is_manager());
create policy "eng members write" on public.engagement_members for all    to authenticated using (public.is_manager()) with check (public.is_manager());

-- to-dos: yours to edit; managers can read everyone's
drop policy if exists "todos read"   on public.todos;
drop policy if exists "todos insert" on public.todos;
drop policy if exists "todos update" on public.todos;
drop policy if exists "todos delete" on public.todos;
create policy "todos read"   on public.todos for select to authenticated using ((user_id = auth.uid() and public.is_active()) or public.is_manager());
create policy "todos insert" on public.todos for insert to authenticated with check (user_id = auth.uid() and public.is_active());
create policy "todos update" on public.todos for update to authenticated using (user_id = auth.uid() and public.is_active()) with check (user_id = auth.uid());
create policy "todos delete" on public.todos for delete to authenticated using (user_id = auth.uid() and public.is_active());

-- ---------- Live updates ---------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['scope_areas','engagement_areas','engagement_members','todos'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when others then null;
    end;
  end loop;
end $$;

-- Check: should list the 13 preset scope areas
select name from public.scope_areas order by sort;
