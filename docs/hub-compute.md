# Shared Local Compute Scheduler (`hub-compute`)

`hub-compute` is a per-user, resource-aware local job scheduler and CLI shared across Provider Hub and other local coding agents (Mistral Vibe, Claude Code / Claude Desktop Code sessions, Codex, and Antigravity). It separates the number of concurrent AI agents from the number of heavy local processes (Blender, Cycles renders, `visual-verify` checks, texture processing, builds, and runtime captures) so teams can work in parallel without saturating CPU, unified memory, or GPU headroom.

## Architecture & trust model

```text
   Provider Hub    Mistral Vibe    Claude Code    Codex    Antigravity
        │               │               │           │           │
        └───────────────┴───────┬───────┴───────────┴───────────┘
                                │  scripts/hub-compute (or ~/.local/bin/hub-compute)
                                ▼
          Per-user private Unix socket (~/.local/state/provider-hub/compute/compute.sock)
                 ┌────────────────────────────────────────────────┐
                 │ hub_compute_daemon.py + hub_compute_policy.py  │
                 │  • Admission control & shared thread/job caps  │
                 │  • Adaptive CPU / memory / thermal / GPU guard │
                 │  • Job history (128 active, 100 recent)        │
                 └────────────────────────────────────────────────┘
                                │  admission lease only (no argv/env sent to daemon)
                                ▼
               Caller-side execution (inherits caller cwd, env & permissions)
          ┌───────────────────────────┬────────────────────────────┐
          │ Foreground `run`          │ Detached `submit`          │
          │ Direct stdin/stdout/stderr│ Detached local supervisor  │
          │ Unchanged exit code       │ Bounded 64 KiB log tail    │
          └───────────────────────────┴────────────────────────────┘
```

Key properties:

- **Lazy, single-instance daemon**: Passive status/job/log queries never start the daemon and return standby exit code `3`. Submitting or running a job (or running `start`, `pause`, or `resume`) acquires an exclusive `flock` on `daemon.lock` and starts one background daemon automatically. The daemon shuts down automatically after 15 minutes of idle time.
- **Private per-user IPC**: `HUB_COMPUTE_HOME` (default `~/.local/state/provider-hub/compute`) must be an absolute directory owned by the current user with `0700` permissions; the Unix socket is `0600`, and every connection verifies peer UID via `LOCAL_PEERCRED` (macOS) or `SO_PEERCRED` (Linux). When `HUB_COMPUTE_HOME` is too long for macOS's 104-byte Unix socket limit, the socket automatically uses a private `0700` directory at `/tmp/hub-compute-<uid>-<sha256-prefix>/compute.sock`.
- **Submitter-side execution**: Commands always launch from the submitting client (or its detached local supervisor for `submit`), inheriting the caller's environment and permissions. The daemon only receives metadata (`kind`, `label`, `cwd`, `threads`, `timeout`, `artifacts`) — never `argv` or environment secrets — and never sends signals to arbitrary PIDs.
- **Clean process-group reaping & crash safety**: Every job runs in its own session (`start_new_session=True`). Cancellation, timeouts, and client `SIGINT`/`SIGTERM`/`SIGHUP` send `SIGTERM` then `SIGKILL` to the entire child process group so orphaned grandchildren cannot leak or hold slots. If the daemon crashes or is killed, open leases terminate their children and a restarted daemon marks in-flight records `interrupted` (exit `75`) without replaying commands that may already have written files.
- **Zero context or transcript bloat**: Job progress, resource telemetry, and bounded 64 KiB logs live outside agent prompts and chat transcripts. Agents receive only job IDs, exit codes, measurements, and artifact paths.

## Components

| Path | Role |
| --- | --- |
| [`Source/hub_compute_daemon.py`](../Source/hub_compute_daemon.py) | Per-user Unix socket service, lease supervisor, process-group reaping, history persistence |
| [`Source/hub_compute_policy.py`](../Source/hub_compute_policy.py) | Shared thread/job budgets, per-class caps, macOS/Linux host pressure probes & adaptive throttling |
| [`Source/hub_compute.py`](../Source/hub_compute.py) | Standard-library CLI (`run`, `submit`, `verify` shortcut, queries, `install`/`uninstall`) |
| [`scripts/hub-compute`](../scripts/hub-compute) | Symlink-resolving, bytecode-free (`sys.dont_write_bytecode = True`) launcher |
| [`Source/hub_compute_blender.py`](../Source/hub_compute_blender.py) | Headless Blender discovery, dynamic `--threads` launcher, and compatible script batching |
| [`Source/ChatCompute.swift`](../Source/ChatCompute.swift), [`Source/ChatChecksPane.swift`](../Source/ChatChecksPane.swift) | Provider Hub desktop **Inspector → Checks** tab |
| [`docs/hub-compute-cli.md`](hub-compute-cli.md) | Detailed CLI syntax, flags, exit codes, and `verify` shortcut reference |

## Installing the CLI launcher

Install a symlink into `~/.local/bin/hub-compute` once from the Provider Hub repository root:

```sh
python3 scripts/hub-compute install
```

Options:

- `python3 scripts/hub-compute install --dir /custom/bin` — install into a different directory.
- `python3 scripts/hub-compute install --force` — replace an existing file or stale symlink (for example after moving the checkout).
- `python3 scripts/hub-compute uninstall` — remove the symlink (refuses to delete unrelated files without `--force`).

The launcher resolves its own symlink and locates `hub_compute.py` in `$HUB_COMPUTE_SOURCE`, `../Source` (checkout), its own directory (bundled worker), and `../lib/provider-hub`. Because it disables bytecode generation, running it from a signed `Provider Hub.app` bundle never writes `__pycache__` into `Contents/Resources/worker`.

## Workload classes & adaptive resource policy

All jobs draw from one **shared thread budget** and one **shared concurrency ceiling** (`max_jobs`), plus per-class and shared-group limits. On a 10-core Apple Silicon Mac (such as an M1 Max), the daemon reserves 2 cores for interactive desktop work and defaults to **8 shared threads** and **6 concurrent jobs**:

| Kind | Default max jobs | Default threads | Shared group | Typical workload |
| --- | ---: | ---: | --- | --- |
| `blender` | 2 | 2 | Blender group | Standard headless Blender mesh scripting, stack audits, format conversion |
| `heavy` | 1 | 4 | Blender group | Heavy boolean/remesh/subdivision evaluation |
| `render` | 1 | 4 | Blender + GPU group | Headless Cycles / Metal renders |
| `capture` | 1 | 2 | GPU group | Full game runtime / GPU frame capture |
| `verify` | 3 | 2 | — | `visual-verify` checks (`vv check`, `vv edits`, `vv fields`) |
| `texture` | 3 | 2 | — | Texture analysis (`vv textures`), compression, atlas baking |
| `mesh` | 5 | 1 | — | Lightweight standalone mesh analysis or conversion |
| `build` | 1 | 4 | — | Swift, C++, Rust, or shader compilation |
| `generic` | 2 | 1 | — | General local jobs |

- **Shared Blender group (`blender`, `heavy`, `render`)**: combined concurrent jobs cannot exceed the `blender` class limit (default `2`).
- **Shared GPU group (`render`, `capture`)**: combined concurrent jobs cannot exceed `max(limit[render], limit[capture])` (default `1`).
- **Fairness**: queued jobs start oldest-eligible first; once a queued job has waited over 30 seconds while other jobs run, admission drains competing work instead of starving it.
- **Child environment**: every admitted job receives `HUB_COMPUTE_ACTIVE=1`, `HUB_COMPUTE_JOB_ID`, `HUB_COMPUTE_THREADS`, plus `OMP_NUM_THREADS`, `OPENBLAS_NUM_THREADS`, `VECLIB_MAXIMUM_THREADS`, `MKL_NUM_THREADS`, and `NUMEXPR_NUM_THREADS` set to the granted thread count.

### Adaptive throttling

`Policy` samples host pressure on demand (at most once per second; macOS `ioreg` GPU utilization at most once every 5 seconds) using native macOS Mach/sysctl/`NSProcessInfo` APIs or Linux `/proc` files:

- **CPU ≥ 85%**, **GPU ≥ 95%**, or **1-minute load ≥ 1.5 × CPU cores** (when CPU% is not yet sampled): halves effective threads and effective max jobs.
- **Memory pressure `warning`**, **thermal state `serious`**, or **swap-out ≥ 8 MiB/s**: drops effective max jobs to `1` and halves effective threads.
- **Memory pressure `critical`** or **thermal state `critical`**: pauses new admissions (`effective_max_jobs = 0`) until pressure recovers.
- Existing running grants are never mutated mid-flight; queued jobs re-check every 0.5 s and resume automatically as pressure falls.

### Environment tuning

| Variable | Scope | Meaning |
| --- | --- | --- |
| `HUB_COMPUTE_HOME` | Daemon & CLI | Private `0700` state directory (default `~/.local/state/provider-hub/compute`) |
| `HUB_COMPUTE_THREADS` | Daemon startup | Override total shared thread budget (`1..1024`; overwritten per child with the job's grant) |
| `HUB_COMPUTE_MAX_JOBS` | Daemon startup | Override total concurrent job cap (`1..1024`, clamped to `HUB_COMPUTE_THREADS`) |
| `HUB_COMPUTE_LIMIT_<KIND>` | Daemon startup | Override a single class cap, e.g. `HUB_COMPUTE_LIMIT_BLENDER=1` (`1..1024`) |
| `HUB_COMPUTE_ADAPTIVE` | Daemon startup | Set `0` to disable adaptive pressure reductions (intended for deterministic tests) |
| `HUB_COMPUTE_SOURCE` | Launcher | Override directory containing `hub_compute.py` |
| `HUB_COMPUTE_LAUNCHER` | `install` / `uninstall` | Override launcher path symlinked by `install` |
| `HUB_COMPUTE_BLENDER` | Blender helper | Explicit headless Blender executable path (checked before `VV_BLENDER` and `PATH`) |
| `HUB_COMPUTE_BIN` | Provider Hub desktop | Explicit `hub-compute` executable override for the desktop Checks inspector |

## CLI quick reference

Full option details live in [`docs/hub-compute-cli.md`](hub-compute-cli.md). Everything after `--` is passed verbatim with no shell expansion.

```sh
# Synchronous foreground run (preserves stdin/stdout/stderr and exact exit code)
hub-compute run verify -- /abs/path/to/vv check model.glb --out .checks/model

# Built-in verify shortcut (records --out as job artifact)
hub-compute run verify --asset model.glb --out .checks/model -- --closest-view 5
hub-compute submit verify --asset model.glb --out .checks/model --wait

# Detached background job + status/logs/cancellation
JOB=$(hub-compute submit render --label shot1 --timeout 600 -- /Applications/Blender.app/Contents/MacOS/Blender -b scene.blend -f 1)
hub-compute status
hub-compute jobs --active
hub-compute get "$JOB"
hub-compute log "$JOB" --limit 8192
hub-compute wait "$JOB" --timeout 120
hub-compute cancel "$JOB"

# Queue controls
hub-compute pause
hub-compute resume
hub-compute shutdown   # alias: stop (succeeds only when no jobs are queued/running)
```

**Nested execution safety**: inside an already-scheduled job (`HUB_COMPUTE_ACTIVE=1`), `hub-compute run` executes the child directly via `os.execve` so wrappers never deadlock waiting on the slot their parent holds. Calling `hub-compute submit` inside a scheduled job is rejected by the daemon.

**Exit codes**:

- `0` — success.
- Child's exit code (`128 + signal` if terminated by signal) — for `run` and `submit --wait`.
- `2` — CLI usage error.
- `3` — daemon is in standby / not running on passive queries (`--json` emits `{"running": false, "error": "..."}`).
- `69` — daemon unavailable or failed to start for `run` / `submit` / `start` (command never ran).
- `75` — job interrupted after acceptance (for example, daemon crashed or disconnected).
- `124` — job or `wait` timed out.
- `126` / `127` — command not executable / not found (checked before queueing on `run`).
- `130` — job cancelled (`cancel` or `SIGINT`).

## Headless Blender orchestration & batching

`Source/hub_compute_blender.py` provides standard-library helpers for headless Blender workloads without shell parsing:

- **Discovery**: `find_blender()` and `probe_blender()` resolve `explicit` → `HUB_COMPUTE_BLENDER` → `VV_BLENDER` → `blender` on `PATH` → `/Applications/Blender.app/Contents/MacOS/Blender`.
- **Safe headless defaults**: `build_blender_argv()` passes `--background`, `--factory-startup`, `--disable-autoexec` (unless explicitly opted in), and `--python-exit-code 1` so Python exceptions fail the job cleanly.
- **Dynamic admission-time threading**: `build_job()` can wrap Blender with `--exec-blender` so the wrapper reads the daemon's granted `HUB_COMPUTE_THREADS` at dispatch time and `os.execv`s Blender with `--threads N` on the same PID.
- **Compatible script batching**: batches compatible `blender`/`mesh` tasks into one headless Blender worker to amortize Blender startup (~0.64 s and ~123 MiB per launch on M1 Max), resetting scene state and purging orphans between tasks, recycling workers when live RSS exceeds the configured ceiling, and keeping `render`, `heavy`, `allow_autoexec`, or explicitly isolated tasks in fresh processes.

## `visual-verify` (`vv`) integration

When `visual-verify` includes automatic `hub-compute` routing (`vvlib/compute.py`), expensive `vv` commands automatically run synchronously through `hub-compute run` when an installed launcher is available, with zero workflow changes:

| `vv` command / input | Scheduled class |
| --- | --- |
| `vv check`, `vv edits`, `vv fields` | `verify` |
| `vv textures` | `texture` |
| `vv stack`, or any `.blend` / `.fbx` / `.usd*` / `.abc` input | `blender` |
| `vv doctor`, `vv receipt`, `vv canary`, `vv diff`, `vv image` | Direct (not queued) |

- **Discovery & opt-out**: `vv` looks for `VV_HUB_COMPUTE`, then `hub-compute` on `PATH`, then `~/.local/bin/hub-compute`. Set `VV_COMPUTE=0` to run `vv` standalone without touching the queue.
- **Safe fallback & no double-execution**: if no launcher is installed, `vv` runs standalone as before. When routed, `vv` uses a private start marker so it falls back locally only if the scheduled child never started and was not cancelled (`130`) or timed out (`124`).
- **Thread forwarding**: inside a scheduled run, `vv` forwards `HUB_COMPUTE_THREADS` as `--threads N` to any headless Blender subprocess it invokes, while the daemon caps NumPy/BLAS thread pools.

## Provider Hub desktop Checks inspector

In Provider Hub's Code window, **Inspector → Checks** (`Source/ChatCompute.swift`, `Source/ChatChecksPane.swift`) lists this workspace's jobs and opens the `visual-verify` reports they wrote. Nothing in it enters chat transcripts or model context:

- The tab appears once the chat's workspace has a job. With nothing running it only watches the date of `jobs.json`; while a job is active, or the tab is open, it asks `hub_compute.py jobs --json`. It never auto-starts the daemon.
- After the daemon's idle shutdown, finished jobs come from `jobs.json`. A job saved there as active died with the daemon and shows as interrupted.
- Offers **Pause queue / Resume** when a job is waiting, per-job **Cancel**, bounded output (`--limit 16384`, only while the daemon runs), and artifact quick actions. Host readings and shared limits are under **Resources**.

See [`docs/chat.md`](chat.md) for the tab itself, [`docs/chat-3d-mesh-viewer.md`](chat-3d-mesh-viewer.md) for the native 3D mesh viewer, and [`docs/chat-image-inspection.md`](chat-image-inspection.md) for bounded `view_image` crops.

## Cross-app setup guide

Because `hub-compute` uses a single per-user Unix socket (`~/.local/state/provider-hub/compute/compute.sock`) and a plain CLI launcher (`~/.local/bin/hub-compute`), every local agent app on the same Mac automatically shares one queue and one resource budget.

### One-time machine setup

1. Install the launcher from the Provider Hub checkout:
   ```sh
   python3 scripts/hub-compute install
   ```
2. Ensure `~/.local/bin` is on your shell `PATH` (for example in `~/.zshrc`):
   ```sh
   export PATH="$HOME/.local/bin:$PATH"
   ```
3. Verify `hub-compute` and `vv` are both reachable:
   ```sh
   "$HOME/.local/bin/hub-compute" status --json || true
   "$HOME/.agents/skills/visual-verify/scripts/vv" doctor
   ```
   Exit code `3` with `{"error": "...", "running": false}` is expected when no job has started the daemon yet.

### Per-app behaviour & notes

| App | Shared skill discovery | How it uses `hub-compute` | Notes |
| --- | --- | --- | --- |
| **Provider Hub (Chat / Code)** | Project `AGENTS.md` / `~/.agents/skills/visual-verify` | Agents call `hub-compute` or `vv` via `run_shell`; desktop **Inspector → Checks** uses bundled `Resources/worker/hub_compute.py` | Set `HUB_COMPUTE_BIN` only if you want the desktop UI to point at a non-default binary |
| **Mistral Vibe (CLI & Desktop)** | `~/.agents/skills/visual-verify` (`/visual-verify`) | Shell tool calls `hub-compute` or `vv` (auto-routed when `vv` compute hook is installed) | GUI desktop apps on macOS may not inherit `~/.zshrc` `PATH`; call `$HOME/.local/bin/hub-compute` explicitly if `command -v hub-compute` is empty |
| **Claude Code & Claude Desktop (Code)** | `~/.claude/skills/visual-verify` symlink (`/visual-verify`) | Shell tool calls `hub-compute` or `vv` in local Code sessions | Ordinary Claude Chat / Cowork sessions run in a separate sandbox without local shell access; use local Code sessions for shared compute |
| **Codex CLI & Codex Desktop** | `~/.agents/skills/visual-verify` (`$visual-verify`) | Shell tool calls `hub-compute` or `vv` | Same macOS GUI `PATH` note: prefer `$HOME/.local/bin/hub-compute` if `~/.local/bin` is not in Codex's inherited `PATH` |
| **Antigravity CLI & Desktop** | `~/.agents/skills/visual-verify` (`/visual-verify`) | Shell tool calls `hub-compute` or `vv` | Same macOS GUI `PATH` note; all apps share `~/.local/state/provider-hub/compute` unless `HUB_COMPUTE_HOME` is overridden |

### Cross-app smoke check

Paste this check into any agent app's shell to confirm it connects to the same shared queue without leaving stale jobs behind:

```sh
HC="$(command -v hub-compute || echo "$HOME/.local/bin/hub-compute")"
"$HC" run generic --label cross-app-check -- python3 -c 'import os; print("job", os.environ["HUB_COMPUTE_JOB_ID"], "threads", os.environ["HUB_COMPUTE_THREADS"])'
"$HC" jobs --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print("daemon_pid", d["daemon_pid"], "recent_jobs", len(d["jobs"]))'
```

Running the second line from two different apps (for example Provider Hub and Mistral Vibe or Codex) should print the **same `daemon_pid`** and list each other's jobs.

## Testing

Run the focused unit tests and independent end-to-end integration/stress suite:

```sh
PYTHONDONTWRITEBYTECODE=1 .venv/bin/python -m pytest -q \
  Source/test_hub_compute_policy.py \
  Source/test_hub_compute_cli.py \
  Source/test_hub_compute_integration.py
```

Every test isolates state inside a temporary `0700` `HUB_COMPUTE_HOME` and shuts its test daemon down cleanly, so running tests never disturbs your real `~/.local/state/provider-hub/compute` daemon.

## Troubleshooting

- **Passive query exits `3` (`hub-compute is not running`)**: Normal standby state. Start the daemon explicitly with `hub-compute start`, or submit/run a job to auto-start it.
- **`run` or `submit` exits `69` (`daemon unavailable`)**: The daemon failed to boot or the launcher could not find `hub_compute.py`. Run `hub-compute start` to see the exact error, and check `HUB_COMPUTE_SOURCE` if running outside a standard checkout.
- **`Expected a private directory owned by this user (0700)`**: Tighten permissions on `HUB_COMPUTE_HOME`: `chmod 700 ~/.local/state/provider-hub/compute`.
- **`Cannot shut down with active or queued jobs`**: Wait for running jobs to finish (`hub-compute jobs --active`) or cancel them (`hub-compute cancel ID`) before running `hub-compute shutdown`.
- **`Nested scheduling would wait on the parent job`**: A script running inside a scheduled job called `hub-compute submit`. Use `hub-compute run` (which automatically executes directly when `HUB_COMPUTE_ACTIVE=1`) or invoke the child command directly.
- **Jobs stay `queued` with a throttle reason**: Run `hub-compute status --json` and inspect `resources.reasons` (for example `Memory pressure critical`, `Thermal state serious`, or `Queue paused`). Run `hub-compute resume` if paused, or let host pressure drop.
- **GUI agent app cannot find `hub-compute`**: Verify `~/.local/bin/hub-compute` exists (`ls -l ~/.local/bin/hub-compute`) and invoke `$HOME/.local/bin/hub-compute` or add `~/.local/bin` to the app's environment `PATH`.
