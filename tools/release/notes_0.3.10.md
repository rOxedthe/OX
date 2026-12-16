**Smoother matches, fewer hitches**

- Changed: turned off the game's own 30 FPS limit when another window has focus (Discord, a browser on a second screen). If you still drop to 30, check "Background Application Max Frame Rate" in the NVIDIA app.
- Fixed: a burst of small hitches in the first 20 seconds of every match. The mods now share one chat search instead of six.
- Fixed: hitches when you entered the lobby, and repeated HUD searches for the Q ability tile in modes without an equipment slot.
- Fixed: player skin looks and their textures stay loaded for the whole map, so respawns and deaths no longer reload them.
- Fixed: a missing-material retry that caused a hitch every time some skin looks respawned.
- Faster: custom character models are much cheaper to draw (no shadows on small parts, no collision or overlap checks).
- Hosts: !start now also ends the pre-round wait in modes like Onslaught, and logs what it did.
- Hosts: player data checks no longer run every second when you are not the host.
- After updating, click Install OX once and restart Splitgate.