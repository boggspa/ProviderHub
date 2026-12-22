# Inspect a local image in Chat or Code

Ask an agent on a vision-capable route to inspect a sheet, screenshot or detail with `view_image`. The tool sends a bounded preview to that agent's model. The transcript records a short tool row with the path, dimensions, source hash prefix and crop. No picture is added to the reply or Team Blackboard. Use `attach_image` when you want to publish the picture in the conversation.

## See what the agent looked at

The inspector's **Images & attachments** section and the Blackboard window list the images this chat's agents and Team members inspected under **Inspected by agents**. You get one tile per source file, newest first, up to 24. Each tile shows the file as it is now, not a saved copy. Its thumbnail is drawn in memory and never written to the chat folder. Click a PNG or JPEG tile to open the file. Right-click it to show the file in Finder or copy its path. Hover to see the dimensions, crop and view count, plus the member's name for a Team member. Helpers started with `delegate` keep their own chats, so their views are not listed here. Chats from before this feature have no records.

The status is checked whenever the Blackboard refreshes. That happens on a new inspection, when the inspector or window opens, and on reconnect. It is not instant.

- **Changed since viewed:** the size or full SHA-256 recorded with the tool row no longer matches.
- **Missing:** the file is gone, unreadable, a symlink or not a regular file.
- **Not downloaded:** the file is cloud-only. It is neither checked nor previewed.

Only text is saved, so a tile shows the file as it is now, not what the agent saw. To share the current pixels, ask the agent to inspect it again or to `attach_image` it.

## Reviewing a visual-verify sheet

Start with the report and check which sheets were actually generated. To see the layout of one sheet, the agent can call `view_image` with these arguments.

```json
{"path":".checks/panel/after/sheet_1.png","max_edge":640}
```

For a close look at a bevel or seam, select a region of the original sheet. The helper crops **before** resizing, preserving small details even on a tall contact sheet.

```json
{"path":".checks/panel/after/sheet_1.png","x":20,"y":220,"width":280,"height":180}
```

Use all four crop fields together. Distances start at the top left of the upright source image after applying orientation. To translate a point from the preview, multiply its x coordinate by `source width / preview width` and y by `source height / preview height`. For an existing crop, use the crop's dimensions as the source dimensions and add its origin. An out-of-bounds rectangle fails. For before/after comparisons, check that the camera, scale and panel layout match before reusing a crop. A changed source hash tells you to reopen a sheet that was regenerated in place.

## Scope and limits

- The agent can read a regular PNG or JPEG in the workspace or an attached folder, up to 8 MiB, 24 megapixels and 16,384 pixels per side. Use an absolute path for an attached folder. Symlinks, parent traversal and multi-frame images are refused.
- An absolute path anywhere else, such as a render the agent saved in `/tmp`, depends on the chat's approval mode. **Manual** asks first, naming the file after symlinks are followed (`/tmp` shows as `/private/tmp`). **Accept Edits** and **YOLO** allow it without asking. Only that exact file is read: if the path points somewhere else by the time the image is read, the call fails. Relative paths still stay inside the workspace.
- One preview can be returned per tool round. `max_edge` accepts 64–1536 pixels and defaults to 1024. The helper never enlarges a region. It can shrink it further to keep the PNG within 1 MiB. Check the actual preview dimensions before judging fine detail.
- The app sends pixels to the selected model. Normal provider and CLI processing applies. Hub keeps the saved tool result text-only. Live CLI sessions may retain a pair of previews in memory to continue the conversation. An older preview's pixels are dropped from later requests and a one-line note takes their place, which the waiting CLI process counts as the same result, so inspecting a third image no longer restarts it. A later model or a reopened chat may need to request the image again.
- Known text-only models, Side Chat and parallel read-only helper lanes lack `view_image`. If the model cannot see the pixels, report the measurements separately and give the reviewer the sheet paths. For `visual-verify`, prove the route with `vv canary` before claiming a visual inspection.
