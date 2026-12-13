
-- Public read models deliberately exclude user IDs, phone, email, payment proof and secrets.
create or replace function public.nve_public_capacity(p_ids uuid[])
returns table(tournament_id uuid,remaining_slots integer)
language sql stable security definer set search_path='' as $$
 select t.id,greatest(0,t.max_entries-(select count(*)::integer from public.tournament_entries e where e.tournament_id=t.id and e.status not in ('cancelled','rejected')))
 from public.tournaments t where t.id=any(p_ids) and t.status<>'draft' and cardinality(p_ids)<=500;
$$;
create or replace function public.nve_public_standings(p_tournament_id uuid)
returns table(display_name text,placement integer,matches_played integer,total_kills integer,placement_points numeric,kill_points numeric,total_points numeric,prize_earned numeric)
language sql stable security definer set search_path='' as $$
 select case when t.team_size>1 then coalesce(nullif(trim(e.team_name),''),'Team '||e.slot_number) else coalesce(nullif(trim(p.free_fire_ign),''),'Player '||e.slot_number) end,
 r.placement,l.matches_played,l.total_kills,l.placement_points,l.kill_points,l.total_points,l.prize_earned
 from public.leaderboard_entries l join public.tournaments t on t.id=l.tournament_id and t.status='completed'
 join public.tournament_entries e on e.id=l.entry_id and e.tournament_id=t.id
 join public.profiles p on p.id=e.captain_user_id
 join public.matches m on m.tournament_id=t.id and m.match_number=1 and m.results_published_at<=now()
 join public.match_results r on r.match_id=m.id and r.entry_id=e.id and r.confirmed_at is not null
 where t.id=p_tournament_id order by l.total_points desc,l.total_kills desc,r.placement asc limit 500;
$$;
revoke all on function public.nve_public_capacity(uuid[]),public.nve_public_standings(uuid) from public,anon,authenticated;
grant execute on function public.nve_public_capacity(uuid[]),public.nve_public_standings(uuid) to anon,authenticated;
-- A separate ledger for manually verified prize transfers, never an automatic payout.
create table if not exists public.prize_disbursements (
 result_id uuid primary key references public.match_results(id) on delete restrict,
 status text not null default 'allocated' check(status in ('allocated','pending','paid','disputed','cancelled')),
 transaction_reference text unique,
 review_note text not null default '',
 updated_by uuid references public.profiles(id),
 updated_at timestamptz not null default now(),
 paid_at timestamptz,
 constraint nve_paid_prize_has_reference check(status<>'paid' or (transaction_reference is not null and paid_at is not null))
);
alter table public.prize_disbursements enable row level security;
revoke all on public.prize_disbursements from public,anon,authenticated;
grant select on public.prize_disbursements to authenticated;
create policy "prize ledger admin only" on public.prize_disbursements for select to authenticated using (nve_private.nve_is_admin());
create or replace function nve_private.record_allocated_prize() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.confirmed_at is not null and new.prize_earned>0 then insert into public.prize_disbursements(result_id) values(new.id) on conflict do nothing;end if;
 return new;
end $$;
revoke all on function nve_private.record_allocated_prize() from public,anon,authenticated;
create trigger nve_prize_allocation after insert on public.match_results for each row execute function nve_private.record_allocated_prize();
insert into public.prize_disbursements(result_id) select id from public.match_results where confirmed_at is not null and prize_earned>0 on conflict do nothing;
create or replace function public.nve_admin_record_prize(p_result_id uuid,p_status text,p_reference text default '',p_note text default '') returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin(); current_row public.prize_disbursements%rowtype; ref text;
begin
 select * into current_row from public.prize_disbursements where result_id=p_result_id for update;
 if not found then raise exception 'No recorded prize allocation';end if;
 if current_row.status in ('paid','cancelled') then raise exception 'This prize record is final; contact an administrator for a reconciliation audit';end if;
 if p_status not in ('pending','paid','disputed','cancelled') then raise exception 'Invalid prize status';end if;
 ref:=nullif(upper(trim(p_reference)),'');
 if p_status='paid' and (ref is null or ref !~ '^[A-Z0-9-]{6,80}$') then raise exception 'Enter the actual verified transfer reference';end if;
 if p_status in ('disputed','cancelled') and length(trim(coalesce(p_note,'')))<3 then raise exception 'Enter a reason';end if;
 update public.prize_disbursements set status=p_status,transaction_reference=case when p_status='paid' then ref else null end,review_note=left(coalesce(p_note,''),500),updated_by=u,updated_at=now(),paid_at=case when p_status='paid' then now() else null end where result_id=p_result_id;
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,entity_id,details) values(u,'prize_'||p_status,'match_result',p_result_id::text,jsonb_build_object('note',left(coalesce(p_note,''),500)));
end $$;
revoke all on function public.nve_admin_record_prize(uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.nve_admin_record_prize(uuid,text,text,text) to authenticated;

create or replace function nve_private.schedule_tick() returns void language plpgsql security definer set search_path='' as $$
declare cfg jsonb; d date:=(now() at time zone 'Asia/Kolkata')::date; startv timestamptz; cutoffv timestamptz; i integer; tid uuid; f public.nve_tournament_format; s integer;
begin
 if not pg_try_advisory_xact_lock(746231911) then return; end if;
 select value into cfg from public.platform_settings where key='daily_schedule';
 if coalesce((cfg->>'enabled')::boolean,false) then
  for i in 1..2 loop
   f:=coalesce((case when i=2 then cfg->>'second_format' else cfg->>'format' end),cfg->>'format')::public.nve_tournament_format;
   s:=case f when 'solo_br' then 1 when 'duo_br' then 2 when 'squad_br' then 4 else coalesce((case when i=2 then cfg->>'second_team_size' else cfg->>'team_size' end)::integer,(cfg->>'team_size')::integer,4) end;
   startv:=(d+case when i=1 then time '17:00' else (cfg->>'second_time')::time end) at time zone 'Asia/Kolkata';
   cutoffv:=startv-make_interval(mins=>(cfg->>'cutoff_minutes')::integer);
   if startv>now() then
    insert into public.tournaments(title,format,team_size,entry_fee,prize_pool,max_entries,session_number,event_date,registration_opens_at,registration_closes_at,starts_at,status,entry_enabled,payment_enabled)
    values('NVE Free Fire · Session '||i,f,s,(cfg->>'fee')::numeric,(cfg->>'prize_pool')::numeric,(cfg->>'capacity')::integer,i,d,(d+coalesce((cfg->>'opens_time')::time,time '00:00')) at time zone 'Asia/Kolkata',cutoffv,startv,'scheduled',(cfg->>'entry_enabled')::boolean,(cfg->>'payment_enabled')::boolean)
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
create or replace function public.nve_admin_schedule(p_config jsonb) returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin(); f public.nve_tournament_format; s integer; cut integer; tm time; cap integer; fee numeric; prize numeric; en boolean; ent boolean; pay boolean; f2 public.nve_tournament_format; s2 integer; ot time;
begin
 f:=(p_config->>'format')::public.nve_tournament_format;s:=case f when 'solo_br' then 1 when 'duo_br' then 2 when 'squad_br' then 4 else (p_config->>'team_size')::integer end;
 cut:=(p_config->>'cutoff_minutes')::integer;tm:=(p_config->>'second_time')::time;cap:=(p_config->>'capacity')::integer;fee:=(p_config->>'fee')::numeric;prize:=coalesce((p_config->>'prize_pool')::numeric,0);
 f2:=coalesce((p_config->>'second_format')::public.nve_tournament_format,f);s2:=case f2 when 'solo_br' then 1 when 'duo_br' then 2 when 'squad_br' then 4 else coalesce((p_config->>'second_team_size')::integer,s) end;ot:=coalesce((p_config->>'opens_time')::time,time '00:00');
 en:=coalesce((p_config->>'enabled')::boolean,false);ent:=coalesce((p_config->>'entry_enabled')::boolean,false);pay:=coalesce((p_config->>'payment_enabled')::boolean,false);
 if f2 is null or s2 is null or s2 not between 1 and 8 or ot>=time '17:00'-make_interval(mins=>cut) or f is null or s is null or s not between 1 and 8 or cut is null or cut not between 1 and 240 or tm is null or tm<=time '17:00' or tm-make_interval(mins=>cut)<=time '17:00' or cap is null or cap not between 1 and 500 or fee is null or fee not between 0 and 100000 or prize not between 0 and 1000000 or (pay and not ent) then raise exception 'Invalid daily schedule'; end if;
 insert into public.platform_settings(key,value,updated_by) values('daily_schedule',jsonb_build_object('enabled',en,'entry_enabled',ent,'payment_enabled',pay,'second_time',tm::text,'cutoff_minutes',cut,'format',f,'team_size',s,'second_format',f2,'second_team_size',s2,'opens_time',ot::text,'fee',fee,'capacity',cap,'prize_pool',prize),u) on conflict(key) do update set value=excluded.value,updated_by=u,updated_at=now();
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,details) values(u,'schedule_changed','settings',jsonb_build_object('enabled',en,'entry_enabled',ent,'payment_enabled',pay));
 perform nve_private.schedule_tick();
end $$;

-- Scheduler settings stay disabled until the verified owner enables them.
update public.platform_settings set value=value || jsonb_build_object('second_format',coalesce(value->>'second_format',value->>'format'),'second_team_size',coalesce((value->>'second_team_size')::integer,(value->>'team_size')::integer),'opens_time',coalesce(value->>'opens_time','00:00')) where key='daily_schedule';
