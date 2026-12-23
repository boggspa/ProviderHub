# Lanes

**Lanes** is the third part of the window, beside Code and Tasks (⌘3). It shows
a chat without its transcript: one lane for each agent, saying what that agent
has in hand, and above the composer whatever needs you. It suits a Team or a
Panel whose transcript is too dense to follow, and it works for a solo chat too.

It is not another kind of chat. A chat open in Lanes is the same chat, draft,
Team and task list that Code and Tasks show, so you can switch part in the
middle of a run. Lanes saves nothing of its own and adds no Host command.

## A lane

While an agent works, or has stopped to ask you something, its lane has three
rows:

1. **Who**: provider mark, the name you gave it, model and effort, its task,
   and how long this run (or this Panel dispatch) has taken.
2. **What it says**: its latest message. Once that is 20 seconds old, the row
   says what the agent is doing instead, in the words of the strip above Code's
   composer: running a command, waiting, thinking.
3. **What it did**: Code's collapsed activity row for the work beside that
   message, and its to-dos as ticks.

An agent that is waiting, queued, finished, failed or idle takes one row, which
ends with why. Click a message, an activity row or the to-dos to open them in
place. Helpers at work stand under the member that sent for them.

The task is, in order: the Panel dispatch it is on, its open task on the Team's
task list, the to-do it is working through, or the last task it finished. A lane
with none of these shows none; nothing is inferred from its text.

Point at a lane to stop that agent alone or open its rows in Code. Click its name
to address it. Drop a task on it to give it that task.

### One row each

The chevron at the end of a lane takes it to one row and back. **⌥-click** it,
or use the button at the end of the line above the lanes, to do that for every
lane. A row keeps the name, task, to-do count and clock, and counts any helpers.
Click it anywhere to open it again. Lanes keep their column when one is put away,
and the window remembers which are, for each chat, until you quit.

### Columns

While a Team runs, its lanes stand two or three across where the window has
room: with the sidebar at its usual width, two from about 1270 points and three
from about 1750. There the task has a row of its own under the name. Otherwise
the lanes keep the composer's width. While others work, more than two waiting
lanes to a column gather into one line, and so do finished ones. A Panel's Boss
and Captains never do.

## What needs you

The card on the composer is the most pressing of these; up to three more stand
above it as lines, and the rest are counted:

1. a question an agent has stopped on
2. an approval (⌘Y and ⌘D, as in Code)
3. a member that asked for your reply
4. a failure, with Resume, and who else could take the task
5. a question that can wait
6. when the run is over, its answer in full, with what it changed

Tasks that finish while others work show as lines. Dismissing a failure, an
answer or a finished task only clears it from here. Dismissing a question tells
the agent there will be no answer, as it does in Code.

## The composer

The composer stays in the middle of the pane, where a new chat's is, whatever
stands around it. It sends exactly as Code's does; `@Name` addresses one member.

**⌥⌘↩**, or the checklist button, adds the draft to the Team's task list instead
of sending it, so nobody is interrupted. The first line is the title, a longer
draft is kept whole as the description, and one `@Name` gives it to that
member. A Team on the Tasks board gets it through the board, which posts it
when the Team is free. If the Host refuses the task, the draft comes back.

Tasks nobody has yet wait along the foot of the pane. Drag one onto a lane, or
click it and choose who takes it. An idle Team with open tasks shows **Start**.

## The sidebar

Lanes uses Code's sidebar with two sections on top: **Needs you**, for chats
stopped on a question, an approval or a failure you have not seen, and
**Working**, with how many of each Team are working and waiting.

## How it is built

- [ChatLanes.swift](../Source/ChatLanes.swift) is the model, with no views:
  what a lane says, the order and columns, what needs the user, and a draft as a
  task. `ChatLanes.build` reads rows, roster, tasks and to-dos already in memory,
  back only to the start of the run.
- [ChatLanesView.swift](../Source/ChatLanesView.swift) draws the lanes,
  [ChatLanesNeeds.swift](../Source/ChatLanesNeeds.swift) the cards, and
  [ChatLanesPart.swift](../Source/ChatLanesPart.swift) the part around them.
- Lanes observes the chat's pane model, as a pane in Code does. Streamed text
  reaches only the message row it belongs to, so a reply arriving redraws one
  line and not the list.
- Code is installed hidden behind Lanes. Its browser answers an agent's browser
  tools, and its panes follow the selection.
- Code and Lanes each have a composer on one draft. Typing publishes nothing, so
  `ChatModel.resyncComposers` brings the other up to date when it shows.
- `ChatModel.lanesInFront` makes the selected chat the one that is seen and has
  the keys, whichever of Code's panes had them last.
- `ChatModel.standing(of:)` says what a chat is doing when no pane shows it. Such
  a chat keeps no rows, so the Host sends its questions all the same, and lists
  the open ones with each chat (`pendingQuestions` in `chats`).
- `chat_agents.visible` publishes a helper's `memberID`, which puts it under its
  member. An older Host does not send it, and a Team's helpers are then left out.

"Lane" also names a Panel dispatch in [chat-panel.md](chat-panel.md) and
[chat-fleet.md](chat-fleet.md). Here it is always one agent.

Tests: [test_chat_lanes.py](../Source/test_chat_lanes.py), which also replays a
Panel run recorded from the real Host, and
[test_hub_window.py](../Source/test_hub_window.py).
