# Contributing

Provider Hub is a native macOS menu bar app: a Swift front end plus a Python
worker that connects Claude Desktop and Codex / ChatGPT Desktop to a set of
model API providers.

Read [`AGENTS.md`](AGENTS.md) before editing in a shared checkout.

## Development setup

You need an Apple Silicon Mac, macOS 14 or newer, Xcode command line tools,
Zstandard, and [`uv`](https://docs.astral.sh/uv/).

```bash
brew install zstd                # statically linked for compressed Codex logs
uv sync                          # Python 3.13 plus cryptography
bash scripts/hooks_install.sh    # installs the pre-commit guard
bash Source/build.sh             # ad-hoc signed development build
```

`Source/build.sh` writes `Provider Hub.app` beside the checkout and
ad-hoc signs it, which is enough to run locally. Developer ID signing and
notarization are maintainer-only steps and are not needed to contribute.
Set `PROVIDER_HUB_ZSTD_PREFIX` to use a different Zstandard installation.
For distribution builds, use a static Zstandard library compiled with a
macOS deployment target of 14.0 or earlier and place its `LICENSE` in that
prefix. A Homebrew bottle may target the OS version on which it was built.

For audited historical recovery, the Hub state directory accepts an optional
`usage-history-v1.json` with `version: 1`. Its `days` object maps UTC dates
(`YYYY-MM-DD`) to provider token totals for gaps. Optional `dailyMinimums`
uses the same format and adds only the shortfall under each audited minimum.
Optional `archiveCorrections` remove verified contributions from matching
Limit Counter buckets and are ignored if the source bucket has changed.
Recovery data belongs in local app state.

## Running the tests

```bash
uv run python -m pytest Source/ -q
uv run python -m unittest discover -s Source -p 'test_*.py'
uv run python scripts/test_work_guard.py
uv run python scripts/test_agent_docs.py
bash .githooks/pre-commit.test.sh
```

Use uv's CPython 3.13, not the system Python 3.9. Some gateway tests bind a
local socket and can fail inside a restricted sandbox — run them unsandboxed
before concluding they are broken.

### Running the built app

`uv sync` creates `.venv`, but the app's Python discovery does **not** search
it: `Source/MistralBridge.swift` prefers a bundled runtime and then looks for a
system-wide interpreter. A source build with no `PROVIDER_HUB_PYTHON_RUNTIME`
therefore needs a discoverable Python 3.11 or newer on the machine, not just
the one in `.venv`. Treat `.venv` as the test environment.

## Pull requests

- Keep changes scoped and add or update tests with behaviour changes.
- Do not commit build output (`.app`, zips, `dist/`, `work/`) or credentials.

## Adding a provider

See [`PROVIDER-ADDITIONS.md`](PROVIDER-ADDITIONS.md) for the provider
contract, metadata sources, and qualification expectations.

## Conduct

Be direct, be kind, assume good faith, and prefer showing evidence over
asserting a conclusion.
