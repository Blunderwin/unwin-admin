#!/usr/bin/env node
/**
 * Pull Arsenal's fixtures from the club's ECAL calendar feed and
 * upsert them into ua_games.
 *
 * Runs in GitHub Actions only: the feed link is a personal subscription
 * and the service key bypasses RLS, so both stay repo secrets. Never
 * print the feed URL. Node 20+, no dependencies.
 *
 * Env:
 *   ARSENAL_ICS_URL       the ECAL .ics subscription link (webcal:// or https://)
 *   SUPABASE_URL          https://xxxx.supabase.co
 *   SUPABASE_SERVICE_KEY  service_role key
 */
import { pathToFileURL } from "node:url";

const COMPETITIONS = [
  ["Premier League",   /premier league/i],
  ["Champions League", /champions league/i],
  ["Europa League",    /europa league/i],
  ["Conference League",/conference league/i],
  ["FA Cup",           /fa cup/i],
  ["League Cup",       /carabao|league cup|efl cup/i],
  ["Community Shield", /community shield/i],
  ["Friendly",         /friendl|pre-season|preseason/i]
];

// Unfold, then collect each VEVENT's own properties. Nested blocks
// (the VALARM reminders, which carry their own DESCRIPTION) are skipped,
// and the first occurrence of a property wins.
export function parseIcs(text){
  const lines = text.replace(/\r\n?/g, "\n").replace(/\n[ \t]/g, "").split("\n");
  const events = [];
  let ev = null, depth = 0;
  for(const raw of lines){
    const line = raw.trimEnd();
    if(line === "BEGIN:VEVENT"){ ev = {}; depth = 0; continue; }
    if(line === "END:VEVENT"){ if(ev) events.push(ev); ev = null; continue; }
    if(!ev) continue;
    if(line.startsWith("BEGIN:")){ depth++; continue; }
    if(line.startsWith("END:")){ depth--; continue; }
    if(depth > 0) continue;
    const m = line.match(/^([A-Z0-9-]+)((?:;[^:]*)?):(.*)$/);
    if(m && !(m[1] in ev)) ev[m[1]] = { params: m[2], value: m[3] };
  }
  return events;
}

const unescape = v => (v || "").replace(/\\([\\;,nN])/g, (_, c) => (c === "n" || c === "N") ? "\n" : c);

// Wall-clock time in London → UTC instant.
function londonToUtc(y, mo, d, h, mi, s){
  const guess = Date.UTC(y, mo - 1, d, h, mi, s);
  const parts = new Intl.DateTimeFormat("en-GB", {
    timeZone: "Europe/London", hourCycle: "h23",
    year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit"
  }).formatToParts(new Date(guess));
  const get = t => Number(parts.find(p => p.type === t).value);
  const shown = Date.UTC(get("year"), get("month") - 1, get("day"), get("hour"), get("minute"), get("second"));
  return new Date(guess - (shown - guess));
}

// The feed writes UTC ("...Z"). Anything else is read as London time;
// a date with no time becomes midday so it lands on the right day.
export function parseDate(prop){
  if(!prop) return null;
  const m = prop.value.match(/^(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2})(Z)?)?$/);
  if(!m) return null;
  const [y, mo, d] = [m[1], m[2], m[3]].map(Number);
  if(m[4] === undefined) return londonToUtc(y, mo, d, 12, 0, 0);
  const [h, mi, s] = [m[4], m[5], m[6]].map(Number);
  return m[7] ? new Date(Date.UTC(y, mo - 1, d, h, mi, s)) : londonToUtc(y, mo, d, h, mi, s);
}

const isArsenal = s => /\barsenal\b/i.test(s);
const tidyTeam  = s => s.replace(/\s+F\.?C\.?$/i, "").trim();

// "Watch live on UK - Sky Sports" → "Sky". Takes the UK entry when the
// line lists several; null when no broadcaster is named.
export function broadcaster(desc){
  const line = (desc.match(/watch live on([^\n]*)/i) || [])[1];
  if(line === undefined) return null;
  const uk = line.match(/\bUK\s*[-–:]\s*([^|,;]+)/i);
  const name = (uk ? uk[1] : line.replace(/^[\s:–-]+/, "").split(/[|,;]/)[0]).trim();
  return /\bsky\b/i.test(name) ? "Sky" : /\btnt\b/i.test(name) ? "TNT" : (name.slice(0, 30) || "TV");
}

// "Arsenal vs Bournemouth (H)" / "Tottenham Hotspur vs Arsenal (A)".
// The (H)/(A) tag decides the seat layout; without one, Arsenal named
// first means home.
export function toGame(ev){
  const summary = unescape(ev.SUMMARY?.value).trim();
  const uid = (ev.UID?.value || "").trim();
  if(!uid) return { skip: "no UID", summary };
  if(/\b(women|wfc|academy|u-?\d{2}s?)\b/i.test(summary)) return { skip: "not the men's first team", summary, quiet: true };

  const m = summary.match(/^(.*?)\s+(?:vs?\.?|versus)\s+(.*?)(?:\s*\(([HAN])\))?\s*$/i);
  if(!m) return { skip: "title not in 'X vs Y' form", summary };
  const [home, away, tag] = [m[1].trim(), m[2].trim(), (m[3] || "").toUpperCase()];
  if(isArsenal(home) === isArsenal(away)) return { skip: "can't tell which side is Arsenal", summary };

  const kickoff = parseDate(ev.DTSTART);
  if(!kickoff || isNaN(kickoff)) return { skip: "unreadable start time", summary };

  const venue = (tag === "H" || tag === "A") ? tag : (isArsenal(home) ? "H" : "A");
  const desc = unescape(ev.DESCRIPTION?.value);
  const lead = desc.split("\n")[0].split("|")[0].trim();
  const comp = COMPETITIONS.find(([, re]) => re.test(lead)) || COMPETITIONS.find(([, re]) => re.test(summary + " " + desc));

  return {
    row: {
      id: uid,
      source: "ics",
      kickoff: kickoff.toISOString(),
      opponent: tidyTeam(isArsenal(home) ? away : home),
      venue,
      competition: comp ? comp[0] : null,
      title: summary,
      location: unescape(ev.LOCATION?.value).trim() || null,
      tv: broadcaster(desc)
    }
  };
}

// A Premier League kick-off is TBC while its TV pick is still to come:
// no broadcaster named, and later than the last game that names one.
// Sat 15:00 games inside that window never name one (UK blackout), so
// the horizon, not the missing line, is what marks a game TBC.
export function markTbc(rows, tv){
  const isPl = r => r.competition === "Premier League";
  const horizon = Math.max(...rows.filter(r => isPl(r) && tv.has(r.id)).map(r => Date.parse(r.kickoff)));
  const known = Number.isFinite(horizon);
  for(const r of rows) r.tbc = known && isPl(r) && !tv.has(r.id) && Date.parse(r.kickoff) > horizon;
  return known ? new Date(horizon).toISOString() : null;
}

async function main(){
  const need = k => { const v = process.env[k]; if(!v){ console.error(`Missing env ${k}`); process.exit(1); } return v; };
  const ICS_URL = need("ARSENAL_ICS_URL").replace(/^webcal:/i, "https:");
  const SB_URL  = need("SUPABASE_URL").replace(/\/$/, "");
  const SB_KEY  = need("SUPABASE_SERVICE_KEY");

  const sb = async (path, init) => {
    const res = await fetch(SB_URL + "/rest/v1/" + path, {
      ...init,
      headers: { apikey: SB_KEY, Authorization: `Bearer ${SB_KEY}`, "Content-Type": "application/json", ...(init?.headers || {}) }
    });
    if(!res.ok) throw new Error(`supabase ${res.status}: ${await res.text()}`);
    return res;
  };

  const res = await fetch(ICS_URL);
  if(!res.ok) throw new Error(`calendar feed answered ${res.status}`);
  const text = await res.text();
  if(!text.includes("BEGIN:VCALENDAR")) throw new Error("calendar feed didn't return a calendar");

  const events = parseIcs(text);
  if(!events.length) throw new Error("calendar feed has no events: has the subscription lapsed?");

  const byId = new Map(), tv = new Set();
  const skipped = [];
  for(const ev of events){
    const r = toGame(ev);
    if(r.row){ byId.set(r.row.id, r.row); r.row.tv ? tv.add(r.row.id) : tv.delete(r.row.id); }
    else if(!r.quiet) skipped.push(r);
  }
  const rows = [...byId.values()];
  if(!rows.length) throw new Error("no event in the feed could be read: has its title format changed?");
  const horizon = markTbc(rows, tv);

  const runStart = new Date().toISOString();
  await sb("ua_games?on_conflict=id", {
    method: "POST",
    headers: { Prefer: "resolution=merge-duplicates,return=minimal" },
    body: JSON.stringify(rows.map(r => ({ ...r, gone: false, seen_at: runStart })))
  });

  const goneRes = await sb(
    `ua_games?source=eq.ics&gone=eq.false&seen_at=lt.${encodeURIComponent(runStart)}&kickoff=gt.${encodeURIComponent(runStart)}`,
    { method: "PATCH", headers: { Prefer: "return=representation" }, body: JSON.stringify({ gone: true }) }
  );
  const gone = await goneRes.json();

  console.log(`Feed: ${events.length} events, ${rows.length} games upserted, ${gone.length} future games no longer in the feed.`);
  if(horizon) console.log(`TV picks announced up to ${horizon}: ${rows.filter(r => r.tbc).length} Premier League games TBC.`);
  else console.log("::warning::No Premier League game names a broadcaster, so none is marked TBC.");
  for(const g of gone) console.log(`::warning::No longer in Arsenal's calendar: ${g.title || g.opponent} (${g.kickoff})`);
  for(const s of skipped) console.log(`::warning::Skipped "${s.summary}": ${s.skip}`);
}

if(process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href){
  main().catch(e => { console.error(e.message); process.exit(1); });
}
