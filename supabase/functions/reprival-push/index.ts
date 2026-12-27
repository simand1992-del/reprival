// RepRival notification sender (Supabase Edge Function).
// GET  returns the public key phones need to subscribe.
// POST delivers whatever notices are waiting. It reads nothing from the request, so it is safe to leave open.
const URL_BASE = Deno.env.get("SUPABASE_URL");
const KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "apikey, content-type, authorization", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const enc = new TextEncoder();

const b64 = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const unb64 = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const join = (...parts) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
};

async function rpc(fn, args = {}) {
  const res = await fetch(`${URL_BASE}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { apikey: KEY, Authorization: `Bearer ${KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  if (!res.ok) throw new Error(`${fn}: ${res.status}`);
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

// The signing key is made here the first time and never leaves the database and this function.
async function getKey() {
  const saved = await rpc("rr_push_key");
  if (saved && saved.public) return saved;
  const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  return await rpc("rr_push_key", {
    p_public: b64(await crypto.subtle.exportKey("raw", pair.publicKey)),
    p_private: await crypto.subtle.exportKey("jwk", pair.privateKey),
  });
}

async function vapidHeader(endpoint, key) {
  const priv = await crypto.subtle.importKey("jwk", key.private, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const part = (o) => b64(enc.encode(JSON.stringify(o)));
  const unsigned = part({ typ: "JWT", alg: "ES256" }) + "." + part({
    aud: new URL(endpoint).origin, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: "https://simand1992-del.github.io/reprival/",
  });
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, priv, enc.encode(unsigned));
  return `vapid t=${unsigned}.${b64(sig)}, k=${key.public}`;
}

async function hkdf(salt, ikm, info, length) {
  const k = await crypto.subtle.importKey("raw", ikm, "HKDF", false, ["deriveBits"]);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt, info }, k, length * 8));
}

// Message encryption for web push: RFC 8291 with aes128gcm (RFC 8188)
async function encrypt(sub, message) {
  const theirs = unb64(sub.p256dh);
  const pair = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  const ours = new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey));
  const theirKey = await crypto.subtle.importKey("raw", theirs, { name: "ECDH", namedCurve: "P-256" }, false, []);
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: theirKey }, pair.privateKey, 256));
  const ikm = await hkdf(unb64(sub.auth), shared, join(enc.encode("WebPush: info\0"), theirs, ours), 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, enc.encode("Content-Encoding: aes128gcm\0"), 16);
  const nonce = await hkdf(salt, ikm, enc.encode("Content-Encoding: nonce\0"), 12);
  const aes = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const body = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, aes, join(enc.encode(message), new Uint8Array([2]))));
  return join(salt, new Uint8Array([0, 0, 16, 0, ours.length]), ours, body);
}

async function send(item, key) {
  try {
    const res = await fetch(item.endpoint, {
      method: "POST",
      redirect: "manual",
      headers: {
        Authorization: await vapidHeader(item.endpoint, key),
        "Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream", TTL: "43200", Urgency: "normal",
      },
      body: await encrypt(item, JSON.stringify({ title: item.title, body: item.body, open: item.open || "" })),
    });
    if (res.status === 404 || res.status === 410) await rpc("rr_push_drop", { p_endpoint: item.endpoint }); // app removed or turned off
    else if (!res.ok) console.error("push refused", new URL(item.endpoint).host, res.status, (await res.text()).slice(0, 200));
    return res.status;
  } catch (e) {
    console.error("push failed", String(e));
    return 0;
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  try {
    const key = await getKey();
    if (req.method === "GET") return Response.json({ key: key.public }, { headers: CORS });
    const items = await rpc("rr_push_claim");
    const results = await Promise.all(items.map((i) => send(i, key)));
    return Response.json({ sent: results.filter((s) => s >= 200 && s < 300).length, of: results.length }, { headers: CORS });
  } catch (e) {
    console.error(String(e));
    return Response.json({ error: "Something went wrong" }, { status: 500, headers: CORS });
  }
});
