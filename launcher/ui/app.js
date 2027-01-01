// OX Launcher. Copyright (c) 2026 OX. Apache-2.0.
// OX Launcher page logic. Talks to the C# host via chrome.webview messages.
"use strict";

// ------------------------------------------------------------------ host bridge
const host = (() => {
  const wv = window.chrome && window.chrome.webview;
  const pending = new Map();
  const listeners = {};
  let next = 1;
  if (wv) wv.addEventListener("message", (e) => {
    const m = e.data;
    if (m && m.event) { (listeners[m.event] || []).forEach((f) => f(m.data)); return; }
    const p = pending.get(m.id);
    if (!p) return;
    pending.delete(m.id);
    m.ok ? p.resolve(m.data) : p.reject(new Error(m.error || "failed"));
  });
  return {
    call(cmd, args) {
      if (!wv) return Promise.reject(new Error("not running inside the launcher"));
      const id = next++;
      return new Promise((resolve, reject) => { pending.set(id, { resolve, reject }); wv.postMessage({ id, cmd, args: args || {} }); });
    },
    on(ev, f) { (listeners[ev] = listeners[ev] || []).push(f); },
  };
})();

const $ = (s) => document.querySelector(s);
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
function setHero(url) {
  const img = $("#heroCustom");
  if (url) { if (img.getAttribute("src") !== url) img.src = url; img.hidden = false; $("#heroShade").hidden = false; $("#hero").classList.add("has-custom"); }
  else { img.hidden = true; img.removeAttribute("src"); $("#heroShade").hidden = true; $("#hero").classList.remove("has-custom"); }
}
let toastTimer;
function toast(msg, err) {
  const t = $("#toast");
  t.textContent = msg; t.className = "toast" + (err ? " err" : ""); t.hidden = false;
  clearTimeout(toastTimer); toastTimer = setTimeout(() => (t.hidden = true), err ? 6000 : 3000);
}
async function call(cmd, args) {
  try { return await host.call(cmd, args); } catch (e) { toast(e.message, true); throw e; }
}

// ------------------------------------------------------------------ ranks (mirror of MatchReporter GameRank)
const TIERS = ["Bronze", "Silver", "Gold", "Platinum", "Diamond", "Proelium", "Champion"];
const ROMAN = { 4: "IV", 3: "III", 2: "II", 1: "I" };
function gameRank(rp, pos) {
  rp = Math.max(0, rp || 0);
  if (rp >= 7200 && pos && pos <= 10) { const d = 4 - Math.min(3, Math.floor((rp - 7200) / 300)); return { tier: 6, div: d, label: "Champion " + ROMAN[d] }; }
  if (rp >= 7200) return { tier: 5, div: 1, label: "Proelium I" };
  const i = Math.min(5, Math.floor(rp / 1200)), d = 4 - Math.min(3, Math.floor((rp - i * 1200) / 300));
  return { tier: i, div: d, label: TIERS[i] + " " + ROMAN[d] };
}
const emblem = (r) => `img/ranks/${TIERS[r.tier].toLowerCase()}_${ROMAN[r.div].toLowerCase()}.png`;
function divProgress(rp, r) {
  if (r.tier >= 5 && rp >= 7200) return 1;
  return ((rp % 300) / 300);
}

// ------------------------------------------------------------------ data
const data = { state: null, me: "", ratings: [], test: [], feed: [], pass: [], rewards: [] };

function parseRatings(text) {
  const out = [];
  (text || "").split(/\r?\n/).forEach((l) => {
    if (!l.trim() || l.startsWith("#")) return;
    const f = l.split("|").map((x) => x.trim());
    if (f.length < 10) return;
    out.push({ key: f[0], name: f[1], rp: +f[2], matches: +f[3], wins: +f[4], losses: +f[5], kills: +f[7], deaths: +f[8],
      bot: f[9] === "bot", peak: +(f[10] || f[2]), top3: +(f[13] || 0) });
  });
  out.sort((a, b) => b.rp - a.rp);
  return out;
}
function parseFeed(text) {
  const matches = [];
  let cur = null;
  (text || "").split(/\r?\n/).forEach((l) => {
    const f = l.split("|");
    if (f[0] === "match") { cur = { t: +f[1], map: f[2], squads: +f[3], winner: f[4], test: f[5] === "1", players: [] }; matches.push(cur); }
    else if (f[0] === "p" && cur) cur.players.push({ name: f[2], place: +f[3], of: +f[4], delta: +f[5], rp: +f[6], tier: f[7], kills: +f[8], move: f[9] });
  });
  return matches.reverse();
}
function parsePipe(text, min) {
  return (text || "").split(/\r?\n/).filter((l) => l.trim() && !l.trim().startsWith("#")).map((l) => l.split("|").map((x) => x.trim())).filter((f) => f.length >= min);
}

async function loadData() {
  const read = (p) => host.call("readMod", { path: p }).catch(() => null);
  const [me, r, rt, feed, pass, rewards] = await Promise.all([
    read("MatchReporter\\me.txt"), read("MatchReporter\\ratings.txt"), read("MatchReporter\\ratings-test.txt"),
    read("MatchReporter\\feed.txt"), read("OXPass\\pass.txt"), read("OXPass\\rewards.txt"),
  ]);
  data.me = (me || "").trim();
  data.ratings = parseRatings(r).filter((x) => !x.bot);
  data.test = parseRatings(rt);
  data.feed = parseFeed(feed);
  data.pass = parsePipe(pass, 2).map((f) => ({ name: f[0], xp: +f[1], last: f[2] || "" })).sort((a, b) => b.xp - a.xp);
  data.rewards = parsePipe(rewards, 3).map((f) => ({ level: +f[0], type: f[1], value: f[2] })).filter((x) => x.level > 0);
}

const passLevel = (xp) => Math.min(50, 1 + Math.floor((xp || 0) / 1000));

// ------------------------------------------------------------------ render
function renderState() {
  const s = data.state;
  if (!s) return;
  const play = $("#play"), st = $("#playStatus");
  play.classList.toggle("running", !!s.running);
  play.textContent = s.running ? "RUNNING" : "PLAY";
  play.disabled = !s.gameFound || s.running;
  st.textContent = !s.gameFound ? "Splitgate 2 not found. Set the folder in Settings."
    : s.running ? "Splitgate 2 is running. Close it to change mods."
    : s.oxInstalled ? "OX " + s.oxInstalled + " ready." : s.oxPresent ? "OX mods found (installed by hand)." : "OX isn't installed yet.";

  const checks = [
    [s.gameFound, "Splitgate 2", s.gameFound ? s.gameDir : "Not found"],
    [s.ue4ss ? true : (s.ue4ssBundled ? "warn" : false), "UE4SS mod loader", s.ue4ss ? "Installed" : (s.ue4ssBundled ? "Not installed yet. Install OX installs it." : "Install it with SGL first (Mods tab), then come back.")],
    [s.gameBuild ? (s.gamePatched ? "warn" : true) : "warn", "Game build", s.gameBuild ? (s.gamePatched ? `${s.gameBuild} (new, not tested with OX yet)` : `${s.gameBuild}`) : "Couldn't read it from Steam"],
    [s.gcfix ? true : (s.ue4ss ? "warn" : false), "UE4SS crash fix", s.gcfix ? "Applied" : "Applied when you install OX"],
    [s.oxInstalled || s.oxPresent ? (s.oxInstalled && s.oxBundled && s.oxInstalled < s.oxBundled ? "warn" : true) : false, "OX mods",
      s.oxInstalled ? (s.oxBundled && s.oxInstalled < s.oxBundled ? `${s.oxInstalled} installed, ${s.oxBundled} available` : `${s.oxInstalled}, up to date`)
      : s.oxPresent ? "Present (not installed by the launcher)" : "Not installed"],
  ];
  $("#checks").innerHTML = checks.map(([ok, t, d]) =>
    `<li><span class="dot ${ok === true ? "ok" : ok === "warn" ? "warn" : "bad"}"></span><div><div>${esc(t)}</div><div class="detail">${esc(d)}</div></div></li>`).join("");
  const ib = $("#install");
  const upd = s.oxInstalled && s.oxBundled && s.oxInstalled < s.oxBundled;
  ib.textContent = s.oxInstalled ? (upd ? "Update OX" : "Reinstall OX") : "Install OX";
  ib.disabled = !s.gameFound || (!s.ue4ss && !s.ue4ssBundled) || s.running || !s.oxBundled;
  $("#installNote").textContent = s.running ? "Close the game first." : "Your ranks, bans, pass progress and settings are kept.";

  $("#gameDir").textContent = s.gameDir || "Not found";
  $("#aboutVer").textContent = "Version " + s.version + (s.oxBundled ? " · OX payload " + s.oxBundled : "");
  $("#afterLaunch").value = (s.settings && s.settings.afterLaunch) || "keep";
  setHero(s.hero || "hero.png");   // the OX chibi Valk is the default; Settings > Hero art overrides it
  renderMods();
  renderPatch();
}

function renderPatch() {
  const s = data.state;
  const on = $("#modsOn"), tg = on.closest(".mods-toggle");
  on.checked = !s.modsOff;
  on.disabled = s.running || !s.gameFound || (!s.ue4ss && !s.modsOff);
  tg.classList.toggle("off", !!s.modsOff);
  $("#modsOnText").textContent = s.modsOff ? "Mods off: Splitgate starts vanilla" : "Mods on";
  if (s.modsOff && !s.running && s.gameFound) $("#playStatus").textContent = "Mods are off. Splitgate will start without UE4SS.";

  const b = $("#patchBanner"), crash = s.lastCrash;
  let show = false;
  if (s.gameUpdating) {
    show = true; b.className = "banner info";
    $("#patchTitle").textContent = "Steam is updating Splitgate";
    $("#patchText").textContent = "Wait for Steam to finish before playing with mods.";
  } else if (crash && !s.modsOff) {
    show = true; b.className = "banner";
    $("#patchTitle").textContent = "Splitgate crashed with mods on";
    $("#patchText").textContent = `${crash.time}, after ${crash.minutes} min (game build ${crash.build}). Play without mods, or turn mods off one at a time on the Mods page to find the cause.`;
  } else if (s.gamePatched && !s.modsOff) {
    show = true; b.className = "banner";
    $("#patchTitle").textContent = "Splitgate was updated";
    $("#patchText").textContent = `Game build ${s.gameBuild}. OX was tested on build ${s.testedBuild || s.modsBuild || "?"}. Game patches can break mods until OX ships a fix. Try it, or play without mods for now.`;
  }
  b.hidden = !show;
  $("#patchAck").hidden = !!s.gameUpdating;
}

function renderPlayer() {
  const me = data.me && data.ratings.find((r) => r.name.toLowerCase() === data.me.toLowerCase());
  const pass = data.me && data.pass.find((p) => p.name.toLowerCase() === data.me.toLowerCase());
  if (!data.me) { $("#playerCard").innerHTML = ""; return; }
  const rp = me ? me.rp : 0, pos = me ? data.ratings.indexOf(me) + 1 : 0, r = gameRank(rp, pos);
  call("presence", { name: data.me, rank: me ? `${r.label} · ${rp} RP` : "Unranked" }).catch(() => {});   // Discord status
  $("#playerCard").innerHTML = `<img src="${emblem(r)}" alt="">
    <div style="flex:1;min-width:0"><div class="pc-name">${esc(data.me)}</div><div class="pc-tier">${esc(r.label)} &middot; ${rp} RP</div>
    <div class="bar"><i style="width:${Math.round(divProgress(rp, r) * 100)}%"></i></div>
    <div class="pc-meta">${me ? `#${pos} &middot; ${me.matches} matches` : "Unranked"}${pass ? ` &middot; Pass Lv ${passLevel(pass.xp)}` : ""}</div></div>`;
}

function renderRecent() {
  const el = $("#recent");
  const list = data.feed.filter((m) => !m.test).slice(0, 6);
  if (!list.length) { el.innerHTML = `<div class="empty">No ranked matches on this PC yet.</div>`; return; }
  el.innerHTML = list.map((m) => {
    const p = m.players.find((x) => data.me && x.name.toLowerCase() === data.me.toLowerCase()) || m.players[0];
    const when = new Date(m.t * 1000).toLocaleString(undefined, { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });
    const d = p ? p.delta : 0;
    return `<div class="match"><div class="place ${p && p.place === 1 ? "p1" : ""}">${p ? "#" + p.place : "-"}</div>
      <div><div class="map">${esc(m.map)}</div><div class="sub">${esc(when)} &middot; ${m.squads} squads${p ? ` &middot; ${p.kills} kills &middot; ${esc(p.tier)}` : ""}</div></div>
      <div class="delta ${d > 0 ? "up" : d < 0 ? "down" : ""}">${p ? (d > 0 ? "+" : "") + d + " RP" : ""}</div></div>`;
  }).join("");
}

let board = "real";
function renderBoard() {
  const rows = board === "real" ? data.ratings : data.test;
  $("#boardEmpty").hidden = rows.length > 0;
  $("#board").innerHTML = rows.slice(0, 200).map((p, i) => {
    const r = gameRank(p.rp, i + 1), me = data.me && p.name.toLowerCase() === data.me.toLowerCase();
    return `<tr class="${me ? "me" : ""}"><td class="pos">${i + 1}</td><td class="name">${esc(p.name)}${p.bot ? '<span class="tag">bot</span>' : ""}${me ? '<span class="tag">you</span>' : ""}</td>
      <td><div class="rank"><img src="${emblem(r)}" alt="">${esc(r.label)}</div></td><td class="r">${p.rp}</td><td class="r">${p.matches}</td><td class="r">${p.wins}</td>
      <td class="r">${p.top3}</td><td class="r">${(p.kills / Math.max(1, p.deaths)).toFixed(2)}</td><td class="r">${p.peak}</td></tr>`;
  }).join("");
}

function renderPass() {
  const me = data.me && data.pass.find((p) => p.name.toLowerCase() === data.me.toLowerCase());
  const xp = me ? me.xp : 0, lv = passLevel(xp), into = lv >= 50 ? 1000 : xp - (lv - 1) * 1000;
  $("#passSummary").innerHTML = `<div class="lvl-big">${lv}</div><div><div class="label">${esc(data.me || "You")} &middot; Level ${lv} of 50</div>
    <div class="bar"><i style="width:${into / 10}%"></i></div><div class="muted small" style="margin-top:6px">${lv >= 50 ? "Max level" : `${into} / 1000 XP to level ${lv + 1}`}</div></div>`;
  const labels = { title: "Title", badge: "Badge", banner: "Banner", color: "Name colour", unlock: "Cosmetic" };
  $("#track").innerHTML = data.rewards.map((r) => `<div class="tier ${r.level <= lv ? "got" : "locked"} ${r.level === lv ? "cur" : ""}">
      <div class="n">${r.level}</div><div><div class="kind">${esc(labels[r.type] || r.type)}</div><div class="val">${esc(r.value)}</div></div></div>`).join("");
  const cur = $("#track .cur");
  if (cur) cur.scrollIntoView({ inline: "center", block: "nearest" });
  $("#passBoard").innerHTML = data.pass.slice(0, 100).map((p, i) => `<tr class="${me === p ? "me" : ""}"><td class="pos">${i + 1}</td><td class="name">${esc(p.name)}</td>
    <td class="r">${passLevel(p.xp)}</td><td class="r">${p.xp}</td><td class="r muted">${esc(p.last)}</td></tr>`).join("");
}

const MOD_INFO = {
  HostTools: "Kick, ban and a safe !start for lobby hosts. !help in chat.",
  MatchReporter: "Ranked BR: RP, tiers, match history, !top and !rank.",
  PerfBoost: "Hosting performance: BR profile, auto quality, F11 toggle, !fps.",
  LeaderboardUI: "In-game leaderboard, ranked and OX Pass pages (F12).",
  OXPass: "The OX Pass: XP from matches, 50 levels of rewards.",
  OXComp: "Comp mode: ready check, Bo3/Bo5, POI claims.",
  OXQueue: "Serverless queue through custom lobbies (Ctrl+Q).",
  OXMusic: "Plays your own songs in the game: !play, !skip, !stop, !vol.",
  OXDiscord: "Posts match results to a Discord webhook (set it in Settings).",
  OXDev: "Developer tools. Leave off.",
  OXShieldWatch: "Diagnostics for the shield-popping bug.",
  OXSkins: "Experimental colour presets.",
};
function renderMods() {
  const s = data.state;
  const card = (m) => `<div class="mod"><div class="info"><div class="t">${esc(m.name)}${m.pack ? `<span class="tag pack-tag">${esc(m.pack)}</span>` : ""}</div><div class="d">${esc(MOD_INFO[m.name] || "UE4SS mod")}</div></div>
    <label class="switch" title="${m.on ? "On" : "Off"}"><input type="checkbox" data-mod="${esc(m.name)}" ${m.on ? "checked" : ""} ${s.running ? "disabled" : ""}><span></span></label></div>`;
  const mods = s.mods || [];
  $("#oxMods").innerHTML = mods.filter((m) => m.ox).map(card).join("") || `<div class="muted">No OX mods installed. Install from the Play tab.</div>`;
  $("#otherMods").innerHTML = mods.filter((m) => !m.ox).map(card).join("") || `<div class="muted">None.</div>`;
}

const BR_FILE = "HostTools\\brsettings.txt";
// The player's own Big Shield key: a line in the same file, read by the mod every 5 seconds. "" = the key from the item list.
// The player's own Warp key (2026-12-29) is a line in it too; as long as there is none, the launcher asks for it when it opens.
let bigKey = "", warpKey = "", pickingKey = "";             // pickingKey: "", "big" or "warp"
const KEY_OK = /^([B-CE-RT-VX-Z]|[0-9]|MOUSE[345])$/;       // not W A S D
const readKey = (name, text) => { const m = new RegExp("^\\s*" + name + "\\s*=\\s*(\\w+)\\s*$", "im").exec(text || ""); return m && KEY_OK.test(m[1].toUpperCase()) ? m[1].toUpperCase() : ""; };
const keyLabel = (k) => k.startsWith("MOUSE") ? "Mouse " + k.slice(5) : k;
function renderBigKey() {
  $("#bigKey").textContent = pickingKey === "big" ? "Press a key..." : bigKey ? keyLabel(bigKey) : "Not changed";
  $("#warpKey").textContent = $("#warpAskKey").textContent = pickingKey === "warp" ? "Press a key..." : keyLabel(warpKey || "J");
  $("#warpKeyReset").disabled = !warpKey || warpKey === "J";
  $("#bigKeyReset").disabled = !bigKey;
}
const brText = () => [...document.querySelectorAll(".br-set")].map((b) => b.dataset.br + "=" + (b.checked ? "on" : "off")).join("\n") + "\n" + (bigKey ? "bigshieldkey=" + bigKey + "\n" : "") + (warpKey ? "warpkey=" + warpKey + "\n" : "");
async function setBigKey(k) {
  const old = bigKey;
  bigKey = k; pickingKey = ""; renderBigKey();
  try { await call("writeMod", { path: BR_FILE, text: brText() }); toast(k ? "Big Shield key: " + keyLabel(k) + ". Works within 5 seconds, even in a match." : "Big Shield uses the key from the item list again."); }
  catch (e) { bigKey = old; renderBigKey(); }
}
async function setWarpKey(k) {                             // true = saved
  const old = warpKey;
  warpKey = k; pickingKey = ""; renderBigKey();
  try { await call("writeMod", { path: BR_FILE, text: brText() }); toast("Warp key: " + keyLabel(k) + ". It works when the host turns Warp on."); return true; }
  catch (e) { warpKey = old; renderBigKey(); return false; }
}
// What another OX feature of this player uses already, or ""
const FACTION_KEYS = { B: "slam", Z: "rush", H: "hack", Q: "wall", G: "frag", T: "smoke", Y: "heal", U: "stim" };      // OXFactions/abilities.txt
function keyTaken(k) {
  if (pickingKey === "warp" && k === bigKey) return "your Big Shield";
  if (pickingKey === "warp" && FACTION_KEYS[k]) return "the OX Factions " + FACTION_KEYS[k] + " ability";
  if (pickingKey === "big" && k === (warpKey || "J")) return "your Warp";
  if (k === ($("#tpSideKey").value.trim().toUpperCase() || "N")) return "the third-person camera";
  return "";
}
function pickedKey(e, k) {
  if (!pickingKey) return;
  e.preventDefault(); e.stopPropagation();
  if (k === "ESCAPE") { pickingKey = ""; renderBigKey(); return; }
  if (!KEY_OK.test(k)) { toast("Use a letter (not W, A, S or D), a number, or mouse button 3, 4 or 5.", true); return; }
  if (keyTaken(k)) { toast(keyLabel(k) + " is already the key for " + keyTaken(k) + ". Pick another one.", true); return; }
  if (pickingKey === "warp") setWarpKey(k); else setBigKey(k);
}
$("#bigKey").addEventListener("click", () => { pickingKey = "big"; renderBigKey(); });
for (const id of ["#warpKey", "#warpAskKey"]) $(id).addEventListener("click", () => { pickingKey = "warp"; renderBigKey(); });
$("#warpKeyReset").addEventListener("click", () => setWarpKey("J"));
// Asked once, when the launcher opens: OX is installed, no key chosen yet, no other window in the way
let warpAsked = false;
function askWarpKey() {
  const s = data.state;
  if (warpAsked || warpKey || !s || !s.gameFound || !(s.oxInstalled || s.oxPresent) || !modal.el.hidden) return;
  warpAsked = true; renderBigKey();
  $("#warpAsk").hidden = false; $("#warpAskKey").focus();
}
$("#warpAskLater").addEventListener("click", () => { pickingKey = ""; renderBigKey(); $("#warpAsk").hidden = true; });
$("#warpAskSave").addEventListener("click", async () => { if (await setWarpKey(warpKey || "J")) $("#warpAsk").hidden = true; });
$("#bigKeyReset").addEventListener("click", () => setBigKey(""));
window.addEventListener("keydown", (e) => pickedKey(e, /^(Digit|Numpad)\d$/.test(e.code) ? (e.code.startsWith("Digit") ? e.code.slice(5) : "NUMPAD") : e.key.toUpperCase()), true);
window.addEventListener("mousedown", (e) => { if (e.button === 1 || e.button > 2) pickedKey(e, e.button === 1 ? "MOUSE3" : "MOUSE" + (e.button + 1)); }, true);
window.addEventListener("mouseup", (e) => { if (e.button > 2) e.preventDefault(); }, true);      // mouse 4 is also "back"
window.addEventListener("blur", () => { if (pickingKey) { pickingKey = ""; renderBigKey(); } });

// ------------------------------------------------------------------ own Battle Royale items (HostTools\items.txt, read by the mod)
const ITEM_FILE = "HostTools\\items.txt";
const ITEM_FX = {
  shield: ["Fills the shield", "Shield pieces (8 = all)", 8],
  heal: ["Heals", "Healing pulses", 8],
  speed: ["Runs faster", "Seconds of speed", 30],
};
const BIG_SHIELD = { name: "Big Shield", fx: "shield", amount: 8, secs: 3, start: 1, most: 2, key: 5, where: ["crates", "stations", "packages"], floor: 6, chance: 0, pack: 50, image: "" };
// where an item is found: the words in items.txt and what the page calls them
const PLACES = { floor: "On the floor", crates: "In crates", stations: "At buy stations", packages: "In care packages" };
function parsePlaces(t) {
  t = (t || "yes").toLowerCase();
  if (t === "yes") return [...BIG_SHIELD.where];
  return Object.keys(PLACES).filter((k) => t.split(/[^a-z]+/).some((w) => w === k || w + "s" === k));
}
const clampNum = (v, min, max, def) => { const n = Math.round(+v); return v === undefined || v === "" || isNaN(n) ? def : Math.max(min, Math.min(max, n)); };
// own effects (HostTools\\effects.txt): name | effect, ability or code | path or function | times or seconds
// Other players' OX looks: OXSkins reads this file (no file or "on" = shown). Your own skin is never affected.
const OTHERS_FILE = "OXSkins\\others.txt";
const TPFOV_FILE = "OXSkins\\tpfov.txt", TPSIDE_FILE = "OXSkins\\tpside.txt", TPWALL_FILE = "OXSkins\\tpwall.txt";
// keys the shoulder swap may use: a letter, a digit word or F1-F12 (names as UE4SS Key.* knows them)
const TP_KEY_OK = /^([A-Z]|F([1-9]|1[0-2])|ZERO|ONE|TWO|THREE|FOUR|FIVE|SIX|SEVEN|EIGHT|NINE|MIDDLE_MOUSE_BUTTON|THUMB_MOUSE_BUTTON|THUMB_MOUSE_BUTTON2|TAB|CAPS_LOCK)$/;
const WELCOME_FILE = "MatchReporter\\welcome.txt";
const FX_FILE = "HostTools\\effects.txt", ZONE_FILE = "HostTools\\zonecolor.txt", ZONE_DEFAULT = "#b340ff";
const FX_BUILTIN = { shield: ITEM_FX.shield, heal: ITEM_FX.heal, speed: ITEM_FX.speed, damage: ["Shoots, reloads and runs faster", "Seconds it lasts", 30],
  storm: ["The zone can't hurt you", "Seconds it lasts", 30], jump: ["Big jump", "How high (1 to 8)", 8], ice: ["Slides very fast", "Seconds it lasts", 30] };
Object.assign(ITEM_FX, FX_BUILTIN);
function ownEffects(text) {
  for (const k in ITEM_FX) delete ITEM_FX[k];
  Object.assign(ITEM_FX, FX_BUILTIN);
  for (const line of (text || "").split(/\r?\n/)) {
    const f = line.split("|").map((x) => x.trim());
    const name = (f[0] || "").toLowerCase(), kind = (f[1] || "").toLowerCase();
    if (line.trim().startsWith("#") || !/^\w{1,24}$/.test(name) || !["effect", "ability", "code"].includes(kind) || (ITEM_FX[name] && !(FX_LATER.includes(name) && ITEM_FX[name] === FX_BUILTIN[name]))) continue;
    const secs = kind === "effect" && (f[3] || "").toLowerCase() === "seconds";
    ITEM_FX[name] = ["Own: " + name, kind === "code" ? "Amount (for your code)" : secs ? "Seconds it lasts" : "How many times", kind === "code" ? 9999 : secs ? 30 : 8];
  }
}
const FX_LATER = ["storm", "jump", "ice"];      // newer names: your own effect with the same name goes first, like in the mod
let items = [], itemsDirty = false, fxDirty = false;
function parseItems(text) {
  if (text === null || text === undefined) return [{ ...BIG_SHIELD, where: [...BIG_SHIELD.where] }];
  return text.split(/\r?\n/).filter((l) => l.trim() && !l.trim().startsWith("#")).map((l) => {
    const f = l.split("|").map((x) => x.trim());
    return { name: f[0], fx: (f[1] || "shield").toLowerCase(), amount: clampNum(f[2], 1, 9999, 8), secs: clampNum(f[3], 1, 20, 6), start: clampNum(f[4], 0, 5, 1), most: clampNum(f[5], 1, 5, 2),
      key: clampNum(f[6], 5, 9, 5), where: parsePlaces(f[7]), floor: clampNum(f[8], 1, 20, 6), chance: clampNum(f[9], 0, 100, 0), pack: clampNum(f[10], 1, 100, 50),
      image: /^[\w-]+\.png$/.test(f[11] || "") ? f[11] : "" };
  }).slice(0, 5);
}
// pictures: made 128 x 128 here, kept as HostTools\item_images\<name>.png, which the mod puts on the item's inventory tile
const pictures = {};
async function itemPicture(file) {
  if (!pictures[file]) pictures[file] = await host.call("item.image.get", { file }).catch(() => null);
  return pictures[file];
}
async function pickPicture(it, f) {
  try {
    const bmp = await createImageBitmap(f), c = document.createElement("canvas"), k = Math.min(128 / bmp.width, 128 / bmp.height);
    c.width = c.height = 128;
    c.getContext("2d").drawImage(bmp, (128 - bmp.width * k) / 2, (128 - bmp.height * k) / 2, bmp.width * k, bmp.height * k);
    const url = c.toDataURL("image/png"), name = (it.name.toLowerCase().replace(/[^a-z0-9]+/g, "_").replace(/^_+|_+$/g, "") || "item") + "_" + Date.now().toString(36) + ".png";
    await call("item.image.set", { file: name, data: url.split(",")[1] });
    pictures[name] = url; it.image = name; itemsDirty = true; renderItems();
    toast("Picture added. Press Save items to keep it.");
  } catch (e) { toast("That picture can't be used: " + e.message, true); }
}
function renderItems() {
  const box = $("#itemList");
  box.textContent = "";
  items.forEach((it, i) => {
    const el = document.createElement("div");
    el.className = "panel item-card";
    const field = (label, input) => { const l = document.createElement("label"); l.append(label, input); el.append(l); return input; };
    const make = (type, value, key, min, max) => {
      const x = document.createElement("input");
      x.type = type;
      if (type === "checkbox") x.checked = value; else x.value = value;
      if (type === "number") { x.min = min; x.max = max; }
      if (type === "text") x.maxLength = 24;
      x.addEventListener("change", () => {
        itemsDirty = true;
        if (type === "number") { x.value = Math.max(min, Math.min(max, Math.round(+x.value) || min)); it[key] = +x.value; }
        else if (type === "checkbox") it[key] = x.checked;
        else { x.value = x.value.replace(/[^A-Za-z0-9 '\-]/g, ""); it[key] = x.value; }
      });
      return x;
    };
    field("Name", make("text", it.name, "name"));
    const sel = document.createElement("select");
    for (const k in ITEM_FX) sel.add(new Option(ITEM_FX[k][0], k, false, k === it.fx));
    if (!ITEM_FX[it.fx]) sel.add(new Option("Missing effect: " + it.fx, it.fx, true, true));      // never turned into another effect without a word
    const fx = ITEM_FX[it.fx] || ["", "Amount", 9999];
    sel.addEventListener("change", () => { it.fx = sel.value; it.amount = Math.min(it.amount, ITEM_FX[it.fx][2]); itemsDirty = true; renderItems(); });
    field("What it does", sel);
    field(fx[1], make("number", it.amount, "amount", 1, fx[2]));
    field("Seconds to use", make("number", it.secs, "secs", 1, 20));
    field("You start with", make("number", it.start, "start", 0, 5));
    field("Most you can carry", make("number", it.most, "most", 1, 5));
    field("Key (5 to 9)", make("number", it.key, "key", 5, 9));
    const places = document.createElement("div");
    places.className = "item-places";
    const head = document.createElement("span"); head.textContent = "Where players find it"; places.append(head);
    for (const k in PLACES) {
      const l = document.createElement("label"), x = document.createElement("input");
      x.type = "checkbox"; x.checked = it.where.includes(k); x.dataset.place = k;
      x.addEventListener("change", () => { it.where = Object.keys(PLACES).filter((p) => p === k ? x.checked : it.where.includes(p)); itemsDirty = true; renderItems(); });
      l.append(x, PLACES[k]); places.append(l);
    }
    el.append(places);
    if (it.where.includes("floor")) field("How many on the floor", make("number", it.floor, "floor", 1, 20));
    if (it.where.includes("crates")) field("Chance in a crate, % (0 = by crate color)", make("number", it.chance, "chance", 0, 100));
    if (it.where.includes("packages")) field("Chance in a care package, %", make("number", it.pack, "pack", 1, 100));
    const pic = document.createElement("div");
    pic.className = "item-pic";
    const img = document.createElement("img"); img.alt = ""; img.hidden = true;
    if (it.image) itemPicture(it.image).then((u) => { if (u) { img.src = u; img.hidden = false; } });
    const file = document.createElement("input"); file.type = "file"; file.accept = "image/*"; file.hidden = true;
    file.addEventListener("change", () => file.files[0] && pickPicture(it, file.files[0]));
    const pick = document.createElement("button"); pick.className = "btn"; pick.textContent = it.image ? "Change picture" : "Choose picture";
    pick.addEventListener("click", () => file.click());
    pic.append(img, pick, file);
    if (it.image) {
      const off = document.createElement("button"); off.className = "btn ghost"; off.textContent = "No picture";
      off.addEventListener("click", () => { it.image = ""; itemsDirty = true; renderItems(); });
      pic.append(off);
    }
    el.append(pic);
    const del = document.createElement("button");
    del.className = "btn ghost item-del"; del.textContent = "Remove";
    del.addEventListener("click", () => { items.splice(i, 1); itemsDirty = true; renderItems(); });
    el.append(del);
    box.append(el);
  });
  if (!items.length) { const e = document.createElement("div"); e.className = "muted"; e.textContent = "No items. Press Add item to make one."; box.append(e); }
  $("#addItem").disabled = items.length >= 5;
}
$("#addItem").addEventListener("click", () => {
  const key = [5, 6, 7, 8, 9].find((k) => !items.some((x) => x.key === k)) || 5;
  items.push({ ...BIG_SHIELD, where: [...BIG_SHIELD.where], name: "New item", amount: 2, secs: 3, key });
  itemsDirty = true; renderItems();
});
$("#saveItems").addEventListener("click", async () => {
  if (items.some((x) => !x.name.trim())) { toast("Give every item a name.", true); return; }
  if (new Set(items.map((x) => x.key)).size < items.length) { toast("Two items use the same key.", true); return; }
  const lost = items.find((x) => !ITEM_FX[x.fx]);
  if (lost) { toast(lost.name + " uses an effect that isn't there: " + lost.fx + ". Add it under Own effects or choose another one.", true); return; }
  const text = "# name | effect | amount | seconds | start with | carry | key | where | on the floor | crate % | package % | picture\n" +
    items.map((x) => [x.name.trim(), x.fx, x.amount, x.secs, x.start, x.most, x.key, x.where.join("+") || "no", x.floor, x.chance || "auto", x.pack, x.image].join(" | ")).join("\n") + "\n";
  try { await call("writeMod", { path: ITEM_FILE, text }); itemsDirty = false; toast("Items saved. They count from the next match you host."); } catch (e) { /* call() showed it */ }
});
async function refresh() {
  try { data.state = await host.call("state"); } catch (e) { toast(e.message, true); return; }
  renderState();
  if (data.state.gameFound) {
    await loadData();
    const tm = await host.call("readMod", { path: "MatchReporter\\testmode.txt" }).catch(() => null);
    $("#testMode").checked = !!(tm && tm.trim() === "on");
    const others = await host.call("readMod", { path: OTHERS_FILE }).catch(() => null);
    $("#othersSkins").checked = !(others && others.trim().toLowerCase() === "off");
    const fov = parseInt(await host.call("readMod", { path: TPFOV_FILE }).catch(() => null), 10);
    $("#tpFov").value = fov >= 60 && fov <= 120 ? fov : 90; $("#tpFovVal").textContent = $("#tpFov").value;
    const side = ((await host.call("readMod", { path: TPSIDE_FILE }).catch(() => null)) || "").split(/\r?\n/);
    $("#tpSide").value = /left/i.test(side[0] || "") ? "left" : "right";
    $("#tpSideKey").value = (side[1] || "").trim().toUpperCase() || "N";
    const wall = (await host.call("readMod", { path: TPWALL_FILE }).catch(() => null)) || "";
    $("#tpWall").checked = /^\s*on/i.test(wall);
    const br = (await host.call("readMod", { path: BR_FILE }).catch(() => null)) || "";
    document.querySelectorAll(".br-set").forEach((x) => { x.checked = !new RegExp("^\\s*" + x.dataset.br + "\\s*=\\s*off", "mi").test(br); });
    if (!pickingKey) { bigKey = readKey("bigshieldkey", br); warpKey = readKey("warpkey", br); renderBigKey(); }
    const fxText = await host.call("readMod", { path: FX_FILE }).catch(() => null);
    if (document.activeElement !== $("#fxText") && !fxDirty) { $("#fxText").value = fxText || ""; ownEffects(fxText); }
    const zc = ((await host.call("readMod", { path: ZONE_FILE }).catch(() => null)) || "").trim();
    if (document.activeElement !== $("#zoneColor")) $("#zoneColor").value = /^#[0-9a-f]{6}$/i.test(zc) ? zc.toLowerCase() : ZONE_DEFAULT;
    if (!itemsDirty) { items = parseItems(await host.call("readMod", { path: ITEM_FILE }).catch(() => null)); renderItems(); }
    const hello = (await host.call("readMod", { path: WELCOME_FILE }).catch(() => null)) || "";
    if (document.activeElement !== $("#welcomeText")) $("#welcomeText").value = hello.trim();
    const cfg = await host.call("readMod", { path: "OXDiscord\\config.txt" }).catch(() => null);
    const m = cfg && cfg.match(/^\s*webhook_url\s*=\s*(\S*)/m);
    $("#webhook").value = m ? m[1] : "";
  }
  renderPlayer(); renderRecent(); renderBoard(); renderPass(); renderPacks();
}

// ------------------------------------------------------------------ mod packs
const packs = { installed: [], catalog: null, catalogError: "", loading: false };
const packMeta = (p) => [p.author && "by " + p.author, p.version && "v" + p.version].filter(Boolean).join(" · ");
function renderPacks() {
  const s = data.state || {};
  const blocked = s.running || !s.gameFound || !s.ue4ss;
  $("#packsInstalled").innerHTML = packs.installed.map((p) => `<div class="pack"><div><div class="t">${esc(p.name)}</div>
      <div class="d">${esc(p.description || "")}</div><div class="m">${esc([packMeta(p), (p.mods || []).join(", ")].filter(Boolean).join(" · "))}</div></div>
      <button class="btn ghost" data-pack-remove="${esc(p.id)}" ${s.running ? "disabled" : ""}>Remove</button></div>`).join("")
    || `<div class="muted">No packs installed.</div>`;
  const cat = packs.catalog;
  $("#packsCatalog").innerHTML = packs.loading ? `<div class="muted">Loading…</div>`
    : packs.catalogError ? `<div class="muted">${esc(packs.catalogError)}</div>`
    : !cat ? `<div class="muted">Press Refresh to see community packs.</div>`
    : !cat.length ? `<div class="muted">No community packs listed yet.</div>`
    : cat.map((p) => {
        const inst = packs.installed.find((x) => x.id === p.id), upd = !!(inst && p.version && vcmp(p.version, inst.version) > 0);
        const label = upd ? "Update" : inst ? "Installed" : "Install";
        return `<div class="pack"><div><div class="t">${esc(p.name)}</div><div class="d">${esc(p.description || "")}</div>
          <div class="m">${esc(packMeta(p))}${p.size ? " · " + Math.max(1, Math.round(p.size / 1024)) + " KB" : ""}</div></div>
          <button class="btn ${inst && !upd ? "ghost" : "primary"}" data-pack-install="${esc(p.id)}" ${blocked || (inst && !upd) ? "disabled" : ""}>${label}</button></div>`;
      }).join("");
}
async function loadPacks() {
  try { const r = await host.call("packs.list"); packs.installed = r.installed || []; if (r.catalog) packs.catalog = r.catalog; } catch (e) { /* not in launcher */ }
  renderPacks();
}
async function loadCatalog() {
  packs.loading = true; packs.catalogError = ""; renderPacks();
  try {
    const r = await host.call("packs.catalog");
    if (!r.configured) packs.catalogError = "This build has no pack catalog.";
    else if (r.error) packs.catalogError = "Couldn't load the catalog: " + r.error;
    else packs.catalog = r.packs || [];
  } catch (e) { packs.catalogError = e.message; }
  packs.loading = false; renderPacks();
}
function packLogStart() { const l = $("#packLog"); l.hidden = false; l.textContent = ""; }
host.on("packs.progress", (p) => { const l = $("#packLog"); l.hidden = false; l.textContent = l.textContent.replace(/Downloading… \d+%\n$/, "") + `Downloading… ${p.pct}%\n`; });
// install/uninstall logs go to whichever log box is open
host.on("log", (line) => { const l = $("#packLog"); if (!l.hidden && $("#page-mods").classList.contains("active")) { l.textContent += line + "\n"; l.scrollTop = l.scrollHeight; } });
async function afterPackChange(msg) { if (msg) toast(msg); await refresh(); await loadPacks(); }
$("#packsCatalog").addEventListener("click", async (e) => {
  const b = e.target.closest("[data-pack-install]"); if (!b) return;
  b.disabled = true; packLogStart();
  try { const r = await call("packs.install", { id: b.dataset.packInstall }); await afterPackChange(`${r.name} installed. It loads next time Splitgate starts.`); }
  catch (err) { b.disabled = false; }
});
$("#packsInstalled").addEventListener("click", async (e) => {
  const b = e.target.closest("[data-pack-remove]"); if (!b) return;
  const p = packs.installed.find((x) => x.id === b.dataset.packRemove);
  if (!confirm(`Remove ${p ? p.name : "this pack"}? Its mods are deleted from the Mods folder.`)) return;
  try { await call("packs.remove", { id: b.dataset.packRemove }); await afterPackChange("Pack removed."); } catch (err) { /* toast shown */ }
});
$("#packFile").addEventListener("click", async () => {
  packLogStart();
  try { const r = await call("packs.installFile"); if (r) await afterPackChange(`${r.name} installed. It loads next time Splitgate starts.`); else $("#packLog").hidden = true; }
  catch (err) { /* toast shown */ }
});
$("#packRefresh").addEventListener("click", loadCatalog);
$("#packMake").addEventListener("click", () => {
  const list = ((data.state && data.state.mods) || []).filter((m) => !m.ox);
  $("#pkMods").innerHTML = list.map((m) => `<label><input type="checkbox" value="${esc(m.name)}" ${m.on ? "checked" : ""}>${esc(m.name)}</label>`).join("")
    || `<div class="muted">No non-OX mods installed to pack.</div>`;
  $("#packModal").hidden = false; $("#pkName").focus();
});
$("#pkCancel").addEventListener("click", () => ($("#packModal").hidden = true));
$("#pkSave").addEventListener("click", async () => {
  const mods = [...document.querySelectorAll("#pkMods input:checked")].map((i) => i.value);
  try {
    const r = await call("packs.export", { name: $("#pkName").value, author: $("#pkAuthor").value, version: $("#pkVersion").value, description: $("#pkDesc").value, mods });
    if (!r) return;
    $("#packModal").hidden = true;
    toast(`Saved ${r.path.split("\\").pop()}${r.skipped ? ` (${r.skipped} player-data files left out)` : ""}.`);
  } catch (err) { /* toast shown */ }
});

// ------------------------------------------------------------------ events
document.querySelectorAll(".nav").forEach((b) => b.addEventListener("click", () => {
  document.querySelectorAll(".nav").forEach((x) => x.classList.toggle("active", x === b));
  document.querySelectorAll(".page").forEach((p) => p.classList.toggle("active", p.id === "page-" + b.dataset.page));
  if (b.dataset.page === "pass") { const cur = $("#track .cur"); if (cur) cur.scrollIntoView({ inline: "center", block: "nearest" }); }
}));
document.querySelectorAll("[data-win]").forEach((b) => b.addEventListener("click", () => host.call("win", { action: b.dataset.win })));
document.querySelectorAll("#boardSeg button").forEach((b) => b.addEventListener("click", () => {
  board = b.dataset.board;
  document.querySelectorAll("#boardSeg button").forEach((x) => x.classList.toggle("on", x === b));
  renderBoard();
}));

$("#play").addEventListener("click", async () => {
  const r = await call("launch");
  if (r === "started") { $("#playStatus").textContent = "Starting Splitgate 2 through Steam…"; }
  else if (r === "running") { toast("Splitgate is already running. If you can't see it, end PortalWars2 in Task Manager and press PLAY again."); }
});
$("#install").addEventListener("click", async () => {
  const b = $("#install"), log = $("#log");
  b.disabled = true; log.hidden = false; log.textContent = "";
  try { data.state = await call("install"); toast("OX installed."); } catch (e) { /* toast shown */ }
  await refresh();
});
host.on("log", (line) => { const log = $("#log"); log.hidden = false; log.textContent += line + "\n"; log.scrollTop = log.scrollHeight; });
// the new launcher carries new OX mods: install them if the host already uses the launcher's OX.
// 2026-12-19: also when the game closes, so an update that arrived while Splitgate was open isn't skipped.
let autoOxBusy = false;
async function autoUpdateOx() {
  const s = data.state;
  if (autoOxBusy || !s) return;
  const autoOx = !(s.settings && s.settings.autoUpdateOx === false);
  if (!(autoOx && s.oxInstalled && s.oxBundled && s.oxInstalled < s.oxBundled && s.ue4ss)) return;
  if (s.running) { toast("New OX mods (" + s.oxBundled + ") will install when you close Splitgate."); return; }
  autoOxBusy = true;
  $("#log").hidden = false; $("#log").textContent = "Updating OX mods to " + s.oxBundled + "…\n";
  try { await host.call("install"); toast("OX mods updated to " + s.oxBundled + "."); } catch (e) { toast("OX mod update failed: " + e.message, true); }
  finally { autoOxBusy = false; }
  await refresh();
}
host.on("game", async (g) => { await refresh(); if (g && g.running === false) await autoUpdateOx(); });

$("#oxMods").parentElement.addEventListener("change", async (e) => {
  const i = e.target.closest("input[data-mod]");
  if (!i) return;
  try { data.state = await call("setMod", { name: i.dataset.mod, on: i.checked }); renderMods(); }
  catch (err) { i.checked = !i.checked; }
});
$("#openMods").addEventListener("click", () => call("openFolder", { which: "mods" }));
$("#openGame").addEventListener("click", () => call("openFolder", { which: "game" }));
$("#openCrashes").addEventListener("click", () => call("openFolder", { which: "crashes" }));
$("#modsOn").addEventListener("change", async (e) => {
  try { data.state = await call("loader.set", { on: e.target.checked }); renderState(); toast(e.target.checked ? "Mods on." : "Mods off. Splitgate starts vanilla until you turn them back on."); }
  catch (err) { e.target.checked = !e.target.checked; }
});
$("#patchVanilla").addEventListener("click", async () => { try { data.state = await call("loader.set", { on: false }); renderState(); toast("Mods off for now."); } catch (e) { /* toast shown */ } });
$("#patchAck").addEventListener("click", async () => { try { data.state = await call("game.ack"); renderState(); } catch (e) { /* toast shown */ } });
host.on("crash", () => refresh());
$("#openData").addEventListener("click", () => call("openFolder", { which: "data" }));
$("#openMusic").addEventListener("click", () => call("openFolder", { which: "music" }));
$("#browseGame").addEventListener("click", async () => { data.state = await call("browseGame"); refresh(); });
$("#pickHero").addEventListener("click", async () => { const r = await call("hero.pick"); if (r !== null) { setHero(r); toast("Hero art set."); } });
$("#clearHero").addEventListener("click", async () => { await call("hero.clear"); setHero("hero.png"); });
$("#afterLaunch").addEventListener("change", (e) => call("setSetting", { key: "afterLaunch", value: e.target.value }));
$("#welcomeSave").addEventListener("click", async () => {
  const text = $("#welcomeText").value.replace(/\s+/g, " ").trim();
  try { await call("writeMod", { path: WELCOME_FILE, text }); $("#welcomeText").value = text; toast(/^off$/i.test(text) ? "Welcome message is off." : text ? "Welcome message saved." : "The normal welcome message is back."); } catch (e) { /* call() showed it */ }
});
$("#zoneColor").addEventListener("change", async () => {
  try { await call("writeMod", { path: ZONE_FILE, text: $("#zoneColor").value + "\n" }); toast("Zone color saved."); } catch (e) { /* call() showed it */ }
});
$("#zoneColorReset").addEventListener("click", async () => {
  try { await call("writeMod", { path: ZONE_FILE, text: "\n" }); $("#zoneColor").value = ZONE_DEFAULT; toast("Zone color is purple again."); } catch (e) { /* call() showed it */ }
});
$("#fxText").addEventListener("input", () => { fxDirty = true; });
$("#saveFx").addEventListener("click", async () => {
  const text = $("#fxText").value.replace(/\r/g, "").trim() + "\n";
  try { await call("writeMod", { path: FX_FILE, text }); fxDirty = false; ownEffects(text); items.forEach((x) => { if (ITEM_FX[x.fx]) x.amount = Math.min(x.amount, ITEM_FX[x.fx][2]); }); renderItems(); toast("Effects saved. Pick them under \"What it does\"."); } catch (e) { /* call() showed it */ }
});
$("#openItems").addEventListener("click", () => call("openFolder", { which: "items" }));
document.querySelectorAll(".br-set").forEach((x) => x.addEventListener("change", async () => {
  try { await call("writeMod", { path: BR_FILE, text: brText() }); toast(x.dataset.br === "zone" ? "Saved. Zone " + (x.checked ? "on" : "off") + " within 5 seconds, also in a match you are hosting." : "Saved. Counts from the next match you host."); }
  catch (e) { x.checked = !x.checked; }
}));
$("#othersSkins").addEventListener("change", async (e) => {
  try { await call("writeMod", { path: OTHERS_FILE, text: e.target.checked ? "on\n" : "off\n" }); toast("Other players' skins " + (e.target.checked ? "shown" : "hidden") + ". Counts from the next match."); }
  catch (err) { e.target.checked = !e.target.checked; }
});
$("#tpFov").addEventListener("input", (e) => { $("#tpFovVal").textContent = e.target.value; });
$("#tpFov").addEventListener("change", async (e) => {
  try { await call("writeMod", { path: TPFOV_FILE, text: e.target.value + "\n" }); toast("Third person field of view: " + e.target.value); }
  catch (err) {}
});
$("#tpSideSave").addEventListener("click", async () => {
  const key = $("#tpSideKey").value.trim().toUpperCase() || "N";
  if (!TP_KEY_OK.test(key)) { toast("Use a letter, F1-F12, a number word (ONE) or MIDDLE_MOUSE_BUTTON.", true); return; }
  try { await call("writeMod", { path: TPSIDE_FILE, text: $("#tpSide").value + "\n" + key + "\n" }); toast("Camera: " + $("#tpSide").value + " shoulder, " + key + " swaps. From the next game start."); }
  catch (err) {}
});
$("#tpWall").addEventListener("change", async (e) => {
  try { await call("writeMod", { path: TPWALL_FILE, text: e.target.checked ? "on\n" : "off\n" }); toast("Camera dodges walls: " + (e.target.checked ? "on" : "off") + ". From the next game start."); }
  catch (err) { e.target.checked = !e.target.checked; }
});
$("#testMode").addEventListener("change", async (e) => {
  try { await call("writeMod", { path: "MatchReporter\\testmode.txt", text: e.target.checked ? "on" : "off" }); toast("Test mode " + (e.target.checked ? "on" : "off") + ". Applies next game start."); }
  catch (err) { e.target.checked = !e.target.checked; }
});
$("#saveWebhook").addEventListener("click", async () => {
  const url = $("#webhook").value.trim();
  if (url && !/^https:\/\/(discord\.com|discordapp\.com|ptb\.discord\.com|canary\.discord\.com)\/api\/webhooks\//.test(url)) { toast("That isn't a Discord webhook URL.", true); return; }
  let cfg = (await host.call("readMod", { path: "OXDiscord\\config.txt" }).catch(() => null)) || "";
  cfg = /^\s*webhook_url\s*=.*$/m.test(cfg) ? cfg.replace(/^\s*webhook_url\s*=.*$/m, "webhook_url = " + url) : cfg + (cfg && !cfg.endsWith("\n") ? "\n" : "") + "webhook_url = " + url + "\n";
  await call("writeMod", { path: "OXDiscord\\config.txt", text: cfg });
  toast(url ? "Webhook saved." : "Webhook removed.");
});
window.addEventListener("focus", () => refresh());

// ------------------------------------------------------------------ customize (OXCustom)
let custom = { values: {}, art: {} };
function renderCustom() {
  const v = custom.values || {};
  if (document.activeElement !== $("#cuTitle")) $("#cuTitle").value = v.title || "";
  $("#cuFramegen").value = v.framegen || "";
  document.querySelectorAll("[data-perf]").forEach((i) => (i.checked = v[i.dataset.perf] !== "off"));
  document.querySelectorAll("[data-art]").forEach((row) => {
    const url = (custom.art || {})[row.dataset.art], img = row.querySelector("img");
    if (url) img.src = url; else img.removeAttribute("src");
    img.hidden = !url; row.querySelector("[data-clear]").disabled = !url;
  });
  $("#customNote").textContent = custom.installed === false ? "Install OX first (Play page). Then you can set your own look and performance here."
    : "Your own look and performance settings. Only you see these. Changes apply the next time Splitgate starts.";
}
async function loadCustom() { custom = (await host.call("custom.get").catch(() => null)) || custom; renderCustom(); }
async function setCustom(key, value, msg) {
  try { custom = await call("custom.set", { key, value }); toast(msg || "Saved. Applies next time Splitgate starts."); } catch (e) { /* toast shown */ }
  renderCustom();
}
document.querySelector('[data-page="custom"]').addEventListener("click", loadCustom);
$("#cuTitleSave").addEventListener("click", () => setCustom("title", $("#cuTitle").value.trim()));
$("#cuFramegen").addEventListener("change", (e) => setCustom("framegen", e.target.value));
document.querySelectorAll("[data-perf]").forEach((i) => i.addEventListener("change", () => setCustom(i.dataset.perf, i.checked ? "" : "off")));
document.querySelectorAll("[data-art]").forEach((row) => {
  row.querySelector("[data-pick]").addEventListener("click", async () => {
    try { const r = await call("custom.pick", { what: row.dataset.art }); if (r) { custom = r; toast("Picture set. It shows next time Splitgate starts."); } } catch (e) { /* toast shown */ }
    renderCustom();
  });
  row.querySelector("[data-clear]").addEventListener("click", async () => {
    try { custom = await call("custom.clear", { what: row.dataset.art }); toast("Back to the default."); } catch (e) { /* toast shown */ }
    renderCustom();
  });
});

// ------------------------------------------------------------------ updates + patch notes
const vcmp = (a, b) => { const x = String(a || "0").split(".").map(Number), y = String(b || "0").split(".").map(Number);
  for (let i = 0; i < Math.max(x.length, y.length); i++) { const d = (x[i] || 0) - (y[i] || 0); if (d) return d; } return 0; };
const notesHtml = (list) => list.map((n) => `<div class="ver"><b>${esc(n.version)}</b><i>${esc(n.title || "")}</i><span>${esc(n.date || "")}</span></div>
  <ul>${(n.items || []).map((i) => `<li>${esc(i)}</li>`).join("")}</ul>`).join("");
let update = null;
const modal = { el: $("#modal"), mode: "" };
function openModal(mode, eyebrow, title, list) {
  modal.mode = mode;
  $("#modalEyebrow").textContent = eyebrow; $("#modalTitle").textContent = title;
  $("#modalNotes").innerHTML = notesHtml(list) || `<p class="muted">No patch notes.</p>`;
  $("#modalProgress").hidden = true;
  $("#modalGo").textContent = mode === "update" ? "Update now" : "Let's go";
  $("#modalLater").hidden = mode !== "update";
  $("#modalGo").disabled = $("#modalLater").disabled = false;
  modal.el.hidden = false; $("#modalGo").focus();
}
function closeModal() {
  modal.el.hidden = true;
  if (modal.mode === "whatsnew") host.call("update.seen").catch(() => {});
  setTimeout(askWarpKey, 300);
}
$("#modalLater").addEventListener("click", closeModal);
document.addEventListener("keydown", (e) => { if (e.key === "Escape" && !modal.el.hidden && !$("#modalGo").disabled) closeModal(); });
$("#modalGo").addEventListener("click", async () => {
  if (modal.mode !== "update") { closeModal(); return; }
  $("#modalGo").disabled = $("#modalLater").disabled = true;
  $("#modalProgress").hidden = false;
  try { await call("update.apply"); $("#modalProgress span").textContent = "Restarting…"; }
  catch (e) { $("#modalGo").disabled = $("#modalLater").disabled = false; $("#modalProgress span").textContent = "Update failed: " + e.message; $("#modalProgress i").style.width = "0%"; }
});
host.on("update.progress", (p) => {
  $("#modalProgress i").style.width = p.pct + "%";
  $("#modalProgress span").textContent = p.stage === "install" ? "Installing…" : `Downloading… ${p.pct}%`;
});
function showUpdate() { if (update) openModal("update", "Update available", `OX Launcher ${update.latest}`, update.notes || []); }
$("#updateBarBtn").addEventListener("click", showUpdate);

async function checkUpdates(manual) {
  $("#updateStatus").textContent = "Checking…";
  let r;
  try { r = await host.call("update.check"); } catch (e) { $("#updateStatus").textContent = e.message; return; }
  if (!r.configured) { $("#updateStatus").textContent = "This build has no update channel."; return; }
  if (r.error) { $("#updateStatus").textContent = "Couldn't check: " + r.error; if (manual) toast("Couldn't check for updates: " + r.error, true); return; }
  if (r.available) {
    update = r;
    $("#updateStatus").textContent = `Version ${r.latest} is available.`;
    $("#updateBarText").textContent = `OX Launcher ${r.latest} is out.`;
    $("#updateBar").hidden = false;
    if (modal.el.hidden) showUpdate();
  } else {
    $("#updateStatus").textContent = `Up to date (${r.current}).`;
    if (manual) toast("You're on the latest version.");
  }
}
$("#checkUpdates").addEventListener("click", () => checkUpdates(true));
$("#showNotes").addEventListener("click", async () => {
  const notes = (await host.call("update.notes").catch(() => null)) || [];
  openModal("notes", "Patch notes", "What's changed", notes);
});
$("#autoOx").addEventListener("change", (e) => call("setSetting", { key: "autoUpdateOx", value: e.target.checked }));
$("#discordStatus").addEventListener("change", (e) => call("setSetting", { key: "discordStatus", value: e.target.checked }));

const hostKeyNote = (on) => { $("#hostKeyNote").textContent = on
  ? "On: results of matches you host count on the shared leaderboard. Save an empty box to turn it off."
  : "Only for hosts the OX team gave a key. Results of matches you host then count on the shared leaderboard."; };
$("#saveHostKey").addEventListener("click", async () => {
  const b = $("#saveHostKey"); b.disabled = true;
  try { const r = await call("host.key", { key: $("#hostKey").value }); $("#hostKey").value = ""; hostKeyNote(r.on); toast(r.on ? "Host key saved" : "Host key removed"); }
  catch (e) { /* call() has shown the reason */ }
  finally { b.disabled = false; }
});

async function startup() {
  await refresh();
  loadPacks().then(() => { if (data.state && data.state.gameFound) loadCatalog(); });
  const s = data.state;
  if (!s) return;
  $("#autoOx").checked = !(s.settings && s.settings.autoUpdateOx === false);
  $("#discordStatus").checked = !(s.settings && s.settings.discordStatus === false);
  hostKeyNote(!!(s.settings && s.settings.hostKey));
  // What's new: once per version, after an update (or on first run)
  if (vcmp(s.version, s.lastSeenVersion) > 0) {
    const notes = ((await host.call("update.notes").catch(() => null)) || [])
      .filter((n) => vcmp(n.version, s.version) <= 0 && (!s.lastSeenVersion || vcmp(n.version, s.lastSeenVersion) > 0));
    if (notes.length) openModal("whatsnew", s.lastSeenVersion ? "Updated" : "Welcome", `What's new in ${s.version}`, notes);
    else host.call("update.seen").catch(() => {});
  }
  await autoUpdateOx();
  askWarpKey();
  if (modal.el.hidden) checkUpdates(false); else setTimeout(() => checkUpdates(false), 4000);
}
startup();

// ------------------------------------------------------------------ Send log (2026-12-18): the end of UE4SS.log to the OX team
$("#sendLog").addEventListener("click", async () => {
  const b = $("#sendLog"), hint = $("#sendLogHint");
  b.disabled = true; b.classList.remove("sent"); b.textContent = "SENDING...";
  try {
    const r = await call("log.send", { note: $("#sendLogNote").value });
    b.textContent = "SENT"; b.classList.add("sent");
    hint.textContent = "Sent (" + r.kb + " KB, code " + r.id + "). Tell the OX team the code: " + r.id;
    $("#sendLogNote").value = "";
    toast("Log sent. Code: " + r.id);
  } catch (e) {
    b.textContent = "SEND LOG";
    hint.textContent = e.message || "The log didn't go through.";
  } finally {
    setTimeout(() => { b.disabled = false; if (b.classList.contains("sent")) { b.textContent = "SEND LOG"; b.classList.remove("sent"); } }, 8000);
  }
});
