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
from about 1750. Side by side, a pane needs about 1030 for two. There the task
has a row of its own under the name. Otherwise the lanes keep the composer's
width. While others work, more than two waiting lanes to a column gather into
one line, and so do finished ones. A Panel's Boss and Captains never do.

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
stands around it, unless a [split](#side-by-side) leaves the pane too short. It
sends exactly as Code's does; `@Name` addresses one member.

**⌥⌘↩**, or the checklist button, adds the draft to the Team's task list instead
of sending it, so nobody is interrupted. The first line is the title, a longer
draft is kept whole as the description, and one `@Name` gives it to that
member. A Team on the Tasks board gets it through the board, which posts it
when the Team is free. If the Host refuses the task, the draft comes back.

Tasks nobody has yet wait along the foot of the pane. Drag one onto a lane, or
click it and choose who takes it. An idle Team with open tasks shows **Start**.

## Side by side

Lanes shows the same panes as Code, as lanes instead of transcripts. Split,
move, resize, maximise or close one in either part and it is done in both: from
a chat's **Open in** menu in the sidebar, by dragging the chat onto a pane's
edge, or with the View menu's pane commands. A browser pane shows its page in
whichever part is in front. [Chat capabilities and panes](chat-capabilities.md#panes)
has the shortcuts and sizes.

- The pane with the ring is the one in use. ⌘Y, ⌘D, ⌘. and ⌥⌘↩ act on its chat
  alone, and when you change part the caret goes to its composer.
- Each chat keeps its own open card, its cleared ones and the lanes you put
  away, whichever pane it is in.
- In a pane under 420 points tall the composer stands at the foot, as Code's
  does, and the lanes above it start at one row each. A card takes its room from
  them. If that is still too little, what the card says scrolls; its name and
  its buttons stay, so **Allow once** is never there without the command.
- In a narrow pane, who else could take a failed task is a menu, **Give to**.

## The sidebar

Lanes uses Code's sidebar with two sections on top: **Needs you**, for chats
stopped on a question, an approval or a failure you have not seen, and
**Working**, with how many of each Team are working and waiting.

## On the iPhone and iPad

The companion shows a chat as lanes too, in place of its transcript. The switch
is in the chat's header (⌃⌘L on a keyboard) and holds for every chat, as the
Mac's tab does.

- **Layout.** A phone has one column, with a hairline between lanes and a colour
  down the leading edge: the provider's while it works, blue when it needs you,
  red when it failed. Where two columns of 340 points fit, lanes are cards two
  across. It goes by the width the app is given and never by the device, so an
  open iPhone Duo, half an iPad and a phone on its side each get what fits.
- **A lane** is closed until you tap it: its name, its task, and what it is doing
  or said a moment ago. Open, it has its last message in full, its to-dos, the
  tools beside that message, and **Message**, **Stop** or **Resume**, and
  **Transcript**. One is open at a time. A solo chat has one lane, already open.
- **What needs you** is one card above the composer, in the transcript and in
  lanes alike, the most pressing first: a question, an approval, a member that
  wants a reply, an agent that stopped. A question is answered there, no longer in
  the transcript. An agent that stopped takes one line, with **Resume**, until you
  open it. The words are said once: a lane whose card is up shows only **Needs
  you**, and tapping it brings its card forward.
- **At rest** the answer stands in a card over the lanes and the composer stays
  at the foot, where a thumb and the keyboard are.
- **The iPhone's header** keeps the chat list, the title, the switch and New chat.
  The title opens the inspector's pages, the Tasks board and Settings. What has
  changed in the workspace ends the line under the composer.

With a Mac before 0.5.123, an approval that was already waiting when you opened
the chat does not show, a long command is cut at 500 characters (the card says
so), and a helper is not placed under its member.

## How it is built

- [ChatLaneRules.swift](../Packages/ProviderHubRemoteCore/Sources/ProviderHubRemoteCore/ChatLaneRules.swift)
  holds the rules every client shares: how an agent stands, the task it has in
  hand, the rows it is read from and the order of the list. The Mac app compiles
  it through a link in `Source`.
- [ChatLanes.swift](../Source/ChatLanes.swift) is the Mac's model, with no views:
  what a lane says, the columns, what needs the user, and a draft as a task.
  `ChatLanes.build` reads rows, roster, tasks and to-dos already in memory, back
  only to the start of the run.
- [CompanionLanes.swift](../Packages/ProviderHubRemoteCore/Sources/ProviderHubRemoteCore/CompanionLanes.swift)
  reads the same lanes from what the Mac sends a phone or an iPad. It has a
  chat's newest rows and pages in the rest, so a member that last spoke before
  them shows its state and its task but no words. Its views are
  [CompanionLanesView.swift](../Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionLanesView.swift)
  and [CompanionNeeds.swift](../Packages/ProviderHubRemote/Sources/ProviderHubRemote/CompanionNeeds.swift).
- [ChatLanesView.swift](../Source/ChatLanesView.swift) draws the lanes,
  [ChatLanesNeeds.swift](../Source/ChatLanesNeeds.swift) the cards, and
  [ChatLanesPart.swift](../Source/ChatLanesPart.swift) the part around them.
- Lanes observes the chat's pane model, as a pane in Code does. Streamed text
  reaches only the message row it belongs to, so a reply arriving redraws one
  line and not the list.
- The app keeps one `ChatWorkspaceController` and one `ChatBrowserStore`, and
  gives both to Code and Lanes. `ChatWorkspaceContent` draws the panes for
  either, from what each gives it for a chat. An extra Code window has its own.
- Code is installed hidden behind Lanes, and its browser answers an agent's
  browser tools. Of the two, only the one on screen takes clicks, the keyboard
  and a page, and says how much room there is to split
  ([ChatSplitWorkspace.swift](../Source/ChatSplitWorkspace.swift)).
- Hidden, Code goes on drawing its transcripts, so four busy panes cost about
  what they cost in Code: in a debug build some 210 ms for each round of text,
  of which Lanes' own part is 16.
- Code and Lanes each have a composer on one draft. Typing publishes nothing, so
  `ChatModel.resyncComposers` brings the others up to date when they show.
- `ChatModel.standing(of:)` says what a chat is doing when no pane shows it. Such
  a chat keeps no rows, so the Host sends its questions all the same, and lists
  the open ones with each chat (`pendingQuestions` in `chats`).
- `chat_agents.visible` publishes a helper's `memberID`, which puts it under its
  member. An older Host does not send it, and a Team's helpers are then left out.

"Lane" also names a Panel dispatch in [chat-panel.md](chat-panel.md) and
[chat-fleet.md](chat-fleet.md). Here it is always one agent.

Tests: [test_chat_lanes.py](../Source/test_chat_lanes.py), which also replays a
Panel run recorded from the real Host, and
[test_hub_window.py](../Source/test_hub_window.py). The panes are in
[test_chat_workspace_ui.py](../Source/test_chat_workspace_ui.py) and
[test_chat_multiview.py](../Source/test_chat_multiview.py).
