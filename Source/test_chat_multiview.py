"""Execute the production Swift multiview layout rules without opening an app."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

CASES = r'''
import Foundation
@main struct Cases {
    static func main() {
        var layout = ChatWorkspaceLayout.initial(chatID: "chat-a")
        precondition(layout.panes.count == 1)
        let first = layout.panes[0].id
        precondition(layout.focusedPaneID == first)
        layout.splitRight(first)
        precondition(layout.panes.count == 2)
        let second = layout.focusedPaneID
        precondition(second != first)
        layout.assignChat(paneID: second, chatID: "chat-b")
        if case .some(.chat(let id)) = layout.assignment(for: second) {
            precondition(id == "chat-b")
        } else {
            preconditionFailure("assignChat did not stick")
        }
        layout.splitBelow(second)
        precondition(layout.panes.count == 3)
        layout.setRatio(splitID: layout.focusedPaneID, ratio: 0.5)
        var deep = layout
        for i in 0..<8 {
            deep.splitRight(deep.focusedPaneID, assignment: .chat(id: "c-\(i)"))
        }
        precondition(deep.panes.count == 11, "nesting must be unlimited by count")
        var clamped = layout
        if case .split(let s) = clamped.root { clamped.setRatio(splitID: s.id, ratio: 99) }
        if case .split(let s) = clamped.root { precondition(s.ratio == 0.8, "ratio must clamp to 0.8") }
        else { preconditionFailure("expected split root") }
        let idsBefore = Set(layout.panes.map(\.id))
        let data = try! layout.save()
        let restored = try! ChatWorkspaceLayout.load(from: data)
        precondition(restored == layout, "Codable round-trip must preserve tree")
        precondition(Set(restored.panes.map(\.id)) == idsBefore, "UUIDs must be stable across persistence")
        var closed = layout
        let untouched = closed
        precondition(!closed.close(paneID: UUID()))
        precondition(closed == untouched, "unknown close must leave layout unchanged")
        let victim = closed.panes[0].id
        precondition(closed.close(paneID: victim))
        precondition(closed.panes.count == 2, "close must collapse sibling up")
        precondition(!closed.panes.contains { $0.id == victim })
        precondition(ChatWorkspaceLayout.maxPanes(total: 1000) >= 2)
        precondition(ChatWorkspaceLayout.minimumPaneSize >= 200, "minimum size must enforce usable bounds")
        var duplicate = layout
        let repeated = ChatWorkspacePane(id:first)
        duplicate.root = .split(ChatWorkspaceSplit(axis:.horizontal,first:.leaf(repeated),second:.leaf(repeated)))
        precondition((try? ChatWorkspaceLayout.load(from: duplicate.save())) == nil,"duplicate UUIDs rejected")
        var invalidRatio = layout
        if case .split(var split) = invalidRatio.root { split.ratio = 0.99; invalidRatio.root = .split(split) }
        precondition((try? ChatWorkspaceLayout.load(from:invalidRatio.save())) == nil,"invalid ratio rejected")
        var overdeep = ChatWorkspaceLayout.initial(chatID:"a")
        for _ in 0..<34 { overdeep.splitRight(overdeep.focusedPaneID) }
        precondition((try? ChatWorkspaceLayout.load(from:overdeep.save())) == nil,"malformed persistence depth rejected")
        // Open in Split View: the new pane lands on the edge asked for.
        var edges = ChatWorkspaceLayout.initial(chatID: "a")
        let anchor = edges.focusedPaneID
        edges.split(anchor, edge: .left, assignment: .chat(id: "left"))
        precondition(edges.panes.map(\.assignment) == [.chat(id: "left"), .chat(id: "a")], "left split leads")
        precondition(edges.focusedPaneID == edges.pane(showing: "left"), "focus moves to the opened pane")
        edges.split(anchor, edge: .top, assignment: .chat(id: "top"))
        precondition(edges.panes.map(\.assignment) == [.chat(id: "left"), .chat(id: "top"), .chat(id: "a")], "top split leads")
        edges.split(anchor, edge: .bottom, assignment: .chat(id: "bottom"))
        precondition(edges.panes.map(\.assignment).last == .chat(id: "bottom"), "bottom split follows")
        precondition(edges.pane(showing: "a") == anchor && edges.pane(showing: "missing") == nil)
        // Next and previous pane wrap in reading order.
        edges.focus(paneID: anchor)
        let order = edges.panes.map(\.id)
        precondition(edges.adjacentPane(1) == order[3] && edges.adjacentPane(-1) == order[1])
        edges.focus(paneID: order[3])
        precondition(edges.adjacentPane(1) == order[0], "next wraps to the first pane")
        edges.focus(paneID: order[0])
        precondition(edges.adjacentPane(-1) == order[3], "previous wraps to the last pane")
        var solo = ChatWorkspaceLayout.initial(chatID: "solo")
        precondition(solo.adjacentPane(1) == solo.focusedPaneID, "one pane has no neighbour")
        solo.split(solo.focusedPaneID, edge: .right)
        precondition((try? ChatWorkspaceLayout.load(from: edges.save())) == edges, "edge splits persist")
        guard case .split(var legacy) = solo.root else { preconditionFailure() }
        precondition(legacy.preferredRatio == nil, "old default is automatic")
        legacy.ratio = 0.6
        solo.root = .split(legacy)
        guard case .split(let custom) = (try! ChatWorkspaceLayout.load(from: solo.save())).root else { preconditionFailure() }
        precondition(custom.preferredRatio == 0.6, "old custom ratio remains manual")
        solo.setRatio(splitID: legacy.id, ratio: 0.5)
        solo.splitRight(solo.focusedPaneID)
        guard case .split(let manual) = (try! ChatWorkspaceLayout.load(from: solo.save())).root else { preconditionFailure() }
        precondition(manual.preferredRatio == 0.5, "deliberate equal split survives insertion and restore")
        precondition(ChatWorkspaceSplit.position(available: 2000, first: 420, second: 848, gap: 8,
                                                 preferredRatio: manual.preferredRatio) == 1000)
        precondition(ChatWorkspaceSplit.position(available: 1300, first: 420, second: 848, gap: 8,
                                                 preferredRatio: manual.preferredRatio) == 452, "respect minimum sizes")
        precondition(ChatWorkspaceSplit.position(available: 6 * 500 + 4 * 8, first: 420, second: 2132, gap: 8,
                                                 preferredRatio: nil) == 500, "six columns can balance below the manual 20% floor")
        print("multiview cases passed")
    }
}
'''

@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "native Swift requires macOS")
class MultiviewTests(unittest.TestCase):
    def test_native_renderer_identity_resize_and_drop_geometry(self):
        source = Path(__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cases = root / "Renderer.swift"
            cases.write_text(RENDERER)
            binary = root / "renderer"
            sources = [source / name for name in ("ChatWorkspaceLayout.swift", "ChatSplitWorkspace.swift", "ChatPaneSizing.swift", "ChatPaneDivider.swift")]
            result = subprocess.run(["xcrun", "swiftc", "-parse-as-library", *map(str, sources), str(cases), "-o", str(binary)], capture_output=True,text=True,timeout=120)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)
            result = subprocess.run([str(binary)],capture_output=True,text=True,timeout=30)
            print(result.stdout)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)

    def test_the_hidden_half_of_one_arrangement_stays_out_of_it(self):
        # Code and Lanes each draw the window's panes, one behind the other.
        source = Path(__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cases = root / "Shared.swift"
            cases.write_text(SHARED)
            binary = root / "shared"
            result = subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(source / "ChatWorkspaceLayout.swift"), str(source / "ChatSplitWorkspace.swift"),
                                     str(cases), "-o", str(binary)], capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("one arrangement, two views passed", result.stdout)

    def test_production_multiview_split_close_size_persistence(self):
        source = Path(__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cases = root / "Cases.swift"
            cases.write_text(CASES)
            binary = root / "cases"
            result = subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-cache-path",
                str(root / "cache"), str(source / "ChatWorkspaceLayout.swift"), str(cases), "-o", str(binary)],
                capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("multiview cases passed", result.stdout)

class MultiviewAffordanceTests(unittest.TestCase):
    """Claude Desktop's split view, reachable without dragging: the sidebar
    opens a chat beside the focused pane and marks the chats on screen."""

    def test_sidebar_opens_chats_in_split_view_and_marks_open_ones(self):
        source = Path(__file__).parent
        rail = (source / "ChatWorkspaces.swift").read_text()
        self.assertIn('Menu("Open in")', rail)
        self.assertIn('Button("Split View") { paneOpener.beside(chat.id) }', rail)
        self.assertIn('Button("Split View Below") { paneOpener.below(chat.id) }', rail)
        self.assertIn("paneOpener.split, paneOpener.openChats.contains(chat.id)", rail)
        window = (source / "ChatWindow.swift").read_text()
        self.assertIn("workspace.open(chat: chat, edge: below ? .bottom : .right, model: model)", window)

    def test_panes_carry_a_header_menu_and_keyboard_navigation(self):
        source = Path(__file__).parent
        ui = (source / "ChatWorkspaceUI.swift").read_text()
        header = ui.split("private func paneHeader", 1)[1].split("private func paneTitle", 1)[0]
        for action in ('"Split Right"', '"Split Below"', '"Maximize Pane"', '"Close Pane"'):
            self.assertIn(action, header)
        menu = (source / "ChatFonts.swift").read_text()
        self.assertIn('("Next Pane", "next", "]"', menu)
        self.assertIn('("Previous Pane", "previous", "["', menu)
        self.assertIn('case "next": focusAdjacent(1, model: model)', ui)


SHARED = r'''
import AppKit
import SwiftUI
/// One of the window's two views of the panes, and what it told.
@MainActor final class Part {
 let controller = ChatNativeWorkspaceController(), host = NSView()
 var focused:[UUID] = [], rooms:[CGSize] = []
 init(width:CGFloat,in root:NSView) {
  host.frame = NSRect(x:0,y:0,width:width,height:700); root.addSubview(host)
  controller.view.frame = host.bounds; controller.view.autoresizingMask = [.width,.height]; host.addSubview(controller.view)
  controller.onRoom = { [unowned self] in rooms.append($0) }
 }
}
@main struct Shared {
 @MainActor static func main() {
  NSApplication.shared.setActivationPolicy(.prohibited)
  var failures:[String] = []
  func check(_ yes:Bool,_ words:String) { if !yes { failures.append(words) } }
  func pump() { RunLoop.main.run(until:Date().addingTimeInterval(0.12)) }
  let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1300,height:700),styleMask:[.titled],backing:.buffered,defer:false)
  let root = NSView(); window.contentView = root
  window.setFrameOrigin(NSPoint(x:-20000,y:-20000)); window.orderFrontRegardless()
  // Code's panes are narrower than Lanes': its inspector stands beside them.
  let code = Part(width:900,in:root), lanes = Part(width:1300,in:root)
  var layout = ChatWorkspaceLayout.initial(chatID:"a")
  let a = layout.focusedPaneID
  layout.splitRight(a,assignment:.chat(id:"b"))
  let b = layout.focusedPaneID
  var request:(pane:UUID,token:UUID)?
  func update() {
   for part in [code,lanes] {
    part.controller.update(layout:layout,focused:layout.focusedPaneID,focusedOnly:false,content:{ _,_ in AnyView(Text("A chat")) },
     onFocus:{ part.focused.append($0) },onDrop:{ _,_,_ in },onResize:{ _,_ in },keyboardFocusRequest:request)
   }
   pump()
  }
  func click(_ x:CGFloat) {
   let event = NSEvent.mouseEvent(with:.leftMouseDown,location:NSPoint(x:x,y:300),modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
    windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
   NSApp.postEvent(event,atStart:true)
   if let next = NSApp.nextEvent(matching:.any,until:Date(),inMode:.default,dequeue:true) { NSApp.sendEvent(next) }
   pump()
  }
  func holds(_ part:Part) -> Bool { (window.firstResponder as? NSView)?.isDescendant(of:part.host) == true }

  code.host.isHidden = true; update()
  click(550) // In Lanes' first pane, and over Code's second.
  check(lanes.focused == [a] && code.focused.isEmpty,"a click is the shown view's: \(lanes.focused == [a]), \(code.focused.count)")
  request = (b,UUID()); update()
  check(holds(lanes),"the keyboard goes to the pane on screen")
  check(lanes.rooms == [CGSize(width:1300,height:700)] && code.rooms.isEmpty,"the room is the shown view's: \(lanes.rooms) \(code.rooms)")

  lanes.host.isHidden = true; code.host.isHidden = false; pump()
  check(code.rooms == [CGSize(width:900,height:700)],"and is told again as the other comes forward: \(code.rooms)")
  request = (b,UUID()); update()
  check(holds(code),"the keyboard follows")
  click(550)
  check(code.focused == [b] && lanes.focused == [a],"and so do clicks: \(code.focused == [b]), \(lanes.focused.count)")

  lanes.host.setFrameSize(NSSize(width:1200,height:700)); pump()
  check(lanes.rooms.count == 1,"a hidden view keeps its size to itself")
  code.host.isHidden = true; lanes.host.isHidden = false; pump()
  check(lanes.rooms.last == CGSize(width:1200,height:700),"until it is back: \(lanes.rooms)")
  lanes.host.isHidden = true; code.host.isHidden = false; pump()
  check(code.rooms == [CGSize(width:900,height:700),CGSize(width:900,height:700)],"and tells it again though it is the same: \(code.rooms)")
  print(failures.isEmpty ? "one arrangement, two views passed" : failures.joined(separator:"\n")); exit(failures.isEmpty ? 0 : 1)
 }
}
'''

RENDERER = r'''
import AppKit
import SwiftUI
import UniformTypeIdentifiers
@main struct Renderer {
 @MainActor static func main() {
  NSApplication.shared.setActivationPolicy(.prohibited)
  let controller = ChatNativeWorkspaceController()
  let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1400,height:1000),styleMask:[.titled,.resizable],backing:.buffered,defer:false)
  window.contentViewController=controller
  controller.view.frame = NSRect(x:0,y:0,width:1400,height:1000)
  var layout = ChatWorkspaceLayout.initial(chatID:"a")
  let a = layout.focusedPaneID
  func check(_ ok:Bool,_ label:String) { if !ok { print("FAIL "+label);exit(1) }; print("PASS "+label) }
  var changed:[UUID:Double] = [:]
  var writes:[UUID] = []
  func update(_ focus:Bool=false) {
   controller.update(layout:layout,focused:layout.focusedPaneID,focusedOnly:focus,
    content:{ id,_ in AnyView(Text(id.uuidString)) },onFocus:{_ in},onDrop:{_,_,_ in},onResize:{ id,ratio in
      writes.append(id); changed[id]=ratio; layout.setRatio(splitID:id,ratio:ratio)
    })
   window.setContentSize(NSSize(width:1400,height:1000))
   controller.view.layoutSubtreeIfNeeded()
   window.displayIfNeeded()
   RunLoop.current.run(until:Date().addingTimeInterval(0.05))
  }
  update()
  let original = controller.leafController(a)!
  let originalHosting = original.children.first!
  layout.splitRight(a,assignment:.chat(id:"b"));let b=layout.focusedPaneID
  update()
  check(controller.leafController(a) === original,"identity after horizontal split")
  guard case .split(let horizontal)=layout.root else { exit(2) }
  let horizontalController=controller.splitController(horizontal.id)!
  let horizontalView=horizontalController.splitView
  check(horizontalView.isVertical,"horizontal means side by side")
  let initial=horizontalView.subviews[0].frame.width
  check(abs(initial/(horizontalView.bounds.width-horizontalView.dividerThickness)-0.5)<0.02,"restored horizontal ratio")
  horizontalView.setPosition(initial-100,ofDividerAt:0)
  horizontalView.layoutSubtreeIfNeeded()
  check(horizontalView.subviews[0].frame.width < initial-50,"horizontal divider changes width")
  check(horizontalController.splitViewItems[0].minimumThickness==420,"minimum leaf width")
  layout.splitBelow(b,assignment:.chat(id:"c"));update()
  check(controller.leafController(a) === original,"identity after nested vertical split")
  guard case .split(let outer)=layout.root,case .split(let vertical)=outer.second else {exit(3)}
  let verticalController=controller.splitController(vertical.id)!
  let verticalView=verticalController.splitView
  check(!verticalView.isVertical,"vertical means top and bottom")
  let oldHeight=verticalView.subviews[0].frame.height
  verticalView.setPosition(oldHeight-80,ofDividerAt:0)
  verticalView.layoutSubtreeIfNeeded()
  check(abs(verticalView.subviews[0].frame.height-oldHeight)>40,"vertical divider changes height")
  check(verticalController.splitViewItems[0].minimumThickness==300,"minimum leaf height")
  update(true);check(controller.leafController(a) === original,"identity in focused mode")
  update(false);check(controller.leafController(a) === original,"identity restored after focus")
  check(controller.leafController(a)?.children.first === originalHosting,"same NSHostingController after reparenting")
  // AppKit routes divider tracking only for an ordered window. Keep the fixture offscreen.
  window.setFrameOrigin(NSPoint(x:-4000,y:200)); window.orderBack(nil)
  let restoredOuter = controller.splitController(horizontal.id)!.splitView
  let restoredInner = controller.splitController(vertical.id)!.splitView
  func pump() { controller.view.layoutSubtreeIfNeeded(); RunLoop.current.run(until:Date().addingTimeInterval(0.02)) }
  // The sidebar takes space from the workspace from outside its native split tree.
  let shell = NSViewController(); shell.view = NSView()
  window.contentViewController = shell
  shell.addChild(controller); shell.view.addSubview(controller.view)
  controller.view.translatesAutoresizingMaskIntoConstraints = false
  let railWidth = controller.view.leadingAnchor.constraint(equalTo:shell.view.leadingAnchor,constant:190)
  NSLayoutConstraint.activate([railWidth,controller.view.trailingAnchor.constraint(equalTo:shell.view.trailingAnchor),
   controller.view.topAnchor.constraint(equalTo:shell.view.topAnchor),controller.view.bottomAnchor.constraint(equalTo:shell.view.bottomAnchor)])
  let sidebar = ChatPaneDivider.DividerView(); sidebar.width = 190
  shell.view.addSubview(sidebar); sidebar.frame = CGRect(x:182,y:0,width:8,height:1000)
  sidebar.resize = { width in railWidth.constant=width; shell.view.layoutSubtreeIfNeeded() }
  func sidebarEvent(_ type:NSEvent.EventType, _ x:CGFloat) -> NSEvent {
   NSEvent.mouseEvent(with:type,location:CGPoint(x:x,y:400),modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
    windowNumber:window.windowNumber,context:nil,eventNumber:2,clickCount:1,pressure:1)!
  }
  shell.view.layoutSubtreeIfNeeded()
  NSApp.sendEvent(sidebarEvent(.leftMouseDown,186))
  for x in stride(from:190,through:310,by:10) { NSApp.sendEvent(sidebarEvent(.leftMouseDragged,CGFloat(x))); pump() }
  NSApp.sendEvent(sidebarEvent(.leftMouseUp,310)); pump()
  check(railWidth.constant == 314 && writes.isEmpty,"sidebar drag moves rail without publishing either pane ratio")
  railWidth.constant=0; shell.view.layoutSubtreeIfNeeded(); pump()
  for width in [1300,1180,1050,1240,1400] {
   window.setContentSize(NSSize(width:width,height:1000)); pump()
  }
  check(writes.isEmpty,"changing available width never persists either divider")
  func drag(_ split:NSSplitView, delta:CGFloat) {
   let first=split.arrangedSubviews[0].frame
   let point=split.isVertical ? CGPoint(x:first.maxX+split.dividerThickness/2,y:first.midY)
    : CGPoint(x:first.midX,y:(split.isFlipped ? first.maxY+split.dividerThickness/2 : first.minY-split.dividerThickness/2))
   let origin=split.convert(point,to:nil)
   func event(_ type:NSEvent.EventType,_ distance:CGFloat)->NSEvent {
    let location=CGPoint(x:origin.x+(split.isVertical ? distance : 0),y:origin.y+(split.isVertical ? 0 : distance))
    return NSEvent.mouseEvent(with:type,location:location,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
     windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
   }
   NSApp.postEvent(event(.leftMouseUp,delta),atStart:true)
   NSApp.postEvent(event(.leftMouseDragged,delta),atStart:true)
   NSApp.postEvent(event(.leftMouseDragged,delta/2),atStart:true)
   NSApp.sendEvent(event(.leftMouseDown,0)); pump()
  }
  final class Tracking: @unchecked Sendable { var events: [String] = [] }
  let tracking = Tracking()
  let observers = ["Begin", "End"].map { phase in
   NotificationCenter.default.addObserver(forName:Notification.Name("ProviderHub.chatDividerDid\(phase)Tracking"),
                                            object:restoredOuter,queue:nil) { _ in tracking.events.append(phase) }
  }
  drag(restoredOuter,delta:-60)
  observers.forEach { NotificationCenter.default.removeObserver($0) }
  check(tracking.events == ["Begin", "End"], "split divider brackets each drag exactly once")
  check(writes == [horizontal.id],"outer drag saves only its own divider, once")
  drag(restoredInner,delta:70)
  check(writes == [horizontal.id,vertical.id],"nested drag saves only its own divider, once")
  let saved=layout
  for _ in 0..<3 { update() }
  check(saved == layout && writes.count == 2,"ordinary SwiftUI refresh preserves both drag results")
  check(abs(restoredOuter.arrangedSubviews[0].frame.width/(restoredOuter.bounds.width-restoredOuter.dividerThickness)-changed[horizontal.id]!)<0.01,"outer position matches saved ratio")
  check(abs(restoredInner.arrangedSubviews[0].frame.height/(restoredInner.bounds.height-restoredInner.dividerThickness)-changed[vertical.id]!)<0.01,"inner position matches saved ratio")
  check(layout.canSplit(a,along:.horizontal,in:CGSize(width:1400,height:1000)),"new split can borrow space from a sibling")
  check(!layout.canSplit(a,along:.horizontal,in:CGSize(width:1200,height:1000)),"new split still respects subtree minimum widths")
  layout.splitRight(a,assignment:.chat(id:"d"));update()
  check(controller.splitController(horizontal.id)!.splitViewItems[0].minimumThickness==848,"recursive subtree width minimum")
  let extra = layout.focusedPaneID
  layout.close(paneID:extra); update()
  check(abs(controller.leafController(a)!.view.frame.width - (controller.view.bounds.width-8)*changed[horizontal.id]!) < 1,
        "manual position returns when minimum-size constraint is released")
  for edge in [ChatWorkspaceEdge.right, .left, .top, .bottom] {
   layout = .initial()
   layout.split(layout.focusedPaneID,edge:edge)
   layout.split(layout.focusedPaneID,edge:edge)
   update(); pump()
   let columns = edge == .left || edge == .right
   let span = columns ? controller.view.bounds.width : controller.view.bounds.height
   let expected = (span - 16) / 3
   let sizes = layout.panes.map { controller.leafController($0.id)!.view.frame.size }
   check(sizes.allSatisfy { abs((columns ? $0.width : $0.height) - expected) <= 1 },
         "three equal panes after repeated \(edge) splits \(sizes)")
   layout.close(paneID:layout.focusedPaneID); update(); pump()
   // AppKit may shrink the window on a small display when the third pane's
   // minimum size is released. Balance against the new workspace bounds.
   let remainingSpan = columns ? controller.view.bounds.width : controller.view.bounds.height
   let remaining = layout.panes.map { controller.leafController($0.id)!.view.frame.size }
   check(remaining.count == 2 && remaining.allSatisfy { abs((columns ? $0.width : $0.height) - (remainingSpan-8)/2) <= 1 },
         "rebalanced after closing a pane on \(edge), span \(remainingSpan), sizes \(remaining)")
  }
  check(writes.count == 2, "automatic balancing leaves persisted overrides alone")
  check(ChatPaneDropGeometry.preview(.left,bounds:CGRect(x:0,y:0,width:1000,height:600)).width==500,"half pane preview")
  check(!ChatPaneDropGeometry.allowed(.right,size:CGSize(width:700,height:700)),"invalid horizontal split suppressed")
  check(!ChatPaneDropGeometry.allowed(.bottom,size:CGSize(width:900,height:500)),"invalid vertical split suppressed")
  check(ChatPaneDropGeometry.zone(at:CGPoint(x:80,y:300),in:CGSize(width:1000,height:700)) == .left,"wide accessible edge target")
  check(ChatPaneDropGeometry.zone(at:CGPoint(x:5,y:8),in:CGSize(width:550,height:800)) == .top,"corner selects the feasible edge")
  check(ChatPaneDropGeometry.zone(at:CGPoint(x:500,y:350),in:CGSize(width:1000,height:700)) == .center,"center still replaces pane")
  let provider=NSItemProvider(item:Data("chat-fixture".utf8) as NSData,typeIdentifier:UTType.chatPaneChatID.identifier)
  var received:String?
  provider.loadDataRepresentation(forTypeIdentifier:UTType.chatPaneChatID.identifier){data,_ in received=data.flatMap{String(data:$0,encoding:.utf8)}}
  let deadline=Date().addingTimeInterval(2)
  while received == nil && Date()<deadline {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
  check(received=="chat-fixture","custom UTI data representation")
  var grid = ChatWorkspaceLayout.initial(chatID:"one")
  let topLeft = grid.focusedPaneID
  grid.splitRight(topLeft, assignment:.chat(id:"two"))
  grid.splitBelow(grid.focusedPaneID, assignment:.chat(id:"three"))
  grid.splitBelow(topLeft, assignment:.chat(id:"four"))
  var revisions: [UUID:Int] = [:]
  var rendered: [UUID] = []
  func refreshGrid(keyed: Bool) {
   let key: (UUID, ChatPaneAssignment?) -> AnyHashable = { id,_ in revisions[id,default:0] }
   controller.update(layout:grid,focused:grid.focusedPaneID,focusedOnly:false,
    content:{ id,_ in rendered.append(id); return AnyView(Text(id.uuidString)) },
    onFocus:{_ in},onDrop:{_,_,_ in},onResize:{_,_ in},contentKey:keyed ? key : nil)
  }
  for _ in 0..<120 { refreshGrid(keyed:false) }
  check(rendered.count == 480, "generic content without a key stays live")
  rendered.removeAll()
  refreshGrid(keyed:true)
  check(rendered == grid.panes.map(\.id), "first keyed refresh installs each pane")
  rendered.removeAll()
  for _ in 0..<120 { refreshGrid(keyed:true) }
  check(rendered.isEmpty, "unrelated workspace updates do not replace hosted roots")
  for pane in grid.panes {
   revisions[pane.id,default:0] += 1
   refreshGrid(keyed:true)
  }
  check(rendered == grid.panes.map(\.id), "each changed pane refreshes without replacing its neighbors")
  rendered.removeAll()
  grid.assignChat(paneID:topLeft,chatID:"replacement")
  refreshGrid(keyed:true)
  check(rendered == [topLeft], "assignment changes always replace the corresponding root")
  print("native renderer cases passed");exit(0)
 }
}
'''
