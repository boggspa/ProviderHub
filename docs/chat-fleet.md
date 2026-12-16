# Fleets in Chat

A **Fleet** is one caller's wide fan-out drawn as a single card in the
transcript, so a lead that dispatches half the Panel, or a model that sends
out several helpers, takes one row instead of a screenful of cards.

## When rows become a Fleet

Within one turn (the rows between two of your messages):

- **Panel lanes.** More than three lanes (four or more) that one lead
  dispatched. The lead comes from the Panel's dispatch ledger (`dispatches`
  on the Team control, docs/chat-panel.md); a lane whose lead the ledger does
  not name yet stays its own card until it does.
- **Helpers.** More than two helpers (three or more) that one speaker
  delegated: the chat's own model in a solo chat, or one Team or Panel member.
  A parallel `delegate` call brings each of its lanes; single and background
  calls bring one helper each; a helper continued with `agent_id` counts once.

Fewer stay exactly as before: lane cards, delegate rows and their lane grid.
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
delegate row open the Fleet on that member. A Fleet holding a live lane stays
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

The Mac draws Fleets. The gathering rule is shared in Core, so the iPhone and
iPad companion and Mac Remote can draw the same cards; until they do, they
keep drawing lane cards (or lane rows) and delegate rows as before.

## Verification

`FleetTests` (Packages/ProviderHubRemote) covers the gathering thresholds, the
per-lead, per-speaker and per-turn grouping, lane rows and live cards inside a
Fleet, jumps, and the activity overview's icon groups; `ActivityTests`
(mac-remote) the restated overview. `test_chat_agents` stops one lane of a
running parallel delegate and a shelved helper through `stop_helper`.
