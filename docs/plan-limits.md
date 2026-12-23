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

## When a client is asked

Each question starts a client for about a second, so the app asks only while
Model Usage is open in a window that shows: every ten minutes while requests
are running through the hub, hourly otherwise, and at once after a change of
settings, which may be another login. `Source/plan_limits.py` also spaces out
each login: ten minutes after an answer, an hour after silence (signed out, not
installed, or a client too old to answer).

Answers are kept in `plan-limits.json` beside the hub's settings, readable only
by the user: percentages, reset times and the account names chosen in the hub.
An answer more than a day old is not shown, and a window past its reset counts
as empty until the login is asked again.
