The original PNG assets are copied verbatim from TaskWraith's
`src/renderer/src/assets/provider-logos`.

The Pi and Cursor light and dark PNGs are copied verbatim from the renderer
assets in TaskWraith 1.9.8. They identify historical usage in Provider Hub.
The usage colours come from that release's provider palette (Pi `#68768C`,
Cursor `#8C7508`), and Cursor's glyph uses its accent as a template.

The following PNGs are copied verbatim from Limit Counter's
`LLMUsageCounter/Assets.xcassets`:

| Hub asset | Limit Counter source | Used by |
| --- | --- | --- |
| `provider-logo-codex.png` | `ProviderCodexLogo.imageset/logo.png` | Retained legacy Codex asset |
| `provider-logo-claude.png` | `ProviderClaudeLogo.imageset/logo.png` | Retained legacy Claude asset |
| `provider-logo-antigravity.png` | `ProviderAntigravityLogo.imageset/logo.png` | AntiGravity |
| `provider-logo-qwen.png` | `ProviderQwenLogo.imageset/logo.png` | Qwen Token Plan |
| `provider-logo-openrouter.png` | `ProviderOpenRouterLogo.imageset/logo.png` | OpenRouter |
| `provider-logo-devin.png` | `ProviderDevinLogo.imageset/logo.png` | Devin |
| `provider-logo-meta.png` | `ProviderMetaLogo.imageset/logo.png` | Muse and Meta display branding |
| `provider-logo-minimax.png` | `ProviderMiniMaxLogo.imageset/logo.png` | MiniMax |
| `provider-logo-mimo-on-light.png` | `ProviderMiMoLogo.imageset/logo-light.png` | MiMo (light appearance) |
| `provider-logo-mimo-on-dark.png` | `ProviderMiMoLogo.imageset/logo-dark.png` | MiMo (dark appearance) |

Both source checkouts remain read-only. The display palette and logo settings
are recorded in `../provider_branding.json`.

The optional `leadingMarkAspectRatio` display setting shows only the leading
glyph of a wordmark, preserving its proportions and centering the complete
glyph in the icon slot. Qwen uses the first 239 pixels of its 1024 × 235 source;
Meta uses the first 340 pixels of its 1024 × 237 source. This follows Limit
Counter's leading-glyph presentation without modifying the source PNGs.
`trailingMarkAspectRatio` is the mirror image for marks that end a wordmark:
MiMo shows the ring that closes "Xiaomi MIMO", the last 127 pixels of its
1024 × 131 source. A logo may set one crop or the other, not both.
The optional `template` setting renders a monochrome asset in the UI's primary
foreground color; Devin uses it so the black source glyph remains visible on
the hub's dark surface. Both settings are supported in user logo overrides;
omitting them preserves the original image rendering.

Runtime provider IDs and account routing stay independent of these display assets.

The active Claude and Codex artwork was supplied by the user and copied
verbatim, without redrawing or recoloring the PNGs:

| Hub asset | Supplied filename | SHA-256 |
| --- | --- | --- |
| `provider-logo-claude-spark.png` | `claude.png` | `9ad0db2010a8ef85741c92ae0dd8945126f5cd738bfb84d077a614f1967bbce7` |
| `provider-logo-codex-cloud.png` | `openai-codex-logo-1024x1024.png` | `dd046d767b00c1b49d119bcbd03404014c9e2067f138ddd06efb9d57a21dddba` |

Claude preserves its transparent orange spark. Codex uses `template: true`
with optional `tint: "accent"`, rendering its neutral source in the provider's
current accent (including user overrides). Templates without `tint` keep the
primary foreground behavior. User logo overrides support the same option.

The sub-provider marks below were supplied by the user for Ollama and
OpenRouter models whose maker differs from the runtime. Each source PNG was
alpha-keyed (background removed, anti-aliased edges preserved), recoloured to
solid black, cropped to its alpha bounding box and downscaled so its longest
side is at most 1024 px, then saved as RGBA. They are rendered only through
`template: true` + `tint: "accent"`, so the accent colour fills the alpha mask
on both light and dark surfaces — NVIDIA's eye and wordmark both take the
green accent, and the marks never depend on their source colours.

| Hub asset | Supplied artwork | Source SHA-256 | Hub SHA-256 |
| --- | --- | --- | --- |
| `provider-logo-nvidia.png` | NVIDIA eye + wordmark | `c0043eb875905e309e017e5661d080d5805a680df8f2d61432d3a6c6b6da1394` | `420b1f7e3e5139561662364ba348fe3e407bbe2dfcf44e200eb6245779fa7714` |
| `provider-logo-ibm.png` | IBM striped wordmark | `52e3275b22c1028a8cb9a991804986cd1f4edabdee339c7bc6bcf57cac0fa039` | `c9d09221037fef61024edcad1b869b64e248e403cce8bd90cad37f2c0e4d161d` |
| `provider-logo-thinkingmachines.png` | THINKING MACHINES wordmark | `590a12f759df582cda92e7e1f5891a96fc7b97bf0b99891980d60efd1ae24222` | `e7e3428c66f0c61eb065a97170f38b9ea153c459bdc2a593b9a4f0be7d192c38` |
| `provider-logo-sakana.png` | Fugu comet mark | `70a8cd62e1286d57f340c952a60a7f1d3c16f377bf894bd200d385bdc8828ce8` | `2e41b7c251fba5b55b8c5c1878ccd30f3fcef5be7e840421daf5db8bb4233e9b` |
| `provider-logo-xiaomi.png` | Xiaomi MiMo wordmark | `2fdf0ba1f537b2acac28ac290647cedf853a3c5a8c1cbc6e15bc2ace6041f7e3` | `193e0d5ccae5dadfb3af8ad204aec55bc148b6348a9623a19fbe399307f3bb75` |

`provider-logo-qwen.png` is now also referenced by the `alibaba` display brand,
so Ollama/OpenRouter Qwen models wear the same leading-glyph crop as the Qwen
Token Plan provider.
