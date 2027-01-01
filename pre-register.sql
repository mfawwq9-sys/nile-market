-- =====================================================================
-- نيل ماركت — التسجيل المسبق للتجار (أوائل 50 محل، أول شهر مجاناً)
-- يلصق في: Supabase Dashboard → SQL Editor → New query → Run
-- يُشغَّل بعد schema.sql الأساسي (بيستفيد من جدول profiles لصلاحية المالك،
-- ولو ما موجود لسه بيشتغل بدونو وبيبقى الوصول للبيانات من لوحة Supabase بس).
-- لا يحتوي أي أسرار. الصفحة بتستخدم المفتاح العام (anon) فقط،
-- وكل الحماية هنا في قاعدة البيانات:
--   * سقف 50 محل مقفول خادمياً بدالة ذرية + قفل استشاري،
--     الإدخال رقم 51 بيترفض حتى لو اتلاعب بالصفحة أو اتبعت طلب مباشر.
--   * منع تكرار نفس رقم الواتساب.
--   * ما في قراءة عامة لبيانات الناس: العدّاد العام بيرجع أرقام بس.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1) جدول التسجيل المسبق (منفصل عن حسابات التجار الكاملة)
--    الحالة: pre_registered سجل مسبقاً / invited اتبعتت ليهو دعوة الإطلاق
--            converted سجل في التطبيق واتحول لطلب محل / rejected مرفوض
--    عند الإطلاق: التاجر يسجل في التطبيق بنفس رقم الواتساب،
--    فتتعبأ بيانات محلو من هنا وتتحول لطلب محل قيد اعتماد المالك،
--    والشهر المجاني يتفعل بعد الاعتماد (ما قبلو).
-- ---------------------------------------------------------------------
create table if not exists public.pre_registrations (
  id             uuid primary key default gen_random_uuid(),
  priority       integer not null unique check (priority between 1 and 50),
  shop_name      text not null check (char_length(trim(shop_name)) between 2 and 80),
  owner_name     text not null check (char_length(trim(owner_name)) between 2 and 80),
  -- صيغة حفظ الرقم موحدة: 0xxxxxxxxx (10 أرقام، الرقم التاني 1-9: 09 زين/أريبا، 01 سوداني وغيرها)
  whatsapp       text not null unique check (whatsapp ~ '^0[1-9][0-9]{8}$'),
  state          text not null check (state in (
                   'الخرطوم','الجزيرة','البحر الأحمر','كسلا','القضارف','سنار',
                   'النيل الأزرق','النيل الأبيض','شمال كردفان','جنوب كردفان',
                   'غرب كردفان','شمال دارفور','جنوب دارفور','غرب دارفور',
                   'شرق دارفور','وسط دارفور','نهر النيل','الشمالية')),
  city           text not null check (char_length(trim(city)) between 1 and 60),
  category       text not null check (category in (
                   'phones','electronics','appliances','fashion','kids','shoes','perfume',
                   'beauty','pharmacy','grocery','bakery','meat','produce',
                   'furniture','homeware','hardware','stationery','toys','sports',
                   'auto','agriculture','jewelry','accessories','gifts','other')),
  products_range text check (products_range in ('1-10','11-30','31-100','100+')),
  consent        boolean not null check (consent = true),
  status         text not null default 'pre_registered'
                 check (status in ('pre_registered','invited','converted','rejected')),
  free_month     boolean not null default true,
  invited_at     timestamptz,
  converted_at   timestamptz,
  converted_shop_id uuid,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create index if not exists pre_registrations_status_idx
  on public.pre_registrations (status, priority);

-- تحديث القيود لو الجدول موجود من قبل (فئات موسعة + أرقام 01/09):
alter table public.pre_registrations drop constraint if exists pre_registrations_whatsapp_check;
alter table public.pre_registrations add constraint pre_registrations_whatsapp_check
  check (whatsapp ~ '^0[1-9][0-9]{8}$');
alter table public.pre_registrations drop constraint if exists pre_registrations_category_check;
alter table public.pre_registrations add constraint pre_registrations_category_check
  check (category in ('phones','electronics','appliances','fashion','kids','shoes','perfume',
                   'beauty','pharmacy','grocery','bakery','meat','produce',
                   'furniture','homeware','hardware','stationery','toys','sports',
                   'auto','agriculture','jewelry','accessories','gifts','other'));

-- ---------------------------------------------------------------------
-- 2) RLS: مقفول تماماً على العامة. لا قراءة ولا إدخال مباشر من الصفحة،
--    الدخول الوحيد عبر الدالتين تحت (security definer).
--    المالك (profiles.role = 'owner') يقدر يقرأ ويدير لو الجدول موجود.
-- ---------------------------------------------------------------------
alter table public.pre_registrations enable row level security;

do $$
begin
  if exists (select 1 from information_schema.tables
             where table_schema = 'public' and table_name = 'profiles') then
    execute 'drop policy if exists pre_reg_owner_all on public.pre_registrations';
    execute $p$
      create policy pre_reg_owner_all on public.pre_registrations
        for all to authenticated
        using (exists (select 1 from public.profiles
                       where id = auth.uid() and role = 'owner'))
        with check (exists (select 1 from public.profiles
                            where id = auth.uid() and role = 'owner'))
    $p$;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 3) العدّاد العام الآمن: أرقام بس، ما بيكشف أي بيانات شخصية.
-- ---------------------------------------------------------------------
create or replace function public.pre_register_count()
returns jsonb
language sql
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'cap', 50,
    'taken', count(*)::int,
    'remaining', greatest(0, 50 - count(*))::int,
    'open', count(*) < 50
  )
  from public.pre_registrations
  where status <> 'rejected';
$$;

-- ---------------------------------------------------------------------
-- 4) دالة التسجيل الذرية: القفل والسقف والتكرار كلهم هنا في الخادم.
--    بترجع jsonb: {ok:true, priority:N} أو {ok:false, error:'full'|'duplicate'|...}
-- ---------------------------------------------------------------------
create or replace function public.pre_register_trader(
  p_shop_name text,
  p_owner_name text,
  p_whatsapp text,
  p_state text,
  p_city text,
  p_category text,
  p_products_range text default null,
  p_consent boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_phone text;
  v_taken integer;
  v_priority integer;
begin
  -- تطبيع الرقم لصيغة الحفظ الموحدة 0xxxxxxxxx:
  -- نقبل +249 كاملة، أو 10 أرقام بالصفر، أو 9 أرقام من غير صفر (الخانة فيها +249 ثابت).
  v_phone := regexp_replace(coalesce(p_whatsapp, ''), '[^0-9]', '', 'g');
  if v_phone like '249%' and length(v_phone) = 12 then
    v_phone := '0' || substr(v_phone, 4);
  elsif length(v_phone) = 9 and v_phone ~ '^[1-9]' then
    v_phone := '0' || v_phone;
  end if;

  if v_phone !~ '^0[1-9][0-9]{8}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_phone');
  end if;
  if coalesce(p_consent, false) is not true then
    return jsonb_build_object('ok', false, 'error', 'no_consent');
  end if;
  if char_length(trim(coalesce(p_shop_name, ''))) < 2
     or char_length(trim(coalesce(p_owner_name, ''))) < 2
     or char_length(trim(coalesce(p_city, ''))) < 1 then
    return jsonb_build_object('ok', false, 'error', 'invalid_fields');
  end if;

  -- قفل ذري: تسجيلين في نفس اللحظة بيتموا واحد ورا التاني،
  -- فمستحيل يعدي السقف أو يتكرر رقم الأولوية.
  perform pg_advisory_xact_lock(hashtext('nile_market_pre_register'));

  if exists (select 1 from public.pre_registrations where whatsapp = v_phone) then
    return jsonb_build_object('ok', false, 'error', 'duplicate');
  end if;

  select count(*) into v_taken
  from public.pre_registrations
  where status <> 'rejected';

  if v_taken >= 50 then
    return jsonb_build_object('ok', false, 'error', 'full');
  end if;

  v_priority := v_taken + 1;

  insert into public.pre_registrations
    (priority, shop_name, owner_name, whatsapp, state, city,
     category, products_range, consent)
  values
    (v_priority, trim(p_shop_name), trim(p_owner_name), v_phone,
     p_state, trim(p_city), p_category,
     nullif(p_products_range, ''), true);

  return jsonb_build_object('ok', true, 'priority', v_priority,
                            'remaining', 50 - v_priority);
exception
  when unique_violation then
    -- سباق نادر على الرقم أو الأولوية: نرجع سبب مفهوم بدل خطأ خام
    if exists (select 1 from public.pre_registrations where whatsapp = v_phone) then
      return jsonb_build_object('ok', false, 'error', 'duplicate');
    end if;
    return jsonb_build_object('ok', false, 'error', 'full');
  when check_violation then
    return jsonb_build_object('ok', false, 'error', 'invalid_fields');
end;
$$;

-- ---------------------------------------------------------------------
-- 5) الصلاحيات: العامة (anon) تقدر تنادي الدالتين بس،
--    وما عندها أي وصول مباشر للجدول.
-- ---------------------------------------------------------------------
revoke all on public.pre_registrations from anon, authenticated;
revoke all on function public.pre_register_count() from public;
revoke all on function public.pre_register_trader(text,text,text,text,text,text,text,boolean) from public;
grant execute on function public.pre_register_count() to anon, authenticated;
grant execute on function public.pre_register_trader(text,text,text,text,text,text,text,boolean) to anon, authenticated;

-- =====================================================================
-- تحقق سريع بعد التشغيل (اختياري، شغّل الأسطر دي براها):
--   select public.pre_register_count();
--   -- المفروض: {"cap": 50, "taken": 0, "remaining": 50, "open": true}
-- =====================================================================
