// Commands page (2026-12-29): every chat command a player or host can type, searchable, one click copies it.
// [command, what it does, who: "all" = everyone, "host" = only the host, "you" = everyone, only changes your own game]
const COMMANDS = [
  ["Party modes", "Extra rules on top of any match. Friends don't need OX. These matches give no ranked points.", [
    ["!modes", "Explains every party mode in chat.", "all"],
    ["!mode juggernaut", "One player is stronger. Take them down to become the Juggernaut.", "host"],
    ["!mode potato", "Somebody carries a bomb. Touch another player to pass it on.", "host"],
    ["!mode switch", "Everybody trades places every 30 seconds.", "host"],
    ["!mode switch 10s", "Sets the time. Works for switch, potato, roulette and supervampire.", "host"],
    ["!mode 10s", "Changes the time of the mode that is on. Points stay.", "host"],
    ["!mode roulette", "The wheel picks something for everybody: turbo, ice, no portals and more.", "host"],
    ["!mode vampire", "Every kill heals you to full.", "host"],
    ["!mode supervampire", "Faster, higher jumps, quicker healing. Every kill in a row boosts you more. No kill for 45 seconds and you die.", "host"],
    ["!mode supervampire 30s", "Super Vampire with your own time, 15 to 300 seconds.", "host"],
    ["!mode bounty", "Three kills without dying put a bounty on your head.", "host"],
    ["!mode potato 10", "First to 10 points wins. Works with every mode.", "host"],
    ["!mode mix", "Another mode every 4 minutes, with trophies.", "host"],
    ["!mode random", "Picks a mode for you.", "host"],
    ["!mode off", "Ends the party mode.", "host"],
    ["!score", "Shows the points.", "all"],
    ["!warp on", "Everybody can jump to a random safe spot, in any mode.", "host"],
    ["!warp off", "Turns the random jumps off for everybody. !warp disable does the same.", "host"],
    ["!warp on 5", "The same, every 5 seconds instead of 20. Any number from 3 to 300, also while it is on.", "host"],
    ["!warp", "Jumps to a random spot. With OX you can also press your Warp key (Settings, normally J).", "all"],
    ["!votemode potato", "Votes for a mode. It starts when 60% of the players want it.", "all"],
  ]],
  ["Zone", "A closing zone for any mode. Battle Royale already has one.", [
    ["!addzone", "Asks you step by step: how many circles, how long, how much damage.", "host"],
    ["!addzone 2 1m 1m 5 30s 10s 20", "All at once: 2 circles, each with wait, closing time and damage.", "host"],
    ["!addzone again", "The same zone once more.", "host"],
    ["!addzone damage 10", "Health lost per second outside the wall.", "host"],
    ["!addzone off", "Removes the zone.", "host"],
    ["!zone off", "Takes the zone of this match away.", "host"],
    ["!zone on", "Brings it back at full size.", "host"],
    ["!zone damage 10", "Damage for every circle. !zone damage normal puts it back.", "host"],
    ["!zonespeed fast", "Battle Royale zone: fast or normal.", "host"],
    ["!zonelook 3 5", "How the wall looks (1 to 5) and how strong (1 to 10).", "host"],
    ["!zoneview", "Shows the wall as players without OX see it. Again = back.", "host"],
  ]],
  ["Match", "", [
    ["!start", "Skips the wait before the match. Stuck? Type !start force", "host"],
    ["!restart", "Starts the match again. Type it twice.", "host"],
    ["!endmatch", "Ends the match. Type it twice.", "host"],
    ["!pause", "Freezes the match for everyone.", "host"],
    ["!unpause", "The match goes on. !resume and !continue do the same.", "host"],
    ["!time add 2:00", "Adds time. Also !time remove 1:00 and !time set 10:00", "host"],
    ["!timeleft", "How long the match still runs.", "host"],
    ["!rtv", "Votes to end the match. 60% of the players are needed.", "all"],
    ["!kill", "Kills your own character when you're stuck. Host: !kill name", "all"],
    ["!kill all", "Kills everybody except you, bots too. No ranked points in that match.", "host"],
    ["!kill red", "Kills one team: blue (your own), red, orange, pink, purple, violet, yellow, brown or teal.", "host"],
    ["!chattest", "Checks if OX can send your key presses to the host.", "all"],
    ["!help", "The list in chat. For example !help addzone explains one command.", "all"],
  ]],
  ["Players and bots", "Part of a name is enough.", [
    ["!addbot 3", "Adds 3 bots.", "host"],
    ["!r 3", "Removes 3 bots.", "host"],
    ["!r bots", "Removes every bot.", "host"],
    ["!players", "Lists everybody.", "host"],
    ["!welcome Hi everyone", "Your own message when players join. The OX Discord link is added by itself.", "host"],
    ["!welcome off", "No welcome message. !welcome on brings it back, !welcome default uses the normal one.", "host"],
    ["!kick name", "Removes a player.", "host"],
    ["!kick all", "Removes everybody but you. Type it twice.", "host"],
    ["!kick blue", "Removes your own team, but not you. Type it twice.", "host"],
    ["!kick red", "Removes the other team. With more teams also orange, pink, purple, violet, yellow, brown and teal.", "host"],
    ["!ban name reason", "Removes a player for good.", "host"],
    ["!unban name", "Lets them back in.", "host"],
    ["!banlist", "Shows who is banned.", "host"],
    ["!mute name", "Mutes a player. !unmute name undoes it.", "host"],
  ]],
  ["Lobby", "", [
    ["!team name 2", "Puts a player on team 2.", "host"],
    ["!swap name name", "Trades the teams of two players.", "host"],
    ["!shuffle", "Mixes everybody into even teams, in the lobby.", "host"],
    ["!spec name", "Makes a player a spectator. !unspec name brings them back.", "host"],
    ["!lock", "Nobody new can join. !unlock opens it again.", "host"],
    ["!limit 8", "At most 8 players. 0 = no limit.", "host"],
    ["!whitelist on", "Only trusted players can join. !trust name adds one.", "host"],
  ]],
  ["Battle Royale", "", [
    ["!big", "Uses your Big Shield.", "all"],
    ["!use big shield", "Uses an item you carry.", "all"],
    ["!giveitem big shield 2", "Puts items in your own bag to try them.", "host"],
    ["!unstuck", "Frees you on Onslaught maps. Stand still for 3 seconds.", "all"],
  ]],
  ["Ranks and OX Pass", "", [
    ["!rank", "Your rank. !rank name shows somebody else's.", "all"],
    ["!top", "The best 5. Also !top team and !top ffa", "all"],
    ["!kd", "Your kills, deaths and damage in this match.", "all"],
    ["!last", "The result of the last match.", "all"],
    ["!rewards", "The next rewards of the OX Pass.", "all"],
    ["!passtop", "The best 5 of the OX Pass.", "all"],
  ]],
  ["Competitive", "Type !comp in the area before the match.", [
    ["!comp", "Turns on ready checks.", "host"],
    ["!ready", "You are ready. !unready takes it back.", "all"],
    ["!forcestart", "Starts without waiting for everybody.", "host"],
    ["!series bo3 TeamA TeamB", "Starts a best of 3.", "host"],
  ]],
  ["Spectating", "Works while you spectate.", [
    ["!watch name", "Watches that player.", "you"],
    ["!freecam", "Free camera on or off.", "you"],
    ["!tour", "Flies through your saved spots.", "you"],
    ["!spot save name", "Saves this camera spot.", "you"],
  ]],
  ["Music", "", [
    ["!play song name", "Plays a song for the lobby. A YouTube link works too.", "all"],
    ["!skip", "Skips the song.", "all"],
    ["!queue", "What is playing and what comes next.", "you"],
    ["!vol 40", "Your music volume, 0 to 100.", "you"],
    ["!stop", "Music off, only for you.", "you"],
  ]],
  ["Your game", "", [
    ["!fov 90", "Third person field of view, 50 to 130.", "you"],
    ["!fps", "Shows your FPS.", "you"],
  ]],
];
const CMD_WHO = { all: "Everyone", host: "Host", you: "Only you" };

(function () {
  const list = document.querySelector("#cmdList"), search = document.querySelector("#cmdSearch");
  let who = "";
  function render() {
    const words = search.value.toLowerCase().replace(/!/g, "").split(/\s+/).filter(Boolean);
    let html = "";
    for (const [title, note, cmds] of COMMANDS) {
      const hits = cmds.filter(([c, d, w]) => (!who || (who === "host" ? w === "host" : w !== "host")) &&
        words.every((x) => (title + " " + c + " " + d).toLowerCase().includes(x)));
      if (!hits.length) continue;
      html += `<h3 class="sub">${esc(title)}</h3>${note ? `<p class="muted small">${esc(note)}</p>` : ""}<div class="panel flush cmds">` +
        hits.map(([c, d, w]) => `<button class="cmd" data-cmd="${esc(c)}" title="Copy"><code>${esc(c)}</code><span class="d">${esc(d)}</span><span class="who ${w}">${CMD_WHO[w]}</span></button>`).join("") + "</div>";
    }
    list.innerHTML = html || '<p class="muted">No command found.</p>';
  }
  search.addEventListener("input", render);
  document.querySelectorAll("#cmdSeg button").forEach((b) => b.addEventListener("click", () => {
    who = b.dataset.who;
    document.querySelectorAll("#cmdSeg button").forEach((x) => x.classList.toggle("on", x === b));
    render();
  }));
  list.addEventListener("click", (e) => {
    const b = e.target.closest("[data-cmd]");
    if (!b) return;
    navigator.clipboard.writeText(b.dataset.cmd).then(() => toast("Copied. Press Enter in the game and paste it with Ctrl+V."), () => toast("Couldn't copy. Type it in the game: " + b.dataset.cmd, true));
  });
  render();
})();
