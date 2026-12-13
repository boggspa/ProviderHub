"""Native Swift and UI wiring qualification for the on-demand 3D mesh viewer."""
import base64
import json
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parent
ROOT = SOURCE.parent
PNG_1X1 = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
)


def build_box_glb(path: Path, half=(1.0, 2.0, 3.0), center=(1.0, 2.0, 3.0)) -> None:
    """Write a watertight 12-triangle, 24-vertex (8 unique) textured binary .glb box."""
    hx, hy, hz = half
    cx, cy, cz = center
    faces = [
        # +Z
        ((0, 0, 1), [(-hx, -hy, hz), (hx, -hy, hz), (hx, hy, hz), (-hx, hy, hz)]),
        # -Z
        ((0, 0, -1), [(hx, -hy, -hz), (-hx, -hy, -hz), (-hx, hy, -hz), (hx, hy, -hz)]),
        # +X
        ((1, 0, 0), [(hx, -hy, hz), (hx, -hy, -hz), (hx, hy, -hz), (hx, hy, hz)]),
        # -X
        ((-1, 0, 0), [(-hx, -hy, -hz), (-hx, -hy, hz), (-hx, hy, hz), (-hx, hy, -hz)]),
        # +Y
        ((0, 1, 0), [(-hx, hy, hz), (hx, hy, hz), (hx, hy, -hz), (-hx, hy, -hz)]),
        # -Y
        ((0, -1, 0), [(-hx, -hy, -hz), (hx, -hy, -hz), (hx, -hy, hz), (-hx, -hy, hz)]),
    ]
    positions = bytearray()
    normals = bytearray()
    uvs = bytearray()
    indices = bytearray()
    uv_quad = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)]
    for f_idx, (n, corners) in enumerate(faces):
        base = f_idx * 4
        for (px, py, pz), (u, v) in zip(corners, uv_quad):
            positions += struct.pack("<3f", cx + px, cy + py, cz + pz)
            normals += struct.pack("<3f", *n)
            uvs += struct.pack("<2f", u, v)
        indices += struct.pack("<6H", base, base + 1, base + 2, base, base + 2, base + 3)

    def pad4(buf: bytes, fill: bytes = b"\x00") -> bytes:
        rem = len(buf) % 4
        return buf if rem == 0 else buf + fill * (4 - rem)

    pos_off = 0
    norm_off = len(positions)
    uv_off = norm_off + len(normals)
    idx_off = uv_off + len(uvs)
    img_off = idx_off + len(indices)
    bin_blob = pad4(bytes(positions) + bytes(normals) + bytes(uvs) + bytes(indices) + PNG_1X1)

    doc = {
        "asset": {"version": "2.0"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"name": "Crate", "mesh": 0}],
        "meshes": [{
            "name": "CrateMesh",
            "primitives": [{
                "attributes": {"POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2},
                "indices": 3,
                "material": 0,
            }],
        }],
        "materials": [{
            "name": "PaintedSteel",
            "pbrMetallicRoughness": {
                "baseColorTexture": {"index": 0},
                "metallicFactor": 0.1,
                "roughnessFactor": 0.45,
            },
        }],
        "textures": [{"source": 0}],
        "images": [{"bufferView": 4, "mimeType": "image/png"}],
        "buffers": [{"byteLength": len(bin_blob)}],
        "bufferViews": [
            {"buffer": 0, "byteOffset": pos_off, "byteLength": len(positions)},
            {"buffer": 0, "byteOffset": norm_off, "byteLength": len(normals)},
            {"buffer": 0, "byteOffset": uv_off, "byteLength": len(uvs)},
            {"buffer": 0, "byteOffset": idx_off, "byteLength": len(indices)},
            {"buffer": 0, "byteOffset": img_off, "byteLength": len(PNG_1X1)},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": 24, "type": "VEC3"},
            {"bufferView": 1, "componentType": 5126, "count": 24, "type": "VEC3"},
            {"bufferView": 2, "componentType": 5126, "count": 24, "type": "VEC2"},
            {"bufferView": 3, "componentType": 5123, "count": 36, "type": "SCALAR"},
        ],
    }
    json_blob = pad4(json.dumps(doc, separators=(",", ":")).encode("utf-8"), fill=b" ")
    total_len = 12 + 8 + len(json_blob) + 8 + len(bin_blob)
    glb = (
        struct.pack("<III", 0x46546C67, 2, total_len)
        + struct.pack("<II", len(json_blob), 0x4E4F534A) + json_blob
        + struct.pack("<II", len(bin_blob), 0x004E4942) + bin_blob
    )
    path.write_bytes(glb)


def build_binary_stl_tetrahedron(path: Path) -> None:
    """Write a closed, consistently wound 4-triangle binary STL tetrahedron."""
    v0 = (0.0, 0.0, 0.0)
    v1 = (2.0, 0.0, 0.0)
    v2 = (0.0, 2.0, 0.0)
    v3 = (0.0, 0.0, 2.0)
    tris = [
        ((0.0, 0.0, -1.0), v0, v2, v1),
        ((0.0, -1.0, 0.0), v0, v1, v3),
        ((-1.0, 0.0, 0.0), v0, v3, v2),
        ((0.57735, 0.57735, 0.57735), v1, v2, v3),
    ]
    data = bytearray(b"ProviderHub STL Fixture".ljust(80, b"\x00"))
    data += struct.pack("<I", len(tris))
    for n, a, b, c in tris:
        data += struct.pack("<12fH", *n, *a, *b, *c, 0)
    path.write_bytes(bytes(data))


def write_multi_prim_gltf(folder: Path) -> Path:
    """Write a .gltf with external .bin, node scale/translation, TRIANGLE_STRIP & TRIANGLE_FAN primitives."""
    strip_pos = struct.pack("<12f", 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0)
    fan_pos = struct.pack("<12f", 2, 0, 0, 3, 0, 0, 3, 1, 0, 2, 1, 0)
    blob = strip_pos + fan_pos
    (folder / "geom.bin").write_bytes(blob)
    doc = {
        "asset": {"version": "2.0"},
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "translation": [10.0, 0.0, 0.0], "scale": [2.0, 2.0, 1.0]}],
        "meshes": [{
            "primitives": [
                {"attributes": {"POSITION": 0}, "mode": 5, "material": 0},
                {"attributes": {"POSITION": 1}, "mode": 6, "material": 1},
            ]
        }],
        "materials": [
            {"name": "MatA", "pbrMetallicRoughness": {"baseColorFactor": [0.8, 0.2, 0.2, 1.0]}},
            {"name": "MatB", "pbrMetallicRoughness": {"baseColorFactor": [0.2, 0.6, 0.9, 1.0]}},
        ],
        "buffers": [{"uri": "geom.bin", "byteLength": len(blob)}],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": len(strip_pos)},
            {"buffer": 0, "byteOffset": len(strip_pos), "byteLength": len(fan_pos)},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3"},
            {"bufferView": 1, "componentType": 5126, "count": 4, "type": "VEC3"},
        ],
    }
    gltf_path = folder / "multi.gltf"
    gltf_path.write_text(json.dumps(doc))
    return gltf_path


STUBS = r'''
import SwiftUI
enum HubTheme {
    enum Semantic {
        static let ink = Color.primary
        static let nsInk = NSColor.labelColor
        static let hairline = Color.primary.opacity(0.12)
        static let selection = Color.primary.opacity(0.065)
        static let raisedSurface = Color.primary.opacity(0.045)
        static let cardFill = Color.black.opacity(0.065)
        static let cardRim = Color.orange.opacity(0.20)
        static let secondaryInk = Color.secondary
        static let surface = Color.white
        static func dynamicNS(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
        }
    }
}
'''

SWIFT_CASES = r'''
import AppKit
import Foundation
import Metal
import SceneKit
import simd

@main struct MeshViewerCases {
    @MainActor static func main() throws {
        func check(_ cond: Bool, _ msg: String) {
            if !cond { fatalError("MeshViewer check failed: \(msg)") }
        }
        func approx(_ a: Float, _ b: Float, tol: Float = 1e-4) -> Bool {
            abs(a - b) <= tol
        }

        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

        // 1. Watertight binary GLB crate
        let crate = try ChatMeshLoader.load(url: root.appendingPathComponent("crate.glb"))
        check(crate.stats.format == "GLB", "Expected GLB format, got \(crate.stats.format)")
        check(crate.stats.meshCount == 1 && crate.stats.primitiveCount == 1, "Crate mesh/prim counts")
        check(crate.stats.materialCount == 1, "Crate material count")
        check(crate.stats.triangleCount == 12, "Crate triangle count \(crate.stats.triangleCount)")
        check(crate.stats.vertexCount == 24 && crate.stats.uniquePositions == 8, "Crate vertex/welded counts")
        check(crate.stats.hasNormals && crate.stats.hasTexcoords, "Crate normals and UVs")
        check(approx(crate.stats.extent.x, 2) && approx(crate.stats.extent.y, 4) && approx(crate.stats.extent.z, 6),
              "Crate extent \(crate.stats.extent)")
        check(approx(crate.stats.center.x, 1) && approx(crate.stats.center.y, 2) && approx(crate.stats.center.z, 3),
              "Crate center \(crate.stats.center)")
        check(crate.stats.isWatertight && crate.stats.shells == 1 && crate.stats.degenerateTriangles == 0,
              "Crate watertight topology")
        let crateHUD = ChatMeshHUDFormatter.format(stats: crate.stats)
        check(!crateHUD.hasWarnings, "Clean crate flagged warnings")
        check(crateHUD.countsLine.contains("12 tris") && crateHUD.countsLine.contains("8 unique")
              && crateHUD.countsLine.contains("Normals ✓") && crateHUD.countsLine.contains("UVs ✓"),
              "Crate counts HUD: \(crateHUD.countsLine)")
        check(crateHUD.topologyLine.contains("Watertight · 1 shell"), "Crate topology HUD: \(crateHUD.topologyLine)")

        // 2. Multi-primitive glTF with node transform, TRIANGLE_STRIP & TRIANGLE_FAN
        let multi = try ChatMeshLoader.load(url: root.appendingPathComponent("gltf_good/multi.gltf"))
        check(multi.stats.format == "GLTF", "Expected GLTF")
        check(multi.stats.meshCount == 1 && multi.stats.primitiveCount == 2 && multi.stats.materialCount == 2,
              "Multi-primitive counts: \(multi.stats)")
        check(multi.stats.triangleCount == 4 && multi.stats.shells == 2, "Two disjoint quads -> 4 tris, 2 shells")
        check(!multi.stats.hasNormals && !multi.stats.hasTexcoords, "Multi glTF omitted normals & UVs")
        // Node transform: x = 10 + 2 * [0..3] = [10..16], y = 2 * [0..1] = [0..2]
        check(approx(multi.stats.boundsMin.x, 10) && approx(multi.stats.boundsMax.x, 16)
              && approx(multi.stats.boundsMax.y, 2), "Transformed bounds: \(multi.stats.boundsMin)...\(multi.stats.boundsMax)")

        // 3. OBJ quad (single polygon where count == vertexCount == 4), STL, PLY, DAE, USDA
        let quadOBJ = try ChatMeshLoader.load(url: root.appendingPathComponent("quad.obj"))
        check(quadOBJ.stats.triangleCount == 2 && quadOBJ.stats.openBoundaryEdges == 4 && !quadOBJ.stats.isWatertight,
              "Quad OBJ topology: \(quadOBJ.stats)")
        check(quadOBJ.stats.hasTexcoords && !quadOBJ.stats.hasNormals, "Quad OBJ attributes")

        let stl = try ChatMeshLoader.load(url: root.appendingPathComponent("tet.stl"))
        check(stl.stats.format == "STL" && stl.stats.triangleCount == 4 && stl.stats.uniquePositions == 4
              && stl.stats.isWatertight, "Binary STL tetrahedron: \(stl.stats)")

        let ply = try ChatMeshLoader.load(url: root.appendingPathComponent("sheet.ply"))
        check(ply.stats.format == "PLY" && ply.stats.triangleCount == 2 && ply.stats.openBoundaryEdges == 4,
              "ASCII PLY sheet: \(ply.stats)")

        let dae = try ChatMeshLoader.load(url: root.appendingPathComponent("tri.dae"))
        check(dae.stats.format == "DAE" && dae.stats.triangleCount == 1 && dae.stats.openBoundaryEdges == 3,
              "Collada DAE triangle: \(dae.stats)")

        let usda = try ChatMeshLoader.load(url: root.appendingPathComponent("tri.usda"))
        check(usda.stats.format == "USDA" && usda.stats.triangleCount == 1, "USDA mesh: \(usda.stats)")

        // 4. Seeded topology defects: non-manifold T-fin, winding reversal, degenerate face, 2 watertight shells
        let defects = try ChatMeshLoader.load(url: root.appendingPathComponent("defects.obj"))
        check(defects.stats.nonManifoldEdges == 1, "Expected 1 non-manifold edge, got \(defects.stats.nonManifoldEdges)")
        check(defects.stats.windingMismatches == 1, "Expected 1 winding mismatch, got \(defects.stats.windingMismatches)")
        check(defects.stats.degenerateTriangles == 1, "Expected 1 degenerate triangle, got \(defects.stats.degenerateTriangles)")
        let defectHUD = ChatMeshHUDFormatter.format(stats: defects.stats)
        check(defectHUD.hasWarnings && defectHUD.topologyLine.contains("1 non-manifold")
              && defectHUD.topologyLine.contains("1 winding") && defectHUD.topologyLine.contains("1 degenerate"),
              "Defect HUD: \(defectHUD.topologyLine)")

        let twoTets = try ChatMeshLoader.load(url: root.appendingPathComponent("two_tets.obj"))
        check(twoTets.stats.isWatertight && twoTets.stats.shells == 2, "Two watertight shells: \(twoTets.stats)")
        check(ChatMeshHUDFormatter.format(stats: twoTets.stats).topologyLine.contains("Watertight · 2 shells"),
              "Two-shell watertight HUD")

        // 5. Security & malformed asset rejections
        for unsafeName in ["escape_parent.gltf", "escape_abs.gltf", "escape_http.gltf", "escape_symlink.gltf"] {
            do {
                _ = try ChatMeshLoader.load(url: root.appendingPathComponent("unsafe").appendingPathComponent(unsafeName))
                fatalError("Expected unsafeExternalReference for \(unsafeName)")
            } catch ChatMeshError.unsafeExternalReference {
                // Expected
            } catch {
                fatalError("Unexpected error for \(unsafeName): \(error)")
            }
        }

        for badName in ["cyclic.gltf", "bad_index.gltf", "truncated.glb"] {
            do {
                _ = try ChatMeshLoader.load(url: root.appendingPathComponent(badName))
                fatalError("Expected malformedAsset for \(badName)")
            } catch ChatMeshError.malformedAsset {
                // Expected
            } catch {
                fatalError("Unexpected error for \(badName): \(error)")
            }
        }

        do {
            _ = try ChatMeshLoader.load(url: root.appendingPathComponent("notes.txt"))
            fatalError("Expected unsupportedFormat")
        } catch ChatMeshError.unsupportedFormat {
            // Expected
        }

        // 6. Canvas modes, overlays, proportional camera clipping, error recovery, and Metal snapshots
        let canvas = ChatMeshCanvas(frame: NSRect(x: 0, y: 0, width: 720, height: 520))
        check(!canvas.loadSynchronously(url: root.appendingPathComponent("truncated.glb")), "Corrupt GLB should return false")
        check(canvas.loaded == nil && (canvas.errorMessage?.isEmpty == false) && canvas.scnView.isHidden,
              "Canvas error state missing")

        check(canvas.loadSynchronously(url: root.appendingPathComponent("crate.glb")), "Valid GLB should load in canvas")
        canvas.layoutSubtreeIfNeeded()
        check(canvas.loaded != nil && canvas.errorMessage == nil && !canvas.scnView.isHidden, "Canvas loaded state")

        canvas.setWireframe(true)
        check(canvas.isWireframeEnabled && canvas.scnView.debugOptions.contains(.showWireframe), "Wireframe toggle")
        canvas.setWireframe(false)
        check(!canvas.scnView.debugOptions.contains(.showWireframe), "Wireframe off")

        canvas.setBoundsVisible(true)
        let bNode = canvas.scnView.scene?.rootNode.childNode(withName: "ProviderHubMeshBoundsOverlay", recursively: false)
        check(bNode != nil && bNode?.isHidden == false, "Bounds overlay visible")
        canvas.setBoundsVisible(false)
        check(bNode?.isHidden == true, "Bounds overlay hidden")

        canvas.setCullBackfaces(true)
        check(canvas.isCullBackfacesEnabled, "Backface cull enabled")

        var cameraPositions: [SIMD3<Float>] = []
        for preset in ChatMeshCameraPreset.allCases {
            canvas.snapCamera(preset)
            if let pos = canvas.scnView.pointOfView?.simdPosition {
                cameraPositions.append(pos)
            }
        }
        check(cameraPositions.count == 4 && cameraPositions[1] != cameraPositions[2] && cameraPositions[2] != cameraPositions[3],
              "Camera presets should move point of view")
        canvas.snapCamera(.front)

        // Huge starship scale (30,000 units) vs tiny bolt (0.004 units): zNear/zFar must bracket the mesh
        check(canvas.loadSynchronously(url: root.appendingPathComponent("huge_ship.obj")), "Huge ship load")
        if let cam = canvas.scnView.pointOfView?.camera {
            check(cam.zFar > 300_000 && cam.zNear > 1.0, "Huge ship zNear/zFar: \(cam.zNear)...\(cam.zFar)")
        }
        check(canvas.loadSynchronously(url: root.appendingPathComponent("tiny_bolt.obj")), "Tiny bolt load")
        if let cam = canvas.scnView.pointOfView?.camera {
            check(cam.zNear < 0.001, "Tiny bolt zNear should avoid clipping: \(cam.zNear)")
        }

        // Metal offscreen renders across Lit, Clay, Normals, UV Checker + normal-less OBJ fallback
        if MTLCreateSystemDefaultDevice() != nil {
            _ = canvas.loadSynchronously(url: root.appendingPathComponent("quad.obj"))
            canvas.setCullBackfaces(false)
            canvas.snapCamera(.front)
            func centerRGB(_ mode: ChatMeshInspectionMode) -> SIMD3<Double> {
                canvas.setMode(mode)
                guard let snap = canvas.renderSnapshot(size: CGSize(width: 96, height: 96)),
                      let tiff = snap.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let c = rep.colorAt(x: 48, y: 48)?.usingColorSpace(.sRGB) else {
                    fatalError("Failed snapshot for \(mode.label)")
                }
                return SIMD3(Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
            }
            let clayRGB = centerRGB(.clay)
            let normRGB = centerRGB(.normals)
            // Synthesized +Z normal maps to roughly (0.5, 0.5, 1.0) in world-normal RGB, distinct from neutral grey clay.
            check(normRGB.z > 0.85 && normRGB.z > clayRGB.z + 0.10,
                  "Normals shader should be blue-dominant on +Z face (normals=\(normRGB), clay=\(clayRGB))")

            // STL lacks UVs, so UV Checker must render the amber/yellow missing-UV indicator (R > G > B).
            _ = canvas.loadSynchronously(url: root.appendingPathComponent("no_uv_front.obj"))
            canvas.snapCamera(.front)
            let missingUV = centerRGB(.uvChecker)
            check(missingUV.x > 0.55 && missingUV.x > missingUV.z + 0.25,
                  "Missing-UV mesh should render warm amber in UV Checker, got \(missingUV)")
        }

        // 7. ChatFileLink integration routes 3D links to ChatMeshViewer without touching web or plain links
        var openedMeshURL: URL?
        ChatFileLink.meshOpener = { url in
            openedMeshURL = url
            return true
        }
        check(ChatFileLink.open("crate.glb", workspace: root.path), "3D relative link should be handled")
        check(openedMeshURL?.lastPathComponent == "crate.glb", "meshOpener received \(String(describing: openedMeshURL))")
        openedMeshURL = nil
        check(!ChatFileLink.open(URL(string: "https://example.com/crate.glb")!, workspace: root.path),
              "Web URL ending in .glb must stay a system web link")
        check(openedMeshURL == nil, "Web URL must not invoke local meshOpener")

        print("CHAT_MESH_VIEWER_SWIFT_OK")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Native SceneKit mesh tests require macOS")
class ChatMeshViewerTests(unittest.TestCase):
    def test_native_mesh_loaders_topology_security_and_shading_modes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixtures = root / "fixtures"
            fixtures.mkdir()

            build_box_glb(fixtures / "crate.glb")
            build_binary_stl_tetrahedron(fixtures / "tet.stl")
            gltf_good = fixtures / "gltf_good"
            gltf_good.mkdir()
            write_multi_prim_gltf(gltf_good)

            (fixtures / "quad.obj").write_text(
                "v -1 -1 0\nv 1 -1 0\nv 1 1 0\nv -1 1 0\n"
                "vt 0 0\nvt 1 0\nvt 1 1\nvt 0 1\n"
                "f 1/1 2/2 3/3 4/4\n"
            )
            (fixtures / "no_uv_front.obj").write_text(
                "v -1 -1 0\nv 1 -1 0\nv 1 1 0\nv -1 1 0\n"
                "f 1 2 3\nf 1 3 4\n"
            )
            (fixtures / "huge_ship.obj").write_text(
                "v -15000 -2000 0\nv 15000 -2000 0\nv 0 4000 0\nf 1 2 3\n"
            )
            (fixtures / "tiny_bolt.obj").write_text(
                "v -0.002 -0.002 0\nv 0.002 -0.002 0\nv 0 0.002 0\nf 1 2 3\n"
            )
            (fixtures / "sheet.ply").write_text(
                "ply\nformat ascii 1.0\nelement vertex 4\n"
                "property float x\nproperty float y\nproperty float z\n"
                "element face 2\nproperty list uchar int vertex_indices\nend_header\n"
                "0 0 0\n1 0 0\n1 1 0\n0 1 0\n3 0 1 2\n3 0 2 3\n"
            )
            (fixtures / "tri.dae").write_text(
                '<?xml version="1.0" encoding="utf-8"?>'
                '<COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">'
                '<asset><unit name="meter" meter="1"/><up_axis>Y_UP</up_axis></asset>'
                '<library_geometries><geometry id="g" name="g"><mesh>'
                '<source id="p"><float_array id="pa" count="9">0 0 0 1 0 0 0 1 0</float_array>'
                '<technique_common><accessor source="#pa" count="3" stride="3">'
                '<param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/>'
                '</accessor></technique_common></source>'
                '<vertices id="v"><input semantic="POSITION" source="#p"/></vertices>'
                '<triangles count="1"><input semantic="VERTEX" source="#v" offset="0"/><p>0 1 2</p></triangles>'
                '</mesh></geometry></library_geometries>'
                '<library_visual_scenes><visual_scene id="s"><node id="n"><instance_geometry url="#g"/></node></visual_scene></library_visual_scenes>'
                '<scene><instance_visual_scene url="#s"/></scene></COLLADA>'
            )
            (fixtures / "tri.usda").write_text(
                '#usda 1.0\ndef Mesh "Tri" {\n'
                '    int[] faceVertexCounts = [3]\n'
                '    int[] faceVertexIndices = [0, 1, 2]\n'
                '    point3f[] points = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]\n'
                '}\n'
            )

            # Seeded defects:
            # - Edge (1,2) shared by 3 faces -> 1 non-manifold edge
            # - Edge (5,6) traversed 5->6 by two faces -> 1 winding mismatch
            # - Face (8,9,10) collinear -> 1 degenerate triangle
            (fixtures / "defects.obj").write_text(
                "v 0 0 0\nv 1 0 0\nv 0 1 0\nv 0 -1 0\nv 0 0 1\n"
                "v 3 0 0\nv 4 0 0\nv 3 1 0\nv 3 -1 0\n"
                "v 6 0 0\nv 7 0 0\nv 8 0 0\n"
                "f 1 2 3\nf 2 1 4\nf 1 2 5\n"
                "f 6 7 8\nf 6 7 9\n"
                "f 10 11 12\n"
            )

            (fixtures / "two_tets.obj").write_text(
                "v 0 0 0\nv 1 0 0\nv 0 1 0\nv 0 0 1\n"
                "v 5 0 0\nv 6 0 0\nv 5 1 0\nv 5 0 1\n"
                "f 1 3 2\nf 1 2 4\nf 1 4 3\nf 2 3 4\n"
                "f 5 7 6\nf 5 6 8\nf 5 8 7\nf 6 7 8\n"
            )

            unsafe = fixtures / "unsafe"
            unsafe.mkdir()
            (fixtures / "outside.bin").write_bytes(b"\x00" * 36)
            (unsafe / "escape.bin").symlink_to(fixtures / "outside.bin")
            for fname, uri in [
                ("escape_parent.gltf", "../outside.bin"),
                ("escape_abs.gltf", "/etc/passwd"),
                ("escape_http.gltf", "https://example.com/mesh.bin"),
                ("escape_symlink.gltf", "escape.bin"),
            ]:
                (unsafe / fname).write_text(json.dumps({
                    "asset": {"version": "2.0"},
                    "buffers": [{"uri": uri, "byteLength": 12}],
                }))

            b64_tri = base64.b64encode(struct.pack("<9f", 0, 0, 0, 1, 0, 0, 0, 1, 0)).decode("ascii")
            (fixtures / "cyclic.gltf").write_text(json.dumps({
                "asset": {"version": "2.0"},
                "scenes": [{"nodes": [0]}],
                "nodes": [{"mesh": 0, "children": [1]}, {"children": [0]}],
                "meshes": [{"primitives": [{"attributes": {"POSITION": 0}}]}],
                "buffers": [{"uri": f"data:application/octet-stream;base64,{b64_tri}", "byteLength": 36}],
                "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36}],
                "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"}],
            }))

            b64_bad_idx = base64.b64encode(
                struct.pack("<9f", 0, 0, 0, 1, 0, 0, 0, 1, 0) + struct.pack("<3H", 0, 1, 99)
            ).decode("ascii")
            (fixtures / "bad_index.gltf").write_text(json.dumps({
                "asset": {"version": "2.0"},
                "scenes": [{"nodes": [0]}],
                "nodes": [{"mesh": 0}],
                "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}],
                "buffers": [{"uri": f"data:application/octet-stream;base64,{b64_bad_idx}", "byteLength": 42}],
                "bufferViews": [
                    {"buffer": 0, "byteOffset": 0, "byteLength": 36},
                    {"buffer": 0, "byteOffset": 36, "byteLength": 6},
                ],
                "accessors": [
                    {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                    {"bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR"},
                ],
            }))

            (fixtures / "truncated.glb").write_bytes(struct.pack("<III", 0x46546C67, 2, 9999) + b"\x00" * 16)
            (fixtures / "notes.txt").write_text("not a mesh")

            (root / "Stubs.swift").write_text(STUBS)
            (root / "Cases.swift").write_text(SWIFT_CASES)
            binary = root / "mesh-viewer-tests"
            swift_files = [
                "ChatFonts.swift", "ChatHues.swift", "ChatMentions.swift",
                "ChatSharedHexColor.swift", "ChatCodeHighlight.swift",
                "ChatSelectableText.swift", "ChatTranscriptText.swift",
                "ChatMeshViewer.swift",
            ]
            compiled = subprocess.run([
                "xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                "-target", f"{platform.machine()}-apple-macosx14.0",
                "-module-cache-path", str(root / "cache"),
                str(root / "Stubs.swift"),
                *(str(SOURCE / name) for name in swift_files),
                str(root / "Cases.swift"),
                "-framework", "AppKit", "-framework", "SwiftUI",
                "-framework", "SceneKit", "-framework", "ModelIO", "-framework", "Metal",
                "-o", str(binary),
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)

            crate_bytes_before = (fixtures / "crate.glb").read_bytes()
            ran = subprocess.run([str(binary), str(fixtures)], capture_output=True, text=True, timeout=60)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("CHAT_MESH_VIEWER_SWIFT_OK", ran.stdout)
            self.assertEqual((fixtures / "crate.glb").read_bytes(), crate_bytes_before,
                             "3D preview must never modify inspected assets on disk")

    def test_desktop_wiring_and_zero_context_bloat_contracts(self):
        build_sh = (SOURCE / "build.sh").read_text()
        self.assertIn('"$SOURCE_DIR/ChatMeshViewer.swift"', build_sh)
        self.assertIn("-framework SceneKit", build_sh)
        self.assertIn("-framework ModelIO", build_sh)

        attachments = (SOURCE / "ChatAttachments.swift").read_text()
        self.assertIn("ChatMeshLoader.isSupported(path: file.path)", attachments)
        self.assertIn("ChatMeshViewer.shared.show(path: file.path, title: file.name)", attachments)
        self.assertIn('return "cube"', attachments)

        rows = (SOURCE / "ChatTranscriptRows.swift").read_text()
        self.assertIn("func chatEnsureMeshLinkOpener()", rows)
        self.assertGreaterEqual(rows.count('Button("Preview 3D")'), 3)

        selectable = (SOURCE / "ChatSelectableText.swift").read_text()
        self.assertIn("static var meshOpener: ((URL) -> Bool)?", selectable)
        self.assertIn("if isMeshFile(url.path), let meshOpener, meshOpener(url) { return true }", selectable)

        viewer = (SOURCE / "ChatMeshViewer.swift").read_text()
        for forbidden in ("prepare_attachments", "blackboard_attach", "attach_image", "ChatAttachment("):
            self.assertNotIn(forbidden, viewer)

        doc = (ROOT / "docs/chat-3d-mesh-viewer.md").read_text()
        for term in (".glb", "Clay", "Normals", "UV Checker", "Watertight"):
            self.assertIn(term, doc)


if __name__ == "__main__":
    unittest.main()
