-- ============================================================
-- Travel ERP — سجل الحذف والتعديلات (admin-only) + تريجر الحماية v3
-- ============================================================

-- أعمدة جديدة: نوع العملية، تفاصيل التغيير، الجهاز
alter table public.erp_deletions add column if not exists action text not null default 'delete';
alter table public.erp_deletions add column if not exists changes jsonb;
alter table public.erp_deletions add column if not exists device text;

-- اسم مقروء للسجل (يستخدمه الحذف والتعديل)
create or replace function public.erp_record_label(f text, rec jsonb)
returns text language sql immutable as $$
  select case f
    when 'bookings' then 'حجز ' || coalesce(rec->>'pnr','') || ' — ' || coalesce(rec->>'client','') || ' — ' || coalesce(rec->>'sell','0') || ' ' || coalesce(rec->>'currency','')
    when 'vouchers' then 'سند ' || coalesce(rec->>'no','') || ' — ' || coalesce(rec->>'party','') || ' — ' || coalesce(rec->>'amount','0') || ' ' || coalesce(rec->>'currency','')
    when 'ticketInventory' then 'تذكرة ' || coalesce(rec->>'ticketNumber','') || ' — ' || coalesce(rec->>'airline', rec->>'supplier','')
    when 'retailCustomers' then 'عميل أفراد ' || coalesce(rec->>'name','')
    when 'companies' then 'شركة ' || coalesce(rec->>'name','')
    when 'suppliers' then 'مورد ' || coalesce(rec->>'name','')
    when 'expenses' then 'مصروف ' || coalesce(rec->>'category','') || ' — ' || coalesce(rec->>'amount','0')
    when 'currentAccountLedger' then 'قيد كشف ' || coalesce(rec->>'docType','') || ' — ' || coalesce(rec->>'docRef','')
    when 'umrahGroups' then 'مجموعة عمرة ' || coalesce(rec->>'name','')
    when 'staff' then 'موظف ' || coalesce(rec->>'name', rec->>'username','')
    when 'bankAccounts' then 'حساب بنكي ' || coalesce(rec->>'name','')
    when 'cashDrawers' then 'خزينة ' || coalesce(rec->>'name','')
    when 'services' then 'خدمة ' || coalesce(rec->>'name','')
    when 'currencies' then 'عملة ' || coalesce(rec->>'code', rec->>'name','')
    when 'chartOfAccounts' then 'بند محاسبي ' || coalesce(rec->>'name','')
    else f || ' — ' || coalesce(rec->>'name', rec->>'id','')
  end
$$;

create or replace function public.erp_data_guard_delete()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare
  v_role text;
  v_name text;
  v_allow boolean := false;
  v_fields text[];
  f text;
  v_old_ids text[];
  v_new_ids text[];
  v_removed text[];
  v_tomb_added int;
  rec jsonb;
  v_old_rec jsonb;
  v_new_rec jsonb;
  v_label text;
  v_device text;
  v_changes jsonb;
begin
  if tg_op <> 'UPDATE' then return new; end if;
  if old.payload is not distinct from new.payload then return new; end if;

  -- أي تنفيذ من غير مستخدم تطبيق (SQL editor / service_role / صيانة) يعدي
  if auth.uid() is null then return new; end if;

  -- الجهاز: من هيدر الطلب بس (مفيش IP ولا تتبع زيادة)
  begin
    v_device := coalesce((current_setting('request.headers', true))::jsonb->>'user-agent', '');
  exception when others then
    v_device := '';
  end;

  select role, coalesce(full_name, username, '') into v_role, v_name
    from public.profiles where user_id = auth.uid() limit 1;
  if v_role is null then
    raise exception 'الحذف مرفوض: مفيش حساب معروف للمستخدم' using errcode = '42501';
  end if;

  if v_role <> 'admin' then
    select coalesce((perms->>'del')::boolean, false) into v_allow
      from public.role_perms where tenant_id = new.tenant_id and role = v_role;
    v_allow := coalesce(v_allow, false);
  else
    v_allow := true;
  end if;

  v_fields := case new.key
    when 'core' then array['bookings','suppliers','services','companies','retailCustomers','ticketInventory','currentAccountLedger','currencies','umrahGroups','vouchers']
    when 'accounting' then array['expenses','chartOfAccounts']
    when 'team' then array['staff']
    when 'bank' then array['bankAccounts','cashDrawers']
    else array[]::text[]
  end;

  foreach f in array v_fields loop
    if old.payload ? f then
      select array_agg(x->>'id') into v_old_ids
        from jsonb_array_elements(coalesce(old.payload->f, '[]'::jsonb)) x
       where x->>'id' is not null;
      select array_agg(x->>'id') into v_new_ids
        from jsonb_array_elements(coalesce(new.payload->f, '[]'::jsonb)) x
       where x->>'id' is not null;

      if v_old_ids is not null then
        v_removed := array((select unnest(v_old_ids) except select unnest(coalesce(v_new_ids, array[]::text[]))));

        if v_removed is not null then
          -- تسجيل كل سجل محذوف قبل أي رفض (لو اترفض الاتنين بيترجعوا مع بعض)
          for rec in select x from jsonb_array_elements(coalesce(old.payload->f,'[]'::jsonb)) x
                      where x->>'id' = any(v_removed) loop
            insert into public.erp_deletions (tenant_id, field, record_id, label, snapshot, action, device, deleted_by, deleted_by_name)
            values (new.tenant_id, f, rec->>'id', public.erp_record_label(f, rec), rec, 'delete', v_device, auth.uid(), v_name);
          end loop;

          if not v_allow then
            raise exception 'الحذف من صلاحية المدير فقط (% سجل من %)', coalesce(array_length(v_removed,1),0), f using errcode = '42501';
          end if;
        end if;
      end if;

      -- التعديلات: نفس السجل موجود قبل وبعد بقيم مختلفة
      for rec in
        select jsonb_build_object('o', o.x, 'n', n.x)
          from jsonb_array_elements(coalesce(new.payload->f,'[]'::jsonb)) n(x)
          join jsonb_array_elements(coalesce(old.payload->f,'[]'::jsonb)) o(x)
            on coalesce(o.x->>'id','') = coalesce(n.x->>'id','')
         where coalesce(o.x->>'id','') <> ''
           and o.x is distinct from n.x
      loop
        v_old_rec := rec->'o';
        v_new_rec := rec->'n';
        select jsonb_object_agg(keys.kk, jsonb_build_object('from', v_old_rec->keys.kk, 'to', v_new_rec->keys.kk))
          into v_changes
          from (select jsonb_object_keys(v_old_rec) as kk union select jsonb_object_keys(v_new_rec) as kk) keys
         where keys.kk <> 'id' and left(keys.kk, 1) <> '_'
           and (v_old_rec->keys.kk) is distinct from (v_new_rec->keys.kk);

        if v_changes is not null then
          insert into public.erp_deletions (tenant_id, field, record_id, label, snapshot, changes, action, device, deleted_by, deleted_by_name)
          values (new.tenant_id, f, v_new_rec->>'id', public.erp_record_label(f, v_new_rec), v_new_rec, v_changes, 'edit', v_device, auth.uid(), v_name);
        end if;
      end loop;
    end if;
  end loop;

  -- شواهد الحذف: ممنوع دور يضيف شاهد حذف جديد من غير الصلاحية
  if (new.payload->'tombstones' is not null) and (not v_allow) then
    select count(*) into v_tomb_added
      from (
        select jsonb_object_keys(new.payload->'tombstones')
        except
        select jsonb_object_keys(coalesce(old.payload->'tombstones', '{}'::jsonb))
      ) k;
    if coalesce(v_tomb_added, 0) > 0 then
      raise exception 'تسجيل حذف من صلاحية المدير فقط' using errcode = '42501';
    end if;
  end if;

  return new;
end $$;
