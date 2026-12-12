Mods folder  (PandemoniumLoader)
==============================
Each mod is a folder in here:   Mods/<ModId>/mod.json  (+ main.lua and/or paks/)

To add a mod:
  1. Unpack/copy the mod's folder into this Mods folder. The folder name must equal the "id" in its mod.json.
  2. Start the game. Open "Mods" on the title screen to enable, disable and configure it.
  3. Lua mods need a game restart to be turned OFF; content (pak) mods need a restart for any change.

To remove a mod: delete its folder (or disable it in the menu).

The loader keeps its own state (PandemoniumLoader/config/state.json), cache, logs and
switch files in PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/, next to the
runtime DLL, so Mods/ contains only mods and their data.
Only install mods from people you trust: Lua mods run with the game's permissions.

No mods are preinstalled. To write your own, see the modding guide on the project site.
