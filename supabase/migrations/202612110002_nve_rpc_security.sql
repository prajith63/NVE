revoke execute on function public.nve_create_entry(uuid,text), public.nve_get_room_details(uuid) from anon;
alter function public.nve_touch_updated_at() set search_path = '';
