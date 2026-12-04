-- =====================================================================
--  BeGood — схема базы данных для Supabase
--  Запустить ОДИН раз: Supabase → SQL Editor → New query → вставить всё → Run
-- =====================================================================

-- ---------- Проверка тегов (до 10 штук, каждый 1–30 символов, без спецсимволов)
create or replace function public.valid_tags(t text[]) returns boolean
language sql immutable as $$
  select coalesce(cardinality(t), 0) <= 10
     and coalesce(bool_and(char_length(x) between 1 and 30
                           and x !~ '[[:space:]<>"''`&#,;/\\]'), true)
  from unnest(coalesce(t, '{}')) as x
$$;

-- ---------- ПРОФИЛИ (создаются автоматически при регистрации)
create table public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  username    text not null unique check (username ~ '^[a-z0-9_]{3,20}$'),
  full_name   text not null default '' check (char_length(full_name) <= 100),
  role        text not null default 'volunteer' check (role in ('volunteer','organizer')),
  org_name    text check (char_length(org_name) <= 100),
  bio         text not null default '' check (char_length(bio) <= 500),
  tags        text[] not null default '{}' check (public.valid_tags(tags)),
  total_hours int  not null default 0,
  created_at  timestamptz not null default now()
);

-- ---------- МЕРОПРИЯТИЯ
create table public.events (
  id               bigint generated always as identity primary key,
  created_by       uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name             text not null check (char_length(name) between 3 and 120),
  description      text not null default '' check (char_length(description) <= 2000),
  category         text not null check (category in ('eco','social','kids','animal')),
  tags             text[] not null default '{}' check (public.valid_tags(tags)),
  event_date       date not null,
  time_range       text not null default '' check (char_length(time_range) <= 40),
  location         text not null default '' check (char_length(location) <= 200),
  hours            int  not null check (hours between 1 and 24),
  total_spots      int  not null check (total_spots between 1 and 1000),
  registered_count int  not null default 0,
  emoji            text check (char_length(emoji) <= 16),
  org_name         text check (char_length(org_name) <= 100),
  created_at       timestamptz not null default now()
);

-- ---------- ЗАПИСИ НА МЕРОПРИЯТИЯ
create table public.registrations (
  id         bigint generated always as identity primary key,
  event_id   bigint not null references public.events(id) on delete cascade,
  user_id    uuid   not null default auth.uid() references public.profiles(id) on delete cascade,
  status     text   not null default 'registered' check (status in ('registered','confirmed')),
  created_at timestamptz not null default now(),
  unique (event_id, user_id)
);

-- ---------- БЕЙДЖИ
create table public.badges (
  id           bigint generated always as identity primary key,
  volunteer_id uuid not null references public.profiles(id) on delete cascade,
  issuer_id    uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name         text not null check (char_length(name) between 1 and 60),
  emoji        text not null default '🏅' check (char_length(emoji) <= 16),
  type         text not null default 'digital' check (type in ('digital','physical')),
  org_name     text check (char_length(org_name) <= 100),
  created_at   timestamptz not null default now()
);

-- ---------- ПРИГЛАШЕНИЯ ПО EMAIL (журнал + лимит отправки)
create table public.invitations (
  id           bigint generated always as identity primary key,
  organizer_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  event_id     bigint not null references public.events(id) on delete cascade,
  email        text not null check (char_length(email) <= 254),
  created_at   timestamptz not null default now()
);

create index on public.events using gin (tags);
create index on public.profiles using gin (tags);
create index on public.events (created_by);
create index on public.registrations (user_id);
create index on public.badges (volunteer_id);
create index on public.invitations (organizer_id, created_at);

-- =====================================================================
--  ФУНКЦИИ И ТРИГГЕРЫ
-- =====================================================================

-- Текущий пользователь — организатор?
create or replace function public.is_organizer() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'organizer')
$$;

-- При регистрации в Supabase Auth автоматически создаём профиль
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  insert into public.profiles (id, username, full_name, role, org_name, bio, tags)
  values (
    new.id,
    lower(coalesce(nullif(m->>'username',''), 'user_' || substr(replace(new.id::text,'-',''),1,8))),
    left(coalesce(m->>'full_name',''), 100),
    case when m->>'role' = 'organizer' then 'organizer' else 'volunteer' end,
    left(m->>'org_name', 100),
    left(coalesce(m->>'bio',''), 500),
    coalesce(array(
      select left(lower(x), 30)
      from jsonb_array_elements_text(case when jsonb_typeof(m->'tags') = 'array' then m->'tags' else '[]'::jsonb end) as x
      limit 10), '{}')
  );
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Запись на мероприятие: проверка мест + счётчики
create or replace function public.on_registration_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
declare c int; t int; h int;
begin
  update public.events set registered_count = registered_count + 1
   where id = new.event_id
   returning registered_count, total_spots, hours into c, t, h;
  if c > t then
    raise exception 'Нет свободных мест';
  end if;
  update public.profiles set total_hours = total_hours + h where id = new.user_id;
  return new;
end $$;

create trigger registrations_after_insert
  after insert on public.registrations
  for each row execute function public.on_registration_insert();

-- Отмена записи
create or replace function public.on_registration_delete() returns trigger
language plpgsql security definer set search_path = '' as $$
declare h int;
begin
  update public.events set registered_count = greatest(registered_count - 1, 0)
   where id = old.event_id returning hours into h;
  update public.profiles set total_hours = greatest(total_hours - coalesce(h,0), 0)
   where id = old.user_id;
  return old;
end $$;

create trigger registrations_after_delete
  after delete on public.registrations
  for each row execute function public.on_registration_delete();

-- =====================================================================
--  ПРАВА ДОСТУПА (что можно делать через публичный ключ)
-- =====================================================================
revoke all on public.profiles, public.events, public.registrations,
              public.badges, public.invitations from anon, authenticated;

-- Публичное чтение (для поиска)
grant select on public.profiles, public.events, public.badges to anon, authenticated;

-- Профиль: менять можно только эти поля (не роль и не часы!)
grant update (full_name, org_name, bio, tags) on public.profiles to authenticated;

-- Мероприятия
grant insert (name, description, category, tags, event_date, time_range, location, hours, total_spots, emoji, org_name)
  on public.events to authenticated;
grant update (name, description, category, tags, event_date, time_range, location, hours, total_spots, emoji, org_name)
  on public.events to authenticated;
grant delete on public.events to authenticated;

-- Записи
grant select, delete on public.registrations to authenticated;
grant insert (event_id) on public.registrations to authenticated;
grant update (status)   on public.registrations to authenticated;

-- Бейджи
grant insert (volunteer_id, name, emoji, type, org_name) on public.badges to authenticated;

-- Приглашения
grant select on public.invitations to authenticated;
grant insert (event_id, email) on public.invitations to authenticated;

-- =====================================================================
--  ROW LEVEL SECURITY (кто какие строки видит/меняет)
-- =====================================================================
alter table public.profiles      enable row level security;
alter table public.events        enable row level security;
alter table public.registrations enable row level security;
alter table public.badges        enable row level security;
alter table public.invitations   enable row level security;

-- profiles
create policy "profiles_select_all" on public.profiles for select using (true);
create policy "profiles_update_own" on public.profiles for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

-- events
create policy "events_select_all" on public.events for select using (true);
create policy "events_insert_organizer" on public.events for insert to authenticated
  with check (created_by = (select auth.uid()) and public.is_organizer());
create policy "events_update_own" on public.events for update to authenticated
  using (created_by = (select auth.uid())) with check (created_by = (select auth.uid()));
create policy "events_delete_own" on public.events for delete to authenticated
  using (created_by = (select auth.uid()));

-- registrations: видит сам волонтёр и организатор этого мероприятия
create policy "reg_select" on public.registrations for select to authenticated
  using (user_id = (select auth.uid())
         or exists (select 1 from public.events e where e.id = event_id and e.created_by = (select auth.uid())));
create policy "reg_insert_self" on public.registrations for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy "reg_update_owner" on public.registrations for update to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.created_by = (select auth.uid())));
create policy "reg_delete_self" on public.registrations for delete to authenticated
  using (user_id = (select auth.uid()));

-- badges
create policy "badges_select_all" on public.badges for select using (true);
create policy "badges_insert_organizer" on public.badges for insert to authenticated
  with check (issuer_id = (select auth.uid()) and public.is_organizer());

-- invitations
create policy "inv_select_own" on public.invitations for select to authenticated
  using (organizer_id = (select auth.uid()));
create policy "inv_insert_own" on public.invitations for insert to authenticated
  with check (organizer_id = (select auth.uid())
              and exists (select 1 from public.events e where e.id = event_id and e.created_by = (select auth.uid())));
