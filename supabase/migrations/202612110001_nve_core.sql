-- NVE / Free Fire only
-- Apply in Supabase SQL Editor or with Supabase CLI migrations.
begin;

create extension if not exists pgcrypto with schema extensions;

create type public.nve_tournament_format as enum ('solo_br', 'duo_br', 'squad_br', 'cs');
create type public.nve_tournament_status as enum ('draft', 'scheduled', 'open', 'full', 'closed', 'in_progress', 'completed', 'cancelled');
create type public.nve_entry_status as enum ('forming', 'pending_review', 'approved', 'rejected', 'cancelled');
create type public.nve_payment_status as enum ('pending_review', 'approved', 'rejected');
create type public.nve_match_status as enum ('scheduled', 'registration_open', 'registration_closed', 'in_progress', 'completed', 'cancelled');
create type public.nve_invitation_status as enum ('pending', 'accepted', 'declined', 'expired', 'revoked');


create table public.admin_users (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'admin' check (role in ('admin','super_admin')),
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);


create schema nve_private;
grant usage on schema nve_private to anon, authenticated;
create or replace function nve_private.nve_is_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.admin_users
    where user_id = auth.uid() and is_active = true
  );
$$;

create or replace function nve_private.nve_is_super_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.admin_users
    where user_id = auth.uid() and is_active = true and role = 'super_admin'
  );
$$;

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  email text not null default '',
  phone text,
  free_fire_ign text,
  free_fire_uid text,
  avatar_url text,
  account_status text not null default 'active' check (account_status in ('active','suspended','banned')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Automatically provision a player profile for each new Supabase Auth user.
create or replace function public.nve_handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, full_name, email)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name', ''),
    coalesce(new.email, '')
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists nve_auth_user_created on auth.users;
create trigger nve_auth_user_created
after insert on auth.users
for each row execute function public.nve_handle_new_user();

create table public.tournaments (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  description text,
  game text not null default 'free_fire' check (game = 'free_fire'),
  format public.nve_tournament_format not null,
  status public.nve_tournament_status not null default 'draft',
  entry_fee numeric(10,2) not null default 49 check (entry_fee >= 0),
  currency text not null default 'INR' check (currency = 'INR'),
  max_entries integer not null default 48 check (max_entries > 0),
  team_size integer not null default 1 check (team_size > 0 and team_size <= 8),
  session_number smallint check (session_number in (1,2)),
  event_date date,
  registration_opens_at timestamptz,
  registration_closes_at timestamptz,
  starts_at timestamptz not null,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (
    (format = 'solo_br' and team_size = 1) or
    (format = 'duo_br' and team_size = 2) or
    (format = 'squad_br' and team_size = 4) or
    (format = 'cs')
  ),
  check (registration_closes_at is null or registration_opens_at is null or registration_closes_at > registration_opens_at)
);

create index tournaments_public_schedule_idx on public.tournaments (starts_at) where status <> 'draft';
create index tournaments_status_idx on public.tournaments (status, starts_at);

-- One entry occupies one tournament slot. A team entry is completed by inviting
-- the remaining players; every player still gets their own registration/payment row.
create table public.tournament_entries (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments(id) on delete restrict,
  captain_user_id uuid not null references public.profiles(id) on delete restrict,
  team_name text,
  slot_number integer not null,
  status public.nve_entry_status not null default 'forming',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (slot_number > 0),
  unique (tournament_id, captain_user_id),
  unique (id, tournament_id)
);

create unique index nve_active_slot_unique on public.tournament_entries(tournament_id,slot_number) where status not in ('cancelled','rejected');
create table public.tournament_registrations (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments(id) on delete restrict,
  entry_id uuid not null,
  user_id uuid not null references public.profiles(id) on delete restrict,
  player_role text not null default 'member' check (player_role in ('captain','member')),
  status public.nve_entry_status not null default 'forming',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (entry_id, tournament_id) references public.tournament_entries(id, tournament_id) on delete cascade,
  unique (tournament_id, user_id),
  unique (entry_id, user_id)
);

create index registrations_user_idx on public.tournament_registrations (user_id, created_at desc);
create index registrations_tournament_idx on public.tournament_registrations (tournament_id, status);

create table public.team_invitations (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments(id) on delete cascade,
  entry_id uuid not null references public.tournament_entries(id) on delete cascade,
  invited_by uuid not null references public.profiles(id) on delete cascade,
  invited_user_id uuid references public.profiles(id) on delete cascade,
  invited_email text,
  token_hash text not null unique,
  status public.nve_invitation_status not null default 'pending',
  expires_at timestamptz not null default (now() + interval '24 hours'),
  created_at timestamptz not null default now(),
  check (invited_user_id is not null or invited_email is not null)
);

create table public.payments (
  id uuid primary key default gen_random_uuid(),
  registration_id uuid not null unique references public.tournament_registrations(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete restrict,
  amount numeric(10,2) not null check (amount >= 0),
  currency text not null default 'INR' check (currency = 'INR'),
  utr text not null,
  screenshot_path text not null,
  status public.nve_payment_status not null default 'pending_review',
  reviewed_by uuid references public.profiles(id),
  reviewed_at timestamptz,
  review_note text,
  submitted_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (utr),
  check ((status = 'pending_review' and reviewed_by is null and reviewed_at is null) or status <> 'pending_review')
);

create index payments_review_queue_idx on public.payments (status, submitted_at);

create table public.matches (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments(id) on delete restrict,
  match_number integer not null default 1 check (match_number > 0),
  status public.nve_match_status not null default 'scheduled',
  starts_at timestamptz not null,
  registration_cutoff_at timestamptz,
  completed_at timestamptz,
  results_published_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tournament_id, match_number)
);

-- Sensitive room details are deliberately separated from the public match row.
create table public.match_secrets (
  match_id uuid primary key references public.matches(id) on delete cascade,
  room_id text,
  room_password text,
  published_at timestamptz,
  updated_by uuid references public.profiles(id),
  updated_at timestamptz not null default now()
);

create table public.match_participants (
  match_id uuid not null references public.matches(id) on delete cascade,
  entry_id uuid not null references public.tournament_entries(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (match_id, entry_id)
);

create table public.match_results (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.matches(id) on delete cascade,
  entry_id uuid not null references public.tournament_entries(id) on delete cascade,
  placement integer not null check (placement > 0),
  kills integer not null default 0 check (kills >= 0),
  placement_points numeric(8,2) not null default 0 check (placement_points >= 0),
  kill_points numeric(8,2) not null default 0 check (kill_points >= 0),
  total_points numeric(8,2) generated always as (placement_points + kill_points) stored,
  prize_earned numeric(10,2) not null default 0 check (prize_earned >= 0),
  confirmed_by uuid references public.profiles(id),
  confirmed_at timestamptz,
  created_at timestamptz not null default now(),
  unique (match_id, entry_id),
  unique (match_id, placement)
);

create table public.leaderboard_entries (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments(id) on delete cascade,
  entry_id uuid not null references public.tournament_entries(id) on delete cascade,
  matches_played integer not null default 0,
  total_kills integer not null default 0,
  placement_points numeric(10,2) not null default 0,
  kill_points numeric(10,2) not null default 0,
  total_points numeric(10,2) generated always as (placement_points + kill_points) stored,
  prize_earned numeric(10,2) not null default 0,
  updated_at timestamptz not null default now(),
  unique (tournament_id, entry_id)
);

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  title text not null,
  message text not null,
  notification_type text not null default 'general',
  read_at timestamptz,
  created_at timestamptz not null default now()
);

create index notifications_user_idx on public.notifications (user_id, created_at desc);

create table public.platform_settings (
  key text primary key,
  value jsonb not null,
  updated_by uuid references public.profiles(id),
  updated_at timestamptz not null default now()
);

create table public.admin_audit_logs (
  id bigint generated always as identity primary key,
  actor_user_id uuid references public.profiles(id),
  action text not null,
  entity_type text not null,
  entity_id text,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index admin_audit_created_idx on public.admin_audit_logs (created_at desc);

create or replace function public.nve_touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger profiles_touch before update on public.profiles for each row execute function public.nve_touch_updated_at();
create trigger tournaments_touch before update on public.tournaments for each row execute function public.nve_touch_updated_at();
create trigger entries_touch before update on public.tournament_entries for each row execute function public.nve_touch_updated_at();
create trigger registrations_touch before update on public.tournament_registrations for each row execute function public.nve_touch_updated_at();
create trigger matches_touch before update on public.matches for each row execute function public.nve_touch_updated_at();

-- Atomic slot reservation: row-lock the tournament before counting and inserting.
-- The entry slot is reserved before payment and stays reserved until rejected/cancelled.
create or replace function public.nve_create_entry(
  p_tournament_id uuid,
  p_team_name text default null
)
returns table(entry_id uuid, registration_id uuid, slot_number integer)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_t public.tournaments%rowtype;
  v_count integer;
  v_entry uuid;
  v_reg uuid;
  v_slot integer;
begin
  if v_user is null then raise exception 'Authentication required'; end if;
  if not exists (select 1 from public.profiles where id=v_user and account_status='active' and nullif(trim(free_fire_ign),'') is not null and nullif(trim(free_fire_uid),'') is not null) then raise exception 'Complete an active Free Fire profile first'; end if;

  select * into v_t from public.tournaments
  where id = p_tournament_id for update;

  if not found then raise exception 'Tournament not found'; end if;
  if v_t.status <> 'open' then raise exception 'Registration is not open'; end if;
  if v_t.registration_opens_at is not null and now() < v_t.registration_opens_at then
    raise exception 'Registration has not opened yet';
  end if;
  if v_t.registration_closes_at is not null and now() >= v_t.registration_closes_at then
    raise exception 'Registration cutoff has passed';
  end if;
  if v_t.starts_at <= now() then raise exception 'Tournament has already started'; end if;

  if exists (
    select 1 from public.tournament_registrations
    where tournament_id = p_tournament_id and user_id = v_user
  ) then raise exception 'You are already registered for this tournament'; end if;

  select count(*) into v_count
  from public.tournament_entries
  where tournament_id = p_tournament_id and status not in ('cancelled','rejected');

  if v_count >= v_t.max_entries then
    update public.tournaments set status = 'full' where id = p_tournament_id;
    raise exception 'Tournament is full';
  end if;

  select min(candidate)
    into v_slot
  from generate_series(1, v_t.max_entries) as candidate
  where not exists (
    select 1 from public.tournament_entries e
    where e.tournament_id = p_tournament_id
      and e.slot_number = candidate
      and e.status not in ('cancelled','rejected')
  );

  if v_slot is null then
    update public.tournaments set status = 'full' where id = p_tournament_id;
    raise exception 'Tournament is full';
  end if;

  insert into public.tournament_entries(tournament_id, captain_user_id, team_name, slot_number)
  values (p_tournament_id, v_user, nullif(trim(p_team_name), ''), v_slot)
  returning id into v_entry;

  insert into public.tournament_registrations(tournament_id, entry_id, user_id, player_role, status)
  values (p_tournament_id, v_entry, v_user, 'captain', 'forming')
  returning id into v_reg;

  if v_count + 1 >= v_t.max_entries then
    update public.tournaments set status = 'full' where id = p_tournament_id;
  end if;

  return query select v_entry, v_reg, v_slot;
end;
$$;

-- Only approved participants can read room details, and only after admin publication.
create or replace function public.nve_get_room_details(p_match_id uuid)
returns table(room_id text, room_password text)
language sql
stable
security definer
set search_path = public
as $$
  select s.room_id, s.room_password
  from public.match_secrets s
  join public.matches m on m.id = s.match_id
  join public.tournament_entries e on e.tournament_id = m.tournament_id
  join public.tournament_registrations r on r.entry_id = e.id
  join public.payments p on p.registration_id = r.id and p.status = 'approved'
  where s.match_id = p_match_id
    and s.published_at is not null
    and s.published_at <= now()
    and exists (select 1 from public.match_participants mp where mp.match_id=m.id and mp.entry_id=e.id)
    and r.user_id = auth.uid()
    and r.status = 'approved'
    and e.status = 'approved'
  limit 1;
$$;

-- RLS is enabled on every application table.
alter table public.profiles enable row level security;
alter table public.admin_users enable row level security;
alter table public.tournaments enable row level security;
alter table public.tournament_entries enable row level security;
alter table public.tournament_registrations enable row level security;
alter table public.team_invitations enable row level security;
alter table public.payments enable row level security;
alter table public.matches enable row level security;
alter table public.match_secrets enable row level security;
alter table public.match_participants enable row level security;
alter table public.match_results enable row level security;
alter table public.leaderboard_entries enable row level security;
alter table public.notifications enable row level security;
alter table public.platform_settings enable row level security;
alter table public.admin_audit_logs enable row level security;

create policy "profiles read self or admin" on public.profiles for select to authenticated
using (id = auth.uid() or nve_private.nve_is_admin());
create policy "profiles update self or admin" on public.profiles for update to authenticated
using (id = auth.uid() or nve_private.nve_is_admin())
with check (id = auth.uid() or nve_private.nve_is_admin());

create policy "admins visible to self or admin" on public.admin_users for select to authenticated
using (user_id = auth.uid() or nve_private.nve_is_admin());

create policy "published tournaments readable" on public.tournaments for select
using (status <> 'draft' or nve_private.nve_is_admin());
create policy "admin manages tournaments" on public.tournaments for all to authenticated
using (nve_private.nve_is_admin()) with check (nve_private.nve_is_admin());

create policy "entries visible to owner or admin" on public.tournament_entries for select to authenticated
using (
  captain_user_id = auth.uid() or nve_private.nve_is_admin() or
  exists (select 1 from public.tournament_registrations r where r.entry_id = tournament_entries.id and r.user_id = auth.uid())
);
create policy "registrations visible to owner or admin" on public.tournament_registrations for select to authenticated
using (user_id = auth.uid() or nve_private.nve_is_admin());
create policy "invitations visible to involved users or admin" on public.team_invitations for select to authenticated
using (invited_by = auth.uid() or invited_user_id = auth.uid() or nve_private.nve_is_admin());

create policy "payments visible to owner or admin" on public.payments for select to authenticated
using (user_id = auth.uid() or nve_private.nve_is_admin());

create policy "matches public metadata" on public.matches for select
using (true);
create policy "match secrets admin only" on public.match_secrets for select to authenticated
using (nve_private.nve_is_admin());
create policy "match participants visible to entry members or admin" on public.match_participants for select to authenticated
using (
  nve_private.nve_is_admin() or exists (
    select 1 from public.tournament_registrations r
    where r.entry_id = match_participants.entry_id and r.user_id = auth.uid() and r.status = 'approved'
  )
);
create policy "confirmed results public" on public.match_results for select
using ((confirmed_at is not null and exists (select 1 from public.matches m where m.id=match_results.match_id and m.results_published_at <= now())) or nve_private.nve_is_admin());
create policy "leaderboards public" on public.leaderboard_entries for select using (true);
create policy "notifications own or admin" on public.notifications for select to authenticated
using (user_id = auth.uid() or nve_private.nve_is_admin());
create policy "notifications update own" on public.notifications for update to authenticated
using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "platform settings admin only" on public.platform_settings for select to authenticated using (nve_private.nve_is_admin());
create policy "audit logs admin only" on public.admin_audit_logs for select to authenticated
using (nve_private.nve_is_admin());

-- All privileged writes (payment reviews, results, tournament administration, invitations,
-- status changes, room publication) must be performed by trusted server/admin workflows.
-- Do not grant client INSERT/UPDATE/DELETE policies for these tables.
revoke all on function public.nve_create_entry(uuid, text) from public;
grant execute on function public.nve_create_entry(uuid, text) to authenticated;
revoke all on function public.nve_get_room_details(uuid) from public;
grant execute on function public.nve_get_room_details(uuid) to authenticated;

-- Explicit permissions; RLS governs visible rows.
revoke all on public.profiles,public.admin_users,public.tournaments,public.tournament_entries,public.tournament_registrations,public.team_invitations,public.payments,public.matches,public.match_secrets,public.match_participants,public.match_results,public.leaderboard_entries,public.notifications,public.platform_settings,public.admin_audit_logs from anon,authenticated;
grant select on public.tournaments,public.matches,public.match_results,public.leaderboard_entries to anon,authenticated;
grant select on public.profiles,public.admin_users,public.tournament_entries,public.tournament_registrations,public.team_invitations,public.payments,public.match_secrets,public.match_participants,public.notifications,public.platform_settings,public.admin_audit_logs to authenticated;
grant update(full_name,phone,free_fire_ign,free_fire_uid,avatar_url) on public.profiles to authenticated;
grant update(read_at) on public.notifications to authenticated;
grant insert,update,delete on public.tournaments to authenticated;
revoke all on function public.nve_handle_new_user() from public,anon,authenticated;
revoke all on function nve_private.nve_is_admin() from public;
grant execute on function nve_private.nve_is_admin() to anon,authenticated;
revoke all on function nve_private.nve_is_super_admin() from public;
grant execute on function nve_private.nve_is_super_admin() to authenticated;
insert into public.profiles(id,full_name,email) select id,coalesce(raw_user_meta_data->>'full_name',raw_user_meta_data->>'name',''),coalesce(email,'') from auth.users on conflict (id) do nothing;
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values ('payment-proofs','payment-proofs',false,5242880,array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
create policy "nve proof own folder upload" on storage.objects for insert to authenticated
with check (bucket_id='payment-proofs' and (storage.foldername(name))[1]=auth.uid()::text);
create policy "nve proof owner or admin read" on storage.objects for select to authenticated
using (bucket_id='payment-proofs' and ((storage.foldername(name))[1]=auth.uid()::text or nve_private.nve_is_admin()));
commit;
