
-- NVE launch controls and match lifecycle. All paid events remain opt-in.
alter table public.tournaments add column if not exists manually_closed boolean not null default false;
create unique index if not exists nve_daily_session_unique on public.tournaments(event_date,session_number) where event_date is not null and session_number is not null;
insert into public.platform_settings(key,value) values('daily_schedule','{"enabled":false,"entry_enabled":false,"payment_enabled":false,"second_time":"19:00","cutoff_minutes":30,"format":"solo_br","team_size":1,"fee":49,"capacity":48,"prize_pool":0}'::jsonb) on conflict(key) do nothing;
-- Privileged writes go through checked, audited RPCs.
revoke insert,update,delete on public.tournaments from authenticated,anon;
create or replace function nve_private.require_admin() returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); begin
if u is null or not nve_private.nve_is_admin() or not exists(select 1 from public.profiles where id=u and account_status='active') then raise exception 'Active administrator required'; end if; return u; end $$;
revoke all on function nve_private.require_admin() from public,anon,authenticated;

create or replace function public.nve_my_entry(p_tournament_id uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); r public.tournament_registrations%rowtype; t public.tournaments%rowtype; e public.tournament_entries%rowtype; n integer; p jsonb;
begin
 if u is null then raise exception 'Sign in first'; end if;
 select * into r from public.tournament_registrations where tournament_id=p_tournament_id and user_id=u;
 if not found then return null; end if;
 select * into t from public.tournaments where id=r.tournament_id;
 select * into e from public.tournament_entries where id=r.entry_id;
 select count(*) into n from public.tournament_registrations where entry_id=e.id and status not in ('rejected','cancelled');
 select jsonb_build_object('status',status,'review_note',review_note) into p from public.payments where registration_id=r.id;
 return jsonb_build_object('registration_id',r.id,'entry_id',e.id,'team_name',e.team_name,'slot_number',e.slot_number,'role',r.player_role,'registration_status',r.status,'entry_status',e.status,'fee_due',r.fee_due,'members',n,'team_size',t.team_size,'payment',p);
end $$;
create or replace function public.nve_confirm_free_entry(p_registration_id uuid) returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); r public.tournament_registrations%rowtype; t public.tournaments%rowtype;
begin
 select * into r from public.tournament_registrations where id=p_registration_id and user_id=u;
 if u is null or not found then raise exception 'Entry unavailable'; end if;
 select * into t from public.tournaments where id=r.tournament_id for update;
 select * into r from public.tournament_registrations where id=p_registration_id for update;
 if not t.entry_enabled or t.status not in ('open','full') or now()>=t.registration_closes_at or now()>=t.starts_at or r.fee_due<>0 or r.status<>'forming' or not exists(select 1 from public.tournament_entries where id=r.entry_id and status='forming') or not exists(select 1 from public.profiles where id=u and account_status='active') then raise exception 'Free entry unavailable'; end if;
 if (select count(*) from public.tournament_registrations where entry_id=r.entry_id and status not in ('rejected','cancelled'))<>t.team_size then raise exception 'Complete your team first'; end if;
 update public.tournament_registrations set status='approved' where id=r.id;
 if (select count(*) from public.tournament_registrations where entry_id=r.entry_id and status='approved')=t.team_size then update public.tournament_entries set status='approved' where id=r.entry_id; end if;
 insert into public.notifications(user_id,title,message,notification_type) values(u,'Free entry confirmed','Check your team status and match schedule.','registration');
end $$;
create or replace function public.nve_admin_save_tournament(p_id uuid,p_config jsonb) returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin(); t public.tournaments%rowtype; idv uuid; fmt public.nve_tournament_format; sizev integer; startv timestamptz; openv timestamptz; closev timestamptz; cap integer; fee numeric; prize numeric; titlev text; entryv boolean; payv boolean;
begin
 fmt:=(p_config->>'format')::public.nve_tournament_format; sizev:=case fmt when 'solo_br' then 1 when 'duo_br' then 2 when 'squad_br' then 4 else (p_config->>'team_size')::integer end;
 startv:=(p_config->>'starts_at')::timestamptz; openv:=(p_config->>'registration_opens_at')::timestamptz; closev:=(p_config->>'registration_closes_at')::timestamptz;
 cap:=(p_config->>'max_entries')::integer; fee:=(p_config->>'entry_fee')::numeric; prize:=coalesce((p_config->>'prize_pool')::numeric,0); titlev:=trim(p_config->>'title');entryv:=coalesce((p_config->>'entry_enabled')::boolean,false);payv:=coalesce((p_config->>'payment_enabled')::boolean,false);
 if titlev is null or length(titlev) not between 3 and 120 or fmt is null or sizev is null or sizev not between 1 and 8 or cap is null or cap not between 1 and 500 or fee is null or fee not between 0 and 100000 or prize not between 0 and 1000000 or openv is null or closev is null or startv is null or not(openv<closev and closev<=startv and startv>now()) or (payv and not entryv) then raise exception 'Invalid tournament settings or times'; end if;
 if p_id is null then
  insert into public.tournaments(title,description,format,team_size,entry_fee,prize_pool,max_entries,registration_opens_at,registration_closes_at,starts_at,status,entry_enabled,payment_enabled,created_by) values(titlev,left(coalesce(p_config->>'description',''),2000),fmt,sizev,fee,prize,cap,openv,closev,startv,'scheduled',entryv,payv,u) returning id into idv;
 else
  select * into t from public.tournaments where id=p_id for update;
  if not found or t.status not in ('draft','scheduled','open','closed','full') or exists(select 1 from public.tournament_entries where tournament_id=p_id) then raise exception 'Only tournaments without entries can be edited'; end if;
  if t.session_number is not null and (startv at time zone 'Asia/Kolkata')::date<>t.event_date then raise exception 'Daily session date cannot be changed'; end if;
  if t.session_number=1 and (startv at time zone 'Asia/Kolkata')::time<>time '17:00' then raise exception 'First daily session must begin at 5 PM IST'; end if;
  update public.tournaments set title=titlev,description=left(coalesce(p_config->>'description',''),2000),format=fmt,team_size=sizev,entry_fee=fee,prize_pool=prize,max_entries=cap,registration_opens_at=openv,registration_closes_at=closev,starts_at=startv,entry_enabled=entryv,payment_enabled=payv,status='scheduled',manually_closed=false where id=p_id returning id into idv;
 end if;
 insert into public.matches(tournament_id,starts_at,registration_cutoff_at) values(idv,startv,closev) on conflict(tournament_id,match_number) do update set starts_at=excluded.starts_at,registration_cutoff_at=excluded.registration_cutoff_at,status='scheduled';
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,entity_id) values(u,'tournament_saved','tournament',idv::text);
 return idv;
end $$;
create or replace function nve_private.schedule_tick() returns void language plpgsql security definer set search_path='' as $$
declare cfg jsonb; d date:=(now() at time zone 'Asia/Kolkata')::date; startv timestamptz; cutoffv timestamptz; i integer; tid uuid; f public.nve_tournament_format; s integer; t record;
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
revoke all on function nve_private.schedule_tick() from public,anon,authenticated;
create or replace function public.nve_admin_schedule(p_config jsonb) returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin(); f public.nve_tournament_format; s integer; cut integer; tm time; cap integer; fee numeric; prize numeric; en boolean; ent boolean; pay boolean;
begin
 f:=(p_config->>'format')::public.nve_tournament_format;s:=case f when 'solo_br' then 1 when 'duo_br' then 2 when 'squad_br' then 4 else (p_config->>'team_size')::integer end;
 cut:=(p_config->>'cutoff_minutes')::integer;tm:=(p_config->>'second_time')::time;cap:=(p_config->>'capacity')::integer;fee:=(p_config->>'fee')::numeric;prize:=coalesce((p_config->>'prize_pool')::numeric,0);
 en:=coalesce((p_config->>'enabled')::boolean,false);ent:=coalesce((p_config->>'entry_enabled')::boolean,false);pay:=coalesce((p_config->>'payment_enabled')::boolean,false);
 if f is null or s is null or s not between 1 and 8 or cut is null or cut not between 1 and 240 or tm is null or tm<=time '17:00' or tm-make_interval(mins=>cut)<=time '17:00' or cap is null or cap not between 1 and 500 or fee is null or fee not between 0 and 100000 or prize not between 0 and 1000000 or (pay and not ent) then raise exception 'Invalid daily schedule'; end if;
 insert into public.platform_settings(key,value,updated_by) values('daily_schedule',jsonb_build_object('enabled',en,'entry_enabled',ent,'payment_enabled',pay,'second_time',tm::text,'cutoff_minutes',cut,'format',f,'team_size',s,'fee',fee,'capacity',cap,'prize_pool',prize),u) on conflict(key) do update set value=excluded.value,updated_by=u,updated_at=now();
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,details) values(u,'schedule_changed','settings',jsonb_build_object('enabled',en,'entry_enabled',ent,'payment_enabled',pay));
 perform nve_private.schedule_tick();
end $$;
create or replace function public.nve_admin_state(p_tournament_id uuid,p_action text) returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin(); t public.tournaments%rowtype; mid uuid; n integer;
begin
 select * into t from public.tournaments where id=p_tournament_id for update;
 if not found then raise exception 'Tournament not found'; end if;
 insert into public.matches(tournament_id,starts_at,registration_cutoff_at) values(t.id,t.starts_at,t.registration_closes_at) on conflict(tournament_id,match_number) do nothing;
 select id into mid from public.matches where tournament_id=t.id and match_number=1;
 if p_action='open' then
  if t.status not in ('scheduled','closed','full') or not t.entry_enabled or t.registration_opens_at is null or t.registration_closes_at is null or now()<t.registration_opens_at or now()>=t.registration_closes_at or now()>=t.starts_at or (t.session_number=2 and not exists(select 1 from public.tournaments a where a.event_date=t.event_date and a.session_number=1 and a.status='completed')) then raise exception 'Cannot open registration'; end if;
  select count(*) into n from public.tournament_entries where tournament_id=t.id and status not in ('cancelled','rejected'); if n>=t.max_entries then raise exception 'Tournament is full';end if;
  update public.tournaments set status='open',manually_closed=false where id=t.id; update public.matches set status='registration_open' where id=mid;
 elsif p_action='close' then
  if t.status not in ('open','full','scheduled') then raise exception 'Cannot close this event';end if;
  update public.tournaments set status='closed',manually_closed=true where id=t.id;update public.matches set status='registration_closed' where id=mid;
 elsif p_action='start' then
  if t.status<>'closed' or now()<t.starts_at then raise exception 'Close registration and wait for match time';end if;
  update public.tournaments set status='in_progress' where id=t.id;update public.matches set status='in_progress' where id=mid;
 elsif p_action='complete' then
  if t.status<>'in_progress' then raise exception 'Start the match first';end if;
  update public.tournaments set status='completed' where id=t.id;update public.matches set status='completed',completed_at=now() where id=mid;
 elsif p_action='cancel' then
  if t.status in ('completed','cancelled','in_progress') then raise exception 'Cannot cancel this event';end if;
  update public.tournaments set status='cancelled',entry_enabled=false,payment_enabled=false,manually_closed=true where id=t.id;update public.matches set status='cancelled' where id=mid;
  update public.tournament_entries set status='cancelled' where tournament_id=t.id;update public.tournament_registrations set status='cancelled' where tournament_id=t.id;
  insert into public.notifications(user_id,title,message,notification_type) select user_id,'Tournament cancelled','Contact NVE for manual review of any payment or refund.','tournament' from public.tournament_registrations where tournament_id=t.id;
 else raise exception 'Unknown action'; end if;
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,entity_id) values(u,'tournament_'||p_action,'tournament',t.id::text);
 if p_action='complete' then perform nve_private.schedule_tick();end if;
end $$;
create or replace function public.nve_admin_publish_room(p_tournament_id uuid,p_room_id text,p_password text) returns integer language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin(); t public.tournaments%rowtype; mid uuid; n integer;
begin
 select * into t from public.tournaments where id=p_tournament_id for update;
 if not found or t.status not in ('closed','in_progress') or length(trim(coalesce(p_room_id,''))) not between 1 and 80 or length(trim(coalesce(p_password,''))) not between 1 and 80 then raise exception 'Close registration and enter valid room credentials';end if;
 select id into mid from public.matches where tournament_id=t.id and match_number=1;
 if mid is null then raise exception 'Match not found';end if;
 insert into public.match_participants(match_id,entry_id)
 select mid,e.id from public.tournament_entries e where e.tournament_id=t.id and e.status='approved' and
 (select count(*) from public.tournament_registrations r join public.profiles p on p.id=r.user_id and p.account_status='active' where r.entry_id=e.id and r.status='approved' and (r.fee_due=0 or exists(select 1 from public.payments pp where pp.registration_id=r.id and pp.status='approved')))=t.team_size on conflict do nothing;
 select count(*) into n from public.match_participants where match_id=mid;
 if n=0 then raise exception 'No approved participants';end if;
 insert into public.match_secrets(match_id,room_id,room_password,published_at,updated_by) values(mid,trim(p_room_id),trim(p_password),now(),u) on conflict(match_id) do update set room_id=excluded.room_id,room_password=excluded.room_password,published_at=now(),updated_by=u,updated_at=now();
 insert into public.notifications(user_id,title,message,notification_type) select r.user_id,'Room details published','Open your tournament entry to retrieve the room ID and password.','match' from public.match_participants mp join public.tournament_registrations r on r.entry_id=mp.entry_id where mp.match_id=mid and r.status='approved';
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,entity_id,details) values(u,'room_published','match',mid::text,jsonb_build_object('entries',n));
 return n;
end $$;
create or replace function public.nve_get_room_details(p_match_id uuid) returns table(room_id text,room_password text) language sql stable security definer set search_path='' as $$
 select s.room_id,s.room_password from public.match_secrets s join public.matches m on m.id=s.match_id join public.tournaments t on t.id=m.tournament_id join public.match_participants mp on mp.match_id=m.id join public.tournament_entries e on e.id=mp.entry_id and e.tournament_id=t.id join public.tournament_registrations r on r.entry_id=e.id join public.profiles p on p.id=r.user_id
 where s.match_id=p_match_id and s.published_at<=now() and t.status in ('closed','in_progress') and p.account_status='active' and r.user_id=auth.uid() and r.status='approved' and e.status='approved' and (r.fee_due=0 or exists(select 1 from public.payments pp where pp.registration_id=r.id and pp.status='approved')) limit 1
$$;
create or replace function public.nve_admin_publish_results(p_tournament_id uuid,p_results jsonb) returns integer language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin(); t public.tournaments%rowtype; mid uuid; n integer; x record; totalprize numeric; pc integer;
begin
 select * into t from public.tournaments where id=p_tournament_id for update;
 if not found or t.status<>'completed' then raise exception 'Complete the match before publishing results';end if;
 select id into mid from public.matches where tournament_id=t.id and match_number=1 and results_published_at is null;
 if mid is null then raise exception 'Results already published or match missing';end if;
 if jsonb_typeof(p_results)<>'array' then raise exception 'Expected results array';end if;
 select count(*) into pc from public.match_participants where match_id=mid;
 n:=jsonb_array_length(p_results);if n<>pc or n=0 then raise exception 'Provide one result per approved match entry';end if;
 select coalesce(sum(q.prize),0) into totalprize from jsonb_to_recordset(p_results) q(entry_id uuid,placement integer,kills integer,placement_points numeric,kill_points numeric,prize numeric);
 if totalprize>t.prize_pool then raise exception 'Prize total exceeds configured prize pool';end if;
 for x in select * from jsonb_to_recordset(p_results) q(entry_id uuid,placement integer,kills integer,placement_points numeric,kill_points numeric,prize numeric) loop
  if x.entry_id is null or x.placement is null or x.placement not between 1 and pc or x.kills is null or x.kills<0 or x.placement_points is null or x.placement_points<0 or x.kill_points is null or x.kill_points<0 or x.prize is null or x.prize<0 or not exists(select 1 from public.match_participants where match_id=mid and entry_id=x.entry_id) then raise exception 'Invalid result or entry';end if;
  insert into public.match_results(match_id,entry_id,placement,kills,placement_points,kill_points,prize_earned,confirmed_by,confirmed_at) values(mid,x.entry_id,x.placement,x.kills,x.placement_points,x.kill_points,x.prize,u,now());
  insert into public.leaderboard_entries(tournament_id,entry_id,matches_played,total_kills,placement_points,kill_points,prize_earned) values(t.id,x.entry_id,1,x.kills,x.placement_points,x.kill_points,x.prize) on conflict(tournament_id,entry_id) do update set matches_played=excluded.matches_played,total_kills=excluded.total_kills,placement_points=excluded.placement_points,kill_points=excluded.kill_points,prize_earned=excluded.prize_earned,updated_at=now();
 end loop;
 update public.matches set results_published_at=now() where id=mid;
 insert into public.notifications(user_id,title,message,notification_type) select r.user_id,'Results published','View your match results and prize allocation in your dashboard.','results' from public.match_participants mp join public.tournament_registrations r on r.entry_id=mp.entry_id where mp.match_id=mid;
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,entity_id,details) values(u,'results_published','match',mid::text,jsonb_build_object('entries',n,'prize_total',totalprize));
 return n;
end $$;
create or replace function public.nve_admin_player_status(p_user_id uuid,p_status text) returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=nve_private.require_admin();begin
 if p_user_id=u or p_status not in ('active','suspended','banned') or exists(select 1 from public.admin_users where user_id=p_user_id and is_active) then raise exception 'Cannot change this account';end if;
 update public.profiles set account_status=p_status where id=p_user_id;if not found then raise exception 'Player not found';end if;
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,entity_id,details) values(u,'player_status_changed','player',p_user_id::text,jsonb_build_object('status',p_status));
end $$;
revoke all on function public.nve_my_entry(uuid),public.nve_confirm_free_entry(uuid),public.nve_admin_save_tournament(uuid,jsonb),public.nve_admin_schedule(jsonb),public.nve_admin_state(uuid,text),public.nve_admin_publish_room(uuid,text,text),public.nve_admin_publish_results(uuid,jsonb),public.nve_admin_player_status(uuid,text),public.nve_get_room_details(uuid) from public,anon,authenticated;
grant execute on function public.nve_my_entry(uuid),public.nve_confirm_free_entry(uuid),public.nve_admin_save_tournament(uuid,jsonb),public.nve_admin_schedule(jsonb),public.nve_admin_state(uuid,text),public.nve_admin_publish_room(uuid,text,text),public.nve_admin_publish_results(uuid,jsonb),public.nve_admin_player_status(uuid,text),public.nve_get_room_details(uuid) to authenticated;
