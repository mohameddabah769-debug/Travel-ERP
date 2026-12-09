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
