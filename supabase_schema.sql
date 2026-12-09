-- Travel ERP: real auth + tenant isolation + role-based RLS
create extension if not exists pgcrypto;

create table if not exists public.tenants (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  role text not null check (role in ('admin','ticketing','umrah','accountant','sales')),
  username text not null,
  full_name text not null,
  role_label text,
  avatar text,
  active boolean not null default true,
  unique (tenant_id, username)
);

create table if not exists public.erp_data (
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  key text not null check (key in ('core','settings','team','bank','accounting','profit')),
  payload jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  updated_by uuid,
  primary key (tenant_id, key)
);

-- helpers (security definer so they can read profiles regardless of RLS)
create or replace function public.my_tenant() returns uuid
language sql stable security definer set search_path = public as
$$ select tenant_id from public.profiles where user_id = auth.uid() and active $$;

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as
$$ select role from public.profiles where user_id = auth.uid() and active $$;

-- who may read / write each key
create or replace function public.can_read_key(k text) returns boolean
language sql stable security definer set search_path = public as $$
  select case k
    when 'core' then my_role() is not null
    when 'settings' then my_role() is not null
    when 'team' then my_role() is not null
    when 'bank' then my_role() = 'admin'
    when 'accounting' then my_role() in ('admin','accountant')
    when 'profit' then my_role() = 'admin'
    else false end
$$;

create or replace function public.can_write_key(k text) returns boolean
language sql stable security definer set search_path = public as $$
  select case k
    when 'core' then my_role() is not null
    when 'settings' then my_role() = 'admin'
    when 'team' then my_role() = 'admin'
    when 'bank' then my_role() = 'admin'
    when 'accounting' then my_role() in ('admin','accountant')
    when 'profit' then my_role() = 'admin'
    else false end
$$;

-- non-admin staff add cost/profit for their own bookings without being able to read it
create or replace function public.merge_profit(patch jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare t uuid := my_tenant();
begin
  if t is null then raise exception 'not allowed'; end if;
  if jsonb_typeof(patch) <> 'object' then raise exception 'bad patch'; end if;
  insert into erp_data(tenant_id,key,payload,updated_by)
  values (t,'profit',patch,auth.uid())
  on conflict (tenant_id,key) do update
    set payload = erp_data.payload || excluded.payload, updated_at = now(), updated_by = auth.uid();
end $$;

alter table public.tenants enable row level security;
alter table public.profiles enable row level security;
alter table public.erp_data enable row level security;

-- lock down: nothing for anon
revoke all on public.tenants, public.profiles, public.erp_data from anon;
revoke all on public.tenants, public.profiles, public.erp_data from authenticated;
grant select on public.tenants to authenticated;
grant select on public.profiles to authenticated;
grant select, insert, update on public.erp_data to authenticated;
revoke all on function public.merge_profit(jsonb) from public, anon;
grant execute on function public.merge_profit(jsonb) to authenticated;
grant execute on function public.my_tenant(), public.my_role(), public.can_read_key(text), public.can_write_key(text) to authenticated;
revoke execute on function public.my_tenant(), public.my_role(), public.can_read_key(text), public.can_write_key(text) from anon, public;

drop policy if exists tenants_read on public.tenants;
create policy tenants_read on public.tenants for select to authenticated using (id = public.my_tenant());

drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select to authenticated
  using (tenant_id = public.my_tenant());

drop policy if exists data_read on public.erp_data;
create policy data_read on public.erp_data for select to authenticated
  using (tenant_id = public.my_tenant() and public.can_read_key(key));

drop policy if exists data_insert on public.erp_data;
create policy data_insert on public.erp_data for insert to authenticated
  with check (tenant_id = public.my_tenant() and public.can_write_key(key));

drop policy if exists data_update on public.erp_data;
create policy data_update on public.erp_data for update to authenticated
  using (tenant_id = public.my_tenant() and public.can_write_key(key))
  with check (tenant_id = public.my_tenant() and public.can_write_key(key));

-- old open table: remove all anonymous access, keep the rows (no deletion)
do $$ begin
  if to_regclass('public.erp_store') is not null then
    execute 'drop policy if exists "Allow Travel ERP Read/Write" on public.erp_store';
    execute 'alter table public.erp_store enable row level security';
    execute 'revoke all on public.erp_store from anon, authenticated';
    begin execute 'alter publication supabase_realtime drop table public.erp_store'; exception when others then null; end;
  end if;
end $$;

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='erp_data') then
    alter publication supabase_realtime add table public.erp_data;
  end if;
end $$;
alter table public.erp_data replica identity full;
-- server-side profit for staff who cannot read cost: cost comes from the admin-only profit key
create or replace function public.calc_profit(p_booking text, p_service text, p_ticket text, p_sell numeric) returns void
language plpgsql security definer set search_path = public as $$
declare t uuid := my_tenant(); pp jsonb; c numeric := 0; entry jsonb;
begin
  if t is null then raise exception 'not allowed'; end if;
  if p_booking is null or p_booking = '' or p_sell is null or p_sell < 0 then raise exception 'bad input'; end if;
  select payload into pp from erp_data where tenant_id = t and key = 'profit';
  pp := coalesce(pp, '{}'::jsonb);
  if coalesce(p_ticket,'') <> '' then c := coalesce((pp->('t:'||p_ticket)->>'netCost')::numeric, 0);
  elsif coalesce(p_service,'') <> '' then c := coalesce((pp->('s:'||p_service)->>'cost')::numeric, 0); end if;
  entry := jsonb_build_object('cost', c, 'profit', p_sell - c);
  insert into erp_data(tenant_id,key,payload,updated_by)
  values (t,'profit',jsonb_build_object('b:'||p_booking, entry),auth.uid())
  on conflict (tenant_id,key) do update
    set payload = erp_data.payload || excluded.payload, updated_at = now(), updated_by = auth.uid();
end $$;
revoke all on function public.calc_profit(text,text,text,numeric) from public, anon;
grant execute on function public.calc_profit(text,text,text,numeric) to authenticated;
create or replace function public.list_cash_accounts() returns jsonb
language plpgsql security definer set search_path = public as $$
declare t uuid := my_tenant(); b jsonb;
begin
  if t is null then raise exception 'not allowed'; end if;
  select payload into b from erp_data where tenant_id=t and key='bank';
  return jsonb_build_object(
    'drawers', coalesce((select jsonb_agg(jsonb_build_object('id',d->>'id','name',d->>'name','cur',d->>'cur')) from jsonb_array_elements(coalesce(b->'cashDrawers','[]'::jsonb)) d),'[]'::jsonb),
    'banks', coalesce((select jsonb_agg(jsonb_build_object('id',d->>'id','name',d->>'name','cur',d->>'cur')) from jsonb_array_elements(coalesce(b->'bankAccounts','[]'::jsonb)) d),'[]'::jsonb));
end $$;

create or replace function public.post_cash_movement(p_name text, p_delta numeric) returns void
language plpgsql security definer set search_path = public as $$
declare t uuid := my_tenant(); b jsonb; arr jsonb; i int; k text; done boolean := false;
begin
  if t is null then raise exception 'not allowed'; end if;
  if p_delta is null or abs(p_delta) > 100000000 then raise exception 'bad amount'; end if;
  select payload into b from erp_data where tenant_id=t and key='bank' for update;
  if b is null then raise exception 'no treasury'; end if;
  foreach k in array array['cashDrawers','bankAccounts'] loop
    exit when done;
    arr := coalesce(b->k,'[]'::jsonb);
    for i in 0..jsonb_array_length(arr)-1 loop
      if arr->i->>'name' = p_name then
        arr := jsonb_set(arr, array[i::text,'bal'], to_jsonb(coalesce((arr->i->>'bal')::numeric,0)+p_delta));
        b := jsonb_set(b, array[k], arr); done := true; exit;
      end if;
    end loop;
  end loop;
  if not done then raise exception 'account not found'; end if;
  update erp_data set payload=b, updated_at=now(), updated_by=auth.uid() where tenant_id=t and key='bank';
end $$;

create or replace function public.admin_create_user(p_username text, p_full_name text, p_role text, p_password text, p_role_label text default null) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare t uuid := my_tenant(); uid uuid := gen_random_uuid(); em text; u text := lower(trim(p_username));
begin
  if t is null or my_role() <> 'admin' then raise exception 'admin only'; end if;
  if u !~ '^[a-z0-9._-]{3,30}$' then raise exception 'bad username'; end if;
  if length(coalesce(p_password,'')) < 8 then raise exception 'password too short'; end if;
  if p_role not in ('admin','ticketing','umrah','accountant','sales') then raise exception 'bad role'; end if;
  if exists (select 1 from profiles where tenant_id=t and username=u) then raise exception 'username exists'; end if;
  em := u || '@erp.alharamain.app';
  if exists (select 1 from auth.users where email=em) then raise exception 'username exists'; end if;
  insert into auth.users(instance_id,id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at,confirmation_token,recovery_token,email_change,email_change_token_new)
  values ('00000000-0000-0000-0000-000000000000',uid,'authenticated','authenticated',em,crypt(p_password,gen_salt('bf')),now(),'{"provider":"email","providers":["email"]}','{"email_verified":true}',now(),now(),'','','','');
  insert into auth.identities(id,user_id,provider,provider_id,identity_data,last_sign_in_at,created_at,updated_at)
  values (gen_random_uuid(),uid,'email',uid::text,jsonb_build_object('sub',uid::text,'email',em,'email_verified',false,'phone_verified',false),now(),now(),now());
  insert into profiles(user_id,tenant_id,role,username,full_name,role_label,active) values (uid,t,p_role,u,p_full_name,p_role_label,true);
  return uid;
end $$;

create or replace function public.admin_update_user(p_username text, p_active boolean, p_role text default null, p_password text default null) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare t uuid := my_tenant(); pr profiles%rowtype;
begin
  if t is null or my_role() <> 'admin' then raise exception 'admin only'; end if;
  select * into pr from profiles where tenant_id=t and username=lower(p_username);
  if not found then raise exception 'user not found'; end if;
  if pr.user_id = auth.uid() and (p_active = false or (p_role is not null and p_role <> 'admin')) then raise exception 'cannot demote yourself'; end if;
  if p_role is not null and p_role not in ('admin','ticketing','umrah','accountant','sales') then raise exception 'bad role'; end if;
  update profiles set active=coalesce(p_active,active), role=coalesce(p_role,role) where user_id=pr.user_id;
  if p_password is not null and p_password <> '' then
    if length(p_password) < 8 then raise exception 'password too short'; end if;
    update auth.users set encrypted_password=crypt(p_password,gen_salt('bf')), updated_at=now() where id=pr.user_id;
  end if;
end $$;

revoke all on function public.list_cash_accounts(), public.post_cash_movement(text,numeric), public.admin_create_user(text,text,text,text,text), public.admin_update_user(text,boolean,text,text) from public, anon;
grant execute on function public.list_cash_accounts(), public.post_cash_movement(text,numeric), public.admin_create_user(text,text,text,text,text), public.admin_update_user(text,boolean,text,text) to authenticated;
