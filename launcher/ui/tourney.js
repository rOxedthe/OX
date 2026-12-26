// Tournament page (2026-12-25). Three parts: Play (personal code), Organise (code from /tourney launcher), Host (match reports).
// The work and all the rights are on the OX brain (src/tourney.js); the PC check and the calls are in launcher/src/Tourney.cs.
// Names come from other people: everything goes through esc().
(function () {
  const line = (box, text, cls) => { box.textContent = text; box.className = "ty-result " + (cls || ""); box.hidden = !text; };
  const nf = (n) => Number(n || 0).toLocaleString("en-US");
  const day = (ms) => new Date(ms).toLocaleString([], { weekday: "short", day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" });
  // the bot's answers are written for Discord: make them plain text
  const plain = (s) => String(s || "").replace(/<t:(\d+):\w>/g, (_, x) => day(x * 1000)).replace(/<#\d+>/g, "the voice channel").replace(/<@&?\d+>/g, "").replace(/\*\*|`/g, "").replace(/\\([*_`~|>\\[\]#])/g, "$1").replace(/\u200b/g, "");
  const STATE = { open: "Sign-ups open", live: "Running", done: "Finished", cancelled: "Cancelled" };
  const left = (ms) => { const s = Math.round((ms - Date.now()) / 1000); if (s <= 0) return "now"; const d = Math.floor(s / 86400), h = Math.floor(s / 3600) % 24, m = Math.floor(s / 60) % 60; return d ? `in ${d} d ${h} h` : h ? `in ${h} h ${m} min` : m ? `in ${m} min` : `in ${s} s`; };
  let tab = "play", view = null, org = null, orgId = "", busy = false, hasKey = false;

  // ---------- shared: standings, teams, awards, matches ----------
  const board = (v, me) => v.standings.length ? `<div class="panel flush ty-gap"><div class="panel-head pad"><h2>Standings</h2><span class="muted small">matches counted: ${v.played}${v.goal ? " of " + v.goal : ""}</span></div>
    <table class="board"><thead><tr><th>#</th><th>Player</th><th class="r">Points</th><th class="r">K / D / A</th><th class="r">Wins</th><th class="r">MVP</th><th class="r">SMVP</th></tr></thead><tbody>${v.standings.map((x) =>
      `<tr${me && x.name === me ? ' class="me"' : ""}><td>${x.pos}</td><td>${esc(x.name)}${x.missed ? ` <span class="muted small">missed ${x.missed}</span>` : ""}</td><td class="r"><b>${nf(x.pts)}</b></td><td class="r">${x.k} / ${x.d} / ${x.a}</td><td class="r">${x.wins}</td><td class="r">${x.mvp}</td><td class="r">${x.smvp}</td></tr>`).join("")}</tbody></table></div>` : "";
  const teams = (v) => v.teams.length ? `<div class="panel flush ty-gap"><div class="panel-head pad"><h2>Teams</h2></div><table class="board ty-teams"><tbody>${v.teams.map((x, i) => `<tr><td>${i + 1}</td><td>${esc(x.name)}<div class="muted small">${esc(x.names.join(", "))}</div></td><td class="r"><b>${nf(x.pts)}</b></td></tr>`).join("")}</tbody></table></div>` : "";
  const awards = (v) => v.awards.length ? `<div class="panel ty-gap"><div class="panel-head"><h2>Awards</h2></div><div class="ty-awards">${v.awards.map((a) => `<div><div class="muted small">${esc(a.name)}</div><b>${esc(a.who)}</b><div class="small">${nf(a.v)} ${esc(a.unit)}</div></div>`).join("")}</div></div>` : "";
  const matches = (v, ctl) => v.matches.length ? `<div class="panel flush ty-gap"><div class="panel-head pad"><h2>Matches</h2></div>${v.matches.map((m) => `<div class="ty-match${m.void ? " void" : ""}"><div class="row-actions" style="justify-content:space-between"><b>Match ${m.n} · ${esc(m.map)} (${esc(m.mode)})${m.void ? ` · doesn't count: ${esc(m.void)}` : ""}</b>${ctl ? `<button class="btn" data-org="${m.void ? "restore" : "revoke"}" data-match="${m.n}">${m.void ? "Count it" : "Revoke"}</button>` : ""}</div>
    <div class="small">${m.rows.map((r) => `${esc(r.name)} <b>+${nf(r.pts)}</b> (${r.k}/${r.d}/${r.a})${r.mvp ? " MVP" : r.smvp ? " SMVP" : ""}`).join(" · ")}</div>
    ${m.out.length ? `<div class="muted small">Points revoked: ${esc(m.out.join(", "))}</div>` : ""}${m.missing.length ? `<div class="muted small">Not in the host's lobby: ${esc(m.missing.join(", "))}</div>` : ""}${ctl && m.extra.length ? `<div class="muted small">In the lobby but not signed up: ${esc(m.extra.join(", "))}</div>` : ""}</div>`).join("")}</div>` : "";

  // ---------- play ----------
  async function loadPlay(quiet) {
    const code = $("#tyCode").value.trim(); if (!code) return;
    try { view = await host.call("tourney.api", { what: "view", code }); line($("#tyPlayError"), ""); drawPlay(); }
    catch (e) { if (!quiet || !view) { view = null; $("#tyPlay").hidden = true; line($("#tyPlayError"), e.message, "bad"); } }
  }
  function drawPlay() {
    const v = view, me = v.me; $("#tyPlay").hidden = false;
    $("#tyHead").innerHTML = `<div class="muted small">${STATE[v.state]} · ${v.signed} of ${v.max} players${v.goal ? ` · ${v.goal} match${v.goal === 1 ? "" : "es"}` : ""}</div><div class="ty-big">${esc(v.tournament)}</div>
      <p>${day(v.starts)}${v.state === "open" ? ` (<span data-left="${v.starts}">${left(v.starts)}</span>)` : ""}</p>
      <p>You play as <b>${esc(me.name)}</b>${me.team ? ` in <b>${esc(me.team)}</b>` : ""}${me.mates.length ? ` with ${esc(me.mates.join(", "))}` : ""}.${me.reserve ? " You're a reserve: you play if somebody doesn't show up." : ""}</p>
      ${v.lobby === null ? "" : `<p>${v.lobby ? `Lobby: <span class="ty-lobby">${esc(v.lobby)}</span> <button class="btn" data-copy="${esc(v.lobby)}">Copy</button>` : "The organiser hasn't set the lobby yet. It shows up here."}</p>`}
      <div class="row-actions">${v.state === "open" ? (me.ready && v.asked ? '<span class="ty-ok">You\'re ready.</span>' : v.asked && !me.here ? '<button class="btn primary" data-act="here">I\'m here</button>' : v.asked ? '<span class="ty-no">Still needed: the PC check below.</span>' : '<span class="muted">Come back 30 minutes before the start.</span>') : ""}
      ${v.state === "live" && me.team ? '<button class="btn" data-act="voice">Take me to my voice channel</button>' : ""}</div>`;
    $("#tyCheckPanel").hidden = !v.check || (v.state !== "open" && v.state !== "live");
    $("#tyPlayBoards").innerHTML = awards(v) + teams(v) + board(v, me.name) + matches(v);
    const others = v.standings.filter((x) => x.name !== me.name); $("#tyReport").hidden = v.state === "cancelled" || !others.length;
    if (document.activeElement !== $("#tyReportWho")) { const old = $("#tyReportWho").value; $("#tyReportWho").innerHTML = others.map((x) => `<option>${esc(x.name)}</option>`).join(""); if (others.some((x) => x.name === old)) $("#tyReportWho").value = old; }
  }
  const act = async (b, more) => { b.disabled = true; try { const r = await call("tourney.api", { what: "act", body: { code: $("#tyCode").value.trim(), what: b.dataset.act || "report", ...more } }); toast(plain(r.text)); await loadPlay(true); return true; } catch (e) { return false; } finally { b.disabled = false; } };
  $("#tyOpen").addEventListener("click", () => loadPlay());
  $("#tyCode").addEventListener("keydown", (e) => { if (e.key === "Enter") loadPlay(); });
  $("#tyPlay").addEventListener("click", (e) => {
    const b = e.target.closest("button"); if (!b) return;
    if (b.dataset.act) act(b, {});
    if (b.dataset.copy) navigator.clipboard.writeText(b.dataset.copy).then(() => toast("Copied."), () => toast("Select it and press Ctrl+C.", true));
  });
  $("#tyReportSend").addEventListener("click", async () => { const why = $("#tyReportWhy").value.trim(); if (!why) return toast("Say what happened.", true); if (await act($("#tyReportSend"), { player: $("#tyReportWho").value, why })) $("#tyReportWhy").value = ""; });

  const showCheck = (r) => {
    const box = $("#tyResult");
    if (r.problem) line(box, r.problem, "bad");
    else if (r.over) line(box, r.tournament + " is over. Nothing is checked any more.", "");
    else if (r.passed) line(box, "Passed at " + r.at + ": nothing from the list is running. Leave the launcher open, it checks again every 5 minutes.", "good");
    else line(box, "Found: " + (r.found || []).join(", ") + ". Close it completely and check again. The organiser of " + r.tournament + " can see this.", "bad");
    running(!r.over);
  };
  const running = (on) => { $("#tyStop").hidden = !on; $("#tyCheck").textContent = on ? "Check again" : "Check my PC"; };
  $("#tyCheck").addEventListener("click", async () => {
    const b = $("#tyCheck"); b.disabled = true;
    try { showCheck(await call("tourney.check", { code: $("#tyCode").value })); loadPlay(true); } catch (e) { line($("#tyResult"), e.message, "bad"); }
    b.disabled = false;
  });
  $("#tyStop").addEventListener("click", async () => { await call("tourney.stop"); running(false); line($("#tyResult"), "Stopped. Your last result gets too old after 30 minutes.", ""); });
  host.on("tourney", showCheck);

  // ---------- organise ----------
  async function loadOrg(quiet) {
    if (!hasKey) return;
    try { org = await host.call("tourney.api", { what: "org", id: orgId }); line($("#tyOrgError"), ""); drawOrg(); }
    catch (e) { line($("#tyOrgError"), e.message, "bad"); if (!quiet || !org) { $("#tyOrg").hidden = true; $("#tyKeyPanel").hidden = false; } }
  }
  const form = (t) => { const d = new Date(t ? t.starts : Date.now() + 86400000), p = (n) => String(n).padStart(2, "0"); return `<div class="ty-form" data-form="${t ? "edit" : "create"}">
    <label>Name<input type="text" name="name" maxlength="80" value="${t ? esc(t.tournament) : ""}"></label><label>Date<input type="date" name="date" value="${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}"></label>
    <label>Time (this PC's time zone)<input type="time" name="time" value="${t ? p(d.getHours()) + ":" + p(d.getMinutes()) : "20:00"}"></label><label>Players per team<input type="number" name="team_size" min="1" max="8" value="${t ? t.size : 1}"></label>
    <label>Most players<input type="number" name="max_players" min="2" max="64" value="${t ? t.max : 32}"></label><label>Matches (0 = you end it)<input type="number" name="matches" min="0" max="50" value="${t ? t.goal : 5}"></label>
    ${t ? "" : '<label><input type="checkbox" name="pc_check" checked> PC check</label>'}<label><input type="checkbox" name="auto_start" ${!t || t.auto ? "checked" : ""}> Start by itself</label>
    <label>What is played<input type="text" name="mode" maxlength="60" placeholder="Like Team Deathmatch on Eden" value="${t ? esc(t.mode || "") : ""}"></label><label><input type="checkbox" name="weekly" ${t && t.weekly ? "checked" : ""}> Every week</label>
    <button class="btn primary" data-org="${t ? "edit" : "create"}">${t ? "Save changes" : "Create and post in Discord"}</button></div>`; };
  function drawOrg() {
    // somebody is typing here: don't pull the page away under them
    const f = document.activeElement; if (f && $("#tyOrg").contains(f) && /INPUT|SELECT/.test(f.tagName) && f.id !== "tyPick") return;
    const o = org, t = o.t, openForms = [...$("#tyOrg").querySelectorAll("details[open]")].map((d) => d.dataset.d), scroll = $("#tyOrg").querySelector(".ty-log")?.scrollTop || 0;
    $("#tyKeyPanel").hidden = true; $("#tyOrg").hidden = false;
    const people = t ? t.people.filter((p) => !p.banned) : [], opts = (l) => l.map((p) => `<option value="${esc(p.id)}">${esc(p.name)}</option>`).join(""), P = t ? t.points : {};
    const more = (d, title, html) => `<details class="panel ty-gap" data-d="${d}"${openForms.includes(d) ? " open" : ""}><summary><b>${title}</b></summary><div class="ty-gap">${html}</div></details>`;
    $("#tyOrg").innerHTML = `<div class="panel"><div class="row-actions" style="justify-content:space-between"><div><div class="muted small">${esc(o.server)} · ${o.level === "all" ? "you can run every tournament here" : "you can run your own tournaments"}</div>
        ${o.list.length ? `<select id="tyPick">${o.list.map((x) => `<option value="${x.id}"${t && x.id === t.id ? " selected" : ""}>#${x.id} ${esc(x.name)} (${STATE[x.state]})</option>`).join("")}</select>` : "No tournaments yet."}</div><button class="btn ghost" data-out="1">Sign out</button></div></div>` +
      more("new", "New tournament", form()) + (!t ? "" : `<div class="panel ty-gap"><div class="muted small">${STATE[t.state]} · ${people.filter((p) => p.ready).length} ready · ${t.signed} of ${t.max} players · matches: ${t.played}${t.goal ? " of " + t.goal : ""}</div><div class="ty-big">${esc(t.tournament)}</div>
        <p>${day(t.starts)}${t.state === "open" ? ` (<span data-left="${t.starts}">${left(t.starts)}</span>), ${t.auto ? "starts by itself" : "you start it"}` : ""}</p>
        ${t.voice ? `<p class="ty-result bad">${esc(plain(t.voice))}</p>` : ""}${!t.hasHost && (t.state === "open" || t.state === "live") ? '<p class="ty-result bad">Nobody has a host code yet, so no match would count. Press one of the host buttons.</p>' : ""}
        ${t.state === "open" || t.state === "live" ? `<div class="row-actions">${t.state === "open" ? '<button class="btn primary" data-org="start">Start now</button>' : '<button class="btn" data-org="move">Move everybody</button>'}<button class="btn" data-org="spotcheck">Spot check a player</button>
          <button class="btn" data-hostme="1">I host the lobby on this PC</button><button class="btn" data-hostcode="1">Host code for somebody else</button><button class="btn ghost" data-org="end" data-sure="1">${t.state === "live" ? "Finish" : "Cancel tournament"}</button></div>
          <div class="row-actions ty-gap"><input type="text" id="tyLobby" class="ty-wide" maxlength="100" placeholder="Lobby code, only the players see it" value="${esc(t.lobby)}"><button class="btn" data-org="lobby">Save lobby</button></div>` : ""}</div>
      <div class="panel flush ty-gap"><div class="panel-head pad"><h2>Players</h2></div><table class="board"><tbody>${t.people.map((p) => `<tr><td>${esc(p.name)}</td><td>${p.team && t.size > 1 ? "Team " + p.team : esc(p.tag || "")}</td><td class="${p.banned ? "ty-no" : p.ready ? "ty-ok" : "muted"}">${esc(p.status)}</td>
        <td class="r"><div class="row-actions" style="justify-content:flex-end">${p.banned ? `<button class="btn" data-org="unban" data-player="${esc(p.id)}">Unban</button>` : `${t.state === "open" && !p.ready ? `<button class="btn" data-org="allow" data-player="${esc(p.id)}">Let in</button>` : ""}${p.cleared ? "" : `<button class="btn" data-org="seen" data-player="${esc(p.id)}">Controller seen</button>`}<button class="btn" data-org="ban" data-player="${esc(p.id)}" data-sure="1">Ban</button>`}</div></td></tr>`).join("") || '<tr><td class="muted">Nobody has joined yet.</td></tr>'}</tbody></table></div>` +
      more("fix", "Points, teams and names", `<div class="row-actions"><select name="pp">${opts(people)}</select><input type="number" name="pa" placeholder="+ or -" step="10"><input type="text" name="pw" class="ty-wide" maxlength="150" placeholder="Why"><button class="btn" data-org="points">Add points</button></div>
        ${t.matches.length ? `<div class="row-actions ty-gap"><select name="rp">${opts(people)}</select><select name="rm">${t.matches.map((m) => `<option value="${m.n}">Match ${m.n}</option>`).join("")}</select><button class="btn" data-org="revoke" data-one="1">Revoke this player's points</button><button class="btn" data-org="restore" data-one="1">Give them back</button></div>` : ""}
        ${t.size > 1 && t.state === "live" ? `<div class="row-actions ty-gap"><select name="tp">${opts(people)}</select><input type="number" name="tn" min="1" value="1"><button class="btn" data-org="team">Put in this team</button></div>` : ""}
        <div class="row-actions ty-gap"><select name="np">${opts(people)}</select><input type="text" name="nn" maxlength="64" placeholder="Correct in-game name"><button class="btn" data-org="add">Correct name</button></div>
        <div class="row-actions ty-gap"><button class="btn" data-org="recount">Recount and post the standings</button></div>`) +
      more("pts", "What counts how much", `<div class="ty-form"><label>Ready-made scoring<select name="s_preset"><option value="">My own numbers below</option><option value="normal">Normal</option><option value="kills">Kills only</option><option value="placement">Placement first (Battle Royale)</option><option value="teamwork">Teamwork (assists = kills)</option></select></label>${[["kill", "Kill"], ["assist", "Assist"], ["death", "Death (like -20)"], ["win", "Win"], ["second", "2nd place"], ["third", "3rd place"], ["mvp", "MVP of a match"], ["max_kills", "Kills that count per match (0 = all)"], ["drop_worst", "Worst matches that don't count"], ["double_match", "Match number that counts double (0 = none)"]].map(([k, n]) => `<label>${n}<input type="number" name="s_${k}" value="${P[k] ?? 0}"></label>`).join("")}<button class="btn" data-org="scoring">Save and recount</button></div>`) +
      (t.state === "open" ? more("edit", "Change the tournament", form(t)) : "") + awards(t) + teams(t) + board(t) + matches(t, true) +
      `<div class="panel ty-gap"><div class="panel-head"><h2>Log</h2></div><div class="ty-log">${t.log.map((x) => `<div><span class="muted">${day(x.t)}</span> <b>${esc(x.by)}</b> ${esc(plain(x.text))}</div>`).join("") || "Nothing yet."}</div></div>`);
    const lg = $("#tyOrg").querySelector(".ty-log"); if (lg) lg.scrollTop = scroll;
  }
  // one command, the same as /tourney ... in Discord
  async function run(b, cmd, options) {
    if (busy) return null; busy = true; b.disabled = true;
    try { const r = await call("tourney.api", { what: "org", body: { cmd, options } }); b.blur(); if (document.activeElement) document.activeElement.blur(); return plain(r.text); }
    catch (e) { return null; } finally { busy = false; b.disabled = false; }
  }
  $("#tyOrg").addEventListener("change", (e) => { if (e.target.id === "tyPick") { orgId = e.target.value; e.target.blur(); loadOrg(); } });
  $("#tyOrg").addEventListener("click", async (e) => {
    const b = e.target.closest("button"); if (!b) return;
    const q = (n) => $("#tyOrg").querySelector(`[name=${n}]`)?.value, id = org.t?.id;
    if (b.dataset.out) { await call("tourney.key", { key: "" }); hasKey = false; org = null; $("#tyOrg").hidden = true; $("#tyKeyPanel").hidden = false; return; }
    if (b.dataset.hostme || b.dataset.hostcode) {
      const text = await run(b, "host", { id }), c = /T\d+-\w+/.exec(text || "")?.[0]; if (!c) return text && toast(text, true);
      if (b.dataset.hostme) { try { await call("tourney.host", { code: c }); hosting(true); line($("#tyHostResult"), "Hosting is on for " + org.t.tournament + ". Every match you finish is sent.", "good"); toast("This PC sends the matches now. Leave the launcher open."); } catch (x) { /* shown */ } }
      else navigator.clipboard.writeText(c).then(() => toast("Host code copied. Give it only to the person who hosts."), () => toast("Host code: " + c));
      return loadOrg(true);
    }
    const cmd = b.dataset.org; if (!cmd) return;
    if (b.dataset.sure) { if (b.dataset.sure !== "2") { const old = b.textContent; b.dataset.sure = "2"; b.textContent = "Sure? Press again"; setTimeout(() => { if (b.isConnected) { b.dataset.sure = "1"; b.textContent = old; } }, 4000); return; } }
    const opt = { id };
    if (cmd === "create" || cmd === "edit") {
      const f = b.closest("[data-form]"), g = (n) => f.querySelector(`[name=${n}]`);
      if (cmd === "create") delete opt.id;
      for (const n of ["name", "team_size", "max_players", "matches"]) opt[n] = g(n).type === "number" ? Number(g(n).value) : g(n).value.trim();
      const same = cmd === "edit" && new Date(g("date").value + "T" + g("time").value).getTime() === org.t.starts;      // unchanged: don't tell everybody a "new" time
      if (!same) { opt.date = g("date").value; opt.time = g("time").value; opt.timezone = Intl.DateTimeFormat().resolvedOptions().timeZone; }
      opt.auto_start = g("auto_start").checked; if (g("pc_check")) opt.pc_check = g("pc_check").checked;
      opt.mode = g("mode").value.trim(); opt.weekly = g("weekly").checked;
      if (!opt.name) return toast("Give it a name.", true);
    }
    if (b.dataset.player) opt.player = b.dataset.player;
    if (b.dataset.match) opt.match = Number(b.dataset.match);
    if (b.dataset.one) { opt.player = q("rp"); opt.match = Number(q("rm")); if (!opt.match) return toast("No match yet.", true); }
    if (cmd === "lobby") { opt.code = $("#tyLobby").value.trim(); if (!opt.code) return toast("Type the lobby code first.", true); }
    if (cmd === "points") { opt.player = q("pp"); opt.amount = Number(q("pa")); opt.reason = q("pw"); }
    if (cmd === "team") { opt.player = q("tp"); opt.number = Number(q("tn")); }
    if (cmd === "add") { opt.player = q("np"); opt.name = q("nn").trim(); if (!opt.name) return toast("Type the name first.", true); }
    if (cmd === "scoring" && q("s_preset")) opt.preset = q("s_preset");      // only the point values; the rules below stay as typed
    if (cmd === "scoring") for (const k of opt.preset ? ["mvp", "max_kills", "drop_worst", "double_match"] : ["kill", "assist", "death", "win", "second", "third", "mvp", "max_kills", "drop_worst", "double_match"]) opt[k] = Number(q("s_" + k)) || 0;
    const text = await run(b, cmd, opt);
    if (text) { toast(text); if (cmd === "create" && /is open/.test(text)) { orgId = /#(\d+)/.exec(text)?.[1] || ""; $("#tyOrg").querySelector('[data-d="new"]').open = false; } await loadOrg(true); }
  });
  $("#tyKeySave").addEventListener("click", async () => {
    const b = $("#tyKeySave"); b.disabled = true;
    try { org = await host.call("tourney.key", { key: $("#tyKey").value }); if (!org) throw new Error("Type the code first."); hasKey = true; $("#tyKey").value = ""; line($("#tyOrgError"), ""); drawOrg(); } catch (e) { line($("#tyOrgError"), e.message, "bad"); }
    b.disabled = false;
  });

  // ---------- host ----------
  const hosting = (on) => { $("#tyHostOff").hidden = !on; $("#tyHostSave").textContent = on ? "Change code" : "Turn on"; };
  $("#tyHostSave").addEventListener("click", async () => {
    const b = $("#tyHostSave"); b.disabled = true;
    try {
      if (!$("#tyHost").value.trim()) throw new Error("Type the host code first.");
      const r = await call("tourney.host", { code: $("#tyHost").value });
      hosting(true); $("#tyHost").value = ""; line($("#tyHostResult"), "You're the host of " + r.tournament + ". Every match you host and finish is sent. Leave the launcher open.", "good");
    } catch (e) { line($("#tyHostResult"), e.message, "bad"); }
    b.disabled = false;
  });
  $("#tyHostOff").addEventListener("click", async () => { await call("tourney.host", { code: "" }); hosting(false); line($("#tyHostResult"), "Off. Matches are no longer sent.", ""); });
  host.on("tourneyHost", (r) => {
    if (r.dead) hosting(false);
    if (r.problem) line($("#tyHostResult"), "Match not counted: " + r.problem, "bad");
    else if (!r.duplicate) line($("#tyHostResult"), r.unfinished ? "Match " + r.match + " was sent, but it wasn't played to the end: it only counts if the organiser restores it." : "Match " + r.match + " is counted (" + r.players + " players).", r.unfinished ? "" : "good");
    refreshNow();
  });

  // ---------- tabs + refreshing, only while the page is open ----------
  const show = (n) => { tab = n; for (const x of ["play", "org", "host"]) $("#ty-" + x).hidden = x !== n; document.querySelectorAll("#tyTabs button").forEach((b) => b.classList.toggle("primary", b.dataset.ty === n)); refreshNow(); };
  const refreshNow = () => { if (!$("#page-tourney").classList.contains("active") || document.hidden || busy) return; if (tab === "play" && view) loadPlay(true); else if (tab === "org") loadOrg(true); };
  $("#tyTabs").addEventListener("click", (e) => { if (e.target.dataset.ty) show(e.target.dataset.ty); });
  document.querySelector('.nav[data-page="tourney"]').addEventListener("click", () => setTimeout(() => { if (tab === "play" && !view) loadPlay(); else refreshNow(); }, 0));
  setInterval(refreshNow, 30000);
  setInterval(() => document.querySelectorAll("#page-tourney [data-left]").forEach((x) => { x.textContent = left(Number(x.dataset.left)); }), 1000);
  (async () => {
    const s = await host.call("tourney.state").catch(() => null);
    if (!s) return;
    $("#tyCode").value = s.code || ""; running(!!s.running); hosting(!!s.host); hasKey = !!s.org;
    if (s.host) line($("#tyHostResult"), "Hosting is on. Every match you finish is sent.", "good");
    if (!s.code && hasKey) show("org");
  })();
})();
