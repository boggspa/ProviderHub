# Plan limits

Settings › Model Usage draws the limits of each account that shows: a bar for
each window of its plan (a 5-hour window, a week, a month, or one model's own
share of the week), beside the plan's name. The sidebar draws the same accounts
as rings.

## Which accounts show

An account is a login of the hub's, or one that Limit Counter measures. Until
the user chooses, these show:

- the login each provider's requests run on, when its client answers
- the accounts of every other provider Limit Counter measures, less the
  providers hidden in that app

**Choose Accounts…** has a tick for each account, and under a shown one a tick
for each of its meters. Bars and rings follow the same ticks. Right-click a ring
to hide its account. Choosing an account beside the login in use keeps both, also
after another login is put in use. An account that is signed out, removed, or no
longer measured drops out by itself.

Limit Counter names accounts its own way, so it cannot say which login the hub
is using. Its accounts of a provider the hub's logins answer for are therefore
apart, under **Also in Limit Counter**, for what only it reads, such as a balance.

Mistral's API allowance is the exception. A Mistral plan has two allowances a
month, one for the API and one for Vibe Code, and Vibe's client tells only its
own. The login in the hub takes the API's from the account in Limit Counter whose
Vibe Code month has the same reset and the same figure. Both apps read one field
of Mistral's, so the two agree to the last digit, less what was used between the
readings (15% of the figure, or one point, is allowed for that). With no such
account, or a reading more than a day old there, only Vibe's is shown.

## Where a reading comes from

1. **The provider's own client.** The hub asks each signed-in Claude, Codex and
   Vibe login the questions behind the client's own status screen:

   | Provider | Limits | Plan |
   | --- | --- | --- |
   | Claude | the CLI's `get_usage` control request (marked experimental in the Agent SDK) | `initialize` |
   | Codex | `account/rateLimits/read` on `codex app-server` | the same answer |
   | Mistral | `_account/read` on `vibe-acp`, for Vibe Code | the same answer |

   No prompt runs, nothing is spent, and no credential passes through the hub.
   Claude leaves the models' own shares out of an answer now and then; the last
   ones then stand until they reset.
2. **Limit Counter**, for every other provider, for one whose login in use has no
   answer, and for Mistral's API allowance.
3. The limits Codex's session logs mention, when neither of these has any.

A window without a limit is no meter. One past its reset, or read two days ago
with no reset to go by, is left out.

## The rings above Settings

A ring stands for an account, around its provider's mark.

- The outer ring is the plan's longest window and the inner one its shortest;
  where a plan has several of a length (AntiGravity has one set for Gemini and
  one for the rest), the fullest. A plan with a single length has one ring. A
  model's own share of the week is in the help text only.
- Mistral's two allowances run out apart, so each has its ring: the API's
  outside and Vibe Code's inside, each at its fullest window.
- A ring fills as the plan is used, in the bars' colours, which are Limit
  Counter's: the provider's own up to 60%, then a blend into orange by 90% and
  red after that. The figure is the window closest to its limit. A spent plan
  shows when it comes back instead.
- Two accounts of one provider say which is which: by plan, or by name when they
  are on the same one.
- The rings take the flattest layout that fits the sidebar: figures beside them,
  up to four across, or under them, up to five, in at most three rows. Past
  fifteen accounts the rest are counted.
- A click opens Model Usage. **Rings in Sidebar** there, or **Hide from
  Sidebar** in the container's menu, turns them off, and then nothing is asked
  for them.

Nothing about them moves by itself. They are redrawn when a reading changes, and
each dial is one canvas, so an animation elsewhere in the sidebar passes it as
one item. Each ring is measured once and the arrangement is worked out from
that. In a debug build a still window takes the same 3 ms of processor time a
second with and without them, and a step of dragging the sidebar the same 34 ms.
A new reading takes about 2 ms, once, with seven rings, and a frame of the
sidebar's working spinner 0.43 ms with seven and 0.51 with fifteen, instead of
0.39.

## When a client is asked

Each question starts a client for about a second, so the app asks only while its
window shows: every ten minutes while requests are running through the hub,
hourly otherwise, and at once after a change of settings, which may be another
login, or of the accounts that show. Only the logins that show are asked. Every
one is asked while **Choose Accounts…** is open, so that each says its plan
there. `Source/plan_limits.py` also spaces out each login: ten minutes after an
answer, an hour after silence (signed out, not installed, or a client too old to
answer). A login whose client had no time to answer, on a busy Mac, stays due,
and each answer is saved as it comes. The worker runs at normal priority: at a
lower one, with other builds running, no client answered in 80 seconds, while at
the same moment all three did in 17.

Answers are kept in `plan-limits.json` beside the hub's settings, readable only
by the user: percentages, reset times, plans and the account names chosen in the
hub. The choice of accounts is in the app's preferences (`hubPlanAccounts`).
An answer more than a day old is not shown, and a window past its reset counts
as empty until the login is asked again.
