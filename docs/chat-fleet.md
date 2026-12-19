# Fleets in Chat

A **Fleet** is one caller's wide fan-out drawn as a single card in the
transcript, so a lead that dispatches half the Panel, or a model that sends
out several helpers, takes one row instead of a screenful of cards.

## When rows become a Fleet

Within one turn (the rows between two of your messages):

- **Panel lanes.** More than one lane (two or more) that one lead
  dispatched. The lead comes from the Panel's dispatch ledger (`dispatches`
  on the Team control, docs/chat-panel.md); a lane whose lead the ledger does
  not name yet stays its own card until it does.
- **Helpers.** More than one helper (two or more) that one speaker
  delegated: the chat's own model in a solo chat, or one Team or Panel member.
  A parallel `delegate` call brings each of its lanes; single and background
  calls bring one helper each; a helper continued with `agent_id` counts once.

A single lane or helper stays exactly as before: its lane card, or its
delegate row.

**Waves.** A Fleet reaches at most 30 rows (`waveSpan`) below the row it
stands in. A lane or helper the same caller sends further down the turn
starts that caller's next wave: a Fleet of its own where it was sent (or its
own card or delegate row when the wave has only one member). A Fleet
therefore stops growing once the conversation has moved on, so a long
autonomous turn never keeps adding members to a card far above the rows you
are following. Nothing in that card shifts the scroll position, and a live
member never draws a far earlier Fleet above the latest page. A helper
continued with `agent_id` in a later wave joins that wave as well. The rule
reads only the saved rows, so a chat reopened later gathers the same way.
Lanes and helpers never share a Fleet, and nothing changes in saved history:
the rule is presentation only (ChatTranscriptFleets, beside
ChatTranscriptLanes in ChatTranscriptLayout.swift). A delegate row inside a
Panel lane stays in that lane's card.

## The card

The Fleet stands where its first lane card or delegate row stood.

- **Top row:** the Fleet mark, a provider icon for every member in order, and
  how the Fleet is doing: "Fleet running · 3 of 5" with a spinner while any
  member runs, otherwise "Fleet finished" with how many are done, failed or
  stopped. A running member's icon carries a dot in its accent, a failed
  one's a red dot, and a stopped one is dimmed. Hover an icon for the
  member's name, model, status and task.
- **Waves:** a later wave shows "Wave 2" (and so on) beside the Fleet mark.
  A click there scrolls to the wave before and opens it.
- **Closed** (the default): only the top row.
- **Open:** a click on an icon shows that member under the top row, as a
  Panel lane card does: its icon, name, model and task, its status, Stop (that
  member only), and for a helper a button that opens it in the inspector.
  Below is a window onto its rows that grows to a cap, then scrolls and
  follows the newest row; the expand button shows every row. Another icon
  switches the window to that member; the shown member's icon, or the
  chevron, closes the Fleet again. The rim takes the shown member's provider
  accent, or the caller's while closed, and is stronger while the Fleet runs.

A lane's rows are its member's transcript rows. A helper's rows are its own
transcript as the Host publishes it (the newest 100 rows of the newest 20
helpers); an older helper that has left that list shows the delegate row that
recorded its result. Jumps from the activity strip to a lane's row or a
delegate row open the Fleet on that member, in the wave the row was made in
(by its time; without one, the latest wave holding that member). A Fleet holding a live lane stays
on the paged window, as the lane card would.

## Stopping one helper

`stop_helper` (`{"command": "stop_helper", "id": <chat>, "agent": <helper id>}`)
stops one helper only. A helper its delegate call still waits on settles as
`stopped`, and the call returns it beside its other lanes; a helper shelved
into the background settles as `stopped` for `delegate_status`. The turn and
the other helpers carry on. An unknown or finished helper is refused.

## The activity strip

The live strip above the composer keeps every active member's provider icon.
Up to three members show each state's verb ("2 Running a command"); four or
more share the overview's states ("3 working · 2 waiting") with each member's
icon beside the count it is in. A line too narrow for that scrolls on the Mac
and the companion; Mac Remote falls back to the counts alone.

## Clients

The Mac draws Fleets of lanes and of helpers. The gathering rule, waves
included, is shared in Core (ChatTranscriptFleets), along with the top row's
summary wording. The companion splits waves the same way; only the Mac shows
the "Wave 2" link.

The iPhone and iPad companion draws Fleets of lanes: two or more lanes one
lead dispatched in a turn gather into one card, sized for a phone. The
Fleet's row names its caller and how it is doing, with a provider mark per
lane (a dot while it runs, a red dot when it failed, dimmed when stopped); on
an iPhone the marks sit under the title, on an iPad beside it. The Fleet is
closed by default. A tap on a mark shows that lane as its lane card would:
the member's name, model and task, its status, and Stop (`team_member_stop`,
that member only) where the companion can control the Team, over the same
capped, self-following window; a tap on that header shows every row. The
shown lane's mark, or the chevron, closes it again. A live lane keeps its
Fleet on the paged window, and a jump to a lane's row opens the Fleet on that
lane, at every row. The lead comes from the team control's `dispatches`
ledger, so a companion paired with a Mac that sends no ledger (remote options
before version 6) keeps every lane a card, as before.

The companion leaves helpers' delegate rows inline: the wire does not let it
show a helper's Fleet. A delegate row reaches it with a single call's
`agentID` but not a parallel call's `agentIDs`, and the `agents` control
carries only the newest 8 helpers with their last 12 rows, without their
task. Helper Fleets on the companion would need `agentIDs` on delegate rows
and the helper's task on `agents`, behind a new remote options version, as
the Panel's ledger came with version 6. Mac Remote still draws lane rows and
delegate rows inline.

## Verification

`FleetTests` (Packages/ProviderHubRemote) covers the gathering thresholds, the
per-lead, per-speaker, per-turn and per-wave grouping (wave numbers, the wave
before, a continued helper in two waves), lane rows and live cards inside a
Fleet, jumps, the summary wording, the companion's path (wire rows, the
ledger's leads, the stand-in's members, helpers left inline), and the
activity overview's icon groups; `ActivityTests`
(mac-remote) the restated overview. `test_chat_agents` stops one lane of a
running parallel delegate and a shelved helper through `stop_helper`.
