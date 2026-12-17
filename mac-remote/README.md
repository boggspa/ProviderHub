# Provider Hub Remote

A native Mac client for the chats running in Provider Hub on another Mac. Its
rail lists recent chats, scheduled messages and host workspaces.
Search (⇧⌘F) and New chat (⌘N) sit above the list. Right-click a chat for the Mac's menu: Open in
(Split View or Split View Below), Rename, Show on Tasks board and Delete. Rename
and Delete need the Mac to run extension 9 of Provider Hub's remote control
(a Provider Hub build newer than 0.5.95 build 161); on an older Mac they show greyed out. Under the composer,
the workspace footer shows the folder, branch and Git changes. The context
ring beside the roster opens usage for the model or each Team member. The app
shows a chat's transcript as it streams and lets you reply, steer a running turn, stop it, allow or deny a tool call, answer a
model's question, attach files, schedule messages for later, start a chat,
and see the chat's changes, Team, to-dos, Blackboard and background
processes. The composer's model chip opens the same roster picker as the Mac
and iPhone: pick the model, reasoning and speed between turns, or set up and
change a Team (its members, run settings and presets) at any time. On a Mac
whose Provider Hub runs Panels, the Team / Panel switch above the seats picks
whether everyone takes each message or the leads dispatch tasks, and a seat's
rank (Boss, Captain or Member) is set from the menu beside it; a running Team must
stop before it switches. A Panel's dispatches draw as lane cards in the
transcript, one lane per member with its status, and a wide fan-out of Panel
dispatches or delegated helpers gathers into one Fleet card by the same rule as
the Mac and iPhone; click a lane to read it, or stop a running one. Provider
Hub does all the work: models, provider keys, tools and files stay on that
Mac. This app is a window onto it, over the same end-to-end encrypted channel
the iPhone companion uses.

The [companion design notes](../docs/companion-design-parity.md) cover the shared composer and platform-specific controls.

When that Mac's Provider Hub has the Tasks board, a Code / Tasks switch heads
the rail (⌘1 and ⌘2, View > Code and View > Tasks). Tasks shows the Inbox in
the rail and every Team's card on the board: who works on what, the tasks no
member holds yet, progress, and an approval answered on the card, with a limit
on how many Teams the board runs at once and Open in Code to go to the Team's
chat. Drag an Inbox task onto a Team's card or one of its lanes to give it to
that Team, or a Team's task onto another lane to move it; a right click does
the same from a menu, and on a task given but not yet posted also edits it,
sends the Team's held tasks now, takes it back or deletes it. A key over the
cards names each status's mark, and a Team of two or more shows how many of its
members write and how many review, read from each one's responsibility. A
card's right click opens the Team out, opens it in Code, sends the tasks it
holds now or takes it off the board; an opened Team has the same menu on its
… button. A card opens out into the Team's lanes; the rail's Archive lists
finished tasks. New task (⌘N in Tasks) writes a task, with screenshots,
files and links, for the Inbox or straight to a Team and one of its members;
New Team (⇧⌘N) makes a Team from the same roster picker, with its folders and
approval mode. In Code, the inspector's Team section shows the chat's Team
tasks: Unassigned with + Task, then each member's under its card, with each
task's status and pins in its menu; drop a task chip on a member's card to
give it to that member, one with no tasks yet included. Chat > Show on Tasks
Board (or the Team section) puts the chat on the board or takes it off. On a
Mac with extension 10 (a Provider Hub build newer than 0.5.97 build 163) the
archive's Clear… empties it after asking, a Team's roles show, and an opened
Team's own folders past its primary take a right click to Remove from this
Team; folders are still added on the Mac.

View > Split Chat Right (⌥⌘D) and Split Chat Below (⇧⌥⌘D) open another chat
beside or under the pane you are working in, and that pane can be split again,
up to four chats at once (the Mac binds three more to one remote). Dragging a
chat from the rail onto a pane does the same, as on the Mac: near an edge it
opens on that side, shown in blue while you hold it there, and in the middle it
takes the pane's place. Each added pane has its own transcript and composer;
its header's chevron swaps its chat and its × closes it, and View > Close Split
Chat (⌥⌘W) closes the focused one. Maximize Pane (⌃⌥⌘F) lets one pane fill the
window while the others wait, open; Next Pane (⌥⌘]) and Previous Pane (⌥⌘[)
move the keyboard between panes, and bring the next one forward while one is
maximized. Dividers keep their share as the window resizes.

⌘Return sends the message and starts a new chat set up as that one was (model,
reasoning, speed, approval mode, folder and Team), leaving the first one
working on the Mac, which needs extension 10; on an older Mac, or while a reply
runs, it sends or steers as Return does.

Settings (⌘,; Preferences before macOS 13) holds the Mac's Appearance settings
that are this app's own: the theme, following macOS or pinned Light or Dark
(also View > Appearance); the window's glass; the seasonal touches and sky; the
reading font (System, System Mono, Inter, Source Serif 4, JetBrains Mono, or
any font from the font panel) and its size in points, set with a slider, a
field or a stepper and reset to 13 pt, which the zoom then scales; and
Custom Colours, a hue for the transcript's background, its text, the composer
and your bubble, previewed in Light and Dark, with a warning, never a fix,
where text would be hard to read. Tool rows and the window's chrome keep the
system font and ink. Each setting is kept under the Mac's own key, and the
three open fonts ship in the app with their licences (`Source/fonts`).

View > Seasonal Touches, Season and Sky Effects are the Mac's Appearance
switches: falling snow, blossom, fireflies or leaves across the reading pane,
frost in the composer and settled snow (with a little fir) on its top edge,
following the calendar or a season you pin; and the sun, moon, stars and
drifting cloud behind the chat on screen, following your clock. The Mac keeps
its sky to the New Thread room; here it stays behind the thread once the chat
starts, under the transcript, which lets it show through. Both start off. They are drawn with Core Graphics on this Mac's processor (Big
Sur has no SwiftUI Canvas), at a few frames a second for the sky and 24 for
the particles, only while the window shows and the app is in front, and stand
still under Reduce Motion. The scene maths is the Mac's, copied into
`SkyModel.swift`; `EffectsTests` keeps it to the Mac's reference values.

The welcome is the Mac's too. A chat with nothing said in it is the New Thread
room: a greeting names the folder the next prompt works in and the model or
Team that will answer, the composer sits centred beneath it, and the sky shows
behind both; the first prompt moves the composer to the bottom and brings the
transcript back over the same sky. With no chat open the pane lists the newest chats and starts
one with New chat. The usage strip under the Mac's room is not on the remote.

Images on the Blackboard (and message attachments) show in the inspector's
Images & attachments section as tiles, the picture itself once its thumbnail
arrives from the Mac; a click opens an image in the viewer, a file in the app
for its kind, and a link in the browser.

It is written for a 2008 MacBook Pro running macOS 11 Big Sur through OpenCore
Legacy Patcher, and runs on any Mac from Big Sur on, Intel or Apple silicon.

## Requirements

- macOS 11 or later.
- A Mac running Provider Hub, reachable on the same local network or the
  same tailnet, with Remote access turned on in its Devices settings.

## Pairing

1. In Provider Hub on the other Mac, choose Devices… from the settings menu
   (the gear under the chat list). Under Remote access switch on the addresses
   this Mac can reach: a LAN address (Ethernet or Wi-Fi) works on the same
   network, which is the way for a Mac that cannot run Tailscale, and the
   Tailscale address works from anywhere on the tailnet. Click Enable, then
   Copy pairing text.
2. Get that text to this Mac (AirDrop, Notes, a message to yourself), open
   Provider Hub Remote, paste it into the pairing field and click Connect.
3. Both Macs show a six-digit code. If they match, click Codes match · Pair on
   the Provider Hub Mac.

The pairing text names every address switched on. This Mac dials them all,
the first at once and each next one 300 ms later, keeps the first that
connects and checks it is the paired Mac before anything else; the address
that worked last time is dialled first. The connecting screen and the
connection row above the chat list show the address in use, or the ones being
tried. Each connection also brings the Provider Hub Mac's current addresses,
so one added later needs no new pairing. A router can hand that Mac a new LAN
address (DHCP): reserve it in the router, or paste a fresh pairing text when
it changes (the code is not asked for again).

The pairing is remembered. The app reconnects by itself when the other Mac
wakes, when this one wakes, when you bring the app forward, and when Provider
Hub on the other Mac is quit and opened again: it keeps dialling an address
that refuses, and keeps App Nap from slowing that down while it is trying.
File > Connection… shows how the link stands; File > Forget This Mac… removes it.

## Building

```sh
bash mac-remote/build.sh
```

This compiles the x86_64 and arm64 slices in release for the
`x86_64-apple-macosx11.0` and `arm64-apple-macosx11.0` triples (so the
compiler refuses any API newer than Big Sur), joins them with `lipo`, and
assembles `mac-remote/Provider Hub Remote.app` (ignored by git):

- the provider logos named by `Source/provider_branding.json`, compiled into
  an asset catalogue with `actool`; that JSON file and `Source/AppIcon.icns`
  are copied from the repository, which keeps the only copy;
- run paths `/usr/lib/swift`, then `@executable_path/../Frameworks`; the
  script fails if a toolchain or build path is left in the binary, or if a
  library it loads through a run path is missing from the bundle;
- the toolchain's back-deployed `libswift_Concurrency.dylib`, but only if the
  binary links it. Today it does not: the app uses callbacks and dispatch
  queues, never `async`/`await`, because Big Sur has no concurrency runtime.

The app is signed ad hoc. Set `REMOTE_SIGN_IDENTITY` to a Developer ID
Application identity to sign it, and any embedded library first, with the
hardened runtime and a timestamp, ready to notarise.

## Checking it

```sh
APP="mac-remote/Provider Hub Remote.app/Contents/MacOS/ProviderHubRemote"
"$APP" --selftest                  # resources, then 500 streamed updates timed
arch -x86_64 "$APP" --selftest     # the Intel slice, under Rosetta
"$APP" --demo                      # the app with a built-in pretend Mac
"$APP" --snapshot out.png --scenario team --appearance dark --pane todos
"$APP" --snapshot out.png --scenario chat --glass on
swift test --package-path mac-remote
```

`--snapshot` draws one window off screen and writes it as a PNG. Scenarios are
`chat`, `team`, `approval`, `pairing`, `connecting` and `welcome`, plus the
`connection` and `new-chat` sheets over a chat; panes are the Mac's five,
`changes`, `team`, `side`, `processes` and `browser`, and `todos`, `blackboard`
and `files` open that section of the Team pane; the size defaults to
1120x720. The composer's scenarios have the Mac render harness's names, so the
two can be laid side by side: `picker-solo`, `picker-team`, `picker-six`,
`picker-off`, `picker-error`, `picker-run` and `picker-panel` draw the roster picker alone,
`sched-later` and `sched-list` the schedule panel alone, and `sched-one` and
`sched-three` the window with messages banked; `context` shows the composer's
context ring with reported token usage. The
transcript's are `rows` (an error, a notice and a call still running),
`rows-team` (a member parked after failures, and a checkpoint),
`rows-panel` (a Panel's lane cards), `rows-fleet` (a fan-out gathered into a
Fleet card),
`history` (a chat far longer than one page) and `history-short` (its first
rows on screen while the quiet row waits for the page before). `--glass off`
(the default) draws the opaque window; `--glass on` draws the glass over a
stand-in for the desktop, which a window drawn off screen does not have; and
`--glass flat` draws the glass as it looks where the blur comes out as one
solid colour. `--season winter|spring|summer|autumn` draws seasonal touches,
`--sky on` the sky (it shows in the `fresh` scenario, a chat with nothing in it
yet), and `--panes 2|3|4` opens that many chat panes, filled from the demo. The Tasks scenarios are a Mac with Tasks: `tasks` (the board),
`tasks-expanded` (one Team opened out), `tasks-task` (an Inbox task given to a
Team), `tasks-new-team` (the New Team sheet), `tasks-team-pane` (Code's
Team pane with the chat's Team tasks), `tasks-archive` (finished tasks),
`tasks-held` (a held task's words being edited) and `tasks-truncated` (a
board the Mac cut to fit). `settings` and `colours` draw those windows alone
(`--surface transcript|text|composer|bubble` picks the surface Custom
Colours edits); `--hues transcript=205:0.7,bubble=12:0.6` paints chosen
colours, `--font inter` and `--text-size 15` set the reading font,
`--maximized` lets the first of `--panes` fill the window, and
`--drop left|right|top|bottom|center` shows a chat held over it.

The tests cover the Markdown reader, streamed edits against a full rebuild, the
transcript's rows and the paging of earlier ones, the commands the app sends,
the roster picker and its Team commands, scheduled messages, the rail, the
header and the glass, the panes' keys and drops, ⌘Return, the Appearance
settings (Custom Colours held to the Mac's maths and contrast rules), how the pairing keeps its addresses current, and a live
pairing and send against the real Python host listening on two loopback
addresses (`Tests/remote_peer.py`, run with `uv`; it exits when the test
process does, so a crash cannot leave `swift test` waiting), through the app's
own connection with an identity held in memory. The roster's rules, the Send
later times and the rail's chat ages are `ProviderHubRemoteCore`'s
(`ChatPickerRules.swift`, `ChatSharedTime.swift`), shared with the Mac app and
the iPhone.

## Why AppKit, and glass that stays still

The MacBook Pro this is for has a Core 2 Duo and a GeForce 9400M without
Metal. Layered animation costs it frames, so the only thing that moves is a
small spinner beside running work (still with Reduce Motion). The transcript is
one TextKit 1 text view on opaque paper: a streamed reply edits only the
characters it changed, and the window redraws at most every 80 ms however
fast the tokens arrive. It lays out a window of the chat, as the Mac and the
iPhone do (ChatTranscriptWindow): the latest 100 rows while you follow it, a
chunk more four screens ahead as you read back, at most 200, and the Mac's
page before once the rows it holds run low, with the line you are reading held
still. The colours are the Mac app's own, composited once into opaque light
and dark pairs.

The chrome around the transcript is glass, as in the Mac app's Glass style:
the rail, the header, the inspector, the roster picker, the schedule panel and
the sheets. Each is the window server's blur of what lies behind the window
(`NSVisualEffectView`, the HUD material on dark and the popover material on
light, as the Mac uses) under one bitmap drawn once with Core Graphics: the
Mac's veil over its glass, a faint cool-to-warm wash, a light crest along the
top, a frost haze and grain, adapted from AVCMeterKit's poor man's glass.
Nothing in it animates or redraws per frame, only when its size or the
appearance changes, and nothing blurs inside the window: the transcript and
the composer stay opaque, as on the Mac. Where the blur comes out as one solid
colour the layers over it still read as glass. View > Glass Effects turns it
off (it is on until you do), and it stays off while Reduce Transparency is on
in Accessibility settings; either way every surface goes back to opaque paint.

On macOS 26 the app asks for the compatibility design, so a new Mac draws the
same window as Big Sur, with this glass rather than Liquid Glass. The roster
picker and the schedule panel open in popovers, as on the Mac, with the glass
inside the popover's own edge and arrow.

## Known limits

- Side chats and the shared browser stay on the Provider Hub Mac; their places
  in the inspector say so.
- The context rings need a Provider Hub that sends a chat's token use to its
  devices (0.5.71 on), the workspace footer’s Git counts one that answers `git_status`
  for them (options version 4), and the Workspaces folders one that sends
  each chat's folder; until then the rail lists every chat under Recents.
- Search looks through the titles, models and folders of the chats the rail
  holds, not through what they say.
- Team presets are kept on each device, as on the Mac and iPhone.
- The Blackboard is read only here. Processes can be watched, not stopped.
- Earlier messages load as you scroll up to them; a quiet row at the top says
  when they are on their way, did not load, or wait for the Mac to connect.
- Each ad hoc build is a new app to the Keychain, which asks again before it
  lets the rebuilt app use the pairing identity. A Developer ID build asks once.
