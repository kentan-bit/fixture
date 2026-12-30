-- Court Manager — Supabase schema (version 2: accounts, sessions, sharing)
-- Run once in the Supabase dashboard: SQL Editor -> New query -> paste -> Run.
--
-- FRESH PROJECT: just run it. Safe to re-run.
-- IF YOU RAN VERSION 1 BEFORE: its tables have a different shape. If that data was only a test,
-- remove the two slashes at the start of the next 4 lines to clear it first.
-- drop table if exists public.session_players cascade;
-- drop table if exists public.sessions cascade;
-- drop table if exists public.players cascade;
-- drop function if exists public.record_session(date, integer, jsonb);

-- Stop early, with a clear message, if the old version 1 tables are still there.
do $$
begin
  if exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = 'players')
     and not exists (select 1 from information_schema.columns
                      where table_schema = 'public' and table_name = 'players' and column_name = 'owner_id') then
    raise exception 'Version 1 tables found. Remove the 4 slashes at the start of the "drop" lines at the top of this script (this deletes the old test players and sessions), then run it again.';
  end if;
end $$;

-- ===========================================================================
-- Accounts
-- ===========================================================================

create table if not exists public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  email        text not null,
  display_name text not null default '',
  role         text not null default 'admin' check (role in ('admin','superadmin')),
  approved     boolean not null default false,     -- nobody gets in until a superadmin approves them
  created_at   timestamptz not null default now()
);

-- Every new sign-up gets a profile (not approved yet).
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, email, display_name)
  values (
    new.id,
    coalesce(new.email, ''),
    coalesce(nullif(btrim(new.raw_user_meta_data ->> 'display_name'), ''), split_part(coalesce(new.email,''), '@', 1))
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Accounts that already existed before this script ran.
insert into public.profiles (id, email, display_name)
select u.id, coalesce(u.email,''), coalesce(nullif(btrim(u.raw_user_meta_data ->> 'display_name'), ''), split_part(coalesce(u.email,''), '@', 1))
  from auth.users u
on conflict (id) do nothing;

-- ===========================================================================
-- Players (each admin has their own list), sessions and attendance
-- ===========================================================================

create table if not exists public.players (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name            text not null check (length(btrim(name)) > 0),
  tier            text not null default 'U' check (tier in ('S','L4','L3','L2','L1','U')),
  gender          text check (gender in ('F','M')),
  can_set         boolean not null default false,
  sessions_played integer not null default 0 check (sessions_played >= 0),
  last_played_on  date,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create unique index if not exists players_owner_name_unique
  on public.players (owner_id, lower(btrim(name)));

-- A session = one event (e.g. "Funplay"), its date, who attended, its settings and its fixture.
create table if not exists public.sessions (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name         text not null check (length(btrim(name)) > 0),
  played_on    date not null default current_date,
  attendee_ids uuid[] not null default '{}',       -- ticked "here today" (owner's players)
  settings     jsonb not null default '{}'::jsonb, -- games, teams, team size, ...
  roster       jsonb not null default '[]'::jsonb, -- snapshot of the players in the fixture
  fixture      jsonb,                              -- the generated games and teams
  counted_at   timestamptz,                        -- set once the session was counted in "Sessions"
  version      integer not null default 1,         -- bumped on every change (detects two people editing)
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create index if not exists sessions_owner_idx on public.sessions (owner_id, played_on desc);

create table if not exists public.session_players (
  session_id   uuid not null references public.sessions(id) on delete cascade,
  player_id    uuid not null references public.players(id)  on delete cascade,
  games_played integer not null default 0 check (games_played >= 0),
  primary key (session_id, player_id)
);
create index if not exists session_players_player_idx on public.session_players (player_id);

-- Who may look at / edit whose sessions. One row = one direction:
-- (owner = sportsvalley, grantee = squadsport) lets squadsport open sportsvalley's sessions,
-- and does NOT let sportsvalley open squadsport's.
create table if not exists public.access_grants (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references public.profiles(id) on delete cascade,
  grantee_id uuid not null references public.profiles(id) on delete cascade,
  can_edit   boolean not null default false,
  created_at timestamptz not null default now(),
  check (owner_id <> grantee_id),
  unique (owner_id, grantee_id)
);

-- ===========================================================================
-- Helper functions used by the security rules
-- ===========================================================================

create or replace function public.is_approved()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select p.approved from public.profiles p where p.id = auth.uid()), false)
$$;

create or replace function public.is_superadmin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select p.approved and p.role = 'superadmin' from public.profiles p where p.id = auth.uid()), false)
$$;

create or replace function public.can_view_owner(o uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_approved() and (
    o = auth.uid()
    or exists (select 1 from public.access_grants g where g.owner_id = o and g.grantee_id = auth.uid())
  )
$$;

create or replace function public.can_edit_owner(o uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_approved() and (
    o = auth.uid()
    or exists (select 1 from public.access_grants g where g.owner_id = o and g.grantee_id = auth.uid() and g.can_edit)
  )
$$;

-- ===========================================================================
-- Triggers
-- ===========================================================================

-- Keep players.sessions_played / last_played_on equal to what session_players says.
create or replace function public.refresh_player_stats()
returns trigger language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  pid := coalesce(new.player_id, old.player_id);
  update public.players p
     set sessions_played = (select count(*) from public.session_players sp where sp.player_id = pid),
         last_played_on  = (select max(s.played_on)
                              from public.session_players sp
                              join public.sessions s on s.id = sp.session_id
                             where sp.player_id = pid)
   where p.id = pid;
  return null;
end;
$$;
drop trigger if exists session_players_stats on public.session_players;
create trigger session_players_stats
  after insert or delete on public.session_players
  for each row execute function public.refresh_player_stats();

create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end;
$$;
drop trigger if exists players_touch on public.players;
create trigger players_touch before update on public.players
  for each row execute function public.touch_updated_at();

-- Sessions: the owner is fixed; people with "edit" access may change the fixture, roster and
-- settings only — not the name, date, attendance or count, which stay with the owner.
create or replace function public.sessions_guard()
returns trigger language plpgsql set search_path = public as $$
begin
  if new.owner_id <> old.owner_id then
    raise exception 'A session cannot change owner' using errcode = '42501';
  end if;
  if auth.uid() is not null and auth.uid() is distinct from old.owner_id then
    if (new.name, new.played_on, new.attendee_ids, new.counted_at)
       is distinct from (old.name, old.played_on, old.attendee_ids, old.counted_at) then
      raise exception 'Only the owner can change the name, date, attendance or count of a session' using errcode = '42501';
    end if;
  end if;
  new.version := old.version + 1;
  new.updated_at := now();
  return new;
end;
$$;
drop trigger if exists sessions_guard_trg on public.sessions;
create trigger sessions_guard_trg before update on public.sessions
  for each row execute function public.sessions_guard();

-- When the owner changes a session's date, "last played" for its players follows.
create or replace function public.sessions_date_changed()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.players p
     set last_played_on = (select max(s.played_on)
                             from public.session_players sp
                             join public.sessions s on s.id = sp.session_id
                            where sp.player_id = p.id)
   where p.id in (select sp.player_id from public.session_players sp where sp.session_id = new.id);
  return null;
end;
$$;
drop trigger if exists sessions_date_changed_trg on public.sessions;
create trigger sessions_date_changed_trg
  after update of played_on on public.sessions
  for each row when (old.played_on is distinct from new.played_on)
  execute function public.sessions_date_changed();

-- ===========================================================================
-- Functions the website calls
-- ===========================================================================

-- Count a session: +1 "Sessions" for each attendee. Owner only. Safe to call again (it replaces).
create or replace function public.finalize_session(p_session uuid, p_players jsonb)
returns void language plpgsql set search_path = public as $$
begin
  if not exists (select 1 from public.sessions s where s.id = p_session and s.owner_id = auth.uid()) then
    raise exception 'Only the owner can count a session' using errcode = '42501';
  end if;
  delete from public.session_players where session_id = p_session;
  insert into public.session_players (session_id, player_id, games_played)
  select p_session, pl.id, coalesce((e ->> 'games_played')::integer, 0)
    from jsonb_array_elements(coalesce(p_players, '[]'::jsonb)) e
    join public.players pl on pl.id = (e ->> 'player_id')::uuid and pl.owner_id = auth.uid()
  on conflict do nothing;
  update public.sessions set counted_at = now() where id = p_session;
end;
$$;

create or replace function public.unfinalize_session(p_session uuid)
returns void language plpgsql set search_path = public as $$
begin
  if not exists (select 1 from public.sessions s where s.id = p_session and s.owner_id = auth.uid()) then
    raise exception 'Only the owner can undo the count of a session' using errcode = '42501';
  end if;
  delete from public.session_players where session_id = p_session;
  update public.sessions set counted_at = null where id = p_session;
end;
$$;

-- Superadmin: approve / deactivate people and set their role.
create or replace function public.admin_set_user(p_user uuid, p_approved boolean, p_role text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_superadmin() then
    raise exception 'Superadmins only' using errcode = '42501';
  end if;
  if p_role not in ('admin','superadmin') then
    raise exception 'Unknown role %', p_role;
  end if;
  if p_user = auth.uid() and (p_approved is not true or p_role <> 'superadmin') then
    raise exception 'You cannot remove your own superadmin access';
  end if;
  update public.profiles set approved = coalesce(p_approved, false), role = p_role where id = p_user;
end;
$$;

-- ===========================================================================
-- Security rules (row level security)
-- ===========================================================================

alter table public.profiles        enable row level security;
alter table public.players         enable row level security;
alter table public.sessions        enable row level security;
alter table public.session_players enable row level security;
alter table public.access_grants   enable row level security;

drop policy if exists "profiles: see yourself, owners who shared with you, or everyone as superadmin" on public.profiles;
drop policy if exists "profiles: edit your own name" on public.profiles;
drop policy if exists "players: owner only" on public.players;
drop policy if exists "sessions: view" on public.sessions;
drop policy if exists "sessions: create own" on public.sessions;
drop policy if exists "sessions: edit" on public.sessions;
drop policy if exists "sessions: delete own" on public.sessions;
drop policy if exists "session_players: owner only" on public.session_players;
drop policy if exists "grants: see your own, superadmin sees all" on public.access_grants;
drop policy if exists "grants: superadmin manages" on public.access_grants;

create policy "profiles: see yourself, owners who shared with you, or everyone as superadmin"
  on public.profiles for select to authenticated
  using (
    id = auth.uid()
    or public.is_superadmin()
    or exists (select 1 from public.access_grants g where g.grantee_id = auth.uid() and g.owner_id = profiles.id)
  );
create policy "profiles: edit your own name"
  on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

create policy "players: owner only"
  on public.players for all to authenticated
  using (owner_id = auth.uid() and public.is_approved())
  with check (owner_id = auth.uid() and public.is_approved());

create policy "sessions: view"
  on public.sessions for select to authenticated
  using (public.can_view_owner(owner_id));
create policy "sessions: create own"
  on public.sessions for insert to authenticated
  with check (owner_id = auth.uid() and public.is_approved());
create policy "sessions: edit"
  on public.sessions for update to authenticated
  using (public.can_edit_owner(owner_id))
  with check (public.can_edit_owner(owner_id));
create policy "sessions: delete own"
  on public.sessions for delete to authenticated
  using (owner_id = auth.uid() and public.is_approved());

create policy "session_players: owner only"
  on public.session_players for all to authenticated
  using (exists (select 1 from public.sessions s where s.id = session_id and s.owner_id = auth.uid() and public.is_approved()))
  with check (exists (select 1 from public.sessions s where s.id = session_id and s.owner_id = auth.uid() and public.is_approved()));

create policy "grants: see your own, superadmin sees all"
  on public.access_grants for select to authenticated
  using (grantee_id = auth.uid() or public.is_superadmin());
create policy "grants: superadmin manages"
  on public.access_grants for all to authenticated
  using (public.is_superadmin()) with check (public.is_superadmin());

-- ===========================================================================
-- Permissions on the tables and functions
-- ===========================================================================

revoke all on public.profiles, public.players, public.sessions, public.session_players, public.access_grants from anon;
revoke all on public.profiles, public.players, public.sessions, public.session_players, public.access_grants from authenticated;

grant select on public.profiles to authenticated;
grant update (display_name) on public.profiles to authenticated;   -- role / approved only change through admin_set_user
grant select, insert, update, delete on public.players, public.sessions, public.session_players to authenticated;
grant select, insert, update, delete on public.access_grants to authenticated;

revoke all on function public.finalize_session(uuid, jsonb), public.unfinalize_session(uuid),
              public.admin_set_user(uuid, boolean, text) from public, anon;
grant execute on function public.finalize_session(uuid, jsonb), public.unfinalize_session(uuid),
              public.admin_set_user(uuid, boolean, text) to authenticated;
grant execute on function public.is_approved(), public.is_superadmin(),
              public.can_view_owner(uuid), public.can_edit_owner(uuid) to authenticated;

-- ===========================================================================
-- YOUR FIRST SUPERADMIN (do this once, after you have registered on the website)
-- Replace the email with yours, then run just this statement:
--
--   update public.profiles set role = 'superadmin', approved = true where email = 'you@example.com';
-- ===========================================================================
