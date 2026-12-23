# Subagents in Chat

Chat supports serial helpers and small batches of read-only parallel lanes.
This follows Fable 5.1's design review and Astra's runtime review. It uses the
same gateway, run loop and inspector for both forms.

## First scope

The `delegate` tool lets a solo parent or Team member ask another model to
complete a self-contained task, waits for its result, then continues. One child
at a time, one level deep. The child receives the existing local tools but
cannot delegate. Use the existing Messages gateway and provider adapters.

This gives a second opinion, focused investigation or bounded implementation
without mailboxes, queues, separate chat tabs or an agent dashboard. By default
the parent waits while its child works. Set `background: true`, or choose
**Run in background** beside its live activity, to continue independently.
Use `delegate_status` to retrieve recorded results, optionally with a bounded
wait. Up to four helpers can be launched in one turn. Helpers continue until
their model finishes or they are stopped. The host rejects
recursive delegation even if a child invents a call.

With a helper's ID, `delegate_status` returns that helper's state and up to the
last 32,000 characters of its latest answer, from the saved record when the
chat was closed or the Host restarted since. A helper that did not finish
reports why, and one saved as working that nothing runs any more is reported as
interrupted. Without an ID it lists only the caller's own helpers (a Team
member never sees another member's): those still working and results not read
yet in full, up to 8,000 characters each and 24,000 together, and up to 20
others in one line each. Results that do not fit are named and stay unread for
the next list. A result counts as read once it has been returned; that mark is
saved with the helper's record, so after a crash a Team member may be shown a
result once more. A list is never an error because a helper in it failed;
asking by ID for a helper that failed or was interrupted is.

## Continuing a finished helper

When a helper's result is incomplete or wrong, or needs a follow-up, the parent
can send that same helper its next task instead of briefing a new one from
scratch: `delegate` with the helper's `agent_id` (from its earlier result) and
a `task`.

```json
{"agent_id": "3f2c…", "task": "The parser misses empty input; add that case and its test."}
```

The helper keeps its ID, its transcript and its exact provider history on its
own route and account, so it reads the new task after everything it said and
did. The task arrives marked as a follow-up from the conversation that
delegated to it. Its record moves to the end of the Subagents list, the
parent's row reads **Continued a helper**, and the parent receives only this
run's answer and changed files, labelled as a continuation. A continuation
that fails never returns the earlier answer.

- Only a helper that finished normally (**ready**) continues. One that failed,
  was stopped or interrupted, or reached a limit may have left uncertain work,
  so it stays for inspection, as recovery leaves it; one still working is read
  with `delegate_status` instead.
- Each continuation uses one of the turn's four helper slots, and it can run in
  the background like any helper.
- It keeps its model and effort, so `choice`, `role` and `effort` are refused
  with `agent_id`, and so is a model that is no longer enabled or whose connection
  changed. Its approval mode is the chat's current one, never the one it
  started with, and it must still be in the chat's folder.
- A read-only lane continues as a read-only lane, on its own; lanes in a
  `tasks` call are always new helpers.
- A Team member continues only helpers it started itself, and reads only those
  with `delegate_status`.

## Helper models

**Settings › Providers › Code tab helpers** holds up to eight Chat model
choices (route and account) in priority order. Each slot can carry an effort
and any of six jobs: **explore**, **work**, **background**, **review**,
**design** and **browser**. Saving the list needs no gateway refresh: the Code
tab re-reads `chat_subagents` from the settings file when it changes
(`GatewayClient.subagent_settings`, which every chat reaches through its
`SessionTransport`), and `chat_subagents.py` does the routing.

- `delegate` takes an optional `role` from that fixed set, on a single helper
  or on each lane, so the tool's schema never changes with the list. A `role`
  given beside `tasks` is the role of every lane that names none. With no
  role, the call's form implies one: lanes **explore**, a `background: true`
  helper uses **background**, and a single helper uses **work**. Lanes are
  read-only, so **work** and **browser** are refused there.
- A helper starts on the first slot tagged with its role. When no slot carries
  that role, **Slot order** starts it on slot 1. **Spread across slots** starts
  each new helper one slot further along, so the lanes of one call get
  different models. Spread also rotates among slots that share a role.
- **review** prefers a model other than the parent's, for a second opinion.
- `choice` still names one model and starts the list. **Only these models**
  refuses a `choice` outside the list.
- Every helper gets the rest of the list as fallbacks, then the parent's
  own model. A helper moves to the next model only when its run ended in a model
  error before it recorded any tool call or question, so nothing it did can
  run twice. It restarts from the task alone, keeps its helper ID, records a
  notice naming the failed model, and its result names both.
- A helper keeps to one account per provider: the first in the order it would
  try. A later slot on another account of that provider, and the parent's own
  model when it is on another account, are left out of that helper's fallbacks.
  A failed request, a usage limit above all, therefore never moves a helper by
  itself from one login or key to another; it goes on to another provider, or
  stops and reports. A list may still hold two accounts of one provider:
  **Spread across slots** starts helpers on each, and no helper uses both.
- A helper that fails with no answer reports why its model request failed, so
  the parent can tell a usage limit from a task that went wrong.
- Slots whose model is not offered now, or cannot use tools, are skipped. With
  no list, or none of its models offered, helpers run on the parent's model
  as before.
- The parent's system prompt lists the offered slots with their jobs and
  efforts. That text changes only when the list or the offered models do.

## Presentation

The parent's delegate tool row retains its expandable recorded result, changed
files and error state. Its arrow opens the **Subagents** inspector, whose compact
rows use the existing provider marks and accents. Selecting a child fills the
pane with its task, messages and tools, without a composer. The workspace sidebar
stays for user chats. The parent turn clock continues through delegation.

Child approvals use the existing approval strip and identify the requesting
model. A shared approval gate serializes parent and helper requests; cancelling
a waiting helper does not answer another agent's approval.
Git counts already cover the workspace and need no separate child view.

## Execution contract

- Without a helper model list, the default is the parent's exact route and
  account; with one, see [Helper models](#helper-models). An override must select an
  enabled, tool-capable catalogue row. Validate route, account and effort on the
  host; never infer an account from a label. Keep compatible effort or use the
  target model's default, rather than silently picking its lowest setting.
- Start with a fresh task and explicitly bounded portable context. Do not fork
  the parent's provider-native history or forward its signed/encrypted
  reasoning. A nested child loop must own its history and tool-result IDs;
  re-entering the mutable parent `ChatService` is not sufficient.
- Inherit the workspace and the parent's Manual / Accept Edits / YOLO ceiling.
  Delegation cannot raise permissions. Parent and background helper patches
  and shell calls share the workspace's write gate, under the rules in
  [Team](chat-team.md): a command the host can prove read-only does not queue.
  Keep normal repository claims and patch validation. Do not classify shell
  commands as read-only by their label.
- Enforce depth, launch and output limits in the host. Omit delegation
  from the child catalogue and reject attempts anyway; prompts are not limits.
- Stop cancels the active request and foreground local command, including a
  child's. An update cancels nothing: the child keeps working, its recorded
  result returns to the parent, and the parent reads the update at its next
  round boundary as the user's own message. No synthetic tool-result injection. A stopped tool may already have changed
  files. Background processes a child started belong to the parent chat and
  keep running; see background shells in [Chat](chat.md#files-and-commands).
- Child identity, visible entries, tool outcomes and opaque provider history
  persist as separate `agent` rows in the parent's JSONL file. They are excluded
  from its small metadata header and retain exact route/account ownership. Portable
  replay includes the recorded task and result, never the child's reasoning.
- Make interrupted and completed outcomes explicit. Retry carries forward
  recorded results and must not rerun a child whose mutation outcome is unknown.
  Recovery leaves uncertain work stopped for inspection. Launching another
  child is a new, visible invocation, not an implicit resume, and so is
  continuing a finished one with its `agent_id`.

## Parallel read-only lanes

The parent `ChatService` has one active chat, cancel event, approval slot and
worker thread. A delegate reuses that loop in its own service with isolated
messages and a separate cancellable `GatewayClient`. The repository's
`subagent_catalogue.py` and `spawn_depth.py` adapt desktop-owned agent tools;
they are not a Chat supervisor.

Use the `tasks` form of `delegate` for two or three self-contained tasks. Every
lane is validated before any starts, including the shared four-helper-per-turn
budget. Each defaults to the helper model list's **explore** model (or the
parent's model/account without a list), or selects an exact enabled catalogue
choice. A provider that refuses concurrent requests reports a failure for that
lane. The harness never retries it on the same model. With a helper model list
it moves to the next model only if the lane had not yet acted, and records that
in the lane's transcript.

```json
{"tasks": [{"task": "Review the cancellation path"}, {"task": "Check the persistence boundary", "choice": "provider/model|account"}]}
```

Each lane has a separate cancellable client and history. Its local tools are
`read_file` and `search_files`; host dispatch also rejects mutation,
shell and recursive delegation. The parent waits until all lanes settle unless
the call is launched in the background or shelved while running.
Successful results survive a sibling failure. The parent receives bounded,
identified recorded output through normal tool-result continuation, without an
extra synthesis prompt. Native reasoning stays within the owning lane's saved
record and is never forwarded as a parent's or sibling's model history.

Compact provider/task chips in the originating transcript row show live lane
activity and open the existing inspector. There are no lane composers,
mailboxes, queued messages, writable lanes or separate orchestration dashboard.
The parent header's time/context remain its own.

Stop cancels every lane and waits for their cleanup before the next parent
request. An update leaves the lanes running; the parent reads it after their
results. Registration is saved before dispatch, and each lane replaces
its own stored snapshot under the parent's persistence lock. Crash recovery
settles incomplete calls without relaunching lanes. Retry continues from the
recorded outcomes; another delegation is a new explicit model tool call.

Fixture tests prove overlapping execution, sibling/account isolation, all-or-none
admission, denied writes, partial failure, continuous turns and thread-start
failure recovery. They also exercise denial, cancellation, steer during delegation, interrupted
recovery, route/account overrides, depth limits, Side Chat generations
and opaque-history isolation. No live-provider concurrency guarantee is implied.
The header's
context figure must continue to describe the parent's context rather than sum
unrelated contexts.
