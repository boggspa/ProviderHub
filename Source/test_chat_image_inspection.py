"""Workspace image inspection: confinement, pixel bounds and transient delivery."""
import base64
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
import zlib

import chat_blackboard
from chat_tools import ChatToolRunner
from cli_images import image_bytes, image_dimensions
from codex_session_pool import digest, history_blocks, image_stub
from test_chat_agents import call
import test_chat_runtime as fixtures
import test_chat_solo_live_edit as live_fixtures
import test_chat_team as team_fixtures


def sheet(width=240, height=160, *, noise=False):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    generator = random.Random(37)
    rows = []
    for row in range(height):
        color = b"\xff\0\0" if row < height // 2 else b"\0\0\xff"
        rows.append(b"\0" + (generator.randbytes(width * 3) if noise else color * width))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"tEXt", b"Comment\0private-test-metadata")
            + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))


class InspectionToolsTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        self.extra = self.root / "extra"
        self.extra.mkdir()
        self.runner = ChatToolRunner(str(self.workspace), roots=[self.extra])
        self.raw = sheet()
        (self.workspace / "sheet.png").write_bytes(self.raw)

    def inspect(self, path="sheet.png", **arguments):
        return self.runner.execute("view_image", {"path": str(path), **arguments})

    def test_refuses_special_files_invalid_bounds_and_bad_inputs_before_decode(self):
        (self.root / "outside.png").write_bytes(self.raw)
        (self.workspace / "alias").symlink_to("sheet.png")
        (self.workspace / "link").symlink_to(self.extra, target_is_directory=True)
        (self.workspace / "partial").write_bytes(self.raw[:-10])
        (self.workspace / "text.png").write_text("not an image")
        os.mkfifo(self.workspace / "pipe")
        with patch("chat_tools.subprocess.run") as helper:
            for path in ("../outside.png", self.root / "outside.png", "partial", "text.png", "pipe", "alias",
                         self.workspace / "alias", self.workspace / "link" / "inside.png", "https://example.test/a.png"):
                with self.subTest(path=path):
                    self.assertTrue(self.inspect(path)["is_error"])
            for args in ({"x": 0}, {"width": 15, "height": 15}, {"max_edge": 63}, {"max_edge": 1537},
                         {"x": True, "y": 0, "width": 15, "height": 15}, {"extra": 1}):
                with self.subTest(args=args):
                    self.assertTrue(self.inspect(**args)["is_error"])
            with patch("chat_attachments.MAX_FILE_BYTES", len(self.raw) - 1):
                self.assertTrue(self.inspect()["is_error"])
            helper.assert_not_called()

    def test_outside_image_needs_the_exact_approved_path(self):
        outside = self.root / "renders"
        outside.mkdir()
        (outside / "shot.png").write_bytes(self.raw)
        (outside / "alias.png").symlink_to(outside / "shot.png")
        (self.workspace / "inside-link").symlink_to(outside, target_is_directory=True)
        described = self.runner.describe("view_image", {"path": str(outside / "alias.png")})
        # The approval names the file read, after symlinks.
        self.assertTrue(described["requires_approval"])
        self.assertEqual(described["outside_image"], str(outside / "shot.png"))
        self.assertIn(str(outside / "shot.png"), described["summary"])
        self.assertFalse(self.runner.describe("view_image", {"path": "sheet.png"})["requires_approval"])
        self.assertNotIn("outside_image", self.runner.describe("view_image", {"path": str(self.workspace / "sheet.png")}))
        with patch("chat_tools.subprocess.run") as helper:
            helper.return_value.stdout = b"240 160\n" + sheet(3, 2)
            # Without the runtime's approval the fence still holds.
            self.assertIn("outside workspace", self.inspect(outside / "shot.png")["content"][0]["text"])
            approved = self.runner.execute("view_image", {"path": str(outside / "alias.png")},
                                           outside_image=str(outside / "shot.png"))
            self.assertFalse(approved["is_error"], approved["content"])
            self.assertEqual(approved["inspected"]["path"], str(outside / "shot.png"))
            self.assertEqual(helper.call_args.kwargs["input"], self.raw)
            # A different file than the one approved, relative escapes and
            # links inside the workspace stay refused.
            for path, grant in ((outside / "shot.png", str(outside / "other.png")),
                                ("../renders/shot.png", str(outside / "shot.png")),
                                ("inside-link/shot.png", str(outside / "shot.png")),
                                (outside / "missing.png", str(outside / "missing.png"))):
                with self.subTest(path=path):
                    result = self.runner.execute("view_image", {"path": str(path)}, outside_image=grant)
                    self.assertTrue(result["is_error"])
            helper.reset_mock()
            self.assertTrue(self.inspect(outside / "missing.png")["is_error"])
            helper.assert_not_called()

    def test_attached_root_is_read_once_and_never_passed_to_the_decoder(self):
        picture = self.extra / "private image.png"
        picture.write_bytes(self.raw)
        with patch("chat_tools.subprocess.run") as helper:
            helper.return_value.stdout = b"240 160\n" + sheet(3, 2)
            result = self.inspect(picture, x=12, y=5, width=3, height=2)
            self.assertFalse(result["is_error"], result["summary"])
            self.assertEqual(helper.call_args.args[0][1:], ["--view-image", "1024", "12", "5", "3", "2"])
            self.assertEqual(helper.call_args.kwargs["input"], self.raw)
            self.assertEqual(image_dimensions(result["content"][1]), (3, 2))
            self.assertNotIn("reply_attachment", result)
            self.assertEqual(result["changed_files"], [])
            helper.return_value.stdout = b"240 160\n" + b"a" * (1024 * 1024 + 1)
            self.assertTrue(self.inspect()["is_error"])
            helper.side_effect = subprocess.TimeoutExpired("helper", 8)
            self.assertIn("timed out", self.inspect()["content"][0]["text"])

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "requires macOS ImageIO")
    def test_real_decoder_crops_in_source_pixels_and_strips_metadata(self):
        helper = self.root / "blackboard-pdf"
        subprocess.run(["xcrun", "swiftc", "-framework", "PDFKit", str(Path(__file__).with_name("ChatBlackboardPDF.swift")),
                        "-o", str(helper)], check=True, capture_output=True, timeout=60)
        with patch.object(chat_blackboard, "PDF_HELPER", helper):
            label, image = self.inspect(max_edge=120)["content"]
            self.assertEqual(image_dimensions(image), (120, 80))
            self.assertIn("240×160", label["text"])
            self.assertIn(hashlib.sha256(self.raw).hexdigest()[:16], label["text"])
            self.assertNotIn(b"private-test-metadata", image_bytes(image))
            for top, expected in ((0, b"\xff\0\0"), (121, b"\0\0\xff")):
                label, image = self.inspect(x=180, y=top, width=50, height=31, max_edge=64)["content"]
                self.assertEqual(image_dimensions(image), (50, 31))
                encoded = image_bytes(image)
                first_row = zlib.decompress(encoded.split(b"IDAT", 1)[1])
                self.assertEqual(first_row[1:4], expected)
            self.assertTrue(self.inspect(x=1, y=150, width=20, height=11)["is_error"])
            self.assertEqual((self.workspace / "sheet.png").read_bytes(), self.raw)
            jpeg = self.workspace / "portrait.jpg"
            subprocess.run(["/usr/bin/sips", "-s", "format", "jpeg", str(self.workspace / "sheet.png"),
                            "--out", str(jpeg)], check=True, capture_output=True, timeout=10)
            original = jpeg.read_bytes()
            orientation = b"Exif\0\0II" + struct.pack("<HIHHHIII", 42, 8, 1, 0x112, 3, 1, 6, 0)
            jpeg.write_bytes(original[:2] + b"\xff\xe1" + struct.pack(">H", len(orientation) + 2) + orientation + original[2:])
            label, image = self.inspect(jpeg, x=0, y=100, width=32, height=32)["content"]
            self.assertIn("160×240", label["text"])
            pixel = zlib.decompress(image_bytes(image).split(b"IDAT", 1)[1])[1:4]
            self.assertGreater(pixel[2], 245)
            self.assertLess(pixel[0], 10)
            (self.workspace / "noise.png").write_bytes(sheet(1280, 1280, noise=True))
            _, preview = self.inspect("noise.png", max_edge=1536)["content"]
            self.assertLessEqual(len(image_bytes(preview)), 1024 * 1024)
            self.assertLess(max(image_dimensions(preview)), 1280)
            (self.workspace / "wide.png").write_bytes(sheet(16385, 1))
            self.assertTrue(self.inspect("wide.png")["is_error"])


    def test_inspection_record_lists_the_live_file_without_pixels(self):
        picture = self.extra / "shot.png"
        picture.write_bytes(self.raw)
        with patch("chat_tools.subprocess.run") as helper:
            helper.return_value.stdout = b"240 160\n" + sheet(3, 2)
            first = self.inspect(picture, x=12, y=5, width=3, height=2)
            second = self.inspect()
        record = first["inspected"]
        self.assertEqual(record["path"], str(picture))
        self.assertEqual(record["sha256"], hashlib.sha256(self.raw).hexdigest())
        self.assertEqual((record["width"], record["height"], record["crop"], record["size"]), (240, 160, [12, 5, 3, 2], len(self.raw)))
        self.assertEqual(second["inspected"]["path"], str(self.workspace / "sheet.png"))
        self.assertNotIn(base64.b64encode(sheet(3, 2)).decode(), json.dumps(record))

        def row(identifier, record, **extra):
            return {"id": identifier, "kind": "tool", "tool": "view_image", "recorded": True, "isError": False,
                    "route": "ollama/test", "time": 1.0, "inspected": record, **extra}
        chat = {"entries": [row("a", second["inspected"]), row("b", record), row("c", second["inspected"], memberName="Ada"),
                            row("d", {**record, "path": "relative.png"}), row("e", record, isError=True),
                            {"id": "f", "kind": "tool", "tool": "read_file", "inspected": record}]}
        listed = chat_blackboard.inspected(chat)
        self.assertEqual([(item["id"], item["views"], item["status"]) for item in listed],
                         [("c", 2, "unchanged"), ("b", 1, "unchanged")])
        self.assertEqual(listed[0]["memberName"], "Ada")
        self.assertNotIn("sha256", json.dumps(listed))
        picture.write_bytes(self.raw[:-12] + b"x" * 12)  # same size, different bytes
        (self.workspace / "sheet.png").unlink()
        self.assertEqual([item["status"] for item in chat_blackboard.inspected(chat)], ["missing", "changed"])
        (self.workspace / "sheet.png").symlink_to(picture)
        self.assertEqual(chat_blackboard.inspected(chat)[0]["status"], "missing")
        chat["entries"] = [row(str(n), {**record, "path": f"/tmp/never-{n}.png"}) for n in range(40)]
        self.assertEqual(len(chat_blackboard.inspected(chat)), chat_blackboard.MAX_INSPECTED)


class InspectionDeliveryTests(unittest.TestCase):
    def setUp(self):
        self.pixels = base64.b64encode(sheet(10, 6)).decode("ascii")
        self.outside_grants = []
        def render(args, outside_image=None):
            self.outside_grants.append(outside_image)
            return ([{"type": "text", "text": "Source 10×6 px; preview 10×6 px."},
                     {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": self.pixels}}],
                    {"path": "/nonexistent/" + args["path"], "name": args["path"], "size": 10, "sha256": "0" * 64,
                     "width": 10, "height": 6, "preview": [10, 6], "crop": None})
        decoder = patch.object(ChatToolRunner, "_view_image", side_effect=render)
        self.render = decoder.start()
        self.addCleanup(decoder.stop)

    def assert_no_persisted_pixels(self, fixture):
        self.assertNotIn(self.pixels, json.dumps(fixture.events))
        for path in fixture.root.rglob("*"):
            if path.is_file():
                self.assertNotIn(self.pixels.encode(), path.read_bytes(), str(path))

    def chat(self, script, *, vision=True, cli=False):
        fixture = fixtures.ChatRuntimeTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        service, transport = fixture.service(script, route="codex/test" if cli else "ollama/test")
        service.models[0].update(vision=vision, source="cli" if cli else "keychain")
        fixture.send(service)
        fixture.finish(service)
        self.assertEqual(service.chat["status"], "ready", service.chat["entries"][-1])
        self.assert_no_persisted_pixels(fixture)
        self.assertFalse((service.attachment_root() / "attachments").exists())
        return transport.requests

    def outside_chat(self, mode, *, allow=True):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        picture = Path(folder.name).resolve() / "render.png"
        picture.write_bytes(sheet(10, 6))
        fixture = fixtures.ChatRuntimeTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        service, transport = fixture.service([call("view_image", {"path": str(picture)}), fixtures.response()])
        service.models[0].update(vision=True)
        service.chat["approvalMode"] = mode
        fixture.send(service)
        if mode == "manual":
            approval = fixture.approval(service)
            self.assertEqual(service.approval["summary"], f"Inspect image outside the workspace: {picture}")
            service.handle({"command": "approve", "id": approval, "allow": allow})
        fixture.finish(service)
        self.assertIsNone(service.approval)
        return picture, transport.requests[1]["messages"][-1]["content"][0]

    def test_outside_image_asks_only_in_manual(self):
        for mode in ("manual", "accept_edits", "yolo"):
            with self.subTest(mode=mode):
                self.outside_grants.clear()
                picture, result = self.outside_chat(mode)
                self.assertFalse(result["is_error"], result)
                self.assertEqual(self.outside_grants, [str(picture)])
        self.outside_grants.clear()
        _, denied = self.outside_chat("manual", allow=False)
        self.assertTrue(denied["is_error"])
        self.assertEqual(self.outside_grants, [])

    def test_one_preview_per_batch_and_no_saved_or_replayed_pixels(self):
        first = call("view_image", {"path": "one.png"}, "first")
        first["content"].extend(call("view_image", {"path": "two.png"}, "second")["content"])
        requests = self.chat([first, call("search_files", {"pattern": "other"}), fixtures.response()])
        self.assertIn("view_image", {tool["name"] for tool in requests[0]["tools"]})
        results = requests[1]["messages"][-1]["content"]
        self.assertEqual(results[0]["content"][1]["source"]["data"], self.pixels)
        self.assertTrue(results[1]["is_error"])
        self.render.assert_called_once()
        self.assertNotIn(self.pixels, json.dumps(requests[2]))
        self.assertIn("Source 10", json.dumps(requests[2]))

    def test_text_only_routes_do_not_advertise_or_execute_inspection(self):
        requests = self.chat([call("view_image", {"path": "one.png"}), fixtures.response()], vision=False)
        self.assertNotIn("view_image", {tool["name"] for tool in requests[0]["tools"]})
        self.assertTrue(requests[1]["messages"][-1]["content"][0]["is_error"])
        self.render.assert_not_called()

    def test_retry_uses_the_same_pixels_without_reopening_the_file(self):
        correction = fixtures.ModelRequestError("The model returned an empty response.", code="empty_response")
        requests = self.chat([call("view_image", {"path": "sheet.png"}), correction, fixtures.response()])
        self.assertEqual([json.dumps(item).count(self.pixels) for item in requests], [0, 1, 1])
        self.render.assert_called_once()

    def test_model_switch_drops_an_undelivered_preview(self):
        fixture = live_fixtures.SoloLiveEditTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        identifier = fixture.create()
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        render = self.render.side_effect

        def blocked(args, outside_image=None):
            entered.set()
            self.assertTrue(release.wait(4))
            return render(args, outside_image)

        self.render.side_effect = blocked
        service, transport = fixture.send(identifier, [call("view_image", {"path": "sheet.png"}), fixtures.response()])
        self.assertTrue(entered.wait(3))
        fixture.host.handle({"command": "configure", "chat": identifier, "id": identifier,
                             "choice": fixture.models[1]["id"], "effort": "high"})
        release.set()
        fixture.wait(lambda: not service.busy)
        self.assertEqual(transport.requests[-1]["model"], "ollama/other")
        self.assertNotIn(self.pixels, json.dumps(transport.requests))
        self.assert_no_persisted_pixels(fixture)

    def test_live_cli_prefix_keeps_at_most_a_comparison_pair(self):
        requests = self.chat([call("view_image", {"path": "one.png"}, "one"),
                              call("view_image", {"path": "two.png"}, "two"),
                              call("view_image", {"path": "three.png"}, "three"), fixtures.response()], cli=True)
        self.assertEqual([json.dumps(item).count(self.pixels) for item in requests], [0, 1, 2, 2])
        first = requests[1]["messages"]
        self.assertEqual(first, requests[2]["messages"][:len(first)])
        self.assertNotIn(self.pixels, json.dumps(requests[3]["messages"][:len(first)]))
        # The first preview's pixels left the third request, but a CLI that was
        # waiting on the second request's wire still finds it unchanged.
        delivered = history_blocks(requests[2]["messages"])
        self.assertEqual(digest(history_blocks(requests[3]["messages"])[:len(delivered)]), digest(delivered))
        stub = image_stub({"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": self.pixels}})
        self.assertEqual(requests[3]["messages"][len(first) - 1]["content"][0]["content"],
                         [{"type": "text", "text": "Source 10×6 px; preview 10×6 px."}, stub])

    def test_team_preview_reaches_only_the_requesting_member(self):
        fixture = team_fixtures.TeamTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        service = fixture.service([[call("view_image", {"path": "sheet.png"}), fixtures.response()], [fixtures.response()]])
        fixture.configure(service)
        fixture.send(service)
        fixture.finish(service)
        self.assertIn(self.pixels, json.dumps(fixture.transports[0].requests[1]))
        self.assertNotIn(self.pixels, json.dumps(fixture.transports[1].requests))
        self.assert_no_persisted_pixels(fixture)

    def test_recorded_row_feeds_the_blackboard_inspected_list(self):
        fixture = fixtures.ChatRuntimeTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        service, _ = fixture.service([call("view_image", {"path": "sheet.png"}), fixtures.response()])
        fixture.send(service)
        fixture.finish(service)
        rows = [item for item in service.chat["entries"] if item.get("tool") == "view_image"]
        self.assertEqual(rows[-1]["inspected"]["path"], "/nonexistent/sheet.png")
        snapshot = chat_blackboard.snapshot(service.chat, service.store.root)
        self.assertEqual([(item["name"], item["status"]) for item in snapshot["inspected"]], [("sheet.png", "missing")])
        chat_blackboard.publish(service)
        published = [event for event in fixture.events if event.get("event") == "blackboard"][-1]["blackboard"]["inspected"]
        self.assertEqual([(item["name"], item["status"]) for item in published], [("sheet.png", "missing")])
        self.assertFalse({"_size", "_sha256"} & set(published[0]))
        self.assert_no_persisted_pixels(fixture)
