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
`--artifact PATH` (repeatable), `--no-inherit-env` (send only `--env`).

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

- `HUB_COMPUTE_HOME`: state directory (daemon-owned).
- `HUB_COMPUTE_SOURCE`: where the launcher finds `hub_compute.py`.
- `HUB_COMPUTE_LAUNCHER`: launcher path used by `install`/`uninstall`.
- Set by the daemon for every job: `HUB_COMPUTE_ACTIVE=1`,
  `HUB_COMPUTE_JOB_ID`, `HUB_COMPUTE_THREADS`.

## Tests

```sh
cd Source && python3 -m unittest test_hub_compute_cli
```
