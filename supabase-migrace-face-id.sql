-- =====================================================================
-- FACE ID / TOUCH ID — JEDEN PŘÍSTUPOVÝ KLÍČ NA ÚČET (1. 12. 2026)
--
-- PROČ: správce se ověřuje obličejem nebo otiskem (přístupový klíč, Supabase
-- Passkeys). Supabase dovolí přidat další klíč komukoli, kdo je přihlášený — tedy
-- i tomu, kdo zná jen heslo. Pak by se heslem dostal do správy. Kontrola Codexem
-- 1. 12.: u kódu z aplikace tohle Supabase hlídal sám, u přístupových klíčů ne.
--
-- CO TO DĚLÁ: databáze nově dovolí přidat přístupový klíč jen účtu, který žádný
-- nemá (první zařízení, nebo po „Vynulovat ověření" v sekci Správci).
-- Kdo už klíč má, ověří se jím — na jiném počítači přes „Použít telefon".
--
-- CO TO NEDĚLÁ: žádný klíč nemaže, přihlašování e-mailem a heslem nemění,
-- pracovníků se netýká (ti přístupové klíče nepoužívají).
-- Spustit se dá klidně víckrát.
-- Jak spustit: Supabase → SQL Editor → vložit celé → Run.
-- =====================================================================

begin;
set local lock_timeout = '5s';

do $zamek$
declare
  v_tabulky text[];
  v_tab text;
begin
  -- Tabulka s uloženými přístupovými klíči (Supabase ji pojmenovává sám) — ta, která
  -- má sloupec user_id a v názvu passkey / webauthn / credential, ne výzvy (challenge).
  select array_agg(c.table_name order by c.table_name) into v_tabulky
    from information_schema.columns c
   where c.table_schema = 'auth' and c.column_name = 'user_id'
     and c.table_name ~ '(passkey|webauthn|credential)' and c.table_name !~ 'challenge';
  if v_tabulky is null or array_length(v_tabulky, 1) <> 1 then
    raise exception 'Nenašel jsem jednoznačně tabulku s přístupovými klíči (nalezeno: %). Nic se nezměnilo — pošlete mi tuhle zprávu.', coalesce(array_to_string(v_tabulky, ', '), 'nic');
  end if;
  v_tab := v_tabulky[1];

  execute format($f$
    create or replace function public.jeden_pristupovy_klic()
    returns trigger
    language plpgsql
    security definer
    set search_path = auth, public
    as $b$
    begin
      -- zámek na účet: dvě souběžná přidání téhož účtu se seřadí (Codex 1. 12.)
      perform pg_advisory_xact_lock(hashtextextended('jeden_pristupovy_klic:' || new.user_id::text, 0));
      if exists (select 1 from auth.%I k where k.user_id = new.user_id) then
        raise exception 'Face ID / Touch ID už na účtu je — další zařízení jde přidat jen po vynulování ověření.' using errcode = '42501';
      end if;
      return new;
    end $b$ $f$, v_tab);

  execute format('drop trigger if exists jeden_pristupovy_klic_trg on auth.%I', v_tab);
  execute format('create trigger jeden_pristupovy_klic_trg before insert on auth.%I for each row execute function public.jeden_pristupovy_klic()', v_tab);
end $zamek$;

revoke all on function public.jeden_pristupovy_klic() from public, anon, authenticated;

commit;

-- KONTROLA: má vyjít jeden řádek — název tabulky s klíči a „pojistka" = 1.
select c.relname as "tabulka s klíči", count(t.oid) as "pojistka"
  from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
 where t.tgname = 'jeden_pristupovy_klic_trg' and not t.tgisinternal and n.nspname = 'auth'
 group by c.relname;
