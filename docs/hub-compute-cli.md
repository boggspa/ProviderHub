# hub-compute command line

`hub-compute` is the command line for the shared Provider Hub compute daemon.
It queues heavy local work (Blender, renders, verification, builds) so several
agents and apps do not overload the machine. Code: `Source/hub_compute.py`,
launcher `scripts/hub-compute`. Standard library only.

## Install

```sh
python3 scripts/hub-compute install            # symlink into ~/.local/bin
python3 scripts/hub-compute install --dir DIR  # another directory
python3 scripts/hub-compute uninstall          # removes only our symlink
```

`install` is idempotent and refuses to replace a foreign file unless `--force`.
The launcher follows its own symlink and finds `hub_compute.py` via
`$HUB_COMPUTE_SOURCE`, `../Source`, its own directory, then
`../lib/provider-hub`.

## How callers find it

- Preferred: `hub-compute` on `PATH`. `install` links it into `~/.local/bin`;
  check with `command -v hub-compute`.
- Otherwise call the full path, `$HOME/.local/bin/hub-compute`, or the
  checkout's `scripts/hub-compute`. Apps started from a GUI often do not
  inherit a shell's `PATH`, so use the full path there.
- The launcher resolves its symlink, so the link keeps working while the
  checkout stays put. If the checkout moves, rerun `install --force` from the
  new location.
- Claude Code and other shell-based agents: their shell tool uses the `PATH`
  they were started with, so use the full path if `~/.local/bin` is not on it.
  Vibe: the same rule applies; this checkout does not verify Vibe's own
  environment, so its owner should confirm the `PATH` it passes.
- No launcher means no queue. Callers run the work directly, as visual-verify
  does, and must not report it as queued.

```sh
hc="$(command -v hub-compute || echo "$HOME/.local/bin/hub-compute")"
if [ -x "$hc" ]; then "$hc" status --json; else echo "hub-compute not installed: run directly"; fi
```

## Running work

Kinds: `blender mesh heavy render verify texture build capture generic`.
Everything after `--` is the command; there is no shell parsing.

```sh
hub-compute run verify -- /abs/path/vv check model.blend   # synchronous
hub-compute submit render --label shot1 --timeout 600 -- blender -b f.blend -a
hub-compute submit build --wait -- make -j4                # wait, use job exit code
```

Options for `run` and `submit`: `--label`, `--timeout SECONDS`, `--threads N`
(policy may lower it), `--cwd DIR`, `--env KEY=VALUE` (repeatable),
`--artifact PATH` (repeatable), `--no-inherit-env` (send only `--env`), and
`--asset`, `--out`, `--vv` for verify or Blender/render/batch flags (below).

### `run` (synchronous)

Waits for admission, then runs the command in this terminal with the caller's
cwd, environment and stdio. The daemon module's `run_foreground` owns stdio,
signals and cancellation. The exit code is the child's, unchanged.

| Code | Meaning |
| --- | --- |
| child's | normal exit (128+signal if signalled) |
| 127 / 126 | command not found / not executable (checked before queueing) |
| 69 | daemon unavailable or failed to start; command never ran |
| 75 | interrupted after acceptance |
| 130 | cancelled |
| 2 | usage error |

Inside a compute job (`HUB_COMPUTE_ACTIVE=1`) `run` executes the command
directly. It never queues behind the job that holds its slot, so wrappers such
as vv can call it unconditionally. `submit` inside a job is refused by the
daemon.

### `submit`

Prints the job id (or `{"job": ...}` with `--json`) and returns. With `--wait`
it waits and exits with the job's mapped code: succeeded 0, failed = child
code, cancelled 130, timed_out 124, interrupted 75.

### `verify` shortcut

`verify` with `--asset` and `--out` builds `vv check ASSET --out OUT` for you:

```sh
hub-compute submit verify --asset .models/crate.glb --out .checks/crate/after --wait
hub-compute run verify --asset .models/crate.glb --out .checks/crate/after -- --contract edit.json
```

- `--asset` (a file or bundle folder) and `--out` (a report folder) resolve
  from the caller's cwd, or `--cwd`, and are made absolute.
- `OUT` is recorded as the job's artifact, so `hub-compute get ID` lists it.
- Text after `--` goes to `vv check` unchanged. `--out` after `--` is refused.
- `--vv PATH` picks the launcher. The default is
  `~/.agents/skills/visual-verify/scripts/vv`; a missing launcher is a usage
  error (exit 2) and nothing is queued.
- `--asset`, `--out` and `--vv` apply only to `KIND verify`. The plain form,
  `verify -- vv check ...`, still works.
- The exit code is vv's own. Read the report and its `report.json` before you
  rely on it.

### `blender` / `render` / batch shortcuts

For kinds `blender`, `mesh`, `heavy` and `render`, `hub-compute` can build
validated headless Blender commands (backed by `Source/hub_compute_blender.py`)
that automatically apply the daemon's admission-time `HUB_COMPUTE_THREADS`
budget to Blender's `--threads` flag via an in-place `os.execv` launcher:

```sh
hub-compute submit blender --script build_interior.py -- --out interior.glb
hub-compute run blender --blend base.blend --script refine.py
hub-compute submit render --scene interior.blend --frame 1 --render-output out/shot_#### --render-format PNG
hub-compute submit blender --script a.py --script b.py --script c.py --wait
hub-compute submit blender --batch tasks.json --max-tasks 4 --max-rss-mb 2048 --wait
```

- **Single script or render:** `--script PATH`, `--blend PATH` (or `--scene PATH`),
  `--scene-name NAME` (`-S`), `--python-expr EXPR`, `--blender PATH`, `--frame N`
  (`-f`), `--anim` (`-a`), `--frame-start N`, `--frame-end N`, `--engine NAME`,
  `--render-output PATH` (`-o`, recorded as an artifact when not `//`-relative),
  `--render-format FMT` (`-F`), `--allow-autoexec`, `--no-factory-startup`.
  `submit render --scene FILE.blend` without `--frame`/`--anim` defaults to
  rendering frame 1 (or `-a` if `--frame-start`/`--frame-end` is given).
  Arguments after `--` are passed to the script after Blender's `--`.
- **Safe script batching:** repeat `--script` or pass `--batch MANIFEST.json`
  (JSON list or `{"tasks": [...]}`). Compatible `blender`/`mesh` tasks pack into
  one headless Blender worker (up to `--max-tasks`, default 8) with clean
  `read_factory_settings` + `orphans_purge` between tasks, optional adjacent
  `--reuse-blend` on the same `.blend`, `--fail-fast`, and live RSS worker
  recycling (`--max-rss-mb`, default 2048; exits `78` with remaining tasks
  recorded in the JSONL results artifact). Unsafe/heavy/render/autoexec/isolated
  (`--isolate`) tasks automatically run in separate Blender processes.
- Plain `submit|run blender -- /path/to/Blender ...` continues to work unchanged.

## Inspecting the queue

These never start the daemon. With the daemon down they exit 3 (`--json` prints
`{"running": false, "error": ...}`).

```sh
hub-compute status [--json]      # daemon + machine state
hub-compute start                # status, starting the daemon if needed
hub-compute jobs [--active] [--json]
hub-compute get ID [--json]
hub-compute log ID [--limit N] [--json]
hub-compute wait ID [--timeout S] # 124 if still running
hub-compute cancel ID
hub-compute pause | resume        # start the daemon if needed (pre-pausing)
hub-compute shutdown              # alias: stop; only when idle
```

`--json` prints the daemon's reply dict verbatim (sorted keys), the contract
used by the desktop Compute inspector.

## Environment

- `HUB_COMPUTE_HOME`: state directory, absolute and private. Default
  `~/.local/state/provider-hub/compute`.
- `HUB_COMPUTE_SOURCE`: where the launcher finds `hub_compute.py`.
- `HUB_COMPUTE_LAUNCHER`: launcher path used by `install`/`uninstall`.
- Set by the daemon for every job: `HUB_COMPUTE_ACTIVE=1`,
  `HUB_COMPUTE_JOB_ID`, `HUB_COMPUTE_THREADS`.

## Tests

```sh
cd Source && python3 -m unittest test_hub_compute_cli
```
