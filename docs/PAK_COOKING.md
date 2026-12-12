# Content pak cooking guide

This guide describes the boundary between the loader and Unreal content. The loader can stage a complete
IoStore set from a mod's `paks/` folder; it does not cook assets, create Unreal packages, or verify that the
game accepts a cooked package. Treat the cooking steps below as a project workflow to validate with your
own UE 5.8 installation and a disposable test mod.

## What the repository confirms

- A mod can carry `paks/<name>.pak`, `<name>.utoc` and `<name>.ucas`. The loader skips an incomplete set.
- At startup, complete sets are copied to the game's `Content/Paks/~mods/` directory. Enable/disable and
  file changes require a game restart for the engine to mount them.
- Loose PNG/JPG/BMP/TGA images can be imported at runtime with `Mod.assets`; audio, video and localized
  text also have runtime helpers. Meshes, animation montages, Blueprints and other cooked asset types need
  Unreal content in a pak.
- The repository's `tools/pak_extract.py` and `tools/ue_convert.py` inspect/extract some game assets. They
  do not build a replacement project or cook assets.

The engine mount order, override precedence, cooked asset compatibility and visible in-game replacement
behavior have not been tested. A successful file copy is not evidence that a package mounted.

## Project setup (author-side workflow; not loader tooling)

Use the Unreal Editor version that matches the game (the repository's roadmap identifies UE 5.8) and
create a disposable project. Set the project content root and asset paths to match the game's `/Game/`
paths when making an override. For new assets, choose a mod-specific path, for example
`/Game/Mods/SampleLantern/`.

The game uses project-specific `BCS_*` reflected classes. Some content refers to those classes in asset
properties and Blueprint graphs. The public repository does not provide a complete game project, plugin
source, class stubs, compatible target platform configuration, or an authoring tool that produces these
classes. A generic UE project therefore cannot be assumed to cook assets that depend on them. Do not invent
placeholder class definitions and treat the result as compatible. For a class-dependent asset, first obtain
or build an authoring setup that accurately matches the game's reflected schema; otherwise the blocker is
the unavailable compatible project/plugin definitions.

In your authoring project, enable IoStore packaging and cook for the same target platform as the game.
Exact editor property names and command-line flags vary by Unreal installation; use that installation's
UE 5.8 packaging documentation and confirm the output is a matched `.pak`, `.utoc`, `.ucas` set. This repo
does not ship or confirm a cooker command. An output set alone still does not establish that the game's
IoStore version, encryption/signing expectations, package versions or mount order accept it.

## Paths: override and add

An override must use the original asset's package path and compatible asset/object names. For example, an
asset at `/Game/Bacchus/Art/Example/SM_Lantern` maps to the project's `Content/Bacchus/Art/Example/SM_Lantern`
package location. A new asset can live under a mod-owned path such as
`/Game/Mods/SampleLantern/SM_Lantern`. These are Unreal package path conventions, not a guarantee of game
mount behavior. Use the local asset export workflow to discover paths from files you own; exported assets
are references for analysis, not a source of copied game content.

## Synthetic example: original mod asset

Create your own simple low-poly lantern mesh and a small hand-painted texture in your authoring project.
Use a unique name and path such as `/Game/Mods/SampleLantern/SM_SampleLantern`. Keep all mesh, material,
texture and animation assets original or properly licensed. This tests whether your project cooks and emits
an IoStore set without relying on game assets. It does not test integration with a game actor or prove
mounting.

For a synthetic icon-only example, put your own `lantern_icon.png` in the mod folder and use the runtime
texture API instead; that path avoids pak cooking entirely:

```lua
local texture, err = Mod.assets.texture("art/lantern_icon.png")
if not texture then
    Mod.log.warn("could not import synthetic icon: %s", tostring(err))
end
```

## Stage and validate cautiously

1. Keep the `.pak`, `.utoc` and `.ucas` outputs together under `Mods/SampleLantern/paks/`.
2. Confirm the mod manifest permits paks (the default is automatic detection).
3. Inspect the loader log for the set being staged. Restart the game for engine mount attempts.
4. Treat runtime visibility as an integration probe: test only with your synthetic asset and a disposable
   mod. Record game version, UE project version, target platform, exact cook settings and observed result.
5. To undo the probe, disable/remove the test mod and restart. The loader removes only its own
   `PNDM_*` staging files; it does not promise to undo engine or save-state effects of arbitrary content.

Do not use save/progression changes as a pak validation technique. A safe validation target is an asset
whose loading and visibility do not require starting, completing or altering a game run.

## Current validation limits

The checked-in code establishes detection, complete-set staging and restart-required status. It does not
establish that a UE 5.8 project can reproduce the game's custom module/plugin classes, which exact cook
settings match the shipped game, whether overrides win mount precedence, or whether a cooked mesh,
animation or Blueprint works in-game. Those require a compatible authoring environment and a controlled
live integration probe. This page is not a tested end-to-end recipe.

Related references: [mod folder and pak staging](MODDING.md#content-paks),
[asset export tools and limitations](ASSET_EXPORT.md), [runtime assets API](api/assets.md).
