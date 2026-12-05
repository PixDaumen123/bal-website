import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

// BAL-KI-Assistent: antwortet aus Bibliothek, Urteilen, Wissen und Klärungsliste – mit nummerierten Quellen.
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const TAGESLIMIT = 30;
const PRO_DOKUMENT = 2; // höchstens zwei Abschnitte aus demselben Dokument

type Treffer = { typ: string; ref_id: number; titel: string; auszug: string; quelle: string; url: string | null; seite: number | null; rang: number };
const link = (t: Treffer) =>
  ({ wissen: "#wissen", klaerung: "#frage-" + t.ref_id, urteil: "#urteil-" + t.ref_id, bibliothek: "#bibliothek-" + t.ref_id, dokument: "#bibliothek-" + t.ref_id } as Record<string, string>)[t.typ] ?? null;
const ART: Record<string, string> = { wissen: "BAL-Wissen", klaerung: "Klärungsliste", urteil: "Urteil", bibliothek: "Bibliothek", dokument: "Dokument" };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    const auth = req.headers.get("Authorization") ?? "";
    const url = Deno.env.get("SUPABASE_URL")!;
    const user = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } }, db: { schema: "bal" } });
    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { db: { schema: "bal" } }); // Projekt A: BAL liegt im Schema "bal"

    const { data: { user: u } } = await user.auth.getUser(auth.replace("Bearer ", ""));
    if (!u) return json({ error: "Nicht angemeldet" }, 401);
    const { data: p } = await user.from("profiles").select("mitglied_status,beschaeftigung,bundesland").eq("id", u.id).single();
    if (!p || p.mitglied_status !== "aktiv") return json({ error: "Nur für aktive Mitglieder" }, 403);

    const { frage, verlauf } = await req.json();
    if (!frage || typeof frage !== "string" || frage.length > 2000) return json({ error: "Bitte eine Frage (max. 2000 Zeichen) stellen." }, 400);
    const hist = (Array.isArray(verlauf) ? verlauf.slice(-6) : [])
      .filter((m: any) => (m.role === "user" || m.role === "assistant") && typeof m.content === "string")
      .map((m: any) => ({ role: m.role, content: m.content.replace(/\[\d{1,2}\]/g, "").slice(0, 4000) }));

    // Tageslimit
    const heute = new Date().toISOString().slice(0, 10);
    const { data: n } = await admin.from("ki_nutzung").select("anzahl").eq("mitglied_id", u.id).eq("tag", heute).maybeSingle();
    if ((n?.anzahl ?? 0) >= TAGESLIMIT) return json({ error: `Tageslimit von ${TAGESLIMIT} Fragen erreicht. Morgen geht es weiter.` }, 429);
    await admin.from("ki_nutzung").upsert({ mitglied_id: u.id, tag: heute, anzahl: (n?.anzahl ?? 0) + 1 });

    // Suche: aktuelle Frage plus letzte Nutzerfrage (für Rückfragen wie „Und bei Teilzeit?“)
    const vorher = [...hist].reverse().find((m) => m.role === "user")?.content ?? "";
    const { data: roh, error: se } = await user.rpc("ki_suche", { p_frage: (frage + " " + vorher.slice(0, 300)).trim(), p_anzahl: 12 });
    if (se) return json({ error: "Suche fehlgeschlagen: " + se.message }, 500);
    const zaehler: Record<string, number> = {};
    const mitText = new Set(((roh ?? []) as Treffer[]).filter((t) => t.typ === "dokument").map((t) => t.ref_id));
    const treffer = ((roh ?? []) as Treffer[]).filter((t) => {
      if (t.typ === "bibliothek" && mitText.has(t.ref_id)) return false; // Volltext-Treffer ersetzt den Katalogeintrag
      const k = t.typ + ":" + t.ref_id;
      zaehler[k] = (zaehler[k] ?? 0) + 1;
      return zaehler[k] <= PRO_DOKUMENT;
    }).slice(0, 8);
    const quellen = treffer.map((t, i) => ({ nr: i + 1, typ: t.typ, art: ART[t.typ] ?? t.typ, titel: t.titel, quelle: t.quelle, url: t.url, seite: t.seite, link: link(t) }));

    const key = Deno.env.get("ANTHROPIC_API_KEY");
    if (!key) {
      const top = treffer.slice(0, 3);
      return json({
        modus: "wissen",
        antwort: top.length
          ? "Das habe ich in unseren Quellen gefunden:\n\n" + top.map((t, i) => `**${t.titel}** [${i + 1}]\n${t.auszug.slice(0, 700)}${t.auszug.length > 700 ? " …" : ""}`).join("\n\n")
          : "Dazu habe ich in unseren Quellen noch nichts gefunden. Stell die Frage gern im Forum oder schlage sie für die Klärungsliste vor.",
        quellen: quellen.slice(0, top.length),
      });
    }

    const block = treffer.length
      ? treffer.map((t, i) => `[${i + 1}] ${ART[t.typ] ?? t.typ} – ${t.quelle}\nTitel: ${t.titel}\n${t.auszug.slice(0, 1800)}`).join("\n\n---\n\n")
      : "(keine passenden Quellen gefunden)";
    const system = `Du bist der KI-Assistent des BAL – Bund der Angestellten Lehrkräfte, eines Vereins (in Gründung) für angestellte (nicht verbeamtete) Lehrkräfte im öffentlichen Dienst in Deutschland.

So antwortest du:
- Auf Deutsch, kurz und klar, parteiisch im Sinne der angestellten Lehrkräfte: Rechte und Ansprüche offensiv aufzeigen, Fristen und konkrete nächste Schritte nennen (schriftlich geltend machen, dokumentieren, in der Klärungsliste als betroffen melden).
- Stütze dich auf die QUELLEN unten. Belege jede Sachaussage direkt danach mit der Quellennummer in eckigen Klammern, z. B. [2] oder [1][3]. Nutze nur Nummern, die es unten gibt.
- Unterscheide Urteile, die für die Lehrkraft ausgingen, von solchen, die verloren wurden – beides ist wichtig.
- Wenn die Quellen die Frage nicht beantworten, sag das offen. Allgemein bekanntes Arbeitsrecht darfst du dann ergänzen, aber kennzeichne es ausdrücklich als „allgemeiner Hinweis ohne Quelle“.
- Erfinde niemals Urteile, Aktenzeichen, Paragrafen, Zahlen oder Seitenzahlen.
- Schließe mit einem Satz, dass dies keine Rechtsberatung im Einzelfall ist.

Das fragende Mitglied ist ${p.beschaeftigung === "beamtet" ? "verbeamtet" : "angestellt"}, Bundesland: ${p.bundesland}. In Hessen gilt der TV-H statt des TV-L.

QUELLEN:
${block}`;

    const r = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({ model: Deno.env.get("KI_MODELL") ?? "claude-haiku-5-5", max_tokens: 1400, system, messages: [...hist, { role: "user", content: frage }] }),
    });
    const d = await r.json();
    if (!r.ok) return json({ error: "KI nicht erreichbar: " + (d?.error?.message ?? r.status) }, 502);
    const antwort = (d.content ?? []).map((c: any) => c.text ?? "").join("");
    const genutzt = new Set([...antwort.matchAll(/\[(\d{1,2})\]/g)].map((m) => Number(m[1])));
    return json({ modus: "ki", antwort, quellen: quellen.filter((q) => genutzt.has(q.nr)) });
  } catch (e) {
    return json({ error: String(e) }, 500);
  }
});
