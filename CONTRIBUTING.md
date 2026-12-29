# Contributing to Pandemonium

For a bug report, include the loader and game versions, operating system, reproduction steps and a redacted log. Use [private reporting](SECURITY.md) for security issues.

## Local checks

Use Lua 5.4, Python 3.10 or later, Git and a current stable Rust toolchain. Install the Python tools in a virtual environment. From the repository root, run the following in Bash.

```bash
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install -r tools/requirements-checks.txt
ulimit -v 8388608
timeout 300 lua tests/run.lua
timeout 30 python3 tests/check_schemas.py
timeout 120 python3 -B tests/check_api_surface.py
timeout 30 python3 tests/check_docs.py
timeout 120 bash tests/check_luals.sh
timeout 60 bash tools/build_site.sh _site
timeout 30 python3 tests/check_site.py _site
timeout 30 python3 tools/make_release_json.py --self-test
timeout 900 cargo test --manifest-path native/Cargo.toml --workspace --locked
timeout 900 cargo clippy --manifest-path native/Cargo.toml --workspace --tests --locked -- -D warnings
timeout 900 cargo test --manifest-path installer/Cargo.toml --locked
timeout 120 python3 tools/third_party.py --check
```

After adding, removing or updating a Rust dependency, run `python3 tools/third_party.py` to regenerate
`tools/release/THIRD-PARTY-LICENSES.md` and commit it with the change.

Install Lua Language Server 3.19.2 on your PATH or set `LUALS_BIN` to its executable. The installer uses native desktop libraries. See the [CI workflow](.github/workflows/test.yml) for Linux packages. Cross-building the Windows DLLs also requires the Rust `x86_64-pc-windows-gnu` target and a MinGW-w64 linker.

## Releasing

`VERSION` is the single source of truth for the release version. Bump it on a branch, open a PR and wait for `Test` on `main`:

```bash
tools/bump_version.sh 1.2.0
```

Then start the release from **Actions → Release → Run workflow** on `main`, entering the version without the leading `v` (`1.2.0`, or `1.2.0-beta.1` for a prerelease). The workflow verifies that the version matches `VERSION`, builds and signs the assets, creates the `v1.2.0` tag at the selected `main` commit, and publishes the GitHub release.

## API and documentation changes

The surface audit walks the runtime mod facade and checks that callable paths are reachable in the LuaLS types and mentioned in the reference. It does not check signatures or methods on returned handles.

The website's API reference is generated from `api/types/*.lua` by `tools/render_reference.py`, so a class, field or function description written there appears on the site. Keep the runtime, LuaLS annotations, documentation, tests and [changelog](CHANGELOG.md) together. Use a fenced Lua example starting with `-- run` to execute it in the mock mod environment. Other Lua examples are syntax checked. Distinguish mock results from observations in the game.

Edit Markdown under `docs/` and HTML fragments under `site/`. The site builder renders the reference and copies logos from `brand/`. Preview `_site/index.html` locally. Treat the build directory as disposable.

Keep game files, extracted assets, local diagnostics, secrets and user paths out of pull requests. Check licensing for every new asset and credit its author.
