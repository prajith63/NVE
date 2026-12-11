
alter table public.tournaments add column if not exists entry_enabled boolean not null default false, add column if not exists payment_enabled boolean not null default false, add column if not exists prize_pool numeric(10,2) not null default 0 check(prize_pool>=0);
alter table public.tournament_registrations add column if not exists fee_due numeric(10,2) not null default 49 check(fee_due>=0);
-- Stop the legacy entry RPC from bypassing the new explicit launch gate.
revoke execute on function public.nve_create_entry(uuid,text) from authenticated,anon,public;

create or replace function public.nve_reserve_entry(p_tournament_id uuid,p_team_name text default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); t public.tournaments%rowtype; e uuid; r uuid; s integer; n integer;
begin
 if u is null or not exists(select 1 from public.profiles p where p.id=u and p.account_status='active' and length(trim(p.full_name))>0 and length(trim(p.free_fire_ign))>0 and p.free_fire_uid ~ '^[0-9]+$') then raise exception 'Complete an active Free Fire profile first'; end if;
 select * into t from public.tournaments where id=p_tournament_id for update;
 if not found or not t.entry_enabled or t.status<>'open' or t.registration_opens_at is null or t.registration_closes_at is null or now()<t.registration_opens_at or now()>=t.registration_closes_at or now()>=t.starts_at then raise exception 'Registration is not open'; end if;
 if exists(select 1 from public.tournament_registrations where tournament_id=t.id and user_id=u) then raise exception 'You already have an entry for this tournament'; end if;
 if t.team_size>1 and (p_team_name is null or length(trim(p_team_name)) not between 2 and 50) then raise exception 'Enter a team name (2–50 characters)'; end if;
 select count(*) into n from public.tournament_entries where tournament_id=t.id and status not in ('rejected','cancelled');
 if n>=t.max_entries then raise exception 'Tournament is full'; end if;
 select min(g.i) into s from generate_series(1,t.max_entries) as g(i) where not exists(select 1 from public.tournament_entries x where x.tournament_id=t.id and x.slot_number=g.i and x.status not in ('rejected','cancelled'));
 insert into public.tournament_entries(tournament_id,captain_user_id,team_name,slot_number) values(t.id,u,case when t.team_size>1 then trim(p_team_name) else null end,s) returning id into e;
 insert into public.tournament_registrations(tournament_id,entry_id,user_id,player_role,fee_due) values(t.id,e,u,'captain',t.entry_fee) returning id into r;
 if n+1>=t.max_entries then update public.tournaments set status='full' where id=t.id; end if;
 insert into public.notifications(user_id,title,message,notification_type) values(u,'Entry reserved','Your entry is reserved, subject to payment verification and team completion.','registration');
 return r;
end $$;
create or replace function public.nve_invite_player(p_registration_id uuid,p_email text)
returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); r public.tournament_registrations%rowtype; t public.tournaments%rowtype; target uuid; i uuid;
begin
 select * into r from public.tournament_registrations where id=p_registration_id and user_id=u and player_role='captain';
 if not found then raise exception 'Captain access required'; end if;
 select * into t from public.tournaments where id=r.tournament_id for update;
 if not t.entry_enabled or t.status not in ('open','full') or now()>=t.registration_closes_at or now()>=t.starts_at or not exists(select 1 from public.tournament_entries where id=r.entry_id and status='forming') then raise exception 'Team changes are closed'; end if;
 if t.team_size<=1 then raise exception 'Solo entries cannot invite players'; end if;
 select id into target from auth.users where lower(email)=lower(trim(p_email)) and email_confirmed_at is not null limit 1;
 if target is null or target=u or exists(select 1 from public.tournament_registrations where tournament_id=t.id and user_id=target) then raise exception 'Invite unavailable; use a verified email of a player not already entered'; end if;
 if (select count(*) from public.tournament_registrations where entry_id=r.entry_id)>=t.team_size then raise exception 'Team is full'; end if;
 if exists(select 1 from public.team_invitations where entry_id=r.entry_id and invited_user_id=target and status='pending' and expires_at>now()) then raise exception 'Invitation already pending'; end if;
 insert into public.team_invitations(tournament_id,entry_id,invited_by,invited_user_id,token_hash,expires_at) values(t.id,r.entry_id,u,target,gen_random_uuid()::text,least(now()+interval '24 hours',t.registration_closes_at)) returning id into i;
 insert into public.notifications(user_id,title,message,notification_type) values(target,'Team invitation','Open your tournament entry page to accept your invitation.','team');
 return i;
end $$;
create or replace function public.nve_accept_invitation(p_invitation_id uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); i public.team_invitations%rowtype; t public.tournaments%rowtype; r uuid; f numeric;
begin
 if u is null or not exists(select 1 from public.profiles p where p.id=u and p.account_status='active' and length(trim(p.full_name))>0 and length(trim(p.free_fire_ign))>0 and p.free_fire_uid ~ '^[0-9]+$') then raise exception 'Complete your Free Fire profile first'; end if;
 select * into i from public.team_invitations where id=p_invitation_id and invited_user_id=u;
 if not found then raise exception 'Invitation unavailable'; end if;
 select * into t from public.tournaments where id=i.tournament_id for update;
 select * into i from public.team_invitations where id=p_invitation_id for update;
 if i.status<>'pending' or i.expires_at<=now() or not t.entry_enabled or t.status not in ('open','full') or now()>=t.registration_closes_at or now()>=t.starts_at or not exists(select 1 from public.tournament_entries where id=i.entry_id and status='forming') then raise exception 'Invitation expired or registration closed'; end if;
 if exists(select 1 from public.tournament_registrations where tournament_id=t.id and user_id=u) then raise exception 'You are already registered'; end if;
 if (select count(*) from public.tournament_registrations where entry_id=i.entry_id)>=t.team_size then raise exception 'Team is full'; end if;
 select fee_due into f from public.tournament_registrations where entry_id=i.entry_id and player_role='captain';
 insert into public.tournament_registrations(tournament_id,entry_id,user_id,player_role,fee_due) values(t.id,i.entry_id,u,'member',f) returning id into r;
 update public.team_invitations set status='accepted' where id=i.id;
 return r;
end $$;
create or replace function public.nve_submit_payment(p_registration_id uuid,p_utr text,p_path text)
returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); r public.tournament_registrations%rowtype; t public.tournaments%rowtype; pid uuid; norm text;
begin
 select * into r from public.tournament_registrations where id=p_registration_id and user_id=u;
 if not found or u is null then raise exception 'Registration not found'; end if;
 select * into t from public.tournaments where id=r.tournament_id for update;
 select * into r from public.tournament_registrations where id=p_registration_id for update;
 if not t.entry_enabled or not t.payment_enabled or t.status not in ('open','full') or now()>=t.registration_closes_at or now()>=t.starts_at or r.status<>'forming' or not exists(select 1 from public.tournament_entries where id=r.entry_id and status='forming') then raise exception 'Payment submission is not available'; end if;
 if not exists(select 1 from public.profiles where id=u and account_status='active') then raise exception 'Account inactive'; end if;
 if (select count(*) from public.tournament_registrations where entry_id=r.entry_id and status not in ('rejected','cancelled'))<>t.team_size then raise exception 'Complete your team before paying'; end if;
 norm:=upper(regexp_replace(trim(p_utr),'[[:space:]]','','g'));
 if norm !~ '^[A-Z0-9]{6,40}$' then raise exception 'Enter a valid transaction reference'; end if;
 if p_path not like u::text||'/'||r.id::text||'/%' or not exists(select 1 from storage.objects where bucket_id='payment-proofs' and name=p_path) then raise exception 'Payment proof missing'; end if;
 insert into public.payments(registration_id,user_id,amount,utr,screenshot_path) values(r.id,u,r.fee_due,norm,p_path) returning id into pid;
 update public.tournament_registrations set status='pending_review' where id=r.id;
 if not exists(select 1 from public.tournament_registrations where entry_id=r.entry_id and status='forming') then update public.tournament_entries set status='pending_review' where id=r.entry_id; end if;
 insert into public.notifications(user_id,title,message,notification_type) values(u,'Payment proof received','Your payment is pending manual review. This is not a confirmation.','payment');
 return pid;
exception when unique_violation then raise exception 'Payment already submitted or transaction reference already used';
end $$;
create or replace function public.nve_review_payment(p_payment_id uuid,p_approve boolean,p_note text default '')
returns void language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); p public.payments%rowtype; r public.tournament_registrations%rowtype; t public.tournaments%rowtype;
begin
 if u is null or not nve_private.nve_is_admin() then raise exception 'Admin access required'; end if;
 select * into p from public.payments where id=p_payment_id;
 if not found then raise exception 'Payment not found'; end if;
 select * into r from public.tournament_registrations where id=p.registration_id;
 select * into t from public.tournaments where id=r.tournament_id for update;
 select * into p from public.payments where id=p_payment_id for update;
 if p.status<>'pending_review' or not exists(select 1 from public.tournament_entries where id=r.entry_id and status in ('forming','pending_review')) then raise exception 'Payment or entry is no longer reviewable'; end if;
 update public.payments set status=case when p_approve then 'approved'::public.nve_payment_status else 'rejected'::public.nve_payment_status end,reviewed_by=u,reviewed_at=now(),review_note=left(coalesce(p_note,''),500) where id=p.id;
 update public.tournament_registrations set status=case when p_approve then 'approved'::public.nve_entry_status else 'rejected'::public.nve_entry_status end where id=r.id;
 if not p_approve then update public.tournament_entries set status='rejected' where id=r.entry_id;
 elsif (select count(*) from public.tournament_registrations where entry_id=r.entry_id and status='approved')=t.team_size then update public.tournament_entries set status='approved' where id=r.entry_id; end if;
 insert into public.notifications(user_id,title,message,notification_type) values(r.user_id,case when p_approve then 'Payment approved' else 'Payment rejected' end,coalesce(nullif(left(p_note,500),''),'Check your dashboard for entry status.'),'payment');
 insert into public.admin_audit_logs(actor_user_id,action,entity_type,entity_id,details) values(u,case when p_approve then 'payment_approved' else 'payment_rejected' end,'payment',p.id::text,jsonb_build_object('note',left(coalesce(p_note,''),500)));
end $$;
revoke all on function public.nve_reserve_entry(uuid,text),public.nve_invite_player(uuid,text),public.nve_accept_invitation(uuid),public.nve_submit_payment(uuid,text,text),public.nve_review_payment(uuid,boolean,text) from public,anon,authenticated;
grant execute on function public.nve_reserve_entry(uuid,text),public.nve_invite_player(uuid,text),public.nve_accept_invitation(uuid),public.nve_submit_payment(uuid,text,text),public.nve_review_payment(uuid,boolean,text) to authenticated;
-- Tighten screenshot uploads to the owner's actual registration, only while payment is enabled.
drop policy if exists "nve proof own folder upload" on storage.objects;
create policy "nve proof registration upload" on storage.objects for insert to authenticated with check(
 bucket_id='payment-proofs' and (storage.foldername(name))[1]=auth.uid()::text
 and exists(select 1 from public.tournament_registrations r join public.tournaments t on t.id=r.tournament_id where r.user_id=auth.uid() and r.id::text=(storage.foldername(name))[2] and r.status='forming' and t.entry_enabled and t.payment_enabled and t.status in ('open','full') and now()<t.registration_closes_at)
);
