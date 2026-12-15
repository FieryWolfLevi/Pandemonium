-- Mods/LuaConsole/eval.lua
-- Edit this file and press F12 (or enable Auto-Watch) to run it on the game thread.
local state = Mod.game.state()
print("inGame =", state.inGame, "coins =", state.coins, "level =", state.level)
return state
