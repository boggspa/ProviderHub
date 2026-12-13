# Inspect a local image in Chat or Code

Ask an agent on a vision-capable route to inspect a sheet, screenshot or detail with `view_image`. The tool sends a bounded preview to that agent's model. The transcript records a short tool row with the path, dimensions, source hash prefix and crop. No picture is added to the reply or Team Blackboard. Use `attach_image` when you want to publish the picture in the conversation.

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
- One preview can be returned per tool round. `max_edge` accepts 64–1536 pixels and defaults to 1024. The helper never enlarges a region. It can shrink it further to keep the PNG within 1 MiB. Check the actual preview dimensions before judging fine detail.
- The app sends pixels to the selected model. Normal provider and CLI processing applies. Hub keeps the saved tool result text-only. Live CLI sessions may retain a pair of previews in memory to continue the conversation. A later model or a reopened chat may need to request the image again.
- Known text-only models, Side Chat and parallel read-only helper lanes lack `view_image`. If the model cannot see the pixels, report the measurements separately and give the reviewer the sheet paths. For `visual-verify`, prove the route with `vv canary` before claiming a visual inspection.
