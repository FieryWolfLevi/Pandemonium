# Read-only mod inspection (H45)

`PandemoniumInstaller --inspect PATH` prints a human preview and
`--inspect-json PATH` prints the JSON report from the module `src/inspect.rs`.
Both are read-only: nothing is installed, extracted, downloaded, enabled,
executed or written. Only folders, installed roots and ZIP archives are
enumerated; RAR and other unsupported containers explain how to select a
user-extracted folder instead and carry no bundled extractor.

The report is a versioned, bounded contract for the in-game Mods panel and the
managed local importer:

```json
{
  "schema": 1,
  "kind": "pandemonium.mod-inspection",
  "input": "/some/folder-or-archive",
  "input_kind": "folder",
  "components": [],
  "notices": [],
  "diagnostics": [],
  "truncated": false,
  "truncation_reasons": [],
  "limits": {},
  "inferred_mod_count": 0,
  "excluded_count": 0,
  "mixed": false,
  "summary": {}
}
```

## Component decisions

Each component has a deterministic `id`, `kind`, `decision`, `counted`, `source`,
`files`, `targets` (exact game-relative paths), `original_targets`, `restart`,
`requirements`, `duplicates`, `uncertainty`, `changes`, `notices`, optional
`pak` and `binary` details, `owner`, `name`, `version`, `api`, `stable_id`,
`dependencies`, `load_after` and `touches_save`.

Decisions are `native_as_is`, `possible_local_pak_wrapper`, `external_owner`,
`manual`, `collision` and `unsupported`. Component kinds cover native mods,
complete/partial/standalone IoStore groups, external script-runtime roots, bundled runtimes, ASI
hosts/plugins, proxy bundles, configs, templates, stock helpers, stock content,
unknown binaries/files, unsupported archives, mixed bundles and manual text.
Component IDs are deterministic length-prefixed identities that include the
distinguishing pak stem, never ordinal suffixes; inserting an earlier sibling
does not shift existing IDs.

- Native manifests are checked by the shared `modtools::validate_manifest`
  rules also used by `pndm validate` and `pndm pack`: unique valid
  `dependencies`/`loadAfter` ids (no self references), `loadStage`,
  `saveNamespace`, boolean `touchesSave`, lowercase unique `permissions`, UTF-8
  byte length for string setting defaults, and object-valued `null` fields
  treated as absent like the loader JSON decoder. Invalid manifests are
  reported as `invalid_manifest` with decision `manual` in both folder and ZIP
  inputs, never `native_as_is`. `api` and its `apiVersion` alias are both
  validated as ranges; when both are present they must agree exactly or
  validation fails, and an `apiVersion`-only manifest uses that effective range
  in the report. A
  directly selected folder is checked against its leaf folder name; a
  root ZIP is checked by its validated manifest ID. Native mods remain as-is
  when they contain only scripts/data/owned pak groups. DLL/ASI payloads inside
  a native bundle are excluded from the native target and inspected separately
  as conservative manual components; the bundle is not recommended for whole
  copying, and manifest-relative runtime/proxy roots are protected from the
  native component. A manifest-relative `Binaries/Win64/version.dll` remains a
  `collision` `proxy_bundle` or `asi_host` with its exact Pandemonium proxy target,
  companion INI files and conflict authority rather than falling through as an
  ambiguous unknown binary. Wrapped runtime directories keep their exact
  manifest-relative Win64 target authority. Actual conflicting Win64 targets remain
  distinct from ambiguous bundled binaries.
- Complete `.pak`/`.utoc`/`.ucas` sets carry a local wrapper `stable_id` and
  wrapper targets under `Mods/<stable_id>/paks/`; partial or standalone sets are
  `unsupported`. Original placement is reported separately only when the layout
  explicitly encodes a game-relative `Content/Paks` or `Paks/~mods` target; a
  bare or wrapped folder does not invent an original target, and
  `Content/Paks/~mods` is mentioned only as an uncertain suggestion.
- Installed stock layout is recognized structurally, not from a file stem:
  direct files under the installed project's own `Content/Paks` (including the
  stock `global` pair and base Windows triple) and the stock staged-build
  `Engine/Config/StagedBuild_<Project>.ini` become uncounted `stock_content`
  components with no local wrapper offer. Actual user replacements remain
  counted under `~mods` or `Mods/<id>/paks`; base-like names under other
  folders remain conservative genuine candidates.
- A `version.dll` at `PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/version.dll`
  is a `collision` with Pandemonium's managed proxy. Matching companion INI
  files stay with that proxy component; the companion-INI options requirement
  is only stated when a matching ASI host INI actually supplied that signal.
  ASI hosts are distinguished from `.asi` plugins; a sibling `.asi` without a
  matching INI is reported as a candidate with explicit no-INI uncertainty, and
  x64 headers, `.dll` or `.asi` suffixes alone do not establish support.
- Bundled script runtimes and local proxy DLLs are `external_owner` components
  that are not counted as user mods. The runtime-directory naming policy is
  structural: a runtime directory is discovered from its DLL plus a `Mods`
  subtree, a matching `<runtime-dll-stem>-settings.ini` with runtime-shaped
  nested support (nested ASI/Lua/EXE, `Mods`/`scripts`/`plugins`/`asi`, or
  metadata backed by a root proxy DLL at the selected root itself, or by a
  `Binaries/Win64` proxy co-located with the runtime directory's project
  layout), or a nested DLL directory directly
  under an actual manifest root that also carries a `Binaries/Win64` proxy
  DLL (preserving both runtime and proxy targets even when inert bytes expose
  no imports). Its actual name is preserved in targets, never assumed from one
  fixed third-party directory name. A nested helper DLL alone is not runtime
  support, and an arbitrary plugin parent folder or a sibling DLL beside it is
  not a manifest root or root proxy: a generic plugin DLL with adjacent
  `settings.ini`/other INI/data files, benign nested resources, a
  `Resources/config.json`, or a nested helper DLL stays manual rather than
  becoming a bundled runtime, even when an unrelated `Binaries/Win64` proxy DLL
  sits at the selected root. Proxy DLLs are
  attached to a layout-proxy runtime component only from the manifest-root
  `Binaries/Win64` directory and keep mapped targets. `shared` helper directories and
  template/example folders are excluded from `inferred_mod_count`; shared
  runtime helper files keep their actual runtime-relative targets. ASI hosts
  keep targets for root-level `scripts/`, `plugins/` and `asi/` host files as
  well as their proxy DLL and companion INI. An ordinary mod listed only in
  `mods.txt` without an enabled marker or native manifest is ambiguous rather
  than assumed to be a stock helper: it stays a counted `script_runtime_root` with
  an uncertainty note. Unknown binaries, unusual configs, ambiguous root INIs and
  mixed bundles remain `manual`.
- Config and explicit `~mods` targets are exact when the selected layout,
  selected ancestor depth or wrapper prefix names them explicitly: selecting a
  game root, project root, `Content/Paks`, `~mods`, `Config` or a wrapped
  `Wrapper/<Project>/...` layout preserves the same
  `<Project>/Content/Paks/~mods/...`, `<Project>/Config/...` target and
  component decision/kind. A bare root INI with no encoded destination has no
  guessed target, and downloaded text/instructions are never interpreted as
  commands or executed.

## Bounds and rejection

The report includes its `limits`. Enumeration is limited by file count and folder
depth; ZIP input, central directory, read budget, text size, binary header size
and report item counts are bounded. Text is read/validated normally at the exact
text limit; one byte over skips reading, never validates the manifest and sets
`truncated=true` with a reason and bounded diagnostic. Partial reads stopped by
the read budget also record a read-budget reason and diagnostic rather than an
item-list cap. ZIP and folder text reads charge the shared read budget once for
the same bytes, so exact-limit parity holds for stored and deflated entries.
Collision detection and peer/source messages are bounded while they are built:
components are clipped first, only retained collision participants are joined,
hidden DLL/ASI payload joins use a bounded sample plus exact totals, and at most
the report-item limit of diagnostics is constructed. All emitted arrays are
clipped after collision detection, with collision decisions retained first in
the component list and exact pre-clip counts kept in `summary`; when
`max_report_items` is zero, one bounded truncation reason and one bounded
diagnostic are retained to explain the clipped report. Huge PE files are read
only up to the binary header budget, with a truncation note when imports may be
incomplete. Decompressed ZIP entries are streamed through the shared read
budget.

Unsafe or ambiguous input is rejected without writes: path traversal, absolute or
drive paths, Windows device names, control characters, trailing dots/spaces,
case-folded duplicate paths, ZIP links/reparse points, ZIP device/special modes,
encrypted or unsupported-compression ZIP entries, unsupported ZIP64 layouts,
symlinks/reparse points or special files in folders, and invalid UTF-8 names.
ZIP end-of-central-directory offsets and sizes are bounds/overflow checked before
subtraction. Local headers must match the central directory name, method and
flags, stay inside the local data area and not overlap another entry's data range.
Stored entries must have equal compressed and uncompressed sizes; deflated entries
validate compression, declared uncompressed size (including a deflated entry that
declares zero output while carrying a compressed stream), trailing compressed
data, extra output and CRC when read completely, and metadata/corruption errors
are reported as errors rather than read-budget truncation. Nested archives are never recursively
opened. Duplicate component targets become `collision` decisions with duplicate
candidates instead of overwriting anything.

The human preview and JSON use the same snake_case contract values and cover the
same report, component, pak, binary, dependency, restart, limit and truncation
fields. Both are deterministic and read-only.

## Limits defaults

`Limits::default()` uses 8192 entries, depth 16, 1 GiB archive size, 16 MiB
central directory, 32 MiB total read budget, 256 KiB text, 1 MiB binary
headers/imports, 4096 report items per list and 1024 path characters.

## Installed external entries (H46)

`PandemoniumInstaller --installed-preview [--game-dir PATH] [--extra-root PATH]` prints a
read-only pre-launch view of installed external entries, and `--installed-json` prints the
versioned schema-1 `pandemonium.installed-view` JSON (same fields in preview and JSON).
The installer Status screen also exposes the preview in a collapsible section; it is
computed on a background thread after selecting a game and refreshed after
install/uninstall/migration completion (never on the GUI thread). It aggregates per-root
reports from the H45 inspector (`src/inspect.rs`, sharing the H56 `modtools` manifest
validator) and never writes, installs, extracts, downloads, executes, migrates, renames or
launches anything. Preview and JSON cover the same schema-1 row/root/view field set
(including source, evidence, original targets, notices, H45 decision/id, free-bytes flag
and native-mod ids).

Default roots are the game `Mods/` folder, structural Win64 external script-runtime `Mods/` roots,
`PUKEY_GODDESS_SHOT_TRICK/Content/Paks`, `Content/Paks/~mods`, and top-level Win64
proxy/ASI/plugin candidates. A direct base `Content/Paks` stock set is excluded by
default; `--extra-root` adds a distinct explicit root (relative paths resolve against the
game root; canonical aliases are deduplicated with provenance). Note that adding the
default `Content/Paks` path itself as an explicit alias keeps the default `paks` root kind
and `include_stock=false`, so that direct base stock remains excluded; use a distinct
explicit root path containing the set (or the library `include_stock` option) to surface
direct base stock as rows. external script-runtime settings
files are reported as scope notices and never recursively followed; columns from
`external-roots.txt`/explicit roots stay read-only.

Each row carries a stable root-namespaced identity
(`external:<root-key>:<H45 component id>`; root-key hashes the root kind and canonical
path, never an ordinal), kind, decision, source/owner/location, startup owner,
configuration (`enabled`, `disabled`, `conflicting`, `override_unconfirmed`, `unknown`,
`not_applicable`), runtime (`missing`, `unconfirmed`, `unknown`; external rows never claim
`loaded` from disk presence), dependencies, conflicts, `priority=unknown`,
`winner=unknown`, next action, allowed/unavailable actions with reasons, requirements,
uncertainty and restart implications. Complete IoStore sets preserve their original root,
directory and filename (including numeric patch suffixes and literal `#2`); partial or
standalone sets stay `unsupported`/missing. Duplicate names remain separate rows; only the
same exact replacement target path is joined as a proven replacement-target conflict with
package contents/priority/winner unverified. Managed native mods are Registry-owned and
excluded from external rows (counted separately); invalid manifests stay
`invalid_manifest`/`manual`. Stock/template components, loader backup containers, managed
staged copies with matching `.pndmsig` sidecars and proven identical duplicate bundles are
excluded; an unproven `PNDM_`/`PGST_` prefix remains visible with uncertainty and
`Mods/Staged/paks/` remains visible as a local wrapper candidate. Managed plugin binaries
inside a valid manifest folder are shown separately as qualified managed plugins.

`proxy_conflicts` lists unverified `Win64/version.dll` conflicts (external ASI host/proxy
and managed-mod-wrapped proxies) with the unverified startup owner, target peers and a
manual next action before launch; no automatic resolution is performed. `legacy::detect`
remains a separate old-loader heuristic and is not used to decide H46 ownership or to
offer migration. Scans are bounded: H45 per-root limits apply to the primary inspection (`Limits::default()`
is 8192 entries, depth 16, 32 MiB read budget, 256 KiB text, 1 MiB binary headers, 4096
report items, 1024 path characters); H46 adds `max_roots=32`, `max_components_per_root=512`,
`max_rows=2048`, `max_aux_entries_per_root=1024`/`max_aux_entries=4096` for root-marker
listings, `max_marker_bytes=64 KiB` per `mods.txt`, a shared
`max_total_read_bytes=8 MiB` auxiliary budget for marker text and duplicate-bundle
fingerprints, and `max_fingerprint_component_bytes=1 MiB` per component. Exceeding any
cap records an explicit truncation reason/diagnostic and duplicate-bundle proof refuses
exclusion when a complete identical read cannot be proven. Fixture tests use original
inert files only and verify deterministic output, unchanged source bytes, bounded budgets
and exact JSON/preview parity. External rows are display
only: H46 provides no enable/disable, script loading, settings/config writes, managed
import or profile/dependency registration.


## Installer ownership of foreign files (H49)

`--install`/`--update` refuses to overwrite an existing file at a planned target when its bytes
differ from the release and are not the previously installed file recorded in `install.json`
(matching SHA-256). It reports `Foreign file conflict at <relative path>` and leaves every byte
untouched, so an unrelated or user-replaced `Win64/version.dll` is never silently overwritten.
`--uninstall` removes only manifest files whose current bytes still match the manifest SHA-256;
modified/user-replaced files (for example a proxy replaced after install) are preserved and
reported in the uninstall output/GUI note. `Mods/`, explicit native plugin files/settings and
unrelated files remain intact across update and uninstall.
