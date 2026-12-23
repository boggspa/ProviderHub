"""Compile and execute the production workspace controller with a model stub."""
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest

STUB = r'''
import SwiftUI
struct ChatSummary { var id:String }
@MainActor final class ChatModel {
 var connected = true
 var models = ["route"]
 var creations = 0
 func newChat() { if !models.isEmpty { creations += 1 } }
 var chats = [ChatSummary(id:"a"),ChatSummary(id:"b")]
 var selectedID:String? = "a"
 var focused:String? = "a"
 var observed:Set<String> = []
 var requested:[String] = []
 func setPaneFocus(_ id:String?) { focused = id }
 func select(_ id:String) { requested.append(id) }
 func observe(chats:Set<String>) { observed = chats }
 var atHome = false
 var startingChat = false
 var pendingSelection:String?
 func leaveHome() { atHome = false }
}
@main struct Cases {
 @MainActor static func main() {
  let key = "chatWorkspaceLayoutV1"
  let old = UserDefaults.standard.object(forKey:key)
  defer { if let old { UserDefaults.standard.set(old,forKey:key) } else { UserDefaults.standard.removeObject(forKey:key) } }
  var failed = 0
  func check(_ ok:Bool,_ label:String) { print((ok ? "PASS " : "FAIL ")+label); if !ok { failed += 1 } }
  func restored(_ assignment:ChatPaneAssignment?) -> (ChatWorkspaceController,UUID) {
   var layout = ChatWorkspaceLayout.initial(chatID:"a")
   layout.splitRight(layout.focusedPaneID,assignment:assignment)
   let focused = layout.focusedPaneID
   UserDefaults.standard.set(try! layout.save(),forKey:key)
   return (ChatWorkspaceController(),focused)
  }
  for (assignment,label) in [(ChatPaneAssignment.chat(id:"b"),"chat"),(.browser(surface:"b"),"browser")] {
   let (controller,pane) = restored(assignment)
   let model = ChatModel()
   controller.reconcile(model)
   check(controller.layout.focusedPaneID == pane,"restore focused "+label)
   check(controller.keyboardFocusRequest?.pane == pane,"the restored focus has the caret, "+label)
   let asked = controller.keyboardFocusRequest?.token
   controller.reconcile(model); controller.selected(nil,model:model)
   check(controller.keyboardFocusRequest?.token == asked,"and is asked for it once: Code and Lanes both keep the panes in step")
   check(controller.layout.panes.first(where:{$0.id == pane})?.assignment == assignment,"restore assignment "+label)
   check(model.requested.last == "b","restore selects saved "+label+" owner")
   let visible = controller.paneOpener(model:model).openChats
   check(visible == (label == "chat" ? ["a", "b"] : ["a"]),"visible chat activity for "+label)
   controller.focusedOnly = true
   check(controller.paneOpener(model:model).openChats == (label == "chat" ? ["b"] : []),"maximized "+label+" keeps hidden chats in sidebar")
   controller.focusedOnly = false
   controller.selected("a",model:model)
   check(controller.layout.focusedPaneID == pane,"ignore mismatched startup selection "+label)
   model.selectedID = "b"; controller.selected("b",model:model)
   check(controller.layout.focusedPaneID == pane,"matching restoration acknowledgement "+label)
  }
  let (empty,pane) = restored(nil)
  let model = ChatModel()
  empty.reconcile(model)
  check(empty.layout.focusedPaneID == pane,"restore empty focus")
  check(empty.layout.panes.first(where:{$0.id == pane})?.assignment == nil,"restore empty assignment")
  check(model.focused == nil,"empty disables chat shortcuts")
  empty.reconcile(model)
  check(empty.layout.panes.first(where:{$0.id == pane})?.assignment == nil,"background publish preserves restored empty pane")
  // A browser picker must use focus() after assignment; exercise that admission.
  empty.layout.assignBrowser(paneID:pane,surface:"a")
  empty.focus(pane,model:model)
  check(model.focused == nil,"browser picker disables chat shortcuts")
  let closed = ChatWorkspaceController()
  closed.layout = .initial(chatID:"a")
  let closeID = closed.layout.focusedPaneID
  closed.close(closeID,model:model)
  check(closed.layout.panes[0].assignment == nil,"close leaves empty pane")
  closed.reconcile(model)
  check(closed.layout.panes[0].assignment == nil,"background publish preserves closed empty pane")
  let navigation = ChatWorkspaceController()
  navigation.layout = .initial(chatID:"a")
  let firstPane = navigation.layout.focusedPaneID
  navigation.layout.splitRight(firstPane,assignment:.chat(id:"b"))
  let secondPane = navigation.layout.focusedPaneID
  navigation.focus(firstPane,model:model)
  check(navigation.keyboardFocusRequest == nil,"ordinary focus does not request a caret move")
  navigation.focusAdjacent(1,model:model)
  check(navigation.layout.focusedPaneID == secondPane && model.focused == "b","next selects the destination chat")
  check(navigation.keyboardFocusRequest?.pane == secondPane,"next requests destination keyboard focus")
  let previousToken = navigation.keyboardFocusRequest?.token
  navigation.focus(firstPane,model:model)
  navigation.focusAdjacent(1,model:model)
  check(navigation.keyboardFocusRequest?.token != previousToken,"repeat destination emits a fresh keyboard request")
  navigation.focusAdjacent(-1,model:model)
  check(navigation.layout.focusedPaneID == firstPane && navigation.keyboardFocusRequest?.pane == firstPane,
        "previous selects and requests the previous pane")
  // The View menu's commands act on the panes in front, Code's or Lanes'.
  navigation.area = CGSize(width:1200,height:500)
  check(!navigation.allows("right",model:model) && !navigation.allows("below",model:model) && navigation.allows("close",model:model),"a full window splits no further")
  navigation.area = CGSize(width:1300,height:500)
  check(navigation.allows("right",model:model) && !navigation.allows("below",model:model),"a wider one does")
  navigation.perform("right",model:model)
  check(navigation.layout.panes.count == 3 && model.focused == nil,"New Pane Right opens an empty pane, which has no keys to give")
  navigation.perform("close",model:model); navigation.perform("focus",model:model)
  check(navigation.layout.panes.count == 2 && navigation.focusedOnly,"Close Pane, and Focus Pane")
  navigation.perform("focus",model:model); navigation.perform("next",model:model)
  check(!navigation.focusedOnly && navigation.keyboardFocusRequest?.pane == navigation.layout.focusedPaneID,"and Next Pane, with the caret")
  model.atHome = true
  check(!["right","below","close","focus","next","previous"].contains { navigation.allows($0,model:model) },"Home has no panes to command")
  model.atHome = false
  for (below, width, expected) in [(false,1200,ChatWorkspaceAxis.horizontal),(true,1200,.vertical),(false,600,.vertical)] {
   let workspace = ChatWorkspaceController()
   let owner = ChatModel()
   workspace.layout = .initial(chatID:"a")
   workspace.reconcile(owner)
   let original = workspace.layout.focusedPaneID
   workspace.focusedOnly = true
   workspace.area = CGSize(width:width,height:800)
   let opener = workspace.paneOpener(model:owner)
   if below { opener.below() } else { opener.beside() }
   guard case .split(let split) = workspace.layout.root else { fatalError("missing new chat pane") }
   let target = workspace.layout.focusedPaneID
   check(split.axis == expected && target != original && !workspace.focusedOnly,"new chat opens on requested or available axis")
   check(owner.creations == 1 && owner.focused == nil,"one creation in newly focused pane")
   owner.chats.append(ChatSummary(id:"new")); owner.selectedID = "new"
   workspace.selected("new",model:owner)
   check(workspace.layout.pane(showing:"a") == original && workspace.layout.pane(showing:"new") == target,
         "worker selection fills the new pane without replacing the original")
   check(owner.focused == "new" && owner.observed == ["a","new"],"both panes observed and new thread focused")
   opener.beside("a")
   check(workspace.layout.focusedPaneID == original && owner.creations == 1,"existing thread still focuses without creating")
  }
  let narrow = ChatWorkspaceController()
  let owner = ChatModel()
  narrow.layout = .initial(chatID:"a")
  narrow.area = CGSize(width:500,height:400)
  let opener = narrow.paneOpener(model:owner)
  opener.below()
  check(owner.creations == 0 && narrow.layout.panes.count == 1 && !narrow.notice.isEmpty,"no room preserves current chat")
  narrow.area = CGSize(width:1200,height:800)
  owner.connected = false; opener.beside()
  owner.connected = true; owner.models = []; opener.below()
  check(owner.creations == 0 && narrow.layout.panes.count == 1,"offline or unconfigured creates no empty split")
  owner.models = ["route"]; narrow.layout = .initial()
  opener.beside()
  check(owner.creations == 1 && narrow.layout.panes.count == 1 && narrow.notice.isEmpty,"empty pane reused for new chat")
  // Home covers the panes; a chat opened from it lands as it would without it.
  let covered = ChatWorkspaceController()
  let host = ChatModel()
  covered.layout = .initial(chatID:"a")
  covered.reconcile(host)
  let only = covered.layout.focusedPaneID
  host.atHome = true
  covered.drop(chat:"b",pane:only,zone:.center,model:host)
  check(!host.atHome && covered.layout.pane(showing:"b") == only,"a chat opened at Home takes the focused pane")
  covered.close(only,model:host); host.selectedID = "a"
  covered.leftHome(host)
  check(covered.layout.pane(showing:"a") == only,"the chat selected all along fills an empty pane as Home goes")
  check(covered.keyboardFocusRequest?.pane == only,"the pane Home covered gets the keyboard back")
  covered.close(only,model:host); host.startingChat = true
  covered.leftHome(host)
  check(covered.layout.pane(showing:"a") == nil,"a pane waiting for its new chat is left for it")
  let resizing = ChatWorkspaceController()
  resizing.layout = .initial(chatID:"a")
  let target = resizing.layout.focusedPaneID
  resizing.layout.splitRight(target,assignment:.chat(id:"b"))
  let threshold = resizing.layout.root.minimumSize(splitting:target,along:.horizontal)
  resizing.area = CGSize(width:threshold.width-200,height:800)
  var updates = 0
  let subscription = resizing.objectWillChange.sink { updates += 1 }
  for offset in 1...199 { resizing.area.width = threshold.width-200+CGFloat(offset) }
  check(updates == 0 && !resizing.canSplit(.right,pane:target),"no pane invalidations within a split size band")
  resizing.area.width = threshold.width
  check(updates == 1 && resizing.canSplit(.right,pane:target),"right split becomes available at minimum width")
  resizing.area.height = resizing.layout.root.minimumSize(splitting:target,along:.vertical).height-1
  check(updates == 2 && !resizing.canSplit(.bottom,pane:target),"below split disables below minimum height")
  resizing.layout.splitRight(target)
  updates = 0
  resizing.area.width += 428
  check(updates == 1 && resizing.canSplit(.right,pane:target),"a new pane invalidates the old width threshold")
  subscription.cancel()
  exit(failed == 0 ? 0 : 1)
 }
}
'''

@unittest.skipUnless(platform.system() == "Darwin", "requires SwiftUI/AppKit")
class WorkspaceControllerTests(unittest.TestCase):
    def test_production_controller_restoration_focus_and_close(self):
        source = Path(__file__).parent
        # Compile the exact controller; view dependencies are irrelevant to state.
        controller = (source / "ChatWorkspaceUI.swift").read_text().split("struct ChatWorkspaceContent<", 1)[0]
        rail = (source / "ChatWorkspaces.swift").read_text()
        window = (source / "ChatWindow.swift").read_text()
        controller += rail[rail.index("struct ChatPaneOpener {"):rail.index("private struct ChatPaneOpenerKey")]
        controller += window[window.index("extension ChatWorkspaceController {"):window.index("struct ChatWindow: View")]
        new_chat = rail.split('title: "New chat"', 1)[1].split('.disabled(!model.connected)', 1)[0]
        self.assertIn("model.newChat()", new_chat)
        self.assertIn(".contextMenu", new_chat)
        self.assertIn("paneOpener.beside()", new_chat)
        self.assertIn("paneOpener.below()", new_chat)
        self.assertIn('title: "Home"', rail.split('title: "New chat"', 1)[1].split("if searching", 1)[0])
        content = (source / "ChatWorkspaceUI.swift").read_text().split("struct ChatWorkspaceContent<", 1)[1]
        leaf = content.split("private func leaf(", 1)[1].split("private func headerState(", 1)[0]
        self.assertLess(leaf.index("ChatStartingPane(header: !lanes)"), leaf.index("picker(id)"))
        self.assertIn("starting: isStarting(id, assignment)", content)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Controller.swift").write_text(controller)
            (root / "Cases.swift").write_text(STUB)
            # Drop zones are shared UI vocabulary, not a replacement controller.
            (root / "DropZone.swift").write_text("enum ChatPaneDropZone { case left,right,top,bottom,center }\n")
            binary = root / "cases"
            compiled = subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(source / "ChatWorkspaceLayout.swift"), str(root / "Controller.swift"), str(root / "DropZone.swift"), str(root / "Cases.swift"), "-o", str(binary)], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=20)
            print(result.stdout)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
