-- =====================================================================
-- PRÁVA SPRÁVCŮ — ZÁMEK V DATABÁZI (krok 3, 1. část; 30. 11. 2026)
--
-- PROČ: omezenému správci (profiles.prava_spravce) zatím sekce schovávala jen
-- aplikace. Databáze znala jen „je správce / není". Tenhle skript naučí databázi
-- práva po sekcích, takže omezený správce se k datům sekce, kterou nemá, nedostane
-- ani mimo aplikaci.
--
-- JAK: stávající pravidla zůstávají BEZE ZMĚNY. Ke každé tabulce docházky se
-- přidá doplňkové ZÚŽENÍ (restrictive policy) — platí jen pro omezeného správce:
--   • pracovník, OSVČ, plný správce (majitel, kancelář), CRM, server → zúžení vždy
--     propustí, nic se pro ně nemění,
--   • omezený správce → u čtení musí mít sekci aspoň „prohlíží", u zápisu „upravuje".
-- Navíc: úpravy cizích profilů podle sloupců (hodinovka jen s Provizemi apod.),
-- peníze v docházce dne jen s Provizemi,
-- sdílené značky (doc_alert_dismissals) podle druhu, nahrávání souborů podle úschovny.
--
-- CO TO NEDĚLÁ: nemaže data, nemění stávající pravidla, netýká se tabulek CRM
-- (leads, agentury, clients, orders…). Dvoufázové ověření v databázi je až 2. část.
-- Dokud nikdo nemá omezená práva, nezmění se v provozu vůbec nic.
-- Spustit se dá klidně víckrát. Kdyby později přibyla nová tabulka ze seznamu,
-- stačí tenhle skript pustit znovu.
-- Jak spustit: Supabase → SQL Editor → vložit celé → Run.
-- =====================================================================

begin;
set local lock_timeout = '5s';

do $pojistka$
begin
  if to_regclass('public.profiles') is null then
    raise exception 'Tabulka profiles neexistuje. Nic se nezměnilo.';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'profiles' and column_name = 'prava_spravce') then
    raise exception 'Chybí sloupec profiles.prava_spravce — nejdřív spusťte supabase-migrace-prava-spravcu.sql. Nic se nezměnilo.';
  end if;
end $pojistka$;

-- Smí přihlášený v některé z daných sekcí číst (p_zapis = false) / zapisovat (true)?
-- Kdo není správce, nebo je plný správce (prava_spravce prázdné), smí vždy — zúžení
-- se ho netýká. SECURITY DEFINER: čte profil bez pravidel tabulky (jinak rekurze).
create or replace function public.smi_sekce(p_sekce text[], p_zapis boolean)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((
    select case
      when p.role is distinct from 'admin' then true
      when p.prava_spravce is null then true
      else exists (
        select 1 from unnest(p_sekce) s
         where (p.prava_spravce ->> s) = 'u'
            or (not p_zapis and (p.prava_spravce ->> s) = 'c'))
    end
    from public.profiles p
    where p.id = auth.uid()
  ), true)
$$;
revoke all on function public.smi_sekce(text[], boolean) from public, anon;
grant execute on function public.smi_sekce(text[], boolean) to authenticated;

-- Sdílené značky (doc_alert_dismissals): komu patří, se pozná podle začátku klíče
-- (stejně jako v aplikaci, pravaSekceZnacky).
create or replace function public.smi_znacka(p_klic text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.smi_sekce(
    case
      when p_klic like 'preg|%' then array['cekajici-registrace']
      when p_klic like 'fakt-%' then array['faktury-archiv']
      when p_klic like 'mmi|%' then array['plan-mmi']
      when p_klic like 'sazba0|%' then array['provize']
      when p_klic like 'vac|%' then array['kalendar']
      when p_klic like 'chat|%' then array['chat']
      when p_klic like 'long|%' then array['dochazka']
      when p_klic like 'upominka-doklady|%' then array['dokumenty', 'pracovnici']
      when p_klic ~ '^[0-9a-f]{8}-[0-9a-f]{4}-' then array['dokumenty', 'pracovnici']
      else array[]::text[]
    end, true)
$$;
revoke all on function public.smi_znacka(text) from public, anon;
grant execute on function public.smi_znacka(text) to authenticated;

-- Úschovny souborů: zápis (nahrání, přepsání, smazání) podle sekce.
create or replace function public.smi_uschovna(p_bucket text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select case p_bucket
    when 'documents'   then public.smi_sekce(array['dokumenty', 'pracovnici', 'faktury-archiv', 'zalohove-faktury'], true)
    when 'contracts'   then public.smi_sekce(array['smlouvy', 'dochazka'], true)
    when 'avatars'     then public.smi_sekce(array['pracovnici'], true)
    when 'site-photos' then public.smi_sekce(array['fotky'], true)
    else true
  end
$$;
revoke all on function public.smi_uschovna(text) from public, anon;
grant execute on function public.smi_uschovna(text) to authenticated;

-- Zúžení po tabulkách: tabulka | sekce pro čtení (null = čtení nezužovat) |
-- sekce pro zápis | (poslední sloupec jen pro přehled; worker_id se zjišťuje z tabulky).
do $zuzeni$
declare
  r record;
  v_cteni text;
  v_zapis text;
begin
  for r in
    select * from (values
      ('attendance',            null,                                                   array['dochazka'],                                       true),
      ('weekly_hour_sheets',    array['dochazka','faktury-archiv','pracovnici'],        array['dochazka'],                                       true),
      ('puntiky',               null,                                                   array['dochazka'],                                       true),
      ('poznamky_dne',          array['dochazka'],                                                   array['dochazka'],                                       false),
      ('teams',                 null,                                                   array['tymy'],                                           false),
      ('subteams',              null,                                                   array['tymy'],                                           false),
      ('team_assignments',      null,                                                   array['tymy','pracovnici'],                              false),
      ('skupinky',              null,                                                   array['tymy','ubytovani'],                               false),
      ('skupinky_lide',         null,                                                   array['tymy','ubytovani'],                               false),
      ('skupinky_presuny',      null,                                                   array['tymy','ubytovani'],                               false),
      ('ubytovani_kody',        null,                                                   array['ubytovani'],                                      true),
      ('companies',             null,                                                   array['faktury'],                                        false),
      ('plan_mmi',              array['plan-mmi'],                                                   array['plan-mmi'],                                       false),
      ('vacations',             null,                                                   array['kalendar','pracovnici'],                          true),
      ('worker_commissions',    array['provize'],                                       array['provize'],                                        true),
      ('provize_payments',      array['provize','faktury-archiv'],                      array['provize','faktury-archiv'],                       true),
      ('provize_platby_firem',  array['provize'],                                       array['provize'],                                        false),
      ('worker_rate_history',   array['provize'],                                       array['provize'],                                        true),
      ('financials',            array['provize'],                                       array['provize'],                                        true),
      ('provize_access',        array['provize','provize-pristup'],                     array['provize-pristup'],                                false),
      ('export_access',         array['tymy','provize-pristup'],                        array['provize-pristup'],                                false),
      ('documents',             array['dokumenty','pracovnici'],                        array['dokumenty','pracovnici'],                         true),
      ('contracts',             array['smlouvy'],                                       array['smlouvy'],                                        true),
      ('worker_invoices',       array['faktury-archiv','provize','zalohove-faktury'],   array['faktury-archiv'],                                 true),
      ('faktury_prijemci',      array['faktury-archiv'],                                array['faktury-archiv'],                                 false),
      ('faktury_odeslane',      array['faktury-archiv'],                                array['faktury-archiv'],                                 false),
      ('zalohove_faktury',      array['zalohove-faktury','faktury-archiv'],             array['zalohove-faktury'],                               true),
      ('client_links',          array['odkazy'],                                        array['odkazy'],                                         false),
      ('client_link_teams',     array['odkazy'],                                        array['odkazy'],                                         false),
      ('client_link_weeks',     array['odkazy'],                                        array['odkazy'],                                         false),
      ('client_link_workers',   array['odkazy'],                                        array['odkazy'],                                         false),
      ('notifications',         null,                                                   array['zpravy','chat','dokumenty','smlouvy','pracovnici'], true),
      ('chat_messages',         array['chat'],                                          array['chat'],                                           true),
      ('announcements',         null,                                                   array['oznameni'],                                       false),
      ('site_photos',           null,                                                   array['fotky'],                                          true),
      ('historie_uprav',        array['historie-uprav'],                                null,                                                    false),
      ('chyby_appky',           array['denik-chyb'],                                    null,                                                    false),
      ('login_history',         array['pristupy','pracovnici'],                         null,                                                    true),
      ('oznameni_precteno',     array['oznameni'],                                      null,                                                    true)
    ) as t(tabulka, cteni, zapis, ma_worker)
  loop
    continue when to_regclass('public.' || r.tabulka) is null;
    -- staré verze zúžení pryč (skript jde pustit víckrát)
    execute format('drop policy if exists "prava_sekci_cteni" on public.%I', r.tabulka);
    execute format('drop policy if exists "prava_sekci_vlozit" on public.%I', r.tabulka);
    execute format('drop policy if exists "prava_sekci_upravit" on public.%I', r.tabulka);
    execute format('drop policy if exists "prava_sekci_smazat" on public.%I', r.tabulka);

    if r.cteni is not null then
      v_cteni := format('(select public.smi_sekce(%L::text[], false))', r.cteni);
      -- vlastní řádky (worker_id) čte i omezený správce vždy — jen když sloupec opravdu existuje
      if exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = r.tabulka and column_name = 'worker_id') then
        v_cteni := '(worker_id = (select auth.uid())) or ' || v_cteni;
      end if;
      execute format('create policy "prava_sekci_cteni" on public.%I as restrictive for select to authenticated using (%s)', r.tabulka, v_cteni);
    end if;
    if r.zapis is not null then
      v_zapis := format('(select public.smi_sekce(%L::text[], true))', r.zapis);
      execute format('create policy "prava_sekci_vlozit" on public.%I as restrictive for insert to authenticated with check (%s)', r.tabulka, v_zapis);
      execute format('create policy "prava_sekci_upravit" on public.%I as restrictive for update to authenticated using (%s) with check (%s)', r.tabulka, v_zapis, v_zapis);
      execute format('create policy "prava_sekci_smazat" on public.%I as restrictive for delete to authenticated using (%s)', r.tabulka, v_zapis);
    end if;
  end loop;
end $zuzeni$;

-- Sdílené značky: zápis podle druhu klíče (čtení nezužovat).
do $znacky$
begin
  if to_regclass('public.doc_alert_dismissals') is null then return; end if;
  drop policy if exists "prava_sekci_vlozit" on public.doc_alert_dismissals;
  drop policy if exists "prava_sekci_upravit" on public.doc_alert_dismissals;
  drop policy if exists "prava_sekci_smazat" on public.doc_alert_dismissals;
  create policy "prava_sekci_vlozit" on public.doc_alert_dismissals as restrictive for insert to authenticated
    with check (public.smi_znacka(dismiss_key));
  create policy "prava_sekci_upravit" on public.doc_alert_dismissals as restrictive for update to authenticated
    using (public.smi_znacka(dismiss_key)) with check (public.smi_znacka(dismiss_key));
  create policy "prava_sekci_smazat" on public.doc_alert_dismissals as restrictive for delete to authenticated
    using (public.smi_znacka(dismiss_key));
end $znacky$;

-- Profily: nový člověk / smazání jen s Pracovníky (nebo Čekajícími registracemi);
-- vlastní profil vždy.
drop policy if exists "prava_sekci_vlozit" on public.profiles;
drop policy if exists "prava_sekci_smazat" on public.profiles;
create policy "prava_sekci_vlozit" on public.profiles as restrictive for insert to authenticated
  with check (id = (select auth.uid()) or (select public.smi_sekce(array['pracovnici','cekajici-registrace'], true)));
create policy "prava_sekci_smazat" on public.profiles as restrictive for delete to authenticated
  using ((select public.smi_sekce(array['pracovnici','cekajici-registrace'], true)));

-- Profily: úprava CIZÍHO profilu podle sloupců (stejně jako v aplikaci,
-- pravaSloupceProfilu). Peníze (hodinovka, provize) jen s Provizemi „upravuje" —
-- i na vlastním profilu a i při založení nového člověka.
create or replace function public.profiles_zamek_sekci()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_prava jsonb;
  v_role text;
  v_vlastni boolean;
  r record;
  v_sekce text[];
begin
  if auth.uid() is null then return new; end if;
  select p.role, p.prava_spravce into v_role, v_prava from public.profiles p where p.id = auth.uid();
  if v_role is distinct from 'admin' or v_prava is null then return new; end if;
  v_vlastni := (case when tg_op = 'UPDATE' then old.id else new.id end) = auth.uid();
  for r in
    select n.key, n.value as nova
      from jsonb_each(to_jsonb(new)) n
      left join jsonb_each(case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end) o using (key)
     where case when tg_op = 'UPDATE' then n.value is distinct from o.value
                else n.value not in ('null'::jsonb, 'false'::jsonb, '""'::jsonb) end
  loop
    v_sekce := case
      when r.key ~ '^(hourly_rate|provize|commission|sazba|eur_czk_rate)' then array['provize']
      when tg_op = 'INSERT' or v_vlastni then null     -- založení a vlastní profil: hlídají se jen peníze
      when r.key in ('prava_spravce', 'role') then array[]::text[]
      when r.key in ('team_id', 'subteam_id') then array['tymy', 'pracovnici']
      when r.key ~ '^(is_active|registration_status|pristup_odebran|odebrani_pristupu)' then array['pristupy', 'cekajici-registrace', 'pracovnici']
      when r.key ~ '^(rezim_prestavky|ve_vykazu)' then array['dochazka', 'pracovnici']
      when r.key ~ '^(accommodation_|ubytovani)' then array['ubytovani', 'pracovnici']
      when r.key ~ '^turnus' then array['kalendar', 'pracovnici']
      when r.key ~ '^invoice_' then array['faktury-archiv', 'pracovnici']
      when r.key in ('updated_at', 'last_seen_at') then null
      else array['pracovnici']
    end;
    continue when v_sekce is null;
    if not exists (select 1 from unnest(v_sekce) s where (v_prava ->> s) = 'u') then
      raise exception 'Tuhle změnu nemáte povolenou (%).', r.key using errcode = '42501';
    end if;
  end loop;
  return new;
end $$;

drop trigger if exists profiles_zamek_sekci_trg on public.profiles;
create trigger profiles_zamek_sekci_trg
  before insert or update on public.profiles
  for each row execute function public.profiles_zamek_sekci();

-- Docházka dne: peníze (ruční částka výplaty, den bez výplaty, den bez provize) jen
-- s Provizemi „upravuje" — stejně jako v aplikaci (pravaJePenizeDochazky). Hodiny smí
-- měnit, kdo má Docházku.
create or replace function public.attendance_zamek_penez()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_prava jsonb;
  v_role text;
  r record;
begin
  if auth.uid() is null then return new; end if;
  select p.role, p.prava_spravce into v_role, v_prava from public.profiles p where p.id = auth.uid();
  if v_role is distinct from 'admin' or v_prava is null or (v_prava ->> 'provize') = 'u' then return new; end if;
  for r in
    select n.key, n.value as nova, o.value as stara
      from jsonb_each(to_jsonb(new)) n
      left join jsonb_each(case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end) o using (key)
     where n.key ~ '^(vyplata_|bez_vyplaty|bez_provize)'
  loop
    if tg_op = 'UPDATE' then
      continue when r.nova is not distinct from r.stara;
    else
      continue when r.nova is null or r.nova in ('null'::jsonb, 'false'::jsonb, '""'::jsonb);
    end if;
    raise exception 'Peníze v docházce smí měnit jen správce s Provizemi (%).', r.key using errcode = '42501';
  end loop;
  return new;
end $$;

do $penize$
begin
  if to_regclass('public.attendance') is not null then
    execute 'drop trigger if exists attendance_zamek_penez_trg on public.attendance';
    execute 'create trigger attendance_zamek_penez_trg before insert or update on public.attendance
               for each row execute function public.attendance_zamek_penez()';
  end if;
end $penize$;

-- Úschovny souborů: nahrání, přepsání a smazání podle sekce.
do $uschovna$
begin
  if to_regclass('storage.objects') is null then return; end if;
  drop policy if exists "prava_sekci_vlozit" on storage.objects;
  drop policy if exists "prava_sekci_upravit" on storage.objects;
  drop policy if exists "prava_sekci_smazat" on storage.objects;
  create policy "prava_sekci_vlozit" on storage.objects as restrictive for insert to authenticated
    with check (public.smi_uschovna(bucket_id));
  create policy "prava_sekci_upravit" on storage.objects as restrictive for update to authenticated
    using (public.smi_uschovna(bucket_id)) with check (public.smi_uschovna(bucket_id));
  create policy "prava_sekci_smazat" on storage.objects as restrictive for delete to authenticated
    using (public.smi_uschovna(bucket_id));
end $uschovna$;

commit;

notify pgrst, 'reload schema';

-- KONTROLA: má vyjít jeden řádek — tabulek se zúžením kolem 39, úschovna 3,
-- pojistka profilů 1, pojistka peněz v docházce 1, funkcí 3.
select
  (select count(distinct tablename) from pg_policies
    where schemaname = 'public' and policyname like 'prava_sekci_%') as "tabulek se zúžením",
  (select count(*) from pg_policies
    where schemaname = 'storage' and policyname like 'prava_sekci_%') as "úschovna",
  (select count(*) from pg_trigger
    where tgname = 'profiles_zamek_sekci_trg' and not tgisinternal) as "pojistka profilů",
  (select count(*) from pg_trigger
    where tgname = 'attendance_zamek_penez_trg' and not tgisinternal) as "pojistka peněz v docházce",
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('smi_sekce', 'smi_znacka', 'smi_uschovna')) as "funkcí";
