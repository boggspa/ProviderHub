#!/bin/bash
set -euo pipefail
SOURCE_DIR="$(cd "$(dirname "$0")" && pwd)"
PACKAGE_DIR="$(dirname "$SOURCE_DIR")"
APP_DIR="$PACKAGE_DIR/Provider Hub.app"
BUILD_DIR="${MISTRAL_BRIDGE_BUILD_DIR:-$SOURCE_DIR/.build}"
ZSTD_PREFIX="${PROVIDER_HUB_ZSTD_PREFIX:-/opt/homebrew/opt/zstd}"
if [ ! -r "$ZSTD_PREFIX/lib/libzstd.a" ] || [ ! -r "$ZSTD_PREFIX/LICENSE" ]; then
  printf 'Zstandard is required for the desktop build. Install with brew install zstd or set PROVIDER_HUB_ZSTD_PREFIX.\n' >&2
  exit 1
fi
mkdir -p "$APP_DIR/Contents/MacOS" "$BUILD_DIR"
# This directory contains generated app content only. Start fresh so removed
# modules and old vendor files cannot survive into a newly signed release.
rm -rf "$APP_DIR/Contents/Resources/worker"
mkdir -p "$APP_DIR/Contents/Resources/worker"
SWIFT_SOURCES=(
  "$SOURCE_DIR/CatalogueSelection.swift" "$SOURCE_DIR/HubModels.swift" "$SOURCE_DIR/LaunchPlan.swift"
  "$SOURCE_DIR/HubLayout.swift" "$SOURCE_DIR/ProviderViews.swift"
  "$SOURCE_DIR/DevinAgentsView.swift" "$SOURCE_DIR/CodexHarness.swift" "$SOURCE_DIR/VibeHarness.swift"
  "$SOURCE_DIR/AntigravityHarness.swift"
  "$SOURCE_DIR/HubTheme.swift" "$SOURCE_DIR/HubGlass.swift" "$SOURCE_DIR/HubUpdater.swift" "$SOURCE_DIR/QuickComposerPanel.swift" "$SOURCE_DIR/HubProviderCards.swift"
  "$SOURCE_DIR/ChatModel.swift" "$SOURCE_DIR/ChatOutboundWriter.swift" "$SOURCE_DIR/ChatMentions.swift" "$SOURCE_DIR/ChatInspectorModel.swift" "$SOURCE_DIR/ChatInspector.swift" "$SOURCE_DIR/ChatTeam.swift" "$SOURCE_DIR/ChatTodos.swift" "$SOURCE_DIR/ChatBlackboardModel.swift" "$SOURCE_DIR/ChatBlackboard.swift" "$SOURCE_DIR/ChatBlackboardThumbnails.swift" "$SOURCE_DIR/ChatBlackboardWindow.swift" "$SOURCE_DIR/ChatBranches.swift" "$SOURCE_DIR/ChatFonts.swift" "$SOURCE_DIR/ChatHues.swift" "$SOURCE_DIR/ChatHueSettings.swift" "$SOURCE_DIR/ChatSettings.swift" "$SOURCE_DIR/ChatTurnTime.swift" "$SOURCE_DIR/ChatStateAccents.swift" "$SOURCE_DIR/ChatWorkspaces.swift" "$SOURCE_DIR/ChatModelPicker.swift" "$SOURCE_DIR/ChatRoster.swift" "$SOURCE_DIR/ChatSchedule.swift" "$SOURCE_DIR/ChatAttachments.swift" "$SOURCE_DIR/ChatImageViewer.swift" "$SOURCE_DIR/ChatToolGlyph.swift" "$SOURCE_DIR/ChatSelectableText.swift" "$SOURCE_DIR/ChatTranscriptText.swift" "$SOURCE_DIR/ChatTranscriptLayout.swift" "$SOURCE_DIR/ChatTranscriptRows.swift" "$SOURCE_DIR/ChatActivityStrip.swift" "$SOURCE_DIR/ChatComposerText.swift" "$SOURCE_DIR/ChatWindow.swift" "$SOURCE_DIR/HubSidebar.swift" "$SOURCE_DIR/ChatTranscript.swift" "$SOURCE_DIR/ChatFleet.swift"
  "$SOURCE_DIR/ChatSeasonal.swift" "$SOURCE_DIR/ChatSky.swift"
  "$SOURCE_DIR/MistralBridge.swift" "$SOURCE_DIR/HubWindow.swift" "$SOURCE_DIR/HubFileMenu.swift"
  "$SOURCE_DIR/ChatPaneSizing.swift" "$SOURCE_DIR/ChatPaneDivider.swift"
  "$SOURCE_DIR/ChatVisualEvidence.swift" "$SOURCE_DIR/ChatVisualEvidencePane.swift"
  "$SOURCE_DIR/ChatCompute.swift" "$SOURCE_DIR/ChatChecksPane.swift"
  "$SOURCE_DIR/ChatMeshViewer.swift"
  "$SOURCE_DIR/ChatGitOverview.swift" "$SOURCE_DIR/ChatTeamControls.swift" "$SOURCE_DIR/HubTokenUsage.swift"
  "$SOURCE_DIR/HubModelUsage.swift" "$SOURCE_DIR/HubModelUsageReader.swift" "$SOURCE_DIR/HubModelUsageLocal.swift" "$SOURCE_DIR/HubPlanLimits.swift" "$SOURCE_DIR/HubPlanRings.swift"
  "$SOURCE_DIR/HubModelUsageView.swift" "$SOURCE_DIR/HubSettingsView.swift" "$SOURCE_DIR/ChatNewThread.swift"
  "$SOURCE_DIR/ChatTasksModel.swift" "$SOURCE_DIR/ChatTasksBoard.swift" "$SOURCE_DIR/ChatTasksProjects.swift" "$SOURCE_DIR/ChatTasksSheets.swift" "$SOURCE_DIR/ChatTasksFixtures.swift"
  "$SOURCE_DIR/ChatLaneRules.swift" "$SOURCE_DIR/ChatLanes.swift" "$SOURCE_DIR/ChatLanesView.swift" "$SOURCE_DIR/ChatLanesNeeds.swift" "$SOURCE_DIR/ChatLanesPart.swift"
  "$SOURCE_DIR/ChatWorkspaceLayout.swift" "$SOURCE_DIR/ChatSplitWorkspace.swift" "$SOURCE_DIR/ChatWorkspaceUI.swift"
  "$SOURCE_DIR/ChatFolderPicker.swift" "$SOURCE_DIR/ChatEnvironmentPicker.swift" "$SOURCE_DIR/ChatProviderActivity.swift"
  "$SOURCE_DIR/ChatCapabilities.swift" "$SOURCE_DIR/ChatBrowser.swift"
  "$SOURCE_DIR/ChatDevices.swift"
  "$SOURCE_DIR/ChatPairingCode.swift"
  "$SOURCE_DIR/ChatQuestions.swift"
  "$SOURCE_DIR/ChatTranscriptScroll.swift"
  "$SOURCE_DIR/ChatSharedPresentation.swift"
  "$SOURCE_DIR/ChatSharedInspector.swift"
  "$SOURCE_DIR/ChatSharedModelPicker.swift"
  "$SOURCE_DIR/ChatSharedRosterPicker.swift"
  "$SOURCE_DIR/ChatPickerRules.swift"
  "$SOURCE_DIR/ChatSharedTime.swift"
  "$SOURCE_DIR/ChatSharedActivity.swift"
  "$SOURCE_DIR/ChatSharedHexColor.swift"
  "$SOURCE_DIR/DigitOdometerModel.swift" "$SOURCE_DIR/DigitOdometer.swift"
  "$SOURCE_DIR/ChatCodeHighlight.swift"
  "$SOURCE_DIR/ChatNotifications.swift"
)
# The host opens authenticated remote chats with the same AppKit client as
# Mac Remote. Link it statically so pairing is available on a clean install.
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"
REMOTE_MODULES="$BUILD_DIR/RemoteModules"
mkdir -p "$REMOTE_MODULES"
REMOTE_CORE=("$PACKAGE_DIR"/Packages/ProviderHubRemoteCore/Sources/ProviderHubRemoteCore/*.swift)
REMOTE_MAC=("$PACKAGE_DIR"/mac-remote/Sources/ProviderHubRemoteMac/*.swift)
remote_swift=(xcrun swiftc -sdk "$MACOS_SDK" -swift-version 5 -parse-as-library -O -whole-module-optimization
  -target arm64-apple-macosx14.0 -module-cache-path "$BUILD_DIR/ModuleCache" -emit-library -static -emit-module)
for module in ProviderHubRemoteCore ProviderHubRemoteMac; do
  if [ "$module" = ProviderHubRemoteCore ]; then inputs=("${REMOTE_CORE[@]}"); else inputs=("${REMOTE_MAC[@]}"); fi
  "${remote_swift[@]}" -module-name "$module" -emit-module-path "$REMOTE_MODULES/$module.swiftmodule" -I "$REMOTE_MODULES" \
    "${inputs[@]}" -o "$REMOTE_MODULES/lib$module.a"
done
xcrun swiftc -sdk "$MACOS_SDK" -swift-version 5 -parse-as-library -O -target arm64-apple-macosx14.0 \
  -I "$REMOTE_MODULES" -L "$REMOTE_MODULES" -lProviderHubRemoteMac -lProviderHubRemoteCore \
  -module-cache-path "$BUILD_DIR/ModuleCache" \
  -D HUB_ZSTD -import-objc-header "$SOURCE_DIR/HubModelUsageZstd.h" -Xcc "-I$ZSTD_PREFIX/include" \
  -framework AppKit -framework SwiftUI -framework Security -framework PDFKit -framework WebKit -framework CryptoKit -framework SceneKit -framework ModelIO \
  "${SWIFT_SOURCES[@]}" "$ZSTD_PREFIX/lib/libzstd.a" \
  -o "$APP_DIR/Contents/MacOS/MistralBridge"
for module in chat_provider_activity peer_broker peer_mcp chat_peers chat_context chat_questions chat_reactions chat_remote chat_remote_controls chat_remote_actions chat_remote_files chat_capabilities chat_browser chat_plugins chat_plugin_mcp chat_git chat_git_overview chat_memory chat_blackboard chat_todos chat_schedule chat_tasks chat_history chat_archives chat_team chat_team_mentions chat_execution chat_attachments chat_catalogue chat_runtime chat_sessions chat_host chat_agents chat_subagents chat_inspector chat_processes chat_workspaces chat_tools hub_compute hub_compute_blender hub_compute_daemon hub_compute_policy hub_compute_verify bridge_core protocol gateway gateway_service model_names fast_models catalogue hub_config providers provider_registry provider_discovery provider_requests devin_agent qwen_provider minimax_provider openrouter_provider gemini_provider branding devin_cli_agent devin_models cerebras_replay catalogue_lifecycle launch_selection responses_native responses_tools responses_bridge responses_compact responses_visualize openai_responses openai_persistent codex_catalogue codex_profile codex_projects codex_token codex_runtime codex_accent codex_quick_composer codex_recent_threads codex_desktop_actions codex_quick_bridge codex_quick_window codex_quick_host claude_accent effort_map chat_tool_order rate_limit usage_ledger spawn_depth subagent_catalogue ollama_lifecycle cli_session cli_lifecycle codex_session_pool cli_routes cli_auth_probe cli_tool_call cli_host_mcp cli_host_bridge cli_live_session host_tools_mcp cli_structured_reply cli_images cli_image_history claude_cli_agent codex_cli_agent agy_cli_agent agy_accounts agy_context muse_cli_agent grok_cli_agent claude_context claude_conversation cli_conversation vibe_cli_agent vibe_app_server plan_limits vibe_catalogue vibe_profile vibe_accent antigravity_catalogue antigravity_effort antigravity_accent antigravity_profile gemini_bridge; do
  cp "$SOURCE_DIR/$module.py" "$APP_DIR/Contents/Resources/worker/"
done
mkdir -p "$APP_DIR/Contents/Resources/scripts"
cp "$PACKAGE_DIR/scripts/hub-compute" "$APP_DIR/Contents/Resources/scripts/hub-compute"
chmod 755 "$APP_DIR/Contents/Resources/scripts/hub-compute"
# Optional capabilities use the same worker; their external executables are
# configured separately and are never downloaded during build or launch.
cp "$SOURCE_DIR/plugin-dependencies.lock.json" "$APP_DIR/Contents/Resources/worker/"
# The launch-decision policy is now canonical in Swift
# (Source/LaunchPlan.swift). There is no Python policy to ship.
cp "$SOURCE_DIR/provider_branding.json" "$SOURCE_DIR/model-usage-rates.json" "$APP_DIR/Contents/Resources/worker/"
xcrun swiftc -swift-version 5 -O -target arm64-apple-macosx14.0 \
  -module-cache-path "$BUILD_DIR/ModuleCache" -framework PDFKit \
  "$SOURCE_DIR/ChatBlackboardPDF.swift" -o "$APP_DIR/Contents/MacOS/blackboard-pdf"
if [ "${MISTRAL_BRIDGE_SKIP_CODESIGN:-0}" != "1" ]; then
  /usr/bin/codesign --force --sign - "$APP_DIR/Contents/MacOS/blackboard-pdf"
fi
cp "$SOURCE_DIR/hub_updater.py" "$SOURCE_DIR/update_install.sh" "$APP_DIR/Contents/Resources/worker/"
cp -R "$SOURCE_DIR/provider-logos" "$APP_DIR/Contents/Resources/worker/"
cp -R "$SOURCE_DIR/fonts" "$APP_DIR/Contents/Resources/worker/"
# Copy only runtime assets; --plugin-dir previews generate local type stubs.
CLAUDE_MODS_DIR="$APP_DIR/Contents/Resources/worker/claude-mods"
for asset in .claude-plugin/marketplace.json \
  provider-hub-accents/.claude-plugin/plugin.json \
  provider-hub-accents/hooks/hooks.json provider-hub-accents/hooks/register.js; do
  mkdir -p "$(dirname "$CLAUDE_MODS_DIR/$asset")"
  cp "$SOURCE_DIR/claude-mods/$asset" "$CLAUDE_MODS_DIR/$asset"
done
cp -R "$SOURCE_DIR/vendor" "$APP_DIR/Contents/Resources/worker/"
# Bytecode caches never ship: the worker writes its own cache into the hub's
# state directory at run time, and a cache inside Resources would be sealed
# into the signature only to go stale.
find "$APP_DIR/Contents/Resources/worker" -type d -name __pycache__ -prune -exec rm -rf {} +
if [ -n "${PROVIDER_HUB_PYTHON_RUNTIME:-}" ]; then
  if [ ! -x "$PROVIDER_HUB_PYTHON_RUNTIME/bin/python3" ]; then
    printf 'The supplied Python runtime is missing bin/python3.\n' >&2
    exit 1
  fi
  # This is generated app content; no user state is stored in the bundle.
  rm -rf "$APP_DIR/Contents/Resources/python"
  ditto "$PROVIDER_HUB_PYTHON_RUNTIME" "$APP_DIR/Contents/Resources/python"
  # Make the copied runtime distributable: prune the development subtrees the
  # worker never imports, rewrite its recorded build prefix (a personal
  # directory) to the neutral value CPython was configured with, then prove the
  # result still runs. This fails the build rather than shipping a stranger's
  # home directory or a runtime that cannot import cryptography.
  python3 "$PACKAGE_DIR/scripts/prepare_runtime.py" \
    "$APP_DIR/Contents/Resources/python" \
    --worker-dir "$APP_DIR/Contents/Resources/worker"
fi
# A bundled CPython arrives with its own bytecode caches, and any copied tree
# can carry .DS_Store droppings. Neither belongs in a signed, notarized
# distribution, so prune the whole bundle rather than only the worker.
find "$APP_DIR" -type d -name __pycache__ -prune -exec rm -rf {} +
find "$APP_DIR" -type f -name .DS_Store -delete
# Apache-2.0 4(a) and 4(d): the licence text and its notices travel with the
# distribution, not only with the source repository.
cp "$PACKAGE_DIR/LICENSE" "$PACKAGE_DIR/NOTICE" "$APP_DIR/Contents/Resources/"
cp "$ZSTD_PREFIX/LICENSE" "$APP_DIR/Contents/Resources/Zstandard-LICENSE"
cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Provider Hub</string>
  <key>CFBundleDisplayName</key><string>Provider Hub</string>
  <key>CFBundleIdentifier</key><string>com.mistralbridge.providerhub</string>
  <key>CFBundleExecutable</key><string>MistralBridge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.5.122</string>
  <key>CFBundleVersion</key><string>188</string>
  <key>BridgeStateName</key><string>Provider Hub Preview</string>
  <key>BridgeProfileID</key><string>14c58c94-d7e8-4a15-96b8-81668956e474</string>
  <key>BridgeDefaultPort</key><integer>11438</integer>
  <key>BridgeKeychainService</key><string>com.mistralbridge.providerhub</string>
  <key>BridgeSeedMistralMetadata</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <!-- Private drags. SwiftUI refuses a drop whose type no app declares. -->
  <key>UTExportedTypeDeclarations</key><array>
    <dict><key>UTTypeIdentifier</key><string>com.mistralbridge.providerhub.team-task</string>
      <key>UTTypeDescription</key><string>Provider Hub task</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array></dict>
    <dict><key>UTTypeIdentifier</key><string>com.mistralbridge.providerhub.chat-id</string>
      <key>UTTypeDescription</key><string>Provider Hub chat</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array></dict>
  </array>
  <key>NSAppleEventsUsageDescription</key><string>Open Mistral Vibe in Terminal when you choose Open Vibe.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Connect your paired Provider Hub companion over your private network when Remote access is enabled.</string>
</dict></plist>
PLIST
if [ -f "$SOURCE_DIR/AppIcon.icns" ]; then cp "$SOURCE_DIR/AppIcon.icns" "$APP_DIR/Contents/Resources/"; fi
# Prove imports against the assembled worker, never the source checkout. A
# missing module otherwise exits before ready and leaves Chat Connecting.
WORKER_PYTHON="${MISTRAL_BRIDGE_WORKER_PYTHON:-$APP_DIR/Contents/Resources/python/bin/python3}"
if [ ! -x "$WORKER_PYTHON" ]; then
  WORKER_PYTHON="$(command -v python3.13 || command -v python3.12 || command -v python3.11 || command -v python3)"
fi
python3 "$SOURCE_DIR/check_worker_imports.py" "$APP_DIR/Contents/Resources/worker" --python "$WORKER_PYTHON"
python3 "$SOURCE_DIR/build_provenance.py" write --source-dir "$SOURCE_DIR" \
  --app-dir "$APP_DIR" --swift-sources "${SWIFT_SOURCES[@]}" "${REMOTE_CORE[@]}" "${REMOTE_MAC[@]}" "$SOURCE_DIR/ChatBlackboardPDF.swift" "$SOURCE_DIR/HubModelUsageZstd.h"
if [ "${MISTRAL_BRIDGE_SKIP_CODESIGN:-0}" = "1" ]; then
  rm -rf "$APP_DIR/Contents/_CodeSignature"
else
  /usr/bin/codesign --force --sign - "$APP_DIR"
  /usr/bin/codesign --verify --strict "$APP_DIR"
fi
printf 'Built %s\n' "$APP_DIR"
