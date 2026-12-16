// OX Launcher. Copyright (c) 2026 OX. Apache-2.0.
// Lobby music: plays the video OXMusic asks for in YouTube's own embedded player, and reports what it does.
// The player is a plain iframe (no YouTube script runs in this page); it talks over postMessage.
"use strict";
(() => {
  const MAX_S = 15 * 60;
  const YT = "https://www.youtube.com";
  const box = document.querySelector("#ytBox"), holder = document.querySelector("#ytHolder"), title = document.querySelector("#ytTitle"), sw = document.querySelector("#ytOn");
  let frame = null, seq = 0, video = "-", volume = 30, done = true, name = "", hello = 0, guard = 0, more = [], own = false, where = "";
  const ask = document.querySelector("#ytAsk");
  const idle = () => report(sw.checked ? "idle" : "off");
  sw.checked = localStorage.getItem("ytOn") !== "0";
  const report = (state) => host.call("yt.status", { state: `${seq}|${state}|${name.replace(/[|\r\n]/g, " ").slice(0, 90)}` }).catch(() => {});
  const send = (m) => { if (frame && frame.contentWindow) frame.contentWindow.postMessage(JSON.stringify(Object.assign({ id: 1, channel: "widget" }, m)), YT); };
  const cmd = (func, ...args) => send({ event: "command", func, args });
  function close() {
    clearInterval(hello); clearTimeout(guard);
    if (frame) frame.remove();
    frame = null; done = true; box.hidden = true;
  }
  function finish(state) {
    if (done) return;
    if (own && state !== "error") { close(); own = false; idle(); if (state === "notfound") toast("Nothing found for that name.", true); if (state === "banned") toast("That song is on your banned list.", true); if (state === "toolong") toast("Songs can be 15 minutes at most.", true); return; }
    if (state === "error" && more.length) { open(more.shift(), 0); return; }   // found by name: try the next result
    close();
    if (own) { own = false; idle(); toast("YouTube doesn't allow that video here.", true); return; }
    report(state);
  }
  // banned_songs.txt: words from a title, or a link. Same rule as Banned() in OXMusic.
  const BAN_FILE = "OXMusic\\banned_songs.txt";
  const plain = (t) => " " + t.toLowerCase().replace(/[\x00-\x20!-\/:-@[-`{-~]+/g, " ").trim() + " ";
  const linkId = (t) => { const m = /youtu/.test(t) && t.match(/(?:youtu\.be\/|[?&]v=|\/shorts\/|\/live\/|\/embed\/)([\w-]{11})/); return m ? m[1] : null; };
  let banned = [], playing = "", checked = false;
  const readBanned = () => host.call("readMod", { path: BAN_FILE }).then((t) => { banned = (t || "").split(/\r?\n/).map((x) => x.trim()).filter((x) => x && !x.startsWith("#")); return t; }).catch(() => "");
  // the list OX staff keep for everyone. An older server doesn't have it: then only the list on this PC counts.
  let shared = [];
  const readShared = () => fetch("https://ox-brain.oxclient.workers.dev/v1/songs/banned").then((r) => (r.ok ? r.json() : null)).then((d) => { if (d && Array.isArray(d.songs)) shared = d.songs.map(String); }).catch(() => {});
  readShared(); setInterval(readShared, 10 * 60 * 1000);
  const isBanned = () => banned.concat(shared).some((b) => { const id = linkId(b); if (id) return id === playing; const w = plain(b); return w.trim() && plain(name).includes(w); });
  // a song starts muted; it gets its sound once its title is known and isn't banned
  function check() {
    if (checked || !name) return;
    if (isBanned()) { more = []; finish("banned"); return; }
    checked = true; cmd("setVolume", volume); cmd("unMute");
  }
  let searches = 0;
  async function search(q, started) {
    const mine = ++searches;
    close(); done = false; name = q; title.textContent = "Searching: " + q; box.hidden = false;
    if (!own) report("loading");
    let ids = [];
    try { ids = await host.call("yt.find", { q }); } catch { /* no internet or YouTube changed */ }
    if (searches !== mine || done) return;
    more = ids.slice(1);
    if (ids.length) open(ids[0], started); else finish("notfound");
  }
  function open(id, started) {
    close();
    done = false; name = ""; playing = id; checked = false; title.textContent = "Loading...";
    const late = Math.floor(Date.now() / 1000) - started;                    // launcher opened in the middle of a song
    frame = document.createElement("iframe");
    frame.allow = "autoplay; encrypted-media";
    frame.referrerPolicy = "strict-origin-when-cross-origin";
    frame.src = `${YT}/embed/${id}?enablejsapi=1&autoplay=1&mute=1&playsinline=1&rel=0&origin=${encodeURIComponent(location.origin)}` + (started && late > 8 ? `&start=${late}` : "");
    holder.append(frame); box.hidden = false;
    hello = setInterval(() => send({ event: "listening" }), 500);            // until it answers
    guard = setTimeout(() => finish("error"), 25000);                        // never started: go on with the next one
    if (!own) report("loading");
  }
  window.addEventListener("message", (e) => {
    if (e.origin !== YT || !frame || e.source !== frame.contentWindow) return;
    let m; try { m = JSON.parse(e.data); } catch { return; }
    if (m.event === "onReady" || m.event === "initialDelivery") {
      clearInterval(hello);
      for (const ev of ["onStateChange", "onError"]) cmd("addEventListener", ev);
      cmd("playVideo");
    }
    if (m.event === "onError") { finish("error"); return; }
    const i = m.info;
    if (i && typeof i === "object") {
      if (i.videoData && i.videoData.title) { name = i.videoData.title; title.textContent = name; check(); if (done) return; }
      if (i.duration > MAX_S) { finish("toolong"); return; }
    }
    const st = m.event === "onStateChange" ? m.info : i && typeof i === "object" ? i.playerState : undefined;
    if (st === 1) { clearTimeout(guard); if (checked) { cmd("setVolume", volume); cmd("unMute"); } if (!own) report("playing"); }
    else if (st === 0) finish("ended");
  });
  function apply(text) {
    const [s, id, vol, at, now] = (text || "").split("|");
    if (vol !== undefined) volume = Math.max(0, Math.min(100, parseInt(vol, 10) || 0));
    const onMap = now === "map" && where !== "map";                          // a map just started: music from the menu ends
    where = now || "";
    const byName = (id || "").startsWith("?") && id.length > 2;
    if (!byName && !/^[\w-]{11}$/.test(id || "")) { video = "-"; seq = parseInt(s, 10) || 0; if (own && !onMap) cmd("setVolume", volume); else { own = false; searches++; close(); } idle(); return; }
    if (+s === seq && id === video) { cmd("setVolume", volume); return; }
    own = false; seq = +s; video = id; more = []; searches++;
    readBanned();
    if (!sw.checked) report("off");
    else if (byName) search(id.slice(1), parseInt(at, 10) || 0);
    else open(id, parseInt(at, 10) || 0);
  }
  host.on("yt", apply);
  sw.addEventListener("change", () => { localStorage.setItem("ytOn", sw.checked ? "1" : "0"); if (!sw.checked) close(); report(sw.checked ? "idle" : "off"); });
  document.querySelector("#ytClose").addEventListener("click", () => { searches++; close(); if (own) { own = false; idle(); } else report("off"); });
  // the box on the Customize page: a song just for you, also in the main menu where there is no chat
  async function askPlay() {
    const t = ask.value.trim();
    if (!t) return;
    const link = linkId(t);
    searches++; own = true; more = []; idle();
    await readBanned();
    if (link) open(link, 0); else search(t, 0);
  }
  const list = document.querySelector("#ytBanned");
  const showBanned = () => readBanned().then((t) => { if (document.activeElement !== list) list.value = t || ""; });
  document.querySelector("#ytBannedSave").addEventListener("click", async () => {
    try { await call("writeMod", { path: BAN_FILE, text: list.value.replace(/\r/g, "").trim() + "\n" }); list.blur(); await showBanned(); toast("Banned songs saved."); } catch { /* call() showed it */ }
  });
  document.querySelector('[data-page="custom"]').addEventListener("click", showBanned);
  showBanned();
  document.querySelector("#ytAskGo").addEventListener("click", askPlay);
  ask.addEventListener("keydown", (e) => { if (e.key === "Enter") askPlay(); });
  report(sw.checked ? "idle" : "off");
})();
