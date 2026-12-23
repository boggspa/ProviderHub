# Plan limits

Settings › Model Usage draws a bar for each window of each plan: a 5-hour
window, a week, a month, or one model's own share of the week.

## Where a reading comes from

One source is used per provider, in this order:

1. **Limit Counter**, while it is measuring that provider (a reading less than
   30 minutes old).
2. **The provider's own client.** The hub asks each signed-in Claude, Codex and
   Vibe login the question behind the client's own status screen:

   | Provider | Request |
   | --- | --- |
   | Claude | the CLI's `get_usage` control request (marked experimental in the Agent SDK) |
   | Codex | `account/rateLimits/read` on `codex app-server` |
   | Mistral | `_account/read` on `vibe-acp` |

   No prompt runs, nothing is spent, and no credential passes through the hub.
3. Limit Counter's old reading, and the limits Codex's session logs mention.

## The rings above Settings

The sidebar of Code, Tasks and Lanes draws a small ring for each provider whose
client answers, around its mark. A ring is the login the provider's requests run
on, never Limit Counter's reading: that app names accounts its own way, so it
cannot say which one the hub is using.

- The outer ring is the plan's longest window and the inner one its shortest. A
  plan with a single window has one ring. A model's own share of the week is in
  the help text only.
- A ring fills as the plan is used, in the bars' colours: the provider's, amber
  from 75% and red from 95%. The figure beside it is the window closest to its
  limit. A spent plan shows when it comes back instead. A sidebar too narrow for
  the figures shows the rings alone.
- A click opens Model Usage. **Rings in Sidebar** there, or **Hide from
  Sidebar** in the container's menu, turns them off, and then nothing is asked
  for them.

Nothing about them moves by itself. They are redrawn when a reading changes, and
each dial is one canvas, so an animation elsewhere in the sidebar passes it as
one item. In a debug build a still window took the same 2 to 3 ms of processor
time a second with and without them, a new reading under 1 ms, and a frame of
the sidebar's working spinner 0.41 ms instead of 0.39.

## When a client is asked

Each question starts a client for about a second, so the app asks only while its
window shows: every ten minutes while requests are running through the hub,
hourly otherwise, and at once after a change of settings, which may be another
login. The rings need only the login in use; every login is asked while Model
Usage is open. `Source/plan_limits.py` also spaces out each login: ten minutes
after an answer, an hour after silence (signed out, not installed, or a client
too old to answer).

Answers are kept in `plan-limits.json` beside the hub's settings, readable only
by the user: percentages, reset times and the account names chosen in the hub.
An answer more than a day old is not shown, and a window past its reset counts
as empty until the login is asked again.
