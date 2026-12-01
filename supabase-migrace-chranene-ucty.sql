-- =====================================================================
-- CHRÁNĚNÉ ÚČTY SPRÁVCŮ (1. 12. 2026)
--
-- PROČ: majitel: „tyhle dva účty nesmí nikdo, žádný správce, zrušit" —
-- Bibiana Kissová a Jan Švamberk (info@subbau.cz).
--
-- CO TO DĚLÁ: přidá k profilu sloupec chraneny_ucet a oběma účtům ho zapne.
-- Chráněný účet pak z aplikace NIKDO jiný (ani plný správce) nesmaže, nevypne mu
-- přístup, nevezme roli správce ani práva a nezmění mu nic v profilu.
-- Server mu nevynuluje dvoufázové ověření ani nezmění heslo či e-mail.
-- Svůj vlastní profil a heslo si chráněný správce mění dál sám.
-- Ochranu zapnout/vypnout jde jen tady v SQL Editoru (aplikace na ni nesáhne).
--
-- CO TO NEDĚLÁ: nikomu nic neodebírá, ostatní správci a pracovníci beze změny.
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

alter table public.profiles add column if not exists chraneny_ucet boolean not null default false;

comment on column public.profiles.chraneny_ucet is
  'Chráněný účet: nikdo jiný ho z aplikace nesmaže, nevypne ani nezmění. Zapíná a vypíná se jen v SQL Editoru.';

create or replace function public.profiles_zamek_chraneny()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_jwt_role text;
  r record;
begin
  -- Server (service_role) a SQL Editor se neomezují (stejně jako profiles_zamek_prava_spravce).
  v_jwt_role := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  if v_jwt_role = 'service_role' then
    return case when tg_op = 'DELETE' then old else new end;
  end if;
  if coalesce(current_setting('request.jwt.claims', true), '') = ''
     and coalesce(current_setting('request.jwt.claim.sub', true), '') = ''
     and coalesce(current_setting('role', true), 'none') not in ('anon', 'authenticated') then
    return case when tg_op = 'DELETE' then old else new end;
  end if;

  if tg_op = 'DELETE' then
    if old.chraneny_ucet then
      raise exception 'Tento účet je chráněný — nikdo ho nemůže smazat.' using errcode = '42501';
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    new.chraneny_ucet := false;          -- ochranu si nikdo nezapne sám
    return new;
  end if;

  -- UPDATE: ochranu z aplikace nikdo nezapne ani nevypne
  if new.chraneny_ucet is distinct from old.chraneny_ucet then
    raise exception 'Ochranu účtu jde měnit jen v Supabase.' using errcode = '42501';
  end if;
  -- Cizí chráněný profil: nic (kromě časových stop a nové verze téže fotky, kterou
  -- appka sama obnovuje všem — údržba zmenšenin)
  if old.chraneny_ucet and old.id is distinct from auth.uid() then
    for r in
      select n.key from jsonb_each(to_jsonb(new)) n join jsonb_each(to_jsonb(old)) o using (key)
       where n.value is distinct from o.value and n.key not in ('updated_at', 'last_seen_at')
         -- zmenšenina fotky: stejný soubor, jen nová verze za otazníkem (?v=…)
         and not (n.key = 'avatar_url' and new.avatar_url is not null and old.avatar_url is not null
                  and split_part(new.avatar_url, '?', 1) = split_part(old.avatar_url, '?', 1))
    loop
      raise exception 'Tento účet je chráněný — nikdo jiný ho nemůže měnit (%).', r.key using errcode = '42501';
    end loop;
  end if;
  return new;
end $$;

comment on function public.profiles_zamek_chraneny() is
  'Chráněné účty: z aplikace je nikdo jiný nesmaže ani nezmění; ochranu mění jen SQL Editor / server.';

drop trigger if exists profiles_zamek_chraneny_trg on public.profiles;
create trigger profiles_zamek_chraneny_trg
  before insert or update or delete on public.profiles
  for each row execute function public.profiles_zamek_chraneny();

-- Zapnout ochranu oběma účtům (podle přihlašovacího e-mailu).
update public.profiles p
   set chraneny_ucet = true
  from auth.users u
 where u.id = p.id
   and lower(u.email) in ('svamberkovi1312@gmail.com', 'info@subbau.cz');

-- Pojistka: oba účty musí být opravdu chráněné, jinak se nic neuloží.
do $kontrola$
declare v_pocet int;
begin
  select count(*) into v_pocet
    from public.profiles p join auth.users u on u.id = p.id
   where p.chraneny_ucet and lower(u.email) in ('svamberkovi1312@gmail.com', 'info@subbau.cz');
  if v_pocet <> 2 then
    raise exception 'Chráněné mají být 2 účty, našel jsem %. Některý e-mail nesedí s přihlašováním — nic se neuložilo.', v_pocet;
  end if;
end $kontrola$;

commit;

notify pgrst, 'reload schema';

-- KONTROLA: mají vyjít DVA řádky — Bibiana Kissová a Jan Švamberk, oba „chráněný = true",
-- a pojistka = 1. Když vyjde méně řádků, e-mail se v přihlašování neshoduje — pošlete mi výsledek.
select p.full_name as "jméno", p.role as "role", p.chraneny_ucet as "chráněný",
       (select count(*) from pg_trigger
         where tgname = 'profiles_zamek_chraneny_trg' and not tgisinternal) as "pojistka"
  from public.profiles p join auth.users u on u.id = p.id
 where lower(u.email) in ('svamberkovi1312@gmail.com', 'info@subbau.cz')
 order by p.full_name;
