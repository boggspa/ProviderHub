# Transcript scrolling stall: evidence and follow-up

## Observed on 11 October 2026

The reported trigger was scrolling upward while new Team activity repeatedly
pulled the transcript toward the bottom. The running macOS app was version
0.5.6, build 67, built from `00103653edc4c1af1b705fc0f2ff6bfb1203e4f7` at
00:47 UTC. It predates the subsequent capability and question-card PRs.

Two read-only `sample` captures, about a minute apart, found:

- Roughly 99% process CPU, with the main thread spending 3,017/3,053 and
  869/875 samples in `GraphHost.flushTransactions`. The sample trees repeatedly
  enter `LazySubviewPlacements`, `LazyStack` measurement/placement and native
  transcript text sizing. The second main-thread sample had no blocking
  system-wait leaf frames.
- The app's physical footprint grew from approximately 1.2 GB to 1.4 GB between
  the two captures. This alone does not identify a retained-object leak.
- The Python processes were mostly waiting on I/O or condition variables.
  The active chat's saved data continued updating after the UI froze. The
  inspected history contained over 6,000 entries with no duplicate entry IDs.

The evidence identifies a main-thread SwiftUI layout stall rather than a
worker-wide execution deadlock. It does not identify one framework-internal
instruction as the unique cause of every possible freeze. Raw samples and
user transcript data are not included in the repository.

## Reproduced interaction

The existing transcript used a geometry preference to recompute `nearBottom`
with a 120-point tolerance, then synchronously called `ScrollViewProxy.scrollTo`
from both entry-count and transcript-version updates. A small upward scroll
was therefore still considered follow mode. Layout changes could re-enable
it without any deliberate user request.

A temporary native fixture hosted the actual `ChatTranscript`, with 180
synthetic Markdown replies. After moving up 70 points, it delivered 40 text
updates through the production model. The original view moved the viewport
down by 147 points. With manual-scroll priority, the same scenario kept its
vertical position unchanged. Both bounded runs completed; the prolonged live
freeze itself has not been deterministically reproduced in that fixture.

## Scoped repair

`ChatTranscriptFollow` owns a persistent follow intention independently of
layout estimates. An observer attached to the existing AppKit scroll view
pauses follow on wheel/trackpad, scrollbar and scroll-key input, before
automatic follow can override it. It observes input without consuming it.

Streaming updates schedule at most one follow per 1/30 second, outside the
current SwiftUI update transaction and without animation. Starting a manual
scroll invalidates pending work. Follow resumes only when the user reaches
the actual bottom, chooses **Latest**, or opens a different chat. Loading
earlier messages pauses follow. The view no longer writes follow state from
a geometry-preference callback or unconditionally follows new user rows.

Native tests cover deferred/burst scheduling, cancelling an already queued
follow, pausing just above the bottom, explicit resume, unrelated scroll
views, initial attachment, and observer teardown. Existing transcript and
pane tests continue to cover text sizing and ownership.

The change does not restart the installed app or alter its running work.
Closing and reopening the current Chat window preserves its worker but
reuses the hosting view, so it is not a window reload facility.

## History paging (December 2026)

Older history now pages in as the reader scrolls up, on the Mac and in the
iOS companion, without a button. The transcript stays an eager `VStack` over a
window of the outline (`ChatTranscriptWindow` in ProviderHubRemoteCore), never
a lazy stack. Following, the window is the latest 100 segments. Once the
reader leaves the latest it is held by the id of its first segment, so rows
arriving below never push one out of its top, and it grows 25 segments at a
time at whichever end the reader nears, letting go of the far end past 200.
Back at the latest it is the latest page again. A jump opens a window around
its row that grows both ways; "Load later messages" is gone with "Load
earlier messages".

### Holding the reading position

Measured in an offscreen harness that drives the real `ChatTranscript`: when
the window changes, SwiftUI resizes the document first, then moves the rows'
AppKit views, then lays out the observer probe, then Core Animation commits.
The probe therefore holds the reader in its own `layout()`, in the same pass:
every row carries a zero-height mark at its top; the probe remembers which
row the viewport's top edge is in and where that row's top sits in the
document, and after a change moves the clip by however far that row moved.
Measured from a row rather than the document's height, rows growing at the
bottom (a live turn) take no part; measured in document coordinates, the
reader's own scrolling never counts. A section header drawn above where it
belongs (the window starts inside the section) is never the row held, because
the window's growth lands between it and the rows under it. When the window
lets go of rows above while the reader is at the very end of the document,
AppKit pulls the viewport back inside the shorter document before the rows
move; that is no scroll of the reader's, so the probe restores the viewport
from where it was rather than from where AppKit left it. The iOS probe does
the same in `layoutSubviews`, adjusting `contentOffset`, which a glide keeps
gliding from: in the simulator a page that landed mid-fling moved the offset
by 1,568 pt and the deceleration carried on from there to rest.

Harness result, every committed frame compared with the one before: 0.0 pt of
movement of the row being read while scrolling up through 720 rows, while a
live turn streamed 200 updates and inserted tool rows below the reader, with
rows arriving while the reader paused (no row left the window's top), after
Home, and while reading down from a far jump until the window met the latest.
Dragging the scroller's knob is the exception by nature: the knob maps to a
fraction of the document, so growth while it is held at the top moves the
content under it, as in any growing document.

### What a growth step costs, and the chunk

All numbers are optimized builds on a heavily shared machine (load average
40 to 120 from other builds), so absolute times are inflated two to four
times; main-thread CPU time, measured per run-loop pass, is steadier than wall
time and is what is quoted.

- The harness first hosted the transcript with `NSHostingView`'s default
  sizing options. Every layout then also measured the window's SwiftUI minimum
  over the whole tree, a quarter of all main-thread time. The app hosts with
  `sizingOptions = []` (HubWindowContent, ChatLeafController), and so does the
  harness now.
- A growth step lays out every row the window holds again, not only the new
  ones: the stack re-sizes its children and every row's view moves down. With
  the row boxes below, a step cost about 176 ms of main-thread CPU at 5
  segments, 223 ms at 10 and 270 to 320 ms at 25; roughly 150 ms of each step
  is that fixed cost, about 4.5 ms each new segment (creating its text views,
  measuring them, drawing them, decoding the provider logo in its header).
- Per 1,000 pt of rows gained that is about 440 ms at chunk 5, 250 ms at 10 and
  130 to 150 ms at 25. Chunk 5 also could not keep ahead of a 4,800 pt/s scroll:
  the reader reached the window's top. 25 is kept: the cheapest per point of
  history, about 2,100 pt (two and a half screens) per step.
- No chunk makes a step fit a frame, so the probe grows the window ahead while
  the reader is still (four screens beyond the viewport) and, while they
  scroll, only when two screens remain. A step taken while nothing moves shows
  no stutter. A long fling still takes a step every 2,000 pt or so.

### Rows redraw only when what they show changes

Profiling the eager stack showed every transcript update rebuilt every row
the window held: rows take closures (and the Mac transcript set closure-valued
environment values per row), which never compare equal, so each streamed word
updated and re-measured every text view on the page. Each Mac segment's rows
now draw through `ChatTranscriptRowBox`, an `Equatable` view keyed on the
entries (compared field by field; ChatEntry is not Equatable, and a test checks
every field is compared) and everything else the rows read. A streamed word
on the latest page went from 56 ms (median, HEAD) to 18 to 22 ms; with a held
window of 150 segments it costs 26 to 28 ms. Plain scrolling is unchanged
(6 to 7 ms a frame).

### The phone

The phone holds the latest 30 entries and asks the Mac for earlier pages of
up to 30 entries (48 KB) with `remote_history`. The window starts at the
phone's first row, so the first upward scroll asks for the page before it at
once, and another as soon as one lands while the window is within 50 segments
of the phone's first row. The Mac acknowledges before the page reaches the
delta stream, so `loadOlder` keeps loading until the rows land (five seconds
at most). While every row the phone holds is laid out and the Mac has more,
the top row is a quiet spinner; a page that did not come offers Try Again; and
offline it says earlier messages load when the Mac is connected. A page that
lands while the reader waits at the top comes into the window in the same
update, so the spinner's place never shows empty. Rows too few to fill the
screen cannot be scrolled up, so while they are, the phone asks for the page
before them while following too, until the screen is full or the Mac has no
more.

## Separate host-lifetime follow-up

The existing Python `ChatHost` already owns sessions, Team execution,
approvals, resource gates, histories and the serial command queue. This
incident does not show that that execution engine is inherently fragile.
Its lifetime and transport remain coupled to the UI:

- `chat_runtime.main` exits on stdin EOF and calls `ChatHost.shutdown`.
- `gateway.serve(..., parent_pipe=True)` also shuts down when its parent pipe
  closes.
- Shutdown cancels work and terminates managed background processes. Saved
  histories and Team journals support recovery; they do not keep live runs
  alive after the owning process exits.
- UI event delivery uses stdout and main-queue callbacks, so a slow/frozen UI
  still needs bounded delivery even after execution is detached.

A lean progression preserves the execution implementation:

| Follow-up | Deliverable | Critical boundary |
| --- | --- | --- |
| 1. Independent lifetime | One per-user host, a private authenticated local socket, explicit attach/detach and shutdown; host-owned gateway lifetime | Closing/reloading the UI must not cancel runs; only an explicit stop/shutdown does |
| 2. Reconnect and bounded delivery | Authoritative snapshots, ordered cursors, coalesced replaceable display events, slow-client handling, stable command IDs and receipts | Dropped/replaced display updates must never drop approvals, answers, tool results or execution receipts |
| 3. Recovery qualification | Crash/reconnect, duplicate client/command, slow reader, approvals, questions and shutdown tests; bounded history projections and memory | Preserve uncertain external-tool outcomes; never automatically replay an action whose completion is unknown |

The first two provide survival across UI reloads or crashes; the third verifies
that separation under failure. A small user-level lifecycle wrapper or launch
agent may supervise the host if required. No additional orchestration engine
is needed. Host restart is a different guarantee from UI restart and must not
be described as transparent execution recovery.

UI-backed tools need an explicit attachment policy. A browser owned by a
window can become unavailable when that window disappears. Such a tool must
report an unavailable or uncertain result accurately, preserve its invocation
identity, and never silently execute against a replacement page.
