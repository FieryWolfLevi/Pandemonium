# Historical API evidence matrix

This is a past development snapshot. Its counts and tooling blockers do not describe the
current release. Use the [feature status table](MODDING.md#api-areas) for current guidance.

This matrix separates **implementation status** from **mock/unit**, **integration**, **live**, and **regression** evidence by build and platform. Source presence or unit tests alone do not prove live gameplay support.

## Audit Baseline

- **Scope**: initial API documentation audit, before the 1.4 API expansion.
- **Runtime Surface (`tests/check_api_surface.py`)**: 214 callable paths, 43 non-callable tables, 11 scalar/other fields, 143 LuaLS classes, 22 aliases, 32 events, 8 returned handles.
- **Missing LuaLS / Reference Evidence**: 0 missing LuaLS, 0 missing reference docs.

## Evidence Matrix by Subsystem

| Subsystem | Implementation | Mock / Unit (`tests/run.lua`) | Integration (`test_integration.lua`) | Live (Linux/Proton) | Live (Windows) | Regression Checks | Blockers / Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Core (`id`, `version`, `log`, `data`, `config`, `util`, `timer`, `key`, `lang`, `events`, `export`) | Implemented | Passed | Passed | `not_run` | `not_run` | `check_api_surface.py`, `check_docs.py` | Live game not launched in this audit |
| Reflection & Hooks (`hooks`, `objects`, `softObject`, `delegates`, `enum`) | Implemented | Passed | Passed | `not_run` | `not_run` | `check_api_surface.py` | Requires live loader/game process for live proof |
| Game Facade (`game`, `game.drinks`, `game.cards`, `game.rules`, `game.phases`, `game.souls`) | Implemented | Passed | Passed | `not_run` | `not_run` | `check_api_surface.py`, `check_schemas.py` | Mocked natives only in unit/integration |
| Lifecycle, Route & Endings (`lifecycle`, `run`, `route`, `endings`) | Implemented | Passed | Passed | `not_run` | `not_run` | `check_api_surface.py` | Mocked ending/reset in integration |
| Dialogue, Text & Audio (`dialogue`, `text`, `audio`) | Implemented | Passed | Passed | `not_run` | `not_run` | `check_api_surface.py` | `PndmAudio` mocked in unit/integration |
| Assets & Media (`assets`, `media`, `anim`, `ui`, `world`, `modes`, `trophies`) | Implemented | Passed | Passed | `not_run` | `not_run` | `check_api_surface.py` | Native texture/video/UI hooks require live game |
| Debug & Loader (`debug`, `loader`) | Implemented | Passed | Passed | `not_run` | `not_run` | `check_api_surface.py` | — |

## Cross-Check & Blockers

- **LuaLS Type Check (`tests/check_luals.sh`)**: LuaLS was unavailable during this audit.
- **Docs & Examples (`tests/check_docs.py`)**: 137 Lua examples checked (3 executed), all syntax valid (exit code 0).
- **CHANGELOG.md**: 0 `Mod.*` paths referenced directly; API surface is documented in `docs/MODDING.md` and `docs/api/*.md`.
