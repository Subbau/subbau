// =====================================================================
// PRÁVA SPRÁVCŮ PO SEKCÍCH — společné ověření pro serverové funkce (30. 11. 2026)
//
// Majitel: další správci mají mít u každé sekce „nevidí / prohlíží / upravuje".
// Práva jsou v profiles.prava_spravce (supabase-migrace-prava-spravcu.sql):
// prázdné = plný správce, jinak {"sekce":"u"|"c"}. Dokud migrace neproběhla,
// sloupec neexistuje a každý správce je plný — přesně jako dosud.
//
// overSpravce(req, klic)  → { ok:true, id, plny, prava } nebo { ok:false, stav, chyba }
// smi(spravce, sekce, uroven) → smí správce v sekci číst ('c') / upravovat ('u')?
// CommonJS — repozitář nemá "type":"module".
// =====================================================================
const SUPABASE_URL = 'https://ceefzlkjnrclfpmhgdmr.supabase.co';
const SUPABASE_ANON_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImNlZWZ6bGtqbnJjbGZwbWhnZG1yIiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzY3MTkxODYsImV4cCI6MjA5MjI5NTE4Nn0.fIewYds5zd3AICHWSpbcfOKk_SfGHuP1I-YR1yKW4NI';

// Sekce správce — stejný seznam jako SEKCE_SPRAVCE v subbau_final.html.
const SEKCE = ['dashboard', 'tymy', 'dochazka', 'plan-mmi', 'kalendar', 'provize', 'pracovnici', 'ubytovani', 'dokumenty',
  'smlouvy', 'faktury-archiv', 'zalohove-faktury', 'faktury', 'zpravy', 'chat', 'oznameni', 'cekajici-registrace', 'fotky',
  'pristupy', 'odkazy', 'provize-pristup', 'historie-uprav', 'denik-chyb'];

// Práva z požadavku do tvaru, který smí do databáze: jen známé sekce a hodnoty c/u.
function cistaPrava(p) {
  if (!p || typeof p !== 'object' || Array.isArray(p)) return null;
  const ven = {};
  for (const s of SEKCE) if (p[s] === 'c' || p[s] === 'u') ven[s] = p[s];
  return ven;
}

function smi(spravce, sekce, uroven) {
  if (!spravce || !spravce.ok) return false;
  if (spravce.plny) return true;
  const mam = spravce.prava && spravce.prava[sekce];
  return uroven === 'c' ? (mam === 'c' || mam === 'u') : mam === 'u';
}

// Ověření správce (30. 11. 2026, od 1. 12. Face ID / Touch ID každé 2 dny): relace musí nést
// čas ověření přístupovým klíčem (amr „passkey") — nebo nouzově kódem z aplikace (amr „totp",
// do potvrzení, že Face ID jde) — mladší 2 dní. Stejné pravidlo jako brána v appce. Klíč relace
// už ověřil Supabase (/auth/v1/user níž), tady se jen čte jeho obsah. Čas „teď" = pozdější
// z hodin serveru a vydání klíče.
const MFA_PLATNOST_S = 2 * 24 * 3600;
function mfaOvereno(token) {
  try {
    const p = JSON.parse(Buffer.from(String(token).split('.')[1], 'base64url').toString('utf8'));
    // Čas je v klíči číslo (sekundy); pro jistotu se přečte i text s datem.
    const sek = (t) => (typeof t === 'number' ? t : (Number(t) || (Date.parse(t) / 1000) || 0));
    const metoda = (m) => m && (m.method === 'totp' || /passkey|webauthn/i.test(String(m.method || '')));
    const kdy = Math.max(0, ...((Array.isArray(p.amr) ? p.amr : []).filter(metoda).map((m) => sek(m.timestamp))));
    const ted = Math.max(Date.now() / 1000, Number(p.iat) || 0);
    return kdy > 0 && kdy <= ted + 300 && ted - kdy < MFA_PLATNOST_S;
  } catch (e) { return false; }
}

async function overSpravce(req, serviceKey) {
  const token = String((req.headers && req.headers.authorization) || '').replace(/^Bearer\s+/i, '').trim();
  if (!token) return { ok: false, stav: 401, chyba: 'missing_token' };
  let id;
  try {
    const r = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
      headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(8000),
    });
    if (!r.ok) return { ok: false, stav: 401, chyba: 'invalid_session' };
    id = (await r.json() || {}).id;
  } catch (e) { return { ok: false, stav: 401, chyba: 'invalid_session', vyjimka: (e && e.name) || 'chyba' }; }
  if (!id) return { ok: false, stav: 401, chyba: 'invalid_session' };
  try {
    const hl = { apikey: serviceKey, Authorization: `Bearer ${serviceKey}` };
    let r = await fetch(`${SUPABASE_URL}/rest/v1/profiles?id=eq.${encodeURIComponent(id)}&select=role,is_active,prava_spravce`,
      { headers: hl, signal: AbortSignal.timeout(8000) });
    let bezSloupce = false;
    if (!r.ok) {
      // Migrace práv ještě neproběhla (sloupec chybí) → jako dosud: každý správce je plný.
      const telo = await r.text().catch(() => '');
      if (r.status === 400 && /42703|prava_spravce/.test(telo)) {
        bezSloupce = true;
        r = await fetch(`${SUPABASE_URL}/rest/v1/profiles?id=eq.${encodeURIComponent(id)}&select=role,is_active`,
          { headers: hl, signal: AbortSignal.timeout(8000) });
      }
      if (!r.ok) return { ok: false, stav: 502, chyba: 'role_check_failed' };
    }
    const radky = await r.json();
    const p = radky && radky[0];
    if (!p || p.role !== 'admin' || p.is_active === false) return { ok: false, stav: 403, chyba: 'forbidden', id };
    const prava = bezSloupce ? null : (p.prava_spravce && typeof p.prava_spravce === 'object' ? p.prava_spravce : null);
    // Bez dvoufázového ověření (relace jen s heslem) správce na serveru nic nesmí.
    if (!mfaOvereno(token)) return { ok: false, stav: 403, chyba: 'mfa_required', id };
    return { ok: true, id, plny: !prava, prava, bezSloupce };
  } catch (e) { return { ok: false, stav: 502, chyba: 'role_check_failed', vyjimka: (e && e.name) || 'chyba', id }; }
}

module.exports = { SUPABASE_URL, SUPABASE_ANON_KEY, SEKCE, cistaPrava, smi, overSpravce, mfaOvereno };
