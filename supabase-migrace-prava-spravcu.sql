-- =====================================================================
-- PRÁVA SPRÁVCŮ PO SEKCÍCH (30. 11. 2026)
--
-- PROČ: majitel chce zakládat další správce a každému vybrat, které sekce
-- uvidí a co v nich smí: „nevidí / jen prohlíží / upravuje". Zakládat správce
-- a měnit práva smí jen PLNÝ správce (dnes majitel a kancelář).
--
-- CO TO DĚLÁ: přidá k profilu jeden sloupec
--   prava_spravce   prázdné = plný správce (všechno jako dosud)
--                   jinak seznam sekcí: {"dochazka":"u","pracovnici":"c"}
--                   („u" = upravuje, „c" = jen prohlíží, sekce v seznamu není = nevidí)
-- a pojistku (spouštěč), která hlídá:
--   • práva smí zapsat a změnit jen plný správce — omezený správce si je sám
--     nepřidá a nezmění je ani nikomu jinému,
--   • nikdo si práva nezmění sám sobě (ani plný správce se omylem nezamkne),
--   • správcem může někoho udělat (nebo mu správce odebrat) jen plný správce,
--   • profil jiného správce smí upravit jen plný správce — omezený správce
--     nemůže plnému vypnout přístup ani mu nic přepsat.
--
-- CO TO NEDĚLÁ: nikomu nic neodebírá. Všichni dnešní správci mají sloupec
-- prázdný, takže zůstávají plnými správci a v aplikaci se pro ně nic nemění.
-- Docházka, faktury, provize ani ostatní pravidla se nemění.
-- Dokud skript neproběhne, karta „Správci" se v Přístupech neukáže.
-- Spustit se dá klidně víckrát.
-- Jak spustit: Supabase → SQL Editor → vložit celé → Run.
-- =====================================================================

begin;
set local lock_timeout = '5s';

do $pojistka$
begin
  if to_regclass('public.profiles') is null then
    raise exception 'Tabulka profiles neexistuje. Nic se nezměnilo.';
  end if;
end $pojistka$;

alter table public.profiles add column if not exists prava_spravce jsonb;

comment on column public.profiles.prava_spravce is
  'Práva správce po sekcích. Prázdné = plný správce. Jinak {"sekce":"u"|"c"} — u = upravuje, c = jen prohlíží, chybějící sekce = nevidí. Zapisuje jen plný správce.';

-- Tvar: buď prázdné, nebo objekt „sekce → c/u".
create or replace function public.prava_spravce_platna(p jsonb)
returns boolean
language sql
immutable
as $$
  select p is null or (
    jsonb_typeof(p) = 'object'
    and not exists (
      select 1 from jsonb_each(p) e
       where e.key !~ '^[a-z][a-z-]{1,40}$'
          or jsonb_typeof(e.value) <> 'string'
          or (e.value #>> '{}') not in ('c', 'u')
    )
  )
$$;

alter table public.profiles drop constraint if exists profiles_prava_spravce_tvar;
alter table public.profiles add constraint profiles_prava_spravce_tvar
  check (public.prava_spravce_platna(prava_spravce));

-- Je přihlášený PLNÝ správce? (role admin, přístup zapnutý, bez omezení)
-- SECURITY DEFINER: čte profil bez pravidel tabulky, jinak by se pravidla nad
-- profiles ptala sama na sebe (viz supabase-migrace-profiles-rekurze.sql).
create or replace function public.je_plny_spravce()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles p
     where p.id = auth.uid()
       and p.role = 'admin'
       and p.is_active is not false
       and p.prava_spravce is null
  )
$$;

revoke all on function public.je_plny_spravce() from public, anon;
grant execute on function public.je_plny_spravce() to authenticated;

create or replace function public.profiles_zamek_prava_spravce()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_jwt_role text;
  v_server boolean := false;      -- service_role nebo SQL Editor
  v_plny boolean := false;        -- přihlášený plný správce
begin
  -- Server (service_role) a zápis přímo v Supabase (SQL Editor) se neomezují —
  -- stejná výjimka jako v profiles_zamek_odebrani_pristupu().
  v_jwt_role := coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  if v_jwt_role = 'service_role' then
    v_server := true;
  elsif coalesce(current_setting('request.jwt.claims', true), '') = ''
     and coalesce(current_setting('request.jwt.claim.sub', true), '') = ''
     and coalesce(current_setting('role', true), 'none') not in ('anon', 'authenticated') then
    v_server := true;
  else
    select exists (
      select 1 from public.profiles p
       where p.id = auth.uid() and p.role = 'admin'
         and p.is_active is not false and p.prava_spravce is null
    ) into v_plny;
  end if;

  if v_server then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if not v_plny then
      -- Nový profil si práva ani roli správce nezaloží sám.
      new.prava_spravce := null;
      if new.role = 'admin' then
        raise exception 'Správce může založit jen plný správce.' using errcode = '42501';
      end if;
    end if;
    return new;
  end if;

  -- UPDATE
  if not v_plny then
    -- Profil JINÉHO správce smí měnit jen plný správce.
    if old.role = 'admin' and old.id is distinct from auth.uid() then
      raise exception 'Profil správce smí upravit jen plný správce.' using errcode = '42501';
    end if;
    -- Práva a roli správce nemění nikdo jiný než plný správce.
    new.prava_spravce := old.prava_spravce;
    if new.role is distinct from old.role and (new.role = 'admin' or old.role = 'admin') then
      new.role := old.role;
    end if;
    return new;
  end if;

  -- Plný správce: sám sobě práva ani roli nemění (aby se omylem nezamkl
  -- a aby vždy zůstal aspoň ten, kdo to dělá).
  if old.id = auth.uid() then
    new.prava_spravce := old.prava_spravce;
    if new.role is distinct from old.role then
      new.role := old.role;
    end if;
  end if;
  return new;
end $$;

comment on function public.profiles_zamek_prava_spravce() is
  'Práva správců po sekcích: zapisuje jen plný správce, nikdo sám sobě; správce zakládá a jiného správce upravuje jen plný správce.';

drop trigger if exists profiles_zamek_prava_spravce_trg on public.profiles;

create trigger profiles_zamek_prava_spravce_trg
  before insert or update on public.profiles
  for each row execute function public.profiles_zamek_prava_spravce();

commit;

notify pgrst, 'reload schema';

-- KONTROLA: má vyjít jeden řádek — sloupec prava_spravce, typ jsonb,
-- pojistka = 1, hlídání tvaru = 1 a „omezených správců" tolik, kolik jste
-- jich zatím založili (napoprvé 0).
select c.column_name as "sloupec", c.data_type as "typ",
       (select count(*) from pg_trigger
         where tgname = 'profiles_zamek_prava_spravce_trg' and not tgisinternal) as "pojistka",
       (select count(*) from pg_constraint
         where conname = 'profiles_prava_spravce_tvar') as "hlídání tvaru",
       (select count(*) from public.profiles
         where role = 'admin' and prava_spravce is not null) as "omezených správců"
  from information_schema.columns c
 where c.table_schema = 'public' and c.table_name = 'profiles'
   and c.column_name = 'prava_spravce';
