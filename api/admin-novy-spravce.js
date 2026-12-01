// =====================================================================
// ZALOŽENÍ SPRÁVCE A JEHO HESLO — /api/admin-novy-spravce (30. 11. 2026)
//
// Majitel: „aby admin mohl zakládat admina a povolit mu, co kde může dělat —
// jen prohlížet, jen upravovat — ať můžu udělat víc adminů". Účet se nedá
// založit z prohlížeče (potřebuje service_role klíč), proto tahle funkce.
//
// SMÍ JEN PLNÝ SPRÁVCE (profiles.prava_spravce prázdné). Omezený správce
// dostane 403 — ani nového správce, ani heslo jinému.
//
// akce 'zalozit': { jmeno, email, heslo, prava }   prava = null → plný správce,
//                 jinak { sekce: 'c' | 'u' } (neznámé sekce a hodnoty se zahodí)
// akce 'heslo':   { userId, heslo }                nové heslo OMEZENÉMU správci
// akce 'mfa-reset': { userId }                       smaže ověření jinému správci (ztracený telefon): kódy z aplikace i přístupové klíče (Face ID / Touch ID)
//                 (plnému správci heslo takhle změnit nejde — jen on sám)
// Chráněnému účtu (profiles.chraneny_ucet, 1. 12. 2026) nejde ani heslo, ani vynulovat ověření.
// Heslo ani e-mail se nikam nezapisují (deník dostane jen krok a kód chyby).
// Vyžaduje supabase-migrace-prava-spravcu.sql; bez ní vrací chybi_migrace.
// =====================================================================
const { zapisChybuServeru, kodZTela } = require('./_denik.js');
const P = require('./_prava.js');

const HITS = new Map();
function rateLimited(key, max, windowMs = 10 * 60 * 1000) {
  const now = Date.now();
  const fresh = (HITS.get(key) ?? []).filter((t) => now - t < windowMs);
  if (fresh.length >= max) { HITS.set(key, fresh); return true; }
  fresh.push(now); HITS.set(key, fresh);
  if (HITS.size > 5000) HITS.clear();
  return false;
}
const clientIp = (req) => String(req.headers['x-forwarded-for'] ?? '').split(',')[0].trim() || 'unknown';
const isEmail = (v) => /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(String(v ?? '').trim());
const jeUuid = (v) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(String(v ?? ''));

function zNasiStranky(req) {
  const h = req.headers || {};
  const host = String(h.host || '');
  const odkud = String(h.origin && h.origin !== 'null' ? h.origin : (h.referer || ''));
  if (!host || !odkud) return false;
  try { return new URL(odkud).host === host; } catch (e) { return false; }
}

// Účet založený v Auth, ke kterému se nepovedl profil, se smaže. Když ani to nejde,
// zůstane účet bez profilu (nepřihlásí se do správy, e-mail je obsazený) — do deníku jde
// zvlášť, ať se dá uklidit ručně v Supabase.
async function uklidUcet(id, hl, kdo) {
  try {
    const r = await fetch(`${P.SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(id)}`, { method: 'DELETE', headers: hl, signal: AbortSignal.timeout(8000) });
    // ucet = účet, který zůstal viset (ten je potřeba v Supabase smazat ručně), ne ten, kdo zakládal.
    if (!r.ok) await zapisChybuServeru('admin-novy-spravce', 'Nepovedený účet správce se nepodařilo uklidit (HTTP ' + r.status + ') — zůstal v Auth bez profilu', { krok: 'uklid', stav: r.status, ucet: id });
  } catch (e) {
    await zapisChybuServeru('admin-novy-spravce', 'Úklid nepovedeného účtu správce spadl (' + ((e && e.name) || 'chyba') + ') — účet zůstal v Auth bez profilu', { krok: 'uklid', kod: (e && e.name) || undefined, ucet: id });
  }
}

module.exports = async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'POST') { res.setHeader('Allow', 'POST'); res.status(405).json({ ok: false, error: 'method_not_allowed' }); return; }
  if (!zNasiStranky(req)) { res.status(403).json({ ok: false, error: 'cizi_stranka' }); return; }
  const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!serviceKey) { res.status(500).json({ ok: false, error: 'server_not_configured' }); return; }
  if (rateLimited(`admin-novy-spravce:${clientIp(req)}`, 15)) { res.status(429).json({ ok: false, error: 'rate_limited' }); return; }

  const kdo = await P.overSpravce(req, serviceKey);
  if (!kdo.ok) {
    if (kdo.vyjimka) await zapisChybuServeru('admin-novy-spravce', 'Ověření správce spadlo (' + kdo.vyjimka + ')', { krok: 'overeni', kod: kdo.vyjimka, ucet: kdo.id });
    res.status(kdo.stav).json({ ok: false, error: kdo.chyba }); return;
  }
  if (kdo.bezSloupce) { res.status(409).json({ ok: false, error: 'chybi_migrace' }); return; }
  if (!kdo.plny) { res.status(403).json({ ok: false, error: 'jen_plny_spravce' }); return; }

  const body = req.body && typeof req.body === 'object' ? req.body : {};
  const akce = String(body.akce ?? 'zalozit');
  const hl = { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, 'Content-Type': 'application/json' };
  // Vynulování dvoufázového ověření (správce přišel o telefon, 30. 11. 2026): smaže všechny
  // jeho faktory v Auth. Jen jinému správci, ne sobě.
  if (akce === 'mfa-reset') {
    const userId = String(body.userId ?? '').trim();
    if (!jeUuid(userId) || userId.toLowerCase() === String(kdo.id).toLowerCase()) { res.status(400).json({ ok: false, error: 'missing_user_id' }); return; }
    try {
      // select=* — sloupec chraneny_ucet existuje až po migraci chranene-ucty; bez ní by výběr padal.
      const r = await fetch(`${P.SUPABASE_URL}/rest/v1/profiles?id=eq.${encodeURIComponent(userId)}&select=*`, { headers: hl, signal: AbortSignal.timeout(8000) });
      const radky = r.ok ? await r.json() : null;
      if (!radky) {
        await zapisChybuServeru('admin-novy-spravce', 'Kontrola správce před vynulováním ověření selhala (HTTP ' + r.status + ')', { krok: 'mfa-cil', stav: r.status, ucet: kdo.id });
        res.status(502).json({ ok: false, error: 'target_check_failed' }); return;
      }
      if (!radky.length || radky[0].role !== 'admin') { res.status(404).json({ ok: false, error: 'target_not_found' }); return; }
      if (radky[0].chraneny_ucet === true) { res.status(403).json({ ok: false, error: 'chraneny_ucet' }); return; }
      const f = await fetch(`${P.SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(userId)}/factors`, { headers: hl, signal: AbortSignal.timeout(8000) });
      if (!f.ok) {
        await zapisChybuServeru('admin-novy-spravce', 'Seznam ověření správce se nenačetl (HTTP ' + f.status + ')', { krok: 'mfa-seznam', stav: f.status, ucet: kdo.id });
        res.status(502).json({ ok: false, error: 'factors_failed' }); return;
      }
      const faktory = await f.json().catch(() => null);
      // Nečitelná odpověď není „žádné ověření" — správce by zůstal zamčený a appka hlásila úspěch.
      if (!Array.isArray(faktory)) {
        await zapisChybuServeru('admin-novy-spravce', 'Seznam ověření správce má nečekaný tvar', { krok: 'mfa-seznam', ucet: kdo.id });
        res.status(502).json({ ok: false, error: 'factors_failed' }); return;
      }
      if (faktory.some((x) => !x || !jeUuid(x.id))) {
        await zapisChybuServeru('admin-novy-spravce', 'Seznam ověření správce obsahuje neplatnou položku', { krok: 'mfa-seznam', ucet: kdo.id });
        res.status(502).json({ ok: false, error: 'factors_failed' }); return;
      }
      // Nejdřív oba seznamy, pak mazat — ať výpadek seznamu klíčů nenechá reset napůl (Codex 1. 12.).
      // Přístupové klíče (Face ID / Touch ID, 1. 12. 2026) — ztracený telefon → smazat všechny.
      const pk = await fetch(`${P.SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(userId)}/passkeys`, { headers: hl, signal: AbortSignal.timeout(8000) });
      if (!pk.ok) {
        await zapisChybuServeru('admin-novy-spravce', 'Seznam přístupových klíčů správce se nenačetl (HTTP ' + pk.status + ')', { krok: 'klice-seznam', stav: pk.status, ucet: kdo.id });
        res.status(502).json({ ok: false, error: 'passkeys_failed' }); return;
      }
      const pkTelo = await pk.json().catch(() => null);
      const klice = Array.isArray(pkTelo) ? pkTelo : (pkTelo && Array.isArray(pkTelo.passkeys) ? pkTelo.passkeys : null);
      if (!klice || klice.some((x) => !x || !/^[A-Za-z0-9_-]{1,200}$/.test(String(x.id || '')))) {
        await zapisChybuServeru('admin-novy-spravce', 'Seznam přístupových klíčů správce má nečekaný tvar', { krok: 'klice-seznam', ucet: kdo.id });
        res.status(502).json({ ok: false, error: 'passkeys_failed' }); return;
      }
      let smazano = 0;
      for (const x of faktory) {
        const d = await fetch(`${P.SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(userId)}/factors/${encodeURIComponent(x.id)}`, { method: 'DELETE', headers: hl, signal: AbortSignal.timeout(8000) });
        if (!d.ok) {
          await zapisChybuServeru('admin-novy-spravce', 'Ověření správce se nesmazalo (HTTP ' + d.status + ')', { krok: 'mfa-smazat', stav: d.status, ucet: kdo.id });
          res.status(502).json({ ok: false, error: 'factor_delete_failed', smazano }); return;
        }
        smazano++;
      }
      for (const x of klice) {
        const d = await fetch(`${P.SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(userId)}/passkeys/${encodeURIComponent(x.id)}`, { method: 'DELETE', headers: hl, signal: AbortSignal.timeout(8000) });
        if (!d.ok) {
          await zapisChybuServeru('admin-novy-spravce', 'Přístupový klíč správce se nesmazal (HTTP ' + d.status + ')', { krok: 'klice-smazat', stav: d.status, ucet: kdo.id });
          res.status(502).json({ ok: false, error: 'passkey_delete_failed', smazano }); return;
        }
        smazano++;
      }
      res.status(200).json({ ok: true, smazano }); return;
    } catch (e) {
      await zapisChybuServeru('admin-novy-spravce', 'Vynulování ověření spadlo cestou (' + ((e && e.name) || 'chyba') + ')', { krok: 'mfa', kod: (e && e.name) || undefined, ucet: kdo.id });
      res.status(502).json({ ok: false, error: 'factors_failed' }); return;
    }
  }

  const heslo = String(body.heslo ?? '');
  if (heslo.length < 8 || heslo.length > 200) { res.status(400).json({ ok: false, error: 'password_too_short' }); return; }

  if (akce === 'heslo') {
    const userId = String(body.userId ?? '').trim();
    if (!jeUuid(userId) || userId.toLowerCase() === String(kdo.id).toLowerCase()) { res.status(400).json({ ok: false, error: 'missing_user_id' }); return; }
    try {
      const r = await fetch(`${P.SUPABASE_URL}/rest/v1/profiles?id=eq.${encodeURIComponent(userId)}&select=*`, { headers: hl, signal: AbortSignal.timeout(8000) });
      const radky = r.ok ? await r.json() : null;
      if (!radky) { res.status(502).json({ ok: false, error: 'target_check_failed' }); return; }
      if (!radky.length || radky[0].role !== 'admin') { res.status(404).json({ ok: false, error: 'target_not_found' }); return; }
      if (!radky[0].prava_spravce) { res.status(403).json({ ok: false, error: 'plnemu_spravci_nejde' }); return; }
      if (radky[0].chraneny_ucet === true) { res.status(403).json({ ok: false, error: 'chraneny_ucet' }); return; }
      const u = await fetch(`${P.SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(userId)}`, { method: 'PUT', headers: hl, body: JSON.stringify({ password: heslo }), signal: AbortSignal.timeout(8000) });
      if (!u.ok) {
        await zapisChybuServeru('admin-novy-spravce', 'Supabase nové heslo správci odmítl (HTTP ' + u.status + ')', { krok: 'heslo', stav: u.status, kod: kodZTela(await u.text().catch(() => '')) || undefined, ucet: kdo.id });
        res.status(502).json({ ok: false, error: 'auth_update_failed' }); return;
      }
      res.status(200).json({ ok: true }); return;
    } catch (e) {
      await zapisChybuServeru('admin-novy-spravce', 'Nové heslo správci spadlo cestou (' + ((e && e.name) || 'chyba') + ')', { krok: 'heslo', kod: (e && e.name) || undefined, ucet: kdo.id });
      res.status(502).json({ ok: false, error: 'auth_update_failed' }); return;
    }
  }

  if (akce !== 'zalozit') { res.status(400).json({ ok: false, error: 'neznama_akce' }); return; }
  const jmeno = String(body.jmeno ?? '').trim().replace(/\s+/g, ' ').slice(0, 120);
  const email = String(body.email ?? '').trim().toLowerCase();
  if (jmeno.length < 2) { res.status(400).json({ ok: false, error: 'missing_name' }); return; }
  if (!isEmail(email) || email.length > 200) { res.status(400).json({ ok: false, error: 'invalid_email' }); return; }
  // prava: null = plný správce (musí přijít výslovně), jinak jen známé sekce s c/u.
  const plny = body.prava === null && body.plny === true;
  const prava = plny ? null : P.cistaPrava(body.prava);
  if (!plny && !prava) { res.status(400).json({ ok: false, error: 'missing_rights' }); return; }

  let novyId = null;
  try {
    const u = await fetch(`${P.SUPABASE_URL}/auth/v1/admin/users`, {
      method: 'POST', headers: hl, signal: AbortSignal.timeout(10000),
      body: JSON.stringify({ email, password: heslo, email_confirm: true, user_metadata: { full_name: jmeno, role: 'admin' } }),
    });
    const telo = await u.text().catch(() => '');
    if (!u.ok) {
      const kod = kodZTela(telo);
      if (u.status === 422 || /email_exists|already.*registered/i.test(telo)) { res.status(409).json({ ok: false, error: 'email_exists' }); return; }
      await zapisChybuServeru('admin-novy-spravce', 'Supabase účet správce nezaložil (HTTP ' + u.status + ')', { krok: 'ucet', stav: u.status, kod: kod || undefined, ucet: kdo.id });
      res.status(502).json({ ok: false, error: 'auth_create_failed' }); return;
    }
    try { novyId = JSON.parse(telo).id; } catch (e) { novyId = null; }
    if (!jeUuid(novyId)) { res.status(502).json({ ok: false, error: 'auth_create_failed' }); return; }

    const p = await fetch(`${P.SUPABASE_URL}/rest/v1/profiles?on_conflict=id`, {
      method: 'POST', headers: { ...hl, Prefer: 'resolution=merge-duplicates,return=minimal' }, signal: AbortSignal.timeout(8000),
      body: JSON.stringify({ id: novyId, full_name: jmeno, email, role: 'admin', is_active: true, registration_status: 'approved', prava_spravce: prava }),
    });
    if (!p.ok) {
      const kod = kodZTela(await p.text().catch(() => ''));
      // Účet bez profilu by se nedal přihlásit ani smazat z appky — uklidit ho.
      await uklidUcet(novyId, hl, kdo.id);
      await zapisChybuServeru('admin-novy-spravce', 'Profil nového správce se nezaložil (HTTP ' + p.status + ')', { krok: 'profil', stav: p.status, kod: kod || undefined, ucet: kdo.id });
      res.status(/42703|PGRST204/.test(String(kod)) ? 409 : 502).json({ ok: false, error: /42703|PGRST204/.test(String(kod)) ? 'chybi_migrace' : 'profile_create_failed' });
      return;
    }
    res.status(200).json({ ok: true, id: novyId, plny: !prava });
  } catch (e) {
    if (novyId) await uklidUcet(novyId, hl, kdo.id);
    await zapisChybuServeru('admin-novy-spravce', 'Založení správce spadlo cestou (' + ((e && e.name) || 'chyba') + ')', { krok: 'zalozit', kod: (e && e.name) || undefined, ucet: kdo.id });
    res.status(502).json({ ok: false, error: 'auth_create_failed' });
  }
};
