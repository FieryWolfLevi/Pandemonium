# Engine delegates (experimental)

Native globals; no `Mod.*` wrapper. Not tested in the game: if the engine layout differs, the
calls fail soft (`nil, err` or an error you can `pcall`) without writing memory.

```lua
local handle = BindDelegate(object, "OnClicked", function(...) end)   -- shorthand for Add

local d = object.OnClicked                      -- a ScriptDelegate userdata
local h1 = d:Add(function(a, b) end)            -- integer handle
d:Remove(h1)                                    -- true / false
d:Clear()                                       -- removes only bindings created by this loader; returns the count

-- A value-carrying delegate such as UMG Slider.OnValueChanged:
local changed = BindDelegate(slider, "OnValueChanged", function(param)
    local raw = param:get()                      -- RemoteUnrealParam-like wrapper
    print("raw slider value", raw)
end)
slider.OnValueChanged:Remove(changed)
```

- Single delegates (`DelegateProperty`): `Add` replaces the current binding (engine `BindDynamic` semantics).
- Inline multicast delegates: `Add` appends, `Remove` removes one entry, `Clear` removes every loader-created entry.
- Sparse multicast delegates are rejected.
- Callback parameters are the usual `param:get()` / `param:set(v)` objects, in declaration order, without the return
  value. `Broadcast` and return-value delegates are not supported. `Mod.ui.panel` sliders use this API for
  `OnValueChanged`; the callback receives the raw native `float` (before row snapping), and the row stores/labels
  the snapped value without writing it back with `SetValue` during a drag (which would fight the pointer).
- Each successful `Add` creates one small rooted helper object that is never freed; call `Remove`/`Clear` when done.
  Bindings are not removed automatically when a mod is disabled.

Use `Mod.debug.inspect(obj)` to find the real property names before binding.
