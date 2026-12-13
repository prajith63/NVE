alter table public.tournaments add column if not exists schedule_managed boolean not null default false;
create or replace function nve_private.schedule_tick() returns void language plpgsql security definer set search_path='' as $$
declare cfg jsonb; today_ist date:=(now() at time zone 'Asia/Kolkata')::date; d date; day_offset integer; startv timestamptz; cutoffv timestamptz; i integer; tid uuid; f public.nve_tournament_format; s integer;
begin
 if not pg_try_advisory_xact_lock(746231911) then return; end if;
 select value into cfg from public.platform_settings where key='daily_schedule';
 if coalesce((cfg->>'enabled')::boolean,false) then
  for day_offset in 0..13 loop
  d:=today_ist+day_offset;
  for i in 1..2 loop
   f:=coalesce((case when i=2 then cfg->>'second_format' else cfg->>'format' end),cfg->>'format')::public.nve_tournament_format;
   s:=case f when 'solo_br' then 1 when 'duo_br' then 2 when 'squad_br' then 4 else coalesce((case when i=2 then cfg->>'second_team_size' else cfg->>'team_size' end)::integer,(cfg->>'team_size')::integer,4) end;
   startv:=(d+case when i=1 then time '17:00' else (cfg->>'second_time')::time end) at time zone 'Asia/Kolkata';
   cutoffv:=startv-make_interval(mins=>(cfg->>'cutoff_minutes')::integer);
   if startv>now() then
    insert into public.tournaments(title,format,team_size,entry_fee,prize_pool,max_entries,session_number,event_date,registration_opens_at,registration_closes_at,starts_at,status,entry_enabled,payment_enabled,schedule_managed)
    values('NVE Free Fire · Session '||i,f,s,(cfg->>'fee')::numeric,(cfg->>'prize_pool')::numeric,(cfg->>'capacity')::integer,i,d,(d+coalesce((cfg->>'opens_time')::time,time '00:00')) at time zone 'Asia/Kolkata',cutoffv,startv,'scheduled',coalesce((cfg->>'entry_enabled')::boolean,false) and ((cfg->>'fee')::numeric=0 or coalesce((cfg->>'payment_enabled')::boolean,false)),coalesce((cfg->>'payment_enabled')::boolean,false),true)
    on conflict(event_date,session_number) where event_date is not null and session_number is not null do update set format=excluded.format,team_size=excluded.team_size,entry_fee=excluded.entry_fee,prize_pool=excluded.prize_pool,max_entries=excluded.max_entries,registration_opens_at=excluded.registration_opens_at,registration_closes_at=excluded.registration_closes_at,starts_at=excluded.starts_at,entry_enabled=excluded.entry_enabled,payment_enabled=excluded.payment_enabled where public.tournaments.schedule_managed and public.tournaments.status='scheduled' and not public.tournaments.manually_closed and not exists(select 1 from public.tournament_entries e where e.tournament_id=public.tournaments.id) and (public.tournaments.format,public.tournaments.team_size,public.tournaments.entry_fee,public.tournaments.prize_pool,public.tournaments.max_entries,public.tournaments.registration_opens_at,public.tournaments.registration_closes_at,public.tournaments.starts_at,public.tournaments.entry_enabled,public.tournaments.payment_enabled) is distinct from (excluded.format,excluded.team_size,excluded.entry_fee,excluded.prize_pool,excluded.max_entries,excluded.registration_opens_at,excluded.registration_closes_at,excluded.starts_at,excluded.entry_enabled,excluded.payment_enabled);
   end if;
  end loop;
  end loop;
 end if;
 -- Close timed-out registration even while creation automation is paused.
 update public.tournaments set status='closed' where status in ('open','full','scheduled') and registration_closes_at<=now();
 update public.tournaments t set status='open' where t.status='scheduled' and t.entry_enabled and (t.entry_fee=0 or t.payment_enabled) and not t.manually_closed and t.registration_opens_at<=now() and t.registration_closes_at>now()
 and (t.session_number is null or (coalesce((cfg->>'enabled')::boolean,false) and (t.session_number=1 or exists(select 1 from public.tournaments a where a.event_date=t.event_date and a.session_number=1 and a.status='completed'))));
 insert into public.matches(tournament_id,starts_at,registration_cutoff_at) select id,starts_at,registration_closes_at from public.tournaments where status not in ('draft','cancelled') on conflict(tournament_id,match_number) do nothing;
 update public.matches m set starts_at=t.starts_at,registration_cutoff_at=t.registration_closes_at from public.tournaments t where m.tournament_id=t.id and t.schedule_managed and t.status='scheduled' and m.status='scheduled' and (m.starts_at,m.registration_cutoff_at) is distinct from (t.starts_at,t.registration_closes_at);
 update public.matches m set status=case t.status when 'open' then 'registration_open'::public.nve_match_status else 'registration_closed'::public.nve_match_status end from public.tournaments t where m.tournament_id=t.id and m.status in ('scheduled','registration_open','registration_closed') and t.status in ('open','full','closed');
 update public.team_invitations set status='expired' where status='pending' and expires_at<=now();
end $$;

revoke all on function nve_private.schedule_tick() from public,anon,authenticated;
