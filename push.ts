// eFootball Cups — push sender
// Paste this whole file into a Supabase Edge Function named exactly: push

const PUBLIC  = Deno.env.get("VAPID_PUBLIC")  ?? "";
const PRIVATE = Deno.env.get("VAPID_PRIVATE") ?? "";
const SUBJECT = Deno.env.get("VAPID_SUBJECT") ?? "mailto:admin@efcup.netlify.app";

function b64urlToBytes(s: string): Uint8Array {
  const pad = s.replace(/-/g, "+").replace(/_/g, "/");
  const bin = atob(pad + "=".repeat((4 - (pad.length % 4)) % 4));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}
function bytesToB64url(b: ArrayBuffer | Uint8Array): string {
  const u = b instanceof Uint8Array ? b : new Uint8Array(b);
  let s = "";
  for (let i = 0; i < u.length; i++) s += String.fromCharCode(u[i]);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function signingKey(): Promise<CryptoKey> {
  const pub = b64urlToBytes(PUBLIC);            // 0x04 || X(32) || Y(32)
  const jwk = {
    kty: "EC", crv: "P-256", ext: true, key_ops: ["sign"],
    x: bytesToB64url(pub.slice(1, 33)),
    y: bytesToB64url(pub.slice(33, 65)),
    d: PRIVATE,
  };
  return await crypto.subtle.importKey("jwk", jwk,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
}

async function vapidHeader(endpoint: string, key: CryptoKey): Promise<string> {
  const aud = new URL(endpoint).origin;
  const header = bytesToB64url(new TextEncoder().encode(
    JSON.stringify({ typ: "JWT", alg: "ES256" })));
  const payload = bytesToB64url(new TextEncoder().encode(JSON.stringify({
    aud, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: SUBJECT })));
  const data = new TextEncoder().encode(header + "." + payload);
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, data);
  return `vapid t=${header}.${payload}.${bytesToB64url(sig)}, k=${PUBLIC}`;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("POST only", { status: 405 });
  if (!PUBLIC || !PRIVATE) return new Response("keys missing", { status: 500 });

  let endpoints: string[] = [];
  try {
    const j = await req.json();
    endpoints = Array.isArray(j?.endpoints) ? j.endpoints.filter((e: unknown) => typeof e === "string") : [];
  } catch { /* ignore */ }
  if (!endpoints.length) return Response.json({ sent: 0 });

  const key = await signingKey();
  let sent = 0, gone: string[] = [];

  await Promise.all(endpoints.slice(0, 500).map(async (ep) => {
    try {
      const res = await fetch(ep, {
        method: "POST",
        headers: {
          "Authorization": await vapidHeader(ep, key),
          "TTL": "86400",
          "Urgency": "high",
          "Content-Length": "0",
        },
      });
      if (res.status === 404 || res.status === 410) gone.push(ep);
      else if (res.ok || res.status === 201) sent++;
    } catch { /* one bad endpoint must not stop the rest */ }
  }));

  // tidy up endpoints the browser has thrown away
  const url = Deno.env.get("SUPABASE_URL");
  const srv = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (gone.length && url && srv) {
    for (const ep of gone) {
      try {
        await fetch(`${url}/rest/v1/rpc/push_forget`, {
          method: "POST",
          headers: { "Content-Type": "application/json", apikey: srv, Authorization: `Bearer ${srv}` },
          body: JSON.stringify({ p_endpoint: ep }),
        });
      } catch { /* ignore */ }
    }
  }
  return Response.json({ sent, dropped: gone.length });
});
