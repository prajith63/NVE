create or replace function nve_private.schedule_tick() returns void language plpgsql security definer set search_path='' as $$
declare cfg jsonb; d date:=(now() at time zone 'Asia/Kolkata')::date; startv timestamptz; cutoffv timestamptz; i integer; tid uuid; f public.nve_tournament_format; s integer;
begin
 if not pg_try_advisory_xact_lock(746231911) then return; end if;
 select value into cfg from public.platform_settings where key='daily_schedule';
 if coalesce((cfg->>'enabled')::boolean,false) then
  f:=(cfg->>'format')::public.nve_tournament_format;s:=(cfg->>'team_size')::integer;
  for i in 1..2 loop
   startv:=(d+case when i=1 then time '17:00' else (cfg->>'second_time')::time end) at time zone 'Asia/Kolkata';
   cutoffv:=startv-make_interval(mins=>(cfg->>'cutoff_minutes')::integer);
   if startv>now() then
    insert into public.tournaments(title,format,team_size,entry_fee,prize_pool,max_entries,session_number,event_date,registration_opens_at,registration_closes_at,starts_at,status,entry_enabled,payment_enabled)
    values('NVE Free Fire · Session '||i,f,s,(cfg->>'fee')::numeric,(cfg->>'prize_pool')::numeric,(cfg->>'capacity')::integer,i,d,d::timestamp at time zone 'Asia/Kolkata',cutoffv,startv,'scheduled',(cfg->>'entry_enabled')::boolean,(cfg->>'payment_enabled')::boolean)
    on conflict(event_date,session_number) where event_date is not null and session_number is not null do nothing;
   end if;
  end loop;
 end if;
 -- Close timed-out registration even while creation automation is paused.
 update public.tournaments set status='closed' where status in ('open','full','scheduled') and registration_closes_at<=now();
 update public.tournaments t set status='open' where t.status='scheduled' and t.entry_enabled and not t.manually_closed and t.registration_opens_at<=now() and t.registration_closes_at>now()
 and (t.session_number is null or (coalesce((cfg->>'enabled')::boolean,false) and (t.session_number=1 or exists(select 1 from public.tournaments a where a.event_date=t.event_date and a.session_number=1 and a.status='completed'))));
 insert into public.matches(tournament_id,starts_at,registration_cutoff_at) select id,starts_at,registration_closes_at from public.tournaments where status not in ('draft','cancelled') on conflict(tournament_id,match_number) do nothing;
 update public.matches m set status=case t.status when 'open' then 'registration_open'::public.nve_match_status else 'registration_closed'::public.nve_match_status end from public.tournaments t where m.tournament_id=t.id and m.status in ('scheduled','registration_open','registration_closed') and t.status in ('open','full','closed');
 update public.team_invitations set status='expired' where status='pending' and expires_at<=now();
end $$;
