#if os(macOS)
import AppKit
import Foundation
import ModelIO
import SceneKit
import SceneKit.ModelIO
import UniformTypeIdentifiers
import simd

enum ChatMeshError: LocalizedError {
    case missingFile(String)
    case unsupportedFormat(String)
    case fileTooLarge(Int64)
    case malformedAsset(String)
    case unsafeExternalReference(String)
    case emptyGeometry

    var errorDescription: String? {
        switch self {
        case .missingFile(let name): return "Could not find “\(name)”."
        case .unsupportedFormat(let ext): return ext.isEmpty ? "This file has no 3D format extension." : "Unsupported 3D format “.\(ext)”."
        case .fileTooLarge(let bytes):
            let text = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return "This 3D asset (\(text)) exceeds the 256 MB local preview limit."
        case .malformedAsset(let reason): return "Could not read 3D mesh: \(reason)"
        case .unsafeExternalReference(let ref): return "Refused external buffer or texture outside the asset folder (\(ref))."
        case .emptyGeometry: return "This 3D file contains no renderable mesh geometry."
        }
    }
}

/// Topology and bounds summary measured directly from the loaded scene, matching
/// visual-verify's structural checks (connected shells, open borders, non-manifold
/// edges, winding reversals, degenerate faces, and attribute channels) without
/// writing temporary files or sending anything to a model context.
struct ChatMeshStats: Equatable {
    static let maxTopologyTriangles = 500_000

    var format: String
    var fileBytes: Int64
    var meshCount: Int
    var primitiveCount: Int
    var materialCount: Int
    var vertexCount: Int
    var uniquePositions: Int
    var triangleCount: Int
    var hasNormals: Bool
    var hasTexcoords: Bool
    var boundsMin: SIMD3<Float>
    var boundsMax: SIMD3<Float>
    var shells: Int
    var openBoundaryEdges: Int
    var nonManifoldEdges: Int
    var windingMismatches: Int
    var degenerateTriangles: Int
    var topologyExact: Bool

    var extent: SIMD3<Float> {
        guard vertexCount > 0 else { return .zero }
        return simd_max(boundsMax - boundsMin, .zero)
    }
    var center: SIMD3<Float> {
        guard vertexCount > 0 else { return .zero }
        return (boundsMin + boundsMax) * 0.5
    }
    var diagonal: Float { simd_length(extent) }
    var isWatertight: Bool {
        topologyExact && triangleCount > 0 && openBoundaryEdges == 0 && nonManifoldEdges == 0 && windingMismatches == 0
    }
}

struct ChatLoadedMesh {
    let url: URL
    let scene: SCNScene
    let stats: ChatMeshStats
}

enum ChatMeshLoader {
    static let maxAssetBytes: Int64 = 256 * 1024 * 1024
    static let supportedExtensions: Set<String> = [
        "glb", "gltf", "obj", "usdz", "usd", "usda", "usdc", "stl", "ply", "dae", "scn"
    ]

    static func isSupported(path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    static func load(url: URL) throws -> ChatLoadedMesh {
        let resolved = url.standardizedFileURL
        let ext = resolved.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { throw ChatMeshError.unsupportedFormat(ext) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ChatMeshError.missingFile(resolved.lastPathComponent)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
        let fileBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileBytes <= maxAssetBytes else { throw ChatMeshError.fileTooLarge(fileBytes) }

        let scene: SCNScene
        switch ext {
        case "glb", "gltf":
            scene = try ChatGLTFLoader.load(url: resolved)
        case "dae":
            if let loaded = try? SCNScene(url: resolved, options: [.checkConsistency: true]), hasGeometry(loaded.rootNode) {
                scene = loaded
            } else {
                scene = try ChatColladaLoader.load(url: resolved)
            }
        case "scn":
            guard let loaded = try? SCNScene(url: resolved, options: [.checkConsistency: true]) else {
                throw ChatMeshError.malformedAsset("SceneKit could not parse \(resolved.lastPathComponent).")
            }
            scene = loaded
        case "usdz", "usd", "usda", "usdc":
            if let direct = try? SCNScene(url: resolved, options: nil), hasGeometry(direct.rootNode) {
                scene = direct
            } else {
                scene = try loadModelIOScene(url: resolved)
            }
        default:
            scene = try loadModelIOScene(url: resolved)
        }

        let stats = analyze(scene: scene, format: ext.uppercased(), fileBytes: fileBytes)
        guard stats.meshCount > 0, stats.vertexCount > 0 else { throw ChatMeshError.emptyGeometry }
        return ChatLoadedMesh(url: resolved, scene: scene, stats: stats)
    }

    private static func loadModelIOScene(url: URL) throws -> SCNScene {
        guard MDLAsset.canImportFileExtension(url.pathExtension) else {
            throw ChatMeshError.unsupportedFormat(url.pathExtension)
        }
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        guard asset.count > 0 else { throw ChatMeshError.emptyGeometry }
        return SCNScene(mdlAsset: asset)
    }

    private static func hasGeometry(_ node: SCNNode) -> Bool {
        if let g = node.geometry, !g.sources(for: .vertex).isEmpty { return true }
        return node.childNodes.contains(where: hasGeometry)
    }

    private struct PositionKey: Hashable {
        let x: UInt32, y: UInt32, z: UInt32
        init(_ p: SIMD3<Float>) {
            x = (p.x == 0 ? 0 : p.x).bitPattern
            y = (p.y == 0 ? 0 : p.y).bitPattern
            z = (p.z == 0 ? 0 : p.z).bitPattern
        }
    }

    private struct EdgeKey: Hashable {
        let lo: Int32, hi: Int32
    }

    private struct EdgeIncidence {
        var forward: Int32 = 0
        var reverse: Int32 = 0
        var firstTri: Int32 = -1
        var total: Int32 { forward + reverse }
    }

    private struct FaceKey: Hashable {
        let a: Int32, b: Int32, c: Int32
    }

    static func analyze(scene: SCNScene, format: String, fileBytes: Int64) -> ChatMeshStats {
        var meshCount = 0
        var primitiveCount = 0
        var materials = Set<ObjectIdentifier>()
        var vertexCount = 0
        var meshesWithNormals = 0
        var meshesWithTexcoords = 0
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var sawFinite = false

        var allPositions: [SIMD3<Float>] = []
        var rawTriangles: [(Int32, Int32, Int32)] = []
        var exact = true

        func visit(_ node: SCNNode, world: simd_float4x4) {
            let current = world * node.simdTransform
            if let geometry = node.geometry, let vSource = geometry.sources(for: .vertex).first, vSource.vectorCount > 0 {
                let localPositions = readPositions(vSource, transform: current)
                if !localPositions.isEmpty {
                    meshCount += 1
                    primitiveCount += max(1, geometry.elements.count)
                    for mat in geometry.materials { materials.insert(ObjectIdentifier(mat)) }
                    if geometry.sources(for: .normal).contains(where: { $0.vectorCount > 0 }) { meshesWithNormals += 1 }
                    if geometry.sources(for: .texcoord).contains(where: { $0.vectorCount > 0 }) { meshesWithTexcoords += 1 }
                    vertexCount += localPositions.count

                    for p in localPositions where p.x.isFinite && p.y.isFinite && p.z.isFinite {
                        minB = simd_min(minB, p)
                        maxB = simd_max(maxB, p)
                        sawFinite = true
                    }

                    let baseIndex = Int32(allPositions.count)
                    let tris = extractTriangles(geometry.elements, vertexCount: localPositions.count)
                    if exact && rawTriangles.count + tris.count <= ChatMeshStats.maxTopologyTriangles {
                        allPositions.append(contentsOf: localPositions)
                        for (i0, i1, i2) in tris {
                            rawTriangles.append((baseIndex + i0, baseIndex + i1, baseIndex + i2))
                        }
                    } else {
                        exact = false
                        rawTriangles.reserveCapacity(0)
                        allPositions.removeAll(keepingCapacity: false)
                    }
                    if !exact {
                        triangleCountAccum += tris.count
                    }
                }
            }
            for child in node.childNodes { visit(child, world: current) }
        }

        var triangleCountAccum = 0
        visit(scene.rootNode, world: matrix_identity_float4x4)
        let totalTriangles = exact ? rawTriangles.count : (rawTriangles.count + triangleCountAccum)
        if !sawFinite {
            minB = .zero; maxB = .zero
        }

        guard exact, totalTriangles > 0 else {
            return ChatMeshStats(
                format: format, fileBytes: fileBytes, meshCount: meshCount, primitiveCount: primitiveCount,
                materialCount: materials.count, vertexCount: vertexCount, uniquePositions: 0,
                triangleCount: totalTriangles, hasNormals: meshCount > 0 && meshesWithNormals == meshCount,
                hasTexcoords: meshCount > 0 && meshesWithTexcoords == meshCount,
                boundsMin: minB, boundsMax: maxB, shells: 0, openBoundaryEdges: 0,
                nonManifoldEdges: 0, windingMismatches: 0, degenerateTriangles: 0, topologyExact: totalTriangles == 0
            )
        }

        var weldMap: [PositionKey: Int32] = [:]
        weldMap.reserveCapacity(min(allPositions.count, totalTriangles * 2))
        var weldedIndex = [Int32](repeating: -1, count: allPositions.count)
        var uniquePts: [SIMD3<Double>] = []
        for (idx, p) in allPositions.enumerated() {
            guard p.x.isFinite && p.y.isFinite && p.z.isFinite else { continue }
            let key = PositionKey(p)
            if let existing = weldMap[key] {
                weldedIndex[idx] = existing
            } else {
                let next = Int32(uniquePts.count)
                weldMap[key] = next
                weldedIndex[idx] = next
                uniquePts.append(SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)))
            }
        }

        let diag = Double(simd_length(maxB - minB))
        let areaCutoff = max(1e-24, (diag * 1e-6) * (diag * 1e-6))
        var degenerate = 0
        var validFaces: [(Int32, Int32, Int32)] = []
        validFaces.reserveCapacity(rawTriangles.count)
        var seenOrientedFaces = Set<FaceKey>()

        for (r0, r1, r2) in rawTriangles {
            let u0 = weldedIndex[Int(r0)], u1 = weldedIndex[Int(r1)], u2 = weldedIndex[Int(r2)]
            if u0 < 0 || u1 < 0 || u2 < 0 || u0 == u1 || u1 == u2 || u2 == u0 {
                degenerate += 1
                continue
            }
            let p0 = uniquePts[Int(u0)], p1 = uniquePts[Int(u1)], p2 = uniquePts[Int(u2)]
            let area = 0.5 * simd_length(simd_cross(p1 - p0, p2 - p0))
            if !area.isFinite || area <= areaCutoff {
                degenerate += 1
                continue
            }
            // Canonical cyclic rotation preserves winding while deduplicating exact copies.
            let cyc: FaceKey
            if u0 < u1 && u0 < u2 { cyc = FaceKey(a: u0, b: u1, c: u2) }
            else if u1 < u0 && u1 < u2 { cyc = FaceKey(a: u1, b: u2, c: u0) }
            else { cyc = FaceKey(a: u2, b: u0, c: u1) }
            if seenOrientedFaces.insert(cyc).inserted {
                validFaces.append((u0, u1, u2))
            }
        }

        var parents = Array(0..<validFaces.count)
        func find(_ x: Int) -> Int {
            var cur = x
            while parents[cur] != cur {
                parents[cur] = parents[parents[cur]]
                cur = parents[cur]
            }
            return cur
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parents[max(ra, rb)] = min(ra, rb) }
        }

        var edges: [EdgeKey: EdgeIncidence] = [:]
        edges.reserveCapacity(validFaces.count * 2)
        for (tIdx, tri) in validFaces.enumerated() {
            let corners = [(tri.0, tri.1), (tri.1, tri.2), (tri.2, tri.0)]
            for (a, b) in corners {
                let fwd = a < b
                let key = fwd ? EdgeKey(lo: a, hi: b) : EdgeKey(lo: b, hi: a)
                var inc = edges[key] ?? EdgeIncidence()
                if inc.firstTri >= 0 { unite(Int(inc.firstTri), tIdx) }
                else { inc.firstTri = Int32(tIdx) }
                if fwd { inc.forward += 1 } else { inc.reverse += 1 }
                edges[key] = inc
            }
        }

        var openEdges = 0
        var nonManifold = 0
        var winding = 0
        for inc in edges.values {
            if inc.total == 1 {
                openEdges += 1
            } else if inc.total > 2 {
                nonManifold += 1
            } else if inc.forward == 2 || inc.reverse == 2 {
                winding += 1
            }
        }

        var roots = Set<Int>()
        for i in 0..<validFaces.count { roots.insert(find(i)) }

        return ChatMeshStats(
            format: format, fileBytes: fileBytes, meshCount: meshCount, primitiveCount: primitiveCount,
            materialCount: materials.count, vertexCount: vertexCount, uniquePositions: uniquePts.count,
            triangleCount: totalTriangles, hasNormals: meshCount > 0 && meshesWithNormals == meshCount,
            hasTexcoords: meshCount > 0 && meshesWithTexcoords == meshCount,
            boundsMin: minB, boundsMax: maxB, shells: roots.count, openBoundaryEdges: openEdges,
            nonManifoldEdges: nonManifold, windingMismatches: winding, degenerateTriangles: degenerate,
            topologyExact: true
        )
    }

    fileprivate static func readPositions(_ source: SCNGeometrySource, transform: simd_float4x4) -> [SIMD3<Float>] {
        let count = source.vectorCount
        let comps = source.componentsPerVector
        let bpc = source.bytesPerComponent
        guard count > 0, comps >= 3, (bpc == 4 || bpc == 8), source.usesFloatComponents else { return [] }
        let stride = source.dataStride > 0 ? source.dataStride : comps * bpc
        let offset = source.dataOffset
        let data = source.data
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<count {
                let pos = offset + i * stride
                guard pos >= 0, pos + 3 * bpc <= raw.count else { break }
                let x: Float, y: Float, z: Float
                if bpc == 4 {
                    var fx: Float = 0, fy: Float = 0, fz: Float = 0
                    memcpy(&fx, base.advanced(by: pos), 4)
                    memcpy(&fy, base.advanced(by: pos + 4), 4)
                    memcpy(&fz, base.advanced(by: pos + 8), 4)
                    x = fx; y = fy; z = fz
                } else {
                    var dx: Double = 0, dy: Double = 0, dz: Double = 0
                    memcpy(&dx, base.advanced(by: pos), 8)
                    memcpy(&dy, base.advanced(by: pos + 8), 8)
                    memcpy(&dz, base.advanced(by: pos + 16), 8)
                    x = Float(dx); y = Float(dy); z = Float(dz)
                }
                let world = transform * SIMD4<Float>(x, y, z, 1)
                out.append(SIMD3<Float>(world.x, world.y, world.z))
            }
        }
        return out
    }

    fileprivate static func extractTriangles(_ elements: [SCNGeometryElement], vertexCount: Int) -> [(Int32, Int32, Int32)] {
        var tris: [(Int32, Int32, Int32)] = []
        for element in elements where element.primitiveCount > 0 {
            let bpi = element.bytesPerIndex
            guard [1, 2, 4, 8].contains(bpi) else { continue }
            let data = element.data
            let totalIndices = data.count / bpi
            func rawUnsigned(_ at: Int) -> UInt64? {
                guard at >= 0, at < totalIndices else { return nil }
                return data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return nil }
                    let ptr = base.advanced(by: at * bpi)
                    switch bpi {
                    case 1: var u: UInt8 = 0; memcpy(&u, ptr, 1); return UInt64(u)
                    case 2: var u: UInt16 = 0; memcpy(&u, ptr, 2); return UInt64(u)
                    case 4: var u: UInt32 = 0; memcpy(&u, ptr, 4); return UInt64(u)
                    default: var u: UInt64 = 0; memcpy(&u, ptr, 8); return u
                    }
                }
            }
            func idx(_ at: Int) -> Int32? {
                guard let v = rawUnsigned(at), v < UInt64(vertexCount), v <= UInt64(Int32.max) else { return nil }
                return Int32(v)
            }
            switch element.primitiveType {
            case .triangles:
                tris.reserveCapacity(tris.count + element.primitiveCount)
                for p in 0..<element.primitiveCount {
                    if let a = idx(p * 3), let b = idx(p * 3 + 1), let c = idx(p * 3 + 2) {
                        tris.append((a, b, c))
                    }
                }
            case .triangleStrip:
                for p in 0..<element.primitiveCount {
                    if let a = idx(p), let b = idx(p + 1), let c = idx(p + 2) {
                        tris.append(p.isMultiple(of: 2) ? (a, b, c) : (b, a, c))
                    }
                }
            case .polygon:
                var cursor = element.primitiveCount
                for p in 0..<element.primitiveCount {
                    guard let rawCount = rawUnsigned(p), rawCount <= UInt64(totalIndices) else { break }
                    let count = Int(rawCount)
                    guard count >= 3, cursor + count <= totalIndices else { cursor += max(0, count); continue }
                    if let v0 = idx(cursor) {
                        for k in 1..<(count - 1) {
                            if let v1 = idx(cursor + k), let v2 = idx(cursor + k + 1) {
                                tris.append((v0, v1, v2))
                            }
                        }
                    }
                    cursor += count
                }
            default:
                break
            }
        }
        return tris
    }
}

/// Native glTF 2.0 (.gltf and binary .glb) scene loader with strict bounds checking
/// and directory-confined external buffer/texture resolution.
enum ChatGLTFLoader {
    private static let glbMagic: UInt32 = 0x46546C67 // "glTF"
    private static let jsonChunkType: UInt32 = 0x4E4F534A // "JSON"
    private static let binChunkType: UInt32 = 0x004E4942 // "BIN\0"
    private static let maxElementsPerAccessor = 5_000_000

    private struct Document: Decodable {
        var asset: AssetInfo
        var scene: Int?
        var scenes: [SceneDef]?
        var nodes: [NodeDef]?
        var meshes: [MeshDef]?
        var accessors: [AccessorDef]?
        var bufferViews: [BufferViewDef]?
        var buffers: [BufferDef]?
        var materials: [MaterialDef]?
        var textures: [TextureDef]?
        var images: [ImageDef]?
    }
    private struct AssetInfo: Decodable { var version: String }
    private struct SceneDef: Decodable { var nodes: [Int]? }
    private struct NodeDef: Decodable {
        var name: String?
        var mesh: Int?
        var children: [Int]?
        var matrix: [Double]?
        var translation: [Double]?
        var rotation: [Double]?
        var scale: [Double]?
    }
    private struct MeshDef: Decodable {
        var name: String?
        var primitives: [PrimitiveDef]
    }
    private struct PrimitiveDef: Decodable {
        var attributes: [String: Int]
        var indices: Int?
        var material: Int?
        var mode: Int?
    }
    private struct AccessorDef: Decodable {
        var bufferView: Int?
        var byteOffset: Int?
        var componentType: Int
        var normalized: Bool?
        var count: Int
        var type: String
        var sparse: SparseDef?
    }
    private struct SparseDef: Decodable {
        var count: Int
        var indices: SparseIndices
        var values: SparseValues
    }
    private struct SparseIndices: Decodable {
        var bufferView: Int
        var byteOffset: Int?
        var componentType: Int
    }
    private struct SparseValues: Decodable {
        var bufferView: Int
        var byteOffset: Int?
    }
    private struct BufferViewDef: Decodable {
        var buffer: Int
        var byteOffset: Int?
        var byteLength: Int
        var byteStride: Int?
    }
    private struct BufferDef: Decodable {
        var uri: String?
        var byteLength: Int
    }
    private struct MaterialDef: Decodable {
        var name: String?
        var pbrMetallicRoughness: PBRDef?
        var normalTexture: TextureInfo?
        var occlusionTexture: TextureInfo?
        var emissiveTexture: TextureInfo?
        var emissiveFactor: [Double]?
        var alphaMode: String?
        var doubleSided: Bool?
    }
    private struct PBRDef: Decodable {
        var baseColorFactor: [Double]?
        var baseColorTexture: TextureInfo?
        var metallicFactor: Double?
        var roughnessFactor: Double?
        var metallicRoughnessTexture: TextureInfo?
    }
    private struct TextureInfo: Decodable { var index: Int }
    private struct TextureDef: Decodable { var source: Int? }
    private struct ImageDef: Decodable {
        var uri: String?
        var bufferView: Int?
    }

    static func load(url: URL) throws -> SCNScene {
        let raw = try Data(contentsOf: url, options: [.mappedIfSafe])
        let baseFolder = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let jsonData: Data
        var binChunk: Data?

        if url.pathExtension.lowercased() == "glb" || (raw.count >= 4 && readU32(raw, at: 0) == glbMagic) {
            guard raw.count >= 20, readU32(raw, at: 0) == glbMagic else {
                throw ChatMeshError.malformedAsset("Invalid GLB header.")
            }
            let version = readU32(raw, at: 4)
            guard version == 2 else {
                throw ChatMeshError.malformedAsset("Unsupported GLB version \(version).")
            }
            let totalLength = Int(readU32(raw, at: 8))
            guard totalLength >= 20, totalLength <= raw.count else {
                throw ChatMeshError.malformedAsset("Truncated GLB container.")
            }
            var offset = 12
            var foundJSON: Data?
            while offset < totalLength {
                guard offset + 8 <= totalLength else {
                    throw ChatMeshError.malformedAsset("Truncated GLB chunk header.")
                }
                let chunkLength = Int(readU32(raw, at: offset))
                let chunkType = readU32(raw, at: offset + 4)
                let (chunkEnd, overflow) = (offset + 8).addingReportingOverflow(chunkLength)
                guard !overflow, chunkLength >= 0, chunkEnd <= totalLength else {
                    throw ChatMeshError.malformedAsset("GLB chunk exceeds container bounds.")
                }
                let payload = raw.subdata(in: (offset + 8)..<chunkEnd)
                if chunkType == jsonChunkType && foundJSON == nil {
                    foundJSON = payload
                } else if chunkType == binChunkType && binChunk == nil {
                    binChunk = payload
                }
                offset = chunkEnd
            }
            guard let parsedJSON = foundJSON else {
                throw ChatMeshError.malformedAsset("GLB container has no JSON chunk.")
            }
            jsonData = parsedJSON
        } else {
            jsonData = raw
        }

        let doc: Document
        do {
            doc = try JSONDecoder().decode(Document.self, from: jsonData)
        } catch {
            throw ChatMeshError.malformedAsset("Invalid glTF JSON (\(error.localizedDescription)).")
        }
        let trimmedVersion = doc.asset.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedVersion == "2.0" || trimmedVersion.hasPrefix("2.") else {
            throw ChatMeshError.malformedAsset("Unsupported glTF version “\(doc.asset.version)”.")
        }

        var resolvedBuffers: [Data] = []
        for (idx, buf) in (doc.buffers ?? []).enumerated() {
            guard buf.byteLength >= 0, Int64(buf.byteLength) <= ChatMeshLoader.maxAssetBytes else {
                throw ChatMeshError.malformedAsset("Invalid glTF buffer length.")
            }
            let data: Data
            if let uri = buf.uri {
                data = try resolveURI(uri, baseFolder: baseFolder)
            } else if idx == 0, let bin = binChunk {
                data = bin
            } else {
                throw ChatMeshError.malformedAsset("Missing data for glTF buffer \(idx).")
            }
            guard data.count >= buf.byteLength else {
                throw ChatMeshError.malformedAsset("glTF buffer \(idx) is shorter than declared byteLength.")
            }
            resolvedBuffers.append(data)
        }

        let bufferViews = doc.bufferViews ?? []
        let accessors = doc.accessors ?? []
        let textures = doc.textures ?? []
        let images = doc.images ?? []
        var imageCache: [Int: NSImage] = [:]

        func bufferSlice(viewIndex: Int) throws -> (data: Data, offset: Int, length: Int, stride: Int?) {
            guard viewIndex >= 0, viewIndex < bufferViews.count else {
                throw ChatMeshError.malformedAsset("glTF bufferView \(viewIndex) out of range.")
            }
            let bv = bufferViews[viewIndex]
            guard bv.buffer >= 0, bv.buffer < resolvedBuffers.count else {
                throw ChatMeshError.malformedAsset("glTF buffer \(bv.buffer) out of range.")
            }
            let buf = resolvedBuffers[bv.buffer]
            let off = bv.byteOffset ?? 0
            let len = bv.byteLength
            let (end, over) = off.addingReportingOverflow(len)
            guard off >= 0, len >= 0, !over, end <= buf.count else {
                throw ChatMeshError.malformedAsset("glTF bufferView \(viewIndex) exceeds buffer bounds.")
            }
            return (buf, off, len, bv.byteStride)
        }

        func loadImage(textureIndex: Int) throws -> NSImage? {
            guard textureIndex >= 0, textureIndex < textures.count,
                  let src = textures[textureIndex].source, src >= 0, src < images.count else { return nil }
            if let cached = imageCache[src] { return cached }
            let imgDef = images[src]
            let imgData: Data
            if let bvIdx = imgDef.bufferView {
                let slice = try bufferSlice(viewIndex: bvIdx)
                imgData = slice.data.subdata(in: slice.offset..<(slice.offset + slice.length))
            } else if let uri = imgDef.uri {
                imgData = try resolveURI(uri, baseFolder: baseFolder)
            } else {
                return nil
            }
            guard let nsImg = NSImage(data: imgData) else { return nil }
            imageCache[src] = nsImg
            return nsImg
        }

        var materialCache: [Int: SCNMaterial] = [:]
        func buildMaterial(index: Int?) throws -> SCNMaterial {
            guard let idx = index else {
                let fallback = SCNMaterial()
                fallback.lightingModel = .physicallyBased
                fallback.diffuse.contents = NSColor(srgbRed: 0.76, green: 0.77, blue: 0.79, alpha: 1)
                fallback.metalness.contents = NSNumber(value: 0.0)
                fallback.roughness.contents = NSNumber(value: 0.6)
                return fallback
            }
            if let cached = materialCache[idx] { return cached }
            let defs = doc.materials ?? []
            guard idx >= 0, idx < defs.count else {
                throw ChatMeshError.malformedAsset("glTF material \(idx) out of range.")
            }
            let def = defs[idx]
            let mat = SCNMaterial()
            mat.name = def.name
            mat.lightingModel = .physicallyBased
            mat.isDoubleSided = (def.doubleSided == true)

            if let pbr = def.pbrMetallicRoughness {
                if let tex = pbr.baseColorTexture, let img = try loadImage(textureIndex: tex.index) {
                    mat.diffuse.contents = img
                    mat.diffuse.wrapS = .repeat
                    mat.diffuse.wrapT = .repeat
                } else if let f = pbr.baseColorFactor, f.count >= 3 {
                    let a = f.count >= 4 ? f[3] : 1.0
                    mat.diffuse.contents = NSColor(
                        srgbRed: CGFloat(linearToSRGB(f[0])),
                        green: CGFloat(linearToSRGB(f[1])),
                        blue: CGFloat(linearToSRGB(f[2])),
                        alpha: CGFloat(min(max(a, 0), 1))
                    )
                } else {
                    mat.diffuse.contents = NSColor(srgbRed: 0.85, green: 0.85, blue: 0.85, alpha: 1)
                }
                let defaultMetal = pbr.metallicRoughnessTexture != nil ? 1.0 : 0.0
                let defaultRough = pbr.metallicRoughnessTexture != nil ? 1.0 : 0.55
                mat.metalness.contents = NSNumber(value: min(max(pbr.metallicFactor ?? defaultMetal, 0), 1))
                mat.roughness.contents = NSNumber(value: min(max(pbr.roughnessFactor ?? defaultRough, 0.04), 1))
            } else {
                mat.diffuse.contents = NSColor(srgbRed: 0.78, green: 0.78, blue: 0.80, alpha: 1)
                mat.metalness.contents = NSNumber(value: 0.0)
                mat.roughness.contents = NSNumber(value: 0.6)
            }

            if let nTex = def.normalTexture, let img = try loadImage(textureIndex: nTex.index) {
                mat.normal.contents = img
                mat.normal.wrapS = .repeat
                mat.normal.wrapT = .repeat
            }
            if let oTex = def.occlusionTexture, let img = try loadImage(textureIndex: oTex.index) {
                mat.ambientOcclusion.contents = img
                mat.ambientOcclusion.wrapS = .repeat
                mat.ambientOcclusion.wrapT = .repeat
            }
            if let eTex = def.emissiveTexture, let img = try loadImage(textureIndex: eTex.index) {
                mat.emission.contents = img
                mat.emission.wrapS = .repeat
                mat.emission.wrapT = .repeat
            } else if let ef = def.emissiveFactor, ef.count >= 3, (ef[0] > 0 || ef[1] > 0 || ef[2] > 0) {
                mat.emission.contents = NSColor(
                    srgbRed: CGFloat(linearToSRGB(ef[0])),
                    green: CGFloat(linearToSRGB(ef[1])),
                    blue: CGFloat(linearToSRGB(ef[2])),
                    alpha: 1
                )
            }
            if def.alphaMode?.uppercased() == "BLEND" {
                mat.transparencyMode = .aOne
                mat.writesToDepthBuffer = false
            }
            materialCache[idx] = mat
            return mat
        }

        func readFloats(accessorIndex: Int) throws -> (values: [Float], components: Int, count: Int) {
            guard accessorIndex >= 0, accessorIndex < accessors.count else {
                throw ChatMeshError.malformedAsset("glTF accessor \(accessorIndex) out of range.")
            }
            let acc = accessors[accessorIndex]
            guard acc.count >= 0, acc.count <= maxElementsPerAccessor,
                  let comps = typeComponentCount(acc.type),
                  let bpc = componentByteSize(acc.componentType) else {
                throw ChatMeshError.malformedAsset("Unsupported glTF accessor \(accessorIndex).")
            }
            let elemBytes = comps * bpc
            let normalized = acc.normalized ?? false
            var out = [Float](repeating: 0, count: acc.count * comps)

            if let bvIndex = acc.bufferView {
                let slice = try bufferSlice(viewIndex: bvIndex)
                let accOffset = acc.byteOffset ?? 0
                let stride = slice.stride ?? elemBytes
                guard accOffset >= 0, stride >= elemBytes else {
                    throw ChatMeshError.malformedAsset("Invalid stride/offset in glTF accessor \(accessorIndex).")
                }
                if acc.count > 0 {
                    let (span, over1) = (acc.count - 1).multipliedReportingOverflow(by: stride)
                    let (endRel, over2) = accOffset.addingReportingOverflow(span + elemBytes)
                    guard !over1, !over2, endRel <= slice.length else {
                        throw ChatMeshError.malformedAsset("glTF accessor \(accessorIndex) exceeds bufferView bounds.")
                    }
                    slice.data.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let start = slice.offset + accOffset
                        for i in 0..<acc.count {
                            let rowPtr = base.advanced(by: start + i * stride)
                            for c in 0..<comps {
                                out[i * comps + c] = decodeFloatComponent(rowPtr.advanced(by: c * bpc), type: acc.componentType, normalized: normalized)
                            }
                        }
                    }
                }
            }

            if let sparse = acc.sparse, sparse.count > 0 {
                guard sparse.count <= acc.count,
                      let idxBpc = componentByteSize(sparse.indices.componentType),
                      [5121, 5123, 5125].contains(sparse.indices.componentType) else {
                    throw ChatMeshError.malformedAsset("Invalid sparse accessor \(accessorIndex).")
                }
                let idxSlice = try bufferSlice(viewIndex: sparse.indices.bufferView)
                let valSlice = try bufferSlice(viewIndex: sparse.values.bufferView)
                let idxOff = sparse.indices.byteOffset ?? 0
                let valOff = sparse.values.byteOffset ?? 0
                guard idxOff >= 0, valOff >= 0,
                      idxOff + sparse.count * idxBpc <= idxSlice.length,
                      valOff + sparse.count * elemBytes <= valSlice.length else {
                    throw ChatMeshError.malformedAsset("Sparse accessor \(accessorIndex) exceeds bufferView bounds.")
                }
                let targets: [Int] = idxSlice.data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return [] }
                    return (0..<sparse.count).map { k in
                        Int(decodeUnsignedComponent(base.advanced(by: idxSlice.offset + idxOff + k * idxBpc), type: sparse.indices.componentType))
                    }
                }
                for (k, target) in targets.enumerated() {
                    guard target >= 0, target < acc.count else {
                        throw ChatMeshError.malformedAsset("Sparse index out of range in accessor \(accessorIndex).")
                    }
                    valSlice.data.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let rowPtr = base.advanced(by: valSlice.offset + valOff + k * elemBytes)
                        for c in 0..<comps {
                            out[target * comps + c] = decodeFloatComponent(rowPtr.advanced(by: c * bpc), type: acc.componentType, normalized: normalized)
                        }
                    }
                }
            }
            return (out, comps, acc.count)
        }

        func readIndices(accessorIndex: Int) throws -> [UInt32] {
            guard accessorIndex >= 0, accessorIndex < accessors.count else {
                throw ChatMeshError.malformedAsset("glTF index accessor \(accessorIndex) out of range.")
            }
            let acc = accessors[accessorIndex]
            guard acc.type == "SCALAR", acc.count >= 0, acc.count <= maxElementsPerAccessor * 3,
                  [5121, 5123, 5125].contains(acc.componentType),
                  let bpc = componentByteSize(acc.componentType) else {
                throw ChatMeshError.malformedAsset("Unsupported glTF index accessor \(accessorIndex).")
            }
            var out = [UInt32](repeating: 0, count: acc.count)
            if let bvIndex = acc.bufferView {
                let slice = try bufferSlice(viewIndex: bvIndex)
                let accOffset = acc.byteOffset ?? 0
                let stride = slice.stride ?? bpc
                guard accOffset >= 0, stride >= bpc else {
                    throw ChatMeshError.malformedAsset("Invalid index stride/offset in accessor \(accessorIndex).")
                }
                if acc.count > 0 {
                    let (span, over1) = (acc.count - 1).multipliedReportingOverflow(by: stride)
                    let (endRel, over2) = accOffset.addingReportingOverflow(span + bpc)
                    guard !over1, !over2, endRel <= slice.length else {
                        throw ChatMeshError.malformedAsset("glTF index accessor \(accessorIndex) exceeds bufferView bounds.")
                    }
                    slice.data.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let start = slice.offset + accOffset
                        for i in 0..<acc.count {
                            out[i] = decodeUnsignedComponent(base.advanced(by: start + i * stride), type: acc.componentType)
                        }
                    }
                }
            }
            return out
        }

        let meshDefs = doc.meshes ?? []
        var geometryCache: [Int: SCNGeometry] = [:]

        func buildGeometry(meshIndex: Int) throws -> SCNGeometry {
            if let cached = geometryCache[meshIndex] { return cached }
            guard meshIndex >= 0, meshIndex < meshDefs.count else {
                throw ChatMeshError.malformedAsset("glTF mesh \(meshIndex) out of range.")
            }
            let meshDef = meshDefs[meshIndex]
            guard !meshDef.primitives.isEmpty else {
                throw ChatMeshError.emptyGeometry
            }

            struct DecodedPrim {
                var positions: [Float]
                var normals: [Float]?
                var texcoords: [Float]?
                var colors: ([Float], Int)?
                var vertexCount: Int
                var indices: [UInt32]
                var mode: Int
                var material: SCNMaterial
            }

            var decodedPrims: [DecodedPrim] = []
            for prim in meshDef.primitives {
                guard let posAcc = prim.attributes["POSITION"] else {
                    throw ChatMeshError.malformedAsset("glTF primitive missing POSITION attribute.")
                }
                let pos = try readFloats(accessorIndex: posAcc)
                guard pos.components == 3, pos.count > 0 else {
                    throw ChatMeshError.malformedAsset("glTF POSITION accessor must be non-empty VEC3.")
                }
                let vCount = pos.count

                var normValues: [Float]?
                if let normAcc = prim.attributes["NORMAL"] {
                    let n = try readFloats(accessorIndex: normAcc)
                    guard n.components == 3, n.count == vCount else {
                        throw ChatMeshError.malformedAsset("glTF NORMAL accessor count/type mismatch.")
                    }
                    normValues = n.values
                }

                var uvValues: [Float]?
                if let uvAcc = prim.attributes["TEXCOORD_0"] {
                    let uv = try readFloats(accessorIndex: uvAcc)
                    guard uv.components == 2, uv.count == vCount else {
                        throw ChatMeshError.malformedAsset("glTF TEXCOORD_0 accessor count/type mismatch.")
                    }
                    uvValues = uv.values
                }

                var colorData: ([Float], Int)?
                if let colAcc = prim.attributes["COLOR_0"] {
                    let col = try readFloats(accessorIndex: colAcc)
                    if (col.components == 3 || col.components == 4), col.count == vCount {
                        colorData = (col.values, col.components)
                    }
                }

                let rawIndices: [UInt32]
                if let idxAcc = prim.indices {
                    rawIndices = try readIndices(accessorIndex: idxAcc)
                } else {
                    rawIndices = (0..<UInt32(vCount)).map { $0 }
                }
                if rawIndices.contains(where: { Int($0) >= vCount }) {
                    throw ChatMeshError.malformedAsset("glTF primitive index out of vertex bounds.")
                }
                let mat = try buildMaterial(index: prim.material)
                decodedPrims.append(DecodedPrim(
                    positions: pos.values, normals: normValues, texcoords: uvValues,
                    colors: colorData, vertexCount: vCount, indices: rawIndices,
                    mode: prim.mode ?? 4, material: mat
                ))
            }

            let allHaveNormals = decodedPrims.allSatisfy { $0.normals != nil }
            let anyHaveNormals = decodedPrims.contains { $0.normals != nil }
            let anyHaveUVs = decodedPrims.contains { $0.texcoords != nil }
            let allHaveColors4 = decodedPrims.allSatisfy { $0.colors != nil }

            var allPos: [Float] = []
            var allNorm: [Float] = []
            var allUV: [Float] = []
            var allCol: [Float] = []
            var elements: [SCNGeometryElement] = []
            var materials: [SCNMaterial] = []

            for prim in decodedPrims {
                let baseVertex = UInt32(allPos.count / 3)
                let (nextVertTotal, over) = Int(baseVertex).addingReportingOverflow(prim.vertexCount)
                guard !over, nextVertTotal <= Int(UInt32.max) else {
                    throw ChatMeshError.malformedAsset("glTF mesh exceeds vertex limit.")
                }
                allPos.append(contentsOf: prim.positions)
                if allHaveNormals || anyHaveNormals {
                    if let n = prim.normals { allNorm.append(contentsOf: n) }
                    else {
                        for _ in 0..<prim.vertexCount { allNorm.append(contentsOf: [0, 0, 1]) }
                    }
                }
                if anyHaveUVs {
                    if let uv = prim.texcoords { allUV.append(contentsOf: uv) }
                    else { allUV.append(contentsOf: [Float](repeating: 0, count: prim.vertexCount * 2)) }
                }
                if allHaveColors4, let (cVals, cComps) = prim.colors {
                    if cComps == 4 { allCol.append(contentsOf: cVals) }
                    else {
                        for i in 0..<prim.vertexCount {
                            allCol.append(contentsOf: [cVals[i * 3], cVals[i * 3 + 1], cVals[i * 3 + 2], 1.0])
                        }
                    }
                }

                let shifted = prim.indices.map { $0 + baseVertex }
                let element: SCNGeometryElement?
                switch prim.mode {
                case 4: // TRIANGLES
                    let triCount = shifted.count / 3
                    if triCount > 0 {
                        let trimmed = Array(shifted.prefix(triCount * 3))
                        let data = trimmed.withUnsafeBufferPointer { Data(buffer: $0) }
                        element = SCNGeometryElement(data: data, primitiveType: .triangles, primitiveCount: triCount, bytesPerIndex: 4)
                    } else { element = nil }
                case 5: // TRIANGLE_STRIP
                    if shifted.count >= 3 {
                        var unrolled: [UInt32] = []
                        unrolled.reserveCapacity((shifted.count - 2) * 3)
                        for p in 0..<(shifted.count - 2) {
                            if p.isMultiple(of: 2) { unrolled.append(contentsOf: [shifted[p], shifted[p + 1], shifted[p + 2]]) }
                            else { unrolled.append(contentsOf: [shifted[p + 1], shifted[p], shifted[p + 2]]) }
                        }
                        let data = unrolled.withUnsafeBufferPointer { Data(buffer: $0) }
                        element = SCNGeometryElement(data: data, primitiveType: .triangles, primitiveCount: unrolled.count / 3, bytesPerIndex: 4)
                    } else { element = nil }
                case 6: // TRIANGLE_FAN
                    if shifted.count >= 3 {
                        var unrolled: [UInt32] = []
                        unrolled.reserveCapacity((shifted.count - 2) * 3)
                        for k in 1..<(shifted.count - 1) {
                            unrolled.append(contentsOf: [shifted[0], shifted[k], shifted[k + 1]])
                        }
                        let data = unrolled.withUnsafeBufferPointer { Data(buffer: $0) }
                        element = SCNGeometryElement(data: data, primitiveType: .triangles, primitiveCount: unrolled.count / 3, bytesPerIndex: 4)
                    } else { element = nil }
                case 1: // LINES
                    let segCount = shifted.count / 2
                    if segCount > 0 {
                        let data = Array(shifted.prefix(segCount * 2)).withUnsafeBufferPointer { Data(buffer: $0) }
                        element = SCNGeometryElement(data: data, primitiveType: .line, primitiveCount: segCount, bytesPerIndex: 4)
                    } else { element = nil }
                case 0: // POINTS
                    if !shifted.isEmpty {
                        let data = shifted.withUnsafeBufferPointer { Data(buffer: $0) }
                        element = SCNGeometryElement(data: data, primitiveType: .point, primitiveCount: shifted.count, bytesPerIndex: 4)
                    } else { element = nil }
                default:
                    throw ChatMeshError.malformedAsset("Unsupported glTF primitive mode \(prim.mode).")
                }
                if let element {
                    elements.append(element)
                    materials.append(prim.material)
                }
            }

            guard !elements.isEmpty else { throw ChatMeshError.emptyGeometry }
            let totalVerts = allPos.count / 3
            var sources: [SCNGeometrySource] = [
                SCNGeometrySource(
                    data: allPos.withUnsafeBufferPointer { Data(buffer: $0) },
                    semantic: .vertex, vectorCount: totalVerts, usesFloatComponents: true,
                    componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12
                )
            ]
            if !allNorm.isEmpty {
                sources.append(SCNGeometrySource(
                    data: allNorm.withUnsafeBufferPointer { Data(buffer: $0) },
                    semantic: .normal, vectorCount: totalVerts, usesFloatComponents: true,
                    componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12
                ))
            }
            if !allUV.isEmpty {
                sources.append(SCNGeometrySource(
                    data: allUV.withUnsafeBufferPointer { Data(buffer: $0) },
                    semantic: .texcoord, vectorCount: totalVerts, usesFloatComponents: true,
                    componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8
                ))
            }
            if !allCol.isEmpty {
                sources.append(SCNGeometrySource(
                    data: allCol.withUnsafeBufferPointer { Data(buffer: $0) },
                    semantic: .color, vectorCount: totalVerts, usesFloatComponents: true,
                    componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16
                ))
            }

            let geom = SCNGeometry(sources: sources, elements: elements)
            geom.name = meshDef.name
            geom.materials = materials
            geometryCache[meshIndex] = geom
            return geom
        }

        let scene = SCNScene()
        let nodeDefs = doc.nodes ?? []
        let rootIndices: [Int]
        if let scenes = doc.scenes, !scenes.isEmpty {
            let activeIdx = doc.scene ?? 0
            guard activeIdx >= 0, activeIdx < scenes.count else {
                throw ChatMeshError.malformedAsset("glTF default scene \(activeIdx) out of range.")
            }
            rootIndices = scenes[activeIdx].nodes ?? []
        } else if !nodeDefs.isEmpty {
            var referenced = Set<Int>()
            for n in nodeDefs { for c in n.children ?? [] { referenced.insert(c) } }
            rootIndices = nodeDefs.indices.filter { !referenced.contains($0) }
        } else if !meshDefs.isEmpty {
            for idx in meshDefs.indices {
                let node = SCNNode(geometry: try buildGeometry(meshIndex: idx))
                scene.rootNode.addChildNode(node)
            }
            return scene
        } else {
            throw ChatMeshError.emptyGeometry
        }

        var instantiatedNodes = 0
        func buildNode(_ index: Int, ancestors: Set<Int>) throws -> SCNNode {
            guard index >= 0, index < nodeDefs.count else {
                throw ChatMeshError.malformedAsset("glTF node \(index) out of range.")
            }
            guard !ancestors.contains(index) else {
                throw ChatMeshError.malformedAsset("Cyclic glTF node hierarchy.")
            }
            instantiatedNodes += 1
            guard instantiatedNodes <= 100_000 else {
                throw ChatMeshError.malformedAsset("glTF node hierarchy exceeds 100,000 instances.")
            }
            let def = nodeDefs[index]
            let node = SCNNode()
            node.name = def.name
            if let m = def.matrix, m.count == 16 {
                node.simdTransform = simd_float4x4(columns: (
                    SIMD4<Float>(Float(m[0]), Float(m[1]), Float(m[2]), Float(m[3])),
                    SIMD4<Float>(Float(m[4]), Float(m[5]), Float(m[6]), Float(m[7])),
                    SIMD4<Float>(Float(m[8]), Float(m[9]), Float(m[10]), Float(m[11])),
                    SIMD4<Float>(Float(m[12]), Float(m[13]), Float(m[14]), Float(m[15]))
                ))
            } else {
                if let t = def.translation, t.count == 3 {
                    node.simdPosition = SIMD3<Float>(Float(t[0]), Float(t[1]), Float(t[2]))
                }
                if let r = def.rotation, r.count == 4 {
                    let q = simd_quatf(ix: Float(r[0]), iy: Float(r[1]), iz: Float(r[2]), r: Float(r[3]))
                    if q.length > 1e-6 { node.simdOrientation = q.normalized }
                }
                if let s = def.scale, s.count == 3 {
                    node.simdScale = SIMD3<Float>(Float(s[0]), Float(s[1]), Float(s[2]))
                }
            }
            if let meshIdx = def.mesh {
                node.geometry = try buildGeometry(meshIndex: meshIdx)
            }
            var nextAncestors = ancestors
            nextAncestors.insert(index)
            for childIdx in def.children ?? [] {
                node.addChildNode(try buildNode(childIdx, ancestors: nextAncestors))
            }
            return node
        }

        for rootIdx in rootIndices {
            scene.rootNode.addChildNode(try buildNode(rootIdx, ancestors: []))
        }
        return scene
    }

    private static func resolveURI(_ uri: String, baseFolder: URL) throws -> Data {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("data:") {
            guard let comma = trimmed.firstIndex(of: ",") else {
                throw ChatMeshError.malformedAsset("Malformed data URI in glTF.")
            }
            let meta = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)..<comma]).lowercased()
            let payload = String(trimmed[trimmed.index(after: comma)...])
            if meta.contains(";base64") {
                guard let decoded = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]) else {
                    throw ChatMeshError.malformedAsset("Invalid base64 data URI in glTF.")
                }
                guard Int64(decoded.count) <= ChatMeshLoader.maxAssetBytes else {
                    throw ChatMeshError.fileTooLarge(Int64(decoded.count))
                }
                return decoded
            } else {
                let text = payload.removingPercentEncoding ?? payload
                let data = Data(text.utf8)
                guard Int64(data.count) <= ChatMeshLoader.maxAssetBytes else {
                    throw ChatMeshError.fileTooLarge(Int64(data.count))
                }
                return data
            }
        }

        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://") || trimmed.contains("\\") {
            throw ChatMeshError.unsafeExternalReference(trimmed)
        }
        let decodedRel = (URL(string: trimmed)?.path).flatMap { $0.isEmpty ? nil : $0 } ?? (trimmed.removingPercentEncoding ?? trimmed)
        if decodedRel.hasPrefix("/") || decodedRel.hasPrefix("~") {
            throw ChatMeshError.unsafeExternalReference(trimmed)
        }
        let parts = decodedRel.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains("..") {
            throw ChatMeshError.unsafeExternalReference(trimmed)
        }
        let candidate = baseFolder.appendingPathComponent(decodedRel).resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = baseFolder.path.hasSuffix("/") ? baseFolder.path : baseFolder.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else {
            throw ChatMeshError.unsafeExternalReference(trimmed)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ChatMeshError.missingFile(candidate.lastPathComponent)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: candidate.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size <= ChatMeshLoader.maxAssetBytes else {
            throw ChatMeshError.fileTooLarge(size)
        }
        return try Data(contentsOf: candidate, options: [.mappedIfSafe])
    }

    private static func readU32(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }

    private static func componentByteSize(_ type: Int) -> Int? {
        switch type {
        case 5120, 5121: return 1
        case 5122, 5123: return 2
        case 5125, 5126: return 4
        default: return nil
        }
    }

    private static func typeComponentCount(_ type: String) -> Int? {
        switch type {
        case "SCALAR": return 1
        case "VEC2": return 2
        case "VEC3": return 3
        case "VEC4", "MAT2": return 4
        case "MAT3": return 9
        case "MAT4": return 16
        default: return nil
        }
    }

    private static func decodeUnsignedComponent(_ ptr: UnsafeRawPointer, type: Int) -> UInt32 {
        switch type {
        case 5121:
            var v: UInt8 = 0; memcpy(&v, ptr, 1); return UInt32(v)
        case 5123:
            var v: UInt16 = 0; memcpy(&v, ptr, 2); return UInt32(UInt16(littleEndian: v))
        case 5125:
            var v: UInt32 = 0; memcpy(&v, ptr, 4); return UInt32(littleEndian: v)
        default:
            return 0
        }
    }

    private static func decodeFloatComponent(_ ptr: UnsafeRawPointer, type: Int, normalized: Bool) -> Float {
        switch type {
        case 5126:
            var bits: UInt32 = 0; memcpy(&bits, ptr, 4)
            return Float(bitPattern: UInt32(littleEndian: bits))
        case 5120:
            var v: Int8 = 0; memcpy(&v, ptr, 1)
            return normalized ? max(Float(v) / 127.0, -1.0) : Float(v)
        case 5121:
            var v: UInt8 = 0; memcpy(&v, ptr, 1)
            return normalized ? Float(v) / 255.0 : Float(v)
        case 5122:
            var raw: UInt16 = 0; memcpy(&raw, ptr, 2)
            let v = Int16(bitPattern: UInt16(littleEndian: raw))
            return normalized ? max(Float(v) / 32767.0, -1.0) : Float(v)
        case 5123:
            var raw: UInt16 = 0; memcpy(&raw, ptr, 2)
            let v = UInt16(littleEndian: raw)
            return normalized ? Float(v) / 65535.0 : Float(v)
        case 5125:
            var raw: UInt32 = 0; memcpy(&raw, ptr, 4)
            let v = UInt32(littleEndian: raw)
            return normalized ? Float(Double(v) / 4294967295.0) : Float(v)
        default:
            return 0
        }
    }

    private static func linearToSRGB(_ linear: Double) -> Double {
        let c = min(max(linear, 0), 1)
        return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055
    }
}

/// Native XML Collada (.dae 1.4 / 1.5) fallback loader when SceneKit's XPC converter
/// declines uncompiled Collada XML. Disables external entity resolution.
enum ChatColladaLoader {
    private struct FloatSource {
        var values: [Float]
        var stride: Int
    }

    static func load(url: URL) throws -> SCNScene {
        let raw = try Data(contentsOf: url, options: [.mappedIfSafe])
        let doc: XMLDocument
        do {
            doc = try XMLDocument(data: raw, options: [.nodeLoadExternalEntitiesNever])
        } catch {
            throw ChatMeshError.malformedAsset("Invalid Collada XML (\(error.localizedDescription)).")
        }
        guard let root = doc.rootElement(), (root.localName ?? root.name)?.uppercased() == "COLLADA" else {
            throw ChatMeshError.malformedAsset("Missing <COLLADA> root element.")
        }

        var zUp = false
        var meterScale: Float = 1.0
        if let asset = children(root, named: "asset").first {
            if let axisText = children(asset, named: "up_axis").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
               axisText == "Z_UP" {
                zUp = true
            }
            if let unitEl = children(asset, named: "unit").first,
               let meterStr = attr(unitEl, "meter"),
               let m = Float(meterStr), m.isFinite, m > 0 {
                meterScale = m
            }
        }

        var geometries: [String: SCNGeometry] = [:]
        var orderedGeometries: [SCNGeometry] = []
        for libGeom in children(root, named: "library_geometries") {
            for geomEl in children(libGeom, named: "geometry") {
                guard let meshEl = children(geomEl, named: "mesh").first,
                      let scnGeom = try parseMesh(meshEl, name: attr(geomEl, "name")) else { continue }
                if let gid = attr(geomEl, "id"), !gid.isEmpty {
                    geometries[gid] = scnGeom
                }
                orderedGeometries.append(scnGeom)
            }
        }
        guard !orderedGeometries.isEmpty else { throw ChatMeshError.emptyGeometry }

        let scene = SCNScene()
        let container = SCNNode()
        if zUp {
            container.simdOrientation = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))
        }
        if abs(meterScale - 1.0) > 1e-6 {
            container.simdScale = SIMD3<Float>(repeating: meterScale)
        }

        var addedNodes = 0
        for libScenes in children(root, named: "library_visual_scenes") {
            for vScene in children(libScenes, named: "visual_scene") {
                for nodeEl in children(vScene, named: "node") {
                    container.addChildNode(parseNode(nodeEl, geometries: geometries, depth: 0))
                    addedNodes += 1
                }
            }
        }
        if addedNodes == 0 {
            for geom in orderedGeometries {
                container.addChildNode(SCNNode(geometry: geom))
            }
        }
        scene.rootNode.addChildNode(container)
        return scene
    }

    private static func parseMesh(_ meshEl: XMLElement, name: String?) throws -> SCNGeometry? {
        var sources: [String: FloatSource] = [:]
        for srcEl in children(meshEl, named: "source") {
            guard let sid = attr(srcEl, "id"),
                  let floatEl = children(srcEl, named: "float_array").first,
                  let text = floatEl.stringValue else { continue }
            let floats = parseFloats(text)
            var stride = 3
            if let tech = children(srcEl, named: "technique_common").first,
               let acc = children(tech, named: "accessor").first,
               let sText = attr(acc, "stride"), let s = Int(sText), s > 0 {
                stride = s
            }
            sources[sid] = FloatSource(values: floats, stride: stride)
        }

        var vertexMap: [String: [String: String]] = [:]
        for vertEl in children(meshEl, named: "vertices") {
            guard let vid = attr(vertEl, "id") else { continue }
            var semMap: [String: String] = [:]
            for inp in children(vertEl, named: "input") {
                if let sem = attr(inp, "semantic")?.uppercased(),
                   let src = stripHash(attr(inp, "source")) {
                    semMap[sem] = src
                }
            }
            vertexMap[vid] = semMap
        }

        var outPos: [Float] = []
        var outNorm: [Float] = []
        var outUV: [Float] = []
        var outIndices: [UInt32] = []
        var sawAllNormals = true
        var sawAnyNormals = false
        var sawAnyUVs = false
        var primGroups = 0

        for tag in ["triangles", "polylist", "polygons"] {
            for primEl in children(meshEl, named: tag) {
                var posSrcID: String?
                var posOffset = 0
                var normSrcID: String?
                var normOffset = 0
                var uvSrcID: String?
                var uvOffset = 0
                var maxOffset = 0

                for inp in children(primEl, named: "input") {
                    guard let sem = attr(inp, "semantic")?.uppercased(),
                          let srcRef = stripHash(attr(inp, "source")) else { continue }
                    let off = attr(inp, "offset").flatMap(Int.init) ?? 0
                    maxOffset = max(maxOffset, off)
                    switch sem {
                    case "VERTEX":
                        if let vInputs = vertexMap[srcRef] {
                            if let p = vInputs["POSITION"] { posSrcID = p; posOffset = off }
                            if let n = vInputs["NORMAL"], normSrcID == nil { normSrcID = n; normOffset = off }
                            if let t = vInputs["TEXCOORD"], uvSrcID == nil { uvSrcID = t; uvOffset = off }
                        }
                    case "POSITION":
                        posSrcID = srcRef; posOffset = off
                    case "NORMAL":
                        normSrcID = srcRef; normOffset = off
                    case "TEXCOORD":
                        if uvSrcID == nil { uvSrcID = srcRef; uvOffset = off }
                    default:
                        break
                    }
                }

                guard let pID = posSrcID, let posSrc = sources[pID], posSrc.stride >= 3 else { continue }
                let indexStep = maxOffset + 1
                let normSrc = normSrcID.flatMap { sources[$0] }.flatMap { $0.stride >= 3 ? $0 : nil }
                let uvSrc = uvSrcID.flatMap { sources[$0] }.flatMap { $0.stride >= 2 ? $0 : nil }
                primGroups += 1
                if normSrc != nil { sawAnyNormals = true } else { sawAllNormals = false }
                if uvSrc != nil { sawAnyUVs = true }

                func emitCorner(_ tupleSlice: ArraySlice<Int>) -> UInt32? {
                    guard tupleSlice.count >= indexStep else { return nil }
                    let base = tupleSlice.startIndex
                    let pIdx = tupleSlice[base + posOffset]
                    let pStart = pIdx * posSrc.stride
                    guard pIdx >= 0, pStart + 3 <= posSrc.values.count else { return nil }
                    let nextVert = outPos.count / 3
                    guard nextVert < 5_000_000 else { return nil }
                    outPos.append(contentsOf: [posSrc.values[pStart], posSrc.values[pStart + 1], posSrc.values[pStart + 2]])

                    if let ns = normSrc {
                        let nIdx = tupleSlice[base + normOffset]
                        let nStart = nIdx * ns.stride
                        if nIdx >= 0, nStart + 3 <= ns.values.count {
                            outNorm.append(contentsOf: [ns.values[nStart], ns.values[nStart + 1], ns.values[nStart + 2]])
                        } else {
                            outNorm.append(contentsOf: [0, 0, 1])
                        }
                    } else {
                        outNorm.append(contentsOf: [0, 0, 1])
                    }

                    if let us = uvSrc {
                        let uIdx = tupleSlice[base + uvOffset]
                        let uStart = uIdx * us.stride
                        if uIdx >= 0, uStart + 2 <= us.values.count {
                            outUV.append(contentsOf: [us.values[uStart], us.values[uStart + 1]])
                        } else {
                            outUV.append(contentsOf: [0, 0])
                        }
                    } else {
                        outUV.append(contentsOf: [0, 0])
                    }
                    return UInt32(nextVert)
                }

                if tag == "triangles" {
                    guard let pText = children(primEl, named: "p").first?.stringValue else { continue }
                    let ints = parseInts(pText)
                    let triTuples = ints.count / (3 * indexStep)
                    for t in 0..<triTuples {
                        let s0 = t * 3 * indexStep
                        if let c0 = emitCorner(ints[s0..<(s0 + indexStep)]),
                           let c1 = emitCorner(ints[(s0 + indexStep)..<(s0 + 2 * indexStep)]),
                           let c2 = emitCorner(ints[(s0 + 2 * indexStep)..<(s0 + 3 * indexStep)]) {
                            outIndices.append(contentsOf: [c0, c1, c2])
                        }
                    }
                } else if tag == "polylist" {
                    guard let vcText = children(primEl, named: "vcount").first?.stringValue,
                          let pText = children(primEl, named: "p").first?.stringValue else { continue }
                    let vcounts = parseInts(vcText)
                    let ints = parseInts(pText)
                    var cursor = 0
                    for vc in vcounts {
                        guard vc >= 3, cursor + vc * indexStep <= ints.count else {
                            cursor += max(0, vc * indexStep)
                            continue
                        }
                        var corners: [UInt32] = []
                        corners.reserveCapacity(vc)
                        for k in 0..<vc {
                            let s = cursor + k * indexStep
                            if let c = emitCorner(ints[s..<(s + indexStep)]) { corners.append(c) }
                        }
                        if corners.count == vc {
                            for k in 1..<(vc - 1) {
                                outIndices.append(contentsOf: [corners[0], corners[k], corners[k + 1]])
                            }
                        }
                        cursor += vc * indexStep
                    }
                } else {
                    for pEl in children(primEl, named: "p") {
                        guard let pText = pEl.stringValue else { continue }
                        let ints = parseInts(pText)
                        let vc = ints.count / indexStep
                        guard vc >= 3 else { continue }
                        var corners: [UInt32] = []
                        for k in 0..<vc {
                            let s = k * indexStep
                            if let c = emitCorner(ints[s..<(s + indexStep)]) { corners.append(c) }
                        }
                        if corners.count == vc {
                            for k in 1..<(vc - 1) {
                                outIndices.append(contentsOf: [corners[0], corners[k], corners[k + 1]])
                            }
                        }
                    }
                }
            }
        }

        let vCount = outPos.count / 3
        let triCount = outIndices.count / 3
        guard primGroups > 0, vCount > 0, triCount > 0 else { return nil }

        var geomSources: [SCNGeometrySource] = [
            SCNGeometrySource(
                data: outPos.withUnsafeBufferPointer { Data(buffer: $0) },
                semantic: .vertex, vectorCount: vCount, usesFloatComponents: true,
                componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12
            )
        ]
        if sawAnyNormals && sawAllNormals {
            geomSources.append(SCNGeometrySource(
                data: outNorm.withUnsafeBufferPointer { Data(buffer: $0) },
                semantic: .normal, vectorCount: vCount, usesFloatComponents: true,
                componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12
            ))
        }
        if sawAnyUVs {
            geomSources.append(SCNGeometrySource(
                data: outUV.withUnsafeBufferPointer { Data(buffer: $0) },
                semantic: .texcoord, vectorCount: vCount, usesFloatComponents: true,
                componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8
            ))
        }

        let elem = SCNGeometryElement(
            data: outIndices.withUnsafeBufferPointer { Data(buffer: $0) },
            primitiveType: .triangles, primitiveCount: triCount, bytesPerIndex: 4
        )
        let geom = SCNGeometry(sources: geomSources, elements: [elem])
        geom.name = name
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = NSColor(srgbRed: 0.78, green: 0.79, blue: 0.82, alpha: 1)
        mat.roughness.contents = NSNumber(value: 0.58)
        mat.metalness.contents = NSNumber(value: 0.05)
        geom.materials = [mat]
        return geom
    }

    private static func parseNode(_ nodeEl: XMLElement, geometries: [String: SCNGeometry], depth: Int) -> SCNNode {
        let node = SCNNode()
        node.name = attr(nodeEl, "name") ?? attr(nodeEl, "id")
        guard depth < 128 else { return node }

        var transform = matrix_identity_float4x4
        for child in (nodeEl.children ?? []).compactMap({ $0 as? XMLElement }) {
            let tag = child.localName ?? child.name ?? ""
            switch tag {
            case "matrix":
                let m = parseFloats(child.stringValue ?? "")
                if m.count == 16 {
                    // Collada matrices are row-major.
                    let mat = simd_float4x4(rows: [
                        SIMD4<Float>(m[0], m[1], m[2], m[3]),
                        SIMD4<Float>(m[4], m[5], m[6], m[7]),
                        SIMD4<Float>(m[8], m[9], m[10], m[11]),
                        SIMD4<Float>(m[12], m[13], m[14], m[15])
                    ])
                    transform = transform * mat
                }
            case "translate":
                let t = parseFloats(child.stringValue ?? "")
                if t.count >= 3 {
                    var mat = matrix_identity_float4x4
                    mat.columns.3 = SIMD4<Float>(t[0], t[1], t[2], 1)
                    transform = transform * mat
                }
            case "scale":
                let s = parseFloats(child.stringValue ?? "")
                if s.count >= 3 {
                    transform = transform * simd_float4x4(diagonal: SIMD4<Float>(s[0], s[1], s[2], 1))
                }
            case "rotate":
                let r = parseFloats(child.stringValue ?? "")
                if r.count >= 4 {
                    let axis = SIMD3<Float>(r[0], r[1], r[2])
                    if simd_length(axis) > 1e-6 {
                        let q = simd_quatf(angle: r[3] * .pi / 180.0, axis: simd_normalize(axis))
                        transform = transform * simd_float4x4(q)
                    }
                }
            default:
                break
            }
        }
        node.simdTransform = transform

        let instances = children(nodeEl, named: "instance_geometry").compactMap { stripHash(attr($0, "url")).flatMap { geometries[$0] } }
        if instances.count == 1 {
            node.geometry = instances[0]
        } else {
            for geom in instances { node.addChildNode(SCNNode(geometry: geom)) }
        }
        for childNodeEl in children(nodeEl, named: "node") {
            node.addChildNode(parseNode(childNodeEl, geometries: geometries, depth: depth + 1))
        }
        return node
    }

    private static func children(_ parent: XMLElement, named tag: String) -> [XMLElement] {
        (parent.children ?? []).compactMap { $0 as? XMLElement }.filter { ($0.localName ?? $0.name) == tag }
    }

    private static func attr(_ el: XMLElement, _ name: String) -> String? {
        el.attribute(forName: name)?.stringValue
    }

    private static func stripHash(_ ref: String?) -> String? {
        guard let r = ref?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty else { return nil }
        return r.hasPrefix("#") ? String(r.dropFirst()) : r
    }

    private static func parseFloats(_ text: String) -> [Float] {
        text.split(whereSeparator: { $0.isWhitespace }).compactMap { Float($0) }
    }

    private static func parseInts(_ text: String) -> [Int] {
        text.split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
    }
}

enum ChatMeshInspectionMode: Int, CaseIterable {
    case lit = 0
    case clay = 1
    case normals = 2
    case uvChecker = 3

    var label: String {
        switch self {
        case .lit: return "Lit"
        case .clay: return "Clay"
        case .normals: return "Normals"
        case .uvChecker: return "UV Checker"
        }
    }
}

enum ChatMeshCameraPreset: Int, CaseIterable {
    case iso = 0
    case front = 1
    case right = 2
    case top = 3

    var label: String {
        switch self {
        case .iso: return "Iso"
        case .front: return "Front"
        case .right: return "Right"
        case .top: return "Top"
        }
    }
}

enum ChatMeshHUDFormatter {
    static func format(stats: ChatMeshStats) -> (countsLine: String, topologyLine: String, hasWarnings: Bool) {
        let bytes = ByteCountFormatter.string(fromByteCount: stats.fileBytes, countStyle: .file)
        let meshText = stats.meshCount == 1 ? "1 mesh" : "\(stats.meshCount) meshes"
        let primExtra = stats.primitiveCount > stats.meshCount ? " (\(stats.primitiveCount) prims)" : ""
        let triText = "\(stats.triangleCount.formatted()) \(stats.triangleCount == 1 ? "tri" : "tris")"
        let uniqueExtra = (stats.uniquePositions > 0 && stats.uniquePositions != stats.vertexCount)
            ? " (\(stats.uniquePositions.formatted()) unique)" : ""
        let vertText = "\(stats.vertexCount.formatted()) \(stats.vertexCount == 1 ? "vert" : "verts")\(uniqueExtra)"
        let matText = "\(stats.materialCount) \(stats.materialCount == 1 ? "mat" : "mats")"
        let normText = stats.hasNormals ? "Normals ✓" : "Normals —"
        let uvText = stats.hasTexcoords ? "UVs ✓" : "UVs —"
        let countsLine = "\(stats.format) · \(bytes) · \(meshText)\(primExtra) · \(triText) · \(vertText) · \(matText) · \(normText) · \(uvText)"

        let ext = stats.extent
        let sizeText = String(format: "Size %.3g × %.3g × %.3g (diag %.3g)", ext.x, ext.y, ext.z, stats.diagonal)
        let boundsText = String(
            format: "[%.3g, %.3g, %.3g]…[%.3g, %.3g, %.3g]",
            stats.boundsMin.x, stats.boundsMin.y, stats.boundsMin.z,
            stats.boundsMax.x, stats.boundsMax.y, stats.boundsMax.z
        )

        let topoSummary: String
        if !stats.topologyExact {
            topoSummary = "Topology audit skipped (>\(ChatMeshStats.maxTopologyTriangles.formatted()) tris)"
        } else if stats.triangleCount == 0 {
            topoSummary = "Point/line geometry (0 tris)"
        } else if stats.isWatertight && stats.degenerateTriangles == 0 {
            let shellWord = stats.shells == 1 ? "1 shell" : "\(stats.shells) shells"
            topoSummary = "Watertight · \(shellWord)"
        } else {
            var parts: [String] = [stats.shells == 1 ? "1 shell" : "\(stats.shells) shells"]
            if stats.openBoundaryEdges > 0 {
                parts.append("\(stats.openBoundaryEdges) open \(stats.openBoundaryEdges == 1 ? "edge" : "edges")")
            }
            if stats.nonManifoldEdges > 0 {
                parts.append("\(stats.nonManifoldEdges) non-manifold")
            }
            if stats.windingMismatches > 0 {
                parts.append("\(stats.windingMismatches) winding")
            }
            if stats.degenerateTriangles > 0 {
                parts.append("\(stats.degenerateTriangles) degenerate")
            }
            topoSummary = parts.joined(separator: " · ")
        }

        let warnings = stats.nonManifoldEdges > 0 || stats.windingMismatches > 0 || stats.degenerateTriangles > 0
        return (countsLine, "\(sizeText) · Bounds \(boundsText) · \(topoSummary)", warnings)
    }
}

enum ChatMeshDiagnostics {
    static let uvCheckerImage: NSImage = {
        let width = 512, height = 512, cells = 16
        let cellSize = width / cells
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32
        ), let ptr = rep.bitmapData else {
            return NSImage(size: NSSize(width: width, height: height))
        }
        for y in 0..<height {
            let cy = y / cellSize
            let ly = y % cellSize
            let vFrac = Double(y) / Double(height - 1)
            for x in 0..<width {
                let cx = x / cellSize
                let lx = x % cellSize
                let uFrac = Double(x) / Double(width - 1)
                let isLight = (cx + cy).isMultiple(of: 2)
                let onBorder = lx == 0 || ly == 0
                let onMajor = (cx % 4 == 0 && lx <= 1) || (cy % 4 == 0 && ly <= 1)

                var r: Double, g: Double, b: Double
                if isLight {
                    r = 216 + 24 * uFrac
                    g = 220 + 14 * (1 - vFrac)
                    b = 228 - 18 * uFrac
                } else {
                    r = 46 + 26 * uFrac
                    g = 52 + 18 * (1 - vFrac)
                    b = 64 - 12 * uFrac
                }
                if onMajor {
                    r = isLight ? 110 : 156
                    g = isLight ? 124 : 168
                    b = isLight ? 142 : 186
                } else if onBorder {
                    r = r * 0.88 + 16
                    g = g * 0.88 + 16
                    b = b * 0.88 + 16
                }
                let off = (y * width + x) * 4
                ptr[off] = UInt8(clamping: Int(r))
                ptr[off + 1] = UInt8(clamping: Int(g))
                ptr[off + 2] = UInt8(clamping: Int(b))
                ptr[off + 3] = 255
            }
        }
        let img = NSImage(size: NSSize(width: width, height: height))
        img.addRepresentation(rep)
        return img
    }()

    static let studioEnvironmentImage: NSImage = {
        let width = 128, height = 64
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32
        ), let ptr = rep.bitmapData else {
            return NSImage(size: NSSize(width: width, height: height))
        }
        for y in 0..<height {
            // y = 0 is zenith, y = height - 1 is nadir
            let v = Double(y) / Double(height - 1)
            for x in 0..<width {
                let u = Double(x) / Double(width)
                let skyMix = max(0, min(1, (0.58 - v) / 0.36))
                let keySpot = exp(-pow((u - 0.22) * 4.5, 2) - pow((v - 0.28) * 4.0, 2))
                let fillSpot = exp(-pow((u - 0.72) * 3.5, 2) - pow((v - 0.38) * 3.5, 2))
                let r = (74 + 106 * skyMix) + 65 * keySpot + 22 * fillSpot
                let g = (76 + 112 * skyMix) + 62 * keySpot + 28 * fillSpot
                let b = (82 + 124 * skyMix) + 56 * keySpot + 38 * fillSpot
                let off = (y * width + x) * 4
                ptr[off] = UInt8(clamping: Int(r))
                ptr[off + 1] = UInt8(clamping: Int(g))
                ptr[off + 2] = UInt8(clamping: Int(b))
                ptr[off + 3] = 255
            }
        }
        let img = NSImage(size: NSSize(width: width, height: height))
        img.addRepresentation(rep)
        return img
    }()

    static func defaultLitMaterial(cullBackfaces: Bool) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = NSColor(srgbRed: 0.76, green: 0.78, blue: 0.81, alpha: 1)
        mat.roughness.contents = NSNumber(value: 0.55)
        mat.metalness.contents = NSNumber(value: 0.05)
        mat.cullMode = .back
        mat.isDoubleSided = !cullBackfaces
        return mat
    }

    static func clayMaterial(cullBackfaces: Bool) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = NSColor(srgbRed: 0.75, green: 0.73, blue: 0.70, alpha: 1)
        mat.roughness.contents = NSNumber(value: 0.78)
        mat.metalness.contents = NSNumber(value: 0.0)
        mat.cullMode = .back
        mat.isDoubleSided = !cullBackfaces
        return mat
    }

    static func normalsMaterial(cullBackfaces: Bool) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = NSColor.white
        mat.cullMode = .back
        mat.isDoubleSided = !cullBackfaces
        mat.shaderModifiers = [
            .fragment: """
            float3 wn = normalize((scn_frame.inverseViewTransform * float4(_surface.normal, 0.0)).xyz);
            _output.color.rgb = wn * 0.5 + 0.5;
            """
        ]
        return mat
    }

    static func uvCheckerMaterial(hasTexcoords: Bool, cullBackfaces: Bool) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .lambert
        mat.cullMode = .back
        mat.isDoubleSided = !cullBackfaces
        if hasTexcoords {
            mat.diffuse.contents = uvCheckerImage
            mat.diffuse.wrapS = .repeat
            mat.diffuse.wrapT = .repeat
            mat.diffuse.mipFilter = .linear
            mat.diffuse.magnificationFilter = .nearest
        } else {
            // Matches visual-verify UV diagnostic convention: amber/yellow indicates missing UVs.
            mat.diffuse.contents = NSColor(srgbRed: 0.93, green: 0.73, blue: 0.16, alpha: 1)
        }
        return mat
    }

    static func makeBoundsNode(min minB: SIMD3<Float>, max maxB: SIMD3<Float>) -> SCNNode {
        let corners: [SIMD3<Float>] = [
            SIMD3(minB.x, minB.y, minB.z), SIMD3(maxB.x, minB.y, minB.z),
            SIMD3(maxB.x, maxB.y, minB.z), SIMD3(minB.x, maxB.y, minB.z),
            SIMD3(minB.x, minB.y, maxB.z), SIMD3(maxB.x, minB.y, maxB.z),
            SIMD3(maxB.x, maxB.y, maxB.z), SIMD3(minB.x, maxB.y, maxB.z)
        ]
        var flat: [Float] = []
        for c in corners { flat.append(contentsOf: [c.x, c.y, c.z]) }
        let indices: [UInt16] = [
            0, 1, 1, 2, 2, 3, 3, 0,
            4, 5, 5, 6, 6, 7, 7, 4,
            0, 4, 1, 5, 2, 6, 3, 7
        ]
        let vSource = SCNGeometrySource(
            data: flat.withUnsafeBufferPointer { Data(buffer: $0) },
            semantic: .vertex, vectorCount: 8, usesFloatComponents: true,
            componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12
        )
        let element = SCNGeometryElement(
            data: indices.withUnsafeBufferPointer { Data(buffer: $0) },
            primitiveType: .line, primitiveCount: 12, bytesPerIndex: 2
        )
        let geom = SCNGeometry(sources: [vSource], elements: [element])
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = NSColor(srgbRed: 0.32, green: 0.78, blue: 0.98, alpha: 0.9)
        geom.materials = [mat]
        let node = SCNNode(geometry: geom)
        node.name = "ProviderHubMeshBoundsOverlay"
        return node
    }

    /// Synthesizes vertex normals on display-cloned geometries that lacked a normal channel,
    /// after `ChatMeshLoader.analyze` has already recorded `hasNormals == false`.
    static func prepareDisplayHierarchy(_ root: SCNNode) -> [(geometry: SCNGeometry, originals: [SCNMaterial], hasUVs: Bool)] {
        var records: [(SCNGeometry, [SCNMaterial], Bool)] = []
        func walk(_ node: SCNNode) {
            if let sourceGeom = node.geometry, var copy = sourceGeom.copy() as? SCNGeometry {
                let origMats = sourceGeom.materials.map { ($0.copy() as? SCNMaterial) ?? $0 }
                if copy.sources(for: .normal).isEmpty,
                   let vSource = copy.sources(for: .vertex).first {
                    let positions = ChatMeshLoader.readPositions(vSource, transform: matrix_identity_float4x4)
                    let tris = ChatMeshLoader.extractTriangles(copy.elements, vertexCount: positions.count)
                    if !positions.isEmpty && !tris.isEmpty {
                        var accum = [SIMD3<Float>](repeating: .zero, count: positions.count)
                        for (i0, i1, i2) in tris {
                            let a = Int(i0), b = Int(i1), c = Int(i2)
                            let n = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
                            if n.x.isFinite && n.y.isFinite && n.z.isFinite {
                                accum[a] += n; accum[b] += n; accum[c] += n
                            }
                        }
                        var flatNormals = [Float](repeating: 0, count: positions.count * 3)
                        for (idx, v) in accum.enumerated() {
                            let len = simd_length(v)
                            let unit = len > 1e-12 ? (v / len) : SIMD3<Float>(0, 1, 0)
                            flatNormals[idx * 3] = unit.x
                            flatNormals[idx * 3 + 1] = unit.y
                            flatNormals[idx * 3 + 2] = unit.z
                        }
                        let nSource = SCNGeometrySource(
                            data: flatNormals.withUnsafeBufferPointer { Data(buffer: $0) },
                            semantic: .normal, vectorCount: positions.count, usesFloatComponents: true,
                            componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12
                        )
                        let rebuilt = SCNGeometry(sources: copy.sources + [nSource], elements: copy.elements)
                        rebuilt.name = copy.name
                        copy = rebuilt
                    }
                }
                copy.materials = origMats
                node.geometry = copy
                let hasUVs = copy.sources(for: .texcoord).contains(where: { $0.vectorCount > 0 })
                records.append((copy, origMats, hasUVs))
            }
            for child in node.childNodes { walk(child) }
        }
        walk(root)
        return records
    }
}

@MainActor final class ChatMeshCanvas: NSView {
    let modeControl = NSSegmentedControl(
        labels: ChatMeshInspectionMode.allCases.map(\.label),
        trackingMode: .selectOne, target: nil, action: nil
    )
    let wireframeButton = NSButton(checkboxWithTitle: "Wire", target: nil, action: nil)
    let boundsButton = NSButton(checkboxWithTitle: "Bounds", target: nil, action: nil)
    let cullButton = NSButton(checkboxWithTitle: "Cull", target: nil, action: nil)
    let cameraControl = NSSegmentedControl(
        labels: ChatMeshCameraPreset.allCases.map(\.label),
        trackingMode: .momentary, target: nil, action: nil
    )
    let reloadButton = NSButton(title: "Reload", target: nil, action: nil)
    let openButton = NSButton(title: "Open…", target: nil, action: nil)
    let revealButton = NSButton(title: "Reveal", target: nil, action: nil)

    let scnView = SCNView(frame: .zero, options: nil)
    let statusLabel = NSTextField(labelWithString: "")
    let countsLabel = NSTextField(labelWithString: "")
    let topologyLabel = NSTextField(labelWithString: "")

    var onOpenFile: ((URL) -> Void)?
    var onReload: (() -> Void)?

    private let topBar = NSView()
    private let bottomBar = NSView()
    private let topRule = NSBox()
    private let bottomRule = NSBox()

    private(set) var currentURL: URL?
    private(set) var loaded: ChatLoadedMesh?
    private(set) var errorMessage: String?
    private(set) var currentMode: ChatMeshInspectionMode = .lit
    private(set) var isWireframeEnabled = false
    private(set) var isBoundsEnabled = false
    private(set) var isCullBackfacesEnabled = false
    private(set) var currentCameraPreset: ChatMeshCameraPreset = .iso

    private var geometryRecords: [(geometry: SCNGeometry, originals: [SCNMaterial], hasUVs: Bool)] = []
    private var boundsNode: SCNNode?
    private var cameraNode: SCNNode?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    private func setupUI() {
        wantsLayer = true

        modeControl.selectedSegment = currentMode.rawValue
        modeControl.controlSize = .small
        modeControl.target = self
        modeControl.action = #selector(handleModeControl)
        modeControl.setAccessibilityLabel("3D shading mode")

        for (btn, title, action) in [
            (wireframeButton, "Overlay triangle wireframe", #selector(handleWireframeToggle)),
            (boundsButton, "Show world axis-aligned bounding box", #selector(handleBoundsToggle)),
            (cullButton, "Cull back-facing triangles", #selector(handleCullToggle))
        ] {
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: 11.5)
            btn.target = self
            btn.action = action
            btn.toolTip = title
        }

        cameraControl.controlSize = .small
        cameraControl.target = self
        cameraControl.action = #selector(handleCameraControl)
        cameraControl.setAccessibilityLabel("Camera preset")

        for (btn, tip, action) in [
            (reloadButton, "Reload 3D mesh from disk", #selector(handleReload)),
            (openButton, "Open another local 3D mesh…", #selector(handleOpenPanel)),
            (revealButton, "Reveal file in Finder", #selector(handleReveal))
        ] {
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: 11.5)
            btn.target = self
            btn.action = action
            btn.toolTip = tip
        }

        for sub in [modeControl, wireframeButton, boundsButton, cullButton, cameraControl, reloadButton, openButton, revealButton] {
            topBar.addSubview(sub)
        }

        scnView.allowsCameraControl = true
        scnView.autoenablesDefaultLighting = false
        scnView.antialiasingMode = .multisampling4X
        scnView.backgroundColor = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1)
        scnView.setAccessibilityLabel("3D mesh viewport")

        statusLabel.alignment = .center
        statusLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 4
        statusLabel.isHidden = true

        countsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countsLabel.textColor = .labelColor
        countsLabel.lineBreakMode = .byTruncatingTail
        countsLabel.isSelectable = true

        topologyLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        topologyLabel.textColor = .secondaryLabelColor
        topologyLabel.lineBreakMode = .byTruncatingMiddle
        topologyLabel.isSelectable = true

        bottomBar.addSubview(countsLabel)
        bottomBar.addSubview(topologyLabel)

        for rule in [topRule, bottomRule] {
            rule.boxType = .separator
        }

        addSubview(scnView)
        addSubview(statusLabel)
        addSubview(topBar)
        addSubview(topRule)
        addSubview(bottomRule)
        addSubview(bottomBar)
    }

    func showLoading(name: String, url: URL?) {
        currentURL = url
        loaded = nil
        errorMessage = nil
        geometryRecords.removeAll()
        scnView.scene = nil
        scnView.isHidden = true
        statusLabel.stringValue = "Loading “\(name)”…"
        statusLabel.isHidden = false
        countsLabel.stringValue = "Reading local 3D asset…"
        topologyLabel.stringValue = "No data is sent to chat history, attachments, or model context."
        topologyLabel.textColor = .secondaryLabelColor
        updateControlsEnabled()
        needsLayout = true
    }

    func showError(_ message: String, url: URL?) {
        currentURL = url
        loaded = nil
        errorMessage = message
        geometryRecords.removeAll()
        scnView.scene = nil
        scnView.isHidden = true
        statusLabel.stringValue = message
        statusLabel.isHidden = false
        countsLabel.stringValue = url?.lastPathComponent ?? "3D preview unavailable"
        topologyLabel.stringValue = message
        topologyLabel.textColor = .systemOrange
        updateControlsEnabled()
        needsLayout = true
    }

    func display(_ mesh: ChatLoadedMesh) {
        currentURL = mesh.url
        loaded = mesh
        errorMessage = nil
        statusLabel.isHidden = true
        scnView.isHidden = false

        let displayScene = SCNScene()
        displayScene.background.contents = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1)
        displayScene.lightingEnvironment.contents = ChatMeshDiagnostics.studioEnvironmentImage
        displayScene.lightingEnvironment.intensity = 1.0

        let contentRoot = mesh.scene.rootNode.clone()
        geometryRecords = ChatMeshDiagnostics.prepareDisplayHierarchy(contentRoot)
        displayScene.rootNode.addChildNode(contentRoot)

        installStudioLights(in: displayScene.rootNode, stats: mesh.stats)

        let bNode = ChatMeshDiagnostics.makeBoundsNode(min: mesh.stats.boundsMin, max: mesh.stats.boundsMax)
        bNode.isHidden = !isBoundsEnabled
        displayScene.rootNode.addChildNode(bNode)
        boundsNode = bNode

        let cam = SCNCamera()
        cam.fieldOfView = 38
        cam.wantsHDR = false
        let radius = max(Double(mesh.stats.diagonal) * 0.5, 0.001)
        cam.zNear = max(radius * 0.002, 0.00005)
        cam.zFar = max(radius * 40.0, 100.0)
        let cNode = SCNNode()
        cNode.name = "ProviderHubMeshCamera"
        cNode.camera = cam
        displayScene.rootNode.addChildNode(cNode)
        cameraNode = cNode

        scnView.scene = displayScene
        scnView.pointOfView = cNode

        applyMaterials()
        applyDebugOptions()
        snapCamera(currentCameraPreset)

        let formatted = ChatMeshHUDFormatter.format(stats: mesh.stats)
        countsLabel.stringValue = formatted.countsLine
        topologyLabel.stringValue = formatted.topologyLine
        topologyLabel.textColor = formatted.hasWarnings ? .systemOrange : .secondaryLabelColor
        updateControlsEnabled()
        needsLayout = true
    }

    @discardableResult
    func loadSynchronously(url: URL) -> Bool {
        do {
            let mesh = try ChatMeshLoader.load(url: url)
            display(mesh)
            return true
        } catch {
            showError((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, url: url)
            return false
        }
    }

    func setMode(_ mode: ChatMeshInspectionMode) {
        currentMode = mode
        modeControl.selectedSegment = mode.rawValue
        applyMaterials()
    }

    func setWireframe(_ enabled: Bool) {
        isWireframeEnabled = enabled
        wireframeButton.state = enabled ? .on : .off
        applyDebugOptions()
    }

    func setBoundsVisible(_ enabled: Bool) {
        isBoundsEnabled = enabled
        boundsButton.state = enabled ? .on : .off
        boundsNode?.isHidden = !enabled
    }

    func setCullBackfaces(_ enabled: Bool) {
        isCullBackfacesEnabled = enabled
        cullButton.state = enabled ? .on : .off
        applyMaterials()
    }

    func snapCamera(_ preset: ChatMeshCameraPreset) {
        currentCameraPreset = preset
        guard let stats = loaded?.stats, let cNode = cameraNode else { return }
        let center = stats.center
        let radius = max(stats.diagonal * 0.5, 0.001)
        let halfFovRad = Float(19.0 * Double.pi / 180.0)
        let dist = (radius / sin(halfFovRad)) * 1.18

        let offset: SIMD3<Float>
        let up: SIMD3<Float>
        switch preset {
        case .iso:
            offset = simd_normalize(SIMD3<Float>(0.72, 0.52, 0.88)) * dist
            up = SIMD3<Float>(0, 1, 0)
        case .front:
            offset = SIMD3<Float>(0, 0, dist)
            up = SIMD3<Float>(0, 1, 0)
        case .right:
            offset = SIMD3<Float>(dist, 0, 0)
            up = SIMD3<Float>(0, 1, 0)
        case .top:
            offset = SIMD3<Float>(0, dist, 0)
            up = SIMD3<Float>(0, 0, -1)
        }
        cNode.simdPosition = center + offset
        cNode.simdLook(at: center, up: up, localFront: SIMD3<Float>(0, 0, -1))

        if let pov = scnView.pointOfView, pov !== cNode {
            pov.simdPosition = cNode.simdPosition
            pov.simdOrientation = cNode.simdOrientation
            if let cam = cNode.camera, let povCam = pov.camera {
                povCam.zNear = cam.zNear
                povCam.zFar = cam.zFar
                povCam.fieldOfView = cam.fieldOfView
            }
        } else {
            scnView.pointOfView = cNode
        }
        scnView.defaultCameraController.target = SCNVector3(CGFloat(center.x), CGFloat(center.y), CGFloat(center.z))
    }

    func renderSnapshot(size: CGSize = CGSize(width: 192, height: 192)) -> NSImage? {
        guard let scene = scnView.scene, let pov = scnView.pointOfView ?? cameraNode else { return nil }
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = pov
        renderer.autoenablesDefaultLighting = false
        renderer.debugOptions = scnView.debugOptions
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }

    private func installStudioLights(in root: SCNNode, stats: ChatMeshStats) {
        let center = stats.center
        let dist = max(stats.diagonal * 2.0, 2.0)

        let key = SCNLight()
        key.type = .directional
        key.intensity = 950
        key.color = NSColor(srgbRed: 1.0, green: 0.98, blue: 0.95, alpha: 1)
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.simdPosition = center + simd_normalize(SIMD3<Float>(0.65, 0.85, 0.75)) * dist
        keyNode.simdLook(at: center, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
        root.addChildNode(keyNode)

        let fill = SCNLight()
        fill.type = .directional
        fill.intensity = 420
        fill.color = NSColor(srgbRed: 0.86, green: 0.92, blue: 1.0, alpha: 1)
        let fillNode = SCNNode()
        fillNode.light = fill
        fillNode.simdPosition = center + simd_normalize(SIMD3<Float>(-0.85, 0.35, 0.45)) * dist
        fillNode.simdLook(at: center, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
        root.addChildNode(fillNode)

        let rim = SCNLight()
        rim.type = .directional
        rim.intensity = 340
        rim.color = NSColor(srgbRed: 0.95, green: 0.96, blue: 1.0, alpha: 1)
        let rimNode = SCNNode()
        rimNode.light = rim
        rimNode.simdPosition = center + simd_normalize(SIMD3<Float>(0.15, -0.55, -0.90)) * dist
        rimNode.simdLook(at: center, up: SIMD3<Float>(0, 1, 0), localFront: SIMD3<Float>(0, 0, -1))
        root.addChildNode(rimNode)

        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 160
        ambient.color = NSColor(srgbRed: 0.88, green: 0.90, blue: 0.94, alpha: 1)
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        root.addChildNode(ambientNode)
    }

    private func applyMaterials() {
        let cull = isCullBackfacesEnabled
        for record in geometryRecords {
            let count = max(1, record.originals.count)
            switch currentMode {
            case .lit:
                if record.originals.isEmpty {
                    record.geometry.materials = [ChatMeshDiagnostics.defaultLitMaterial(cullBackfaces: cull)]
                } else {
                    record.geometry.materials = record.originals.map { orig in
                        let copy = (orig.copy() as? SCNMaterial) ?? orig
                        copy.cullMode = .back
                        if cull { copy.isDoubleSided = false }
                        return copy
                    }
                }
            case .clay:
                let mat = ChatMeshDiagnostics.clayMaterial(cullBackfaces: cull)
                record.geometry.materials = Array(repeating: mat, count: count)
            case .normals:
                let mat = ChatMeshDiagnostics.normalsMaterial(cullBackfaces: cull)
                record.geometry.materials = Array(repeating: mat, count: count)
            case .uvChecker:
                let mat = ChatMeshDiagnostics.uvCheckerMaterial(hasTexcoords: record.hasUVs, cullBackfaces: cull)
                record.geometry.materials = Array(repeating: mat, count: count)
            }
        }
    }

    private func applyDebugOptions() {
        var opts: SCNDebugOptions = []
        if isWireframeEnabled { opts.insert(.showWireframe) }
        scnView.debugOptions = opts
    }

    private func updateControlsEnabled() {
        let ready = loaded != nil
        modeControl.isEnabled = ready
        wireframeButton.isEnabled = ready
        boundsButton.isEnabled = ready
        cullButton.isEnabled = ready
        cameraControl.isEnabled = ready
        reloadButton.isEnabled = currentURL != nil
        revealButton.isEnabled = currentURL != nil
    }

    @objc private func handleModeControl() {
        if let mode = ChatMeshInspectionMode(rawValue: modeControl.selectedSegment) {
            setMode(mode)
        }
    }

    @objc private func handleWireframeToggle() {
        setWireframe(wireframeButton.state == .on)
    }

    @objc private func handleBoundsToggle() {
        setBoundsVisible(boundsButton.state == .on)
    }

    @objc private func handleCullToggle() {
        setCullBackfaces(cullButton.state == .on)
    }

    @objc private func handleCameraControl() {
        let idx = cameraControl.selectedSegment
        if let preset = ChatMeshCameraPreset(rawValue: idx) {
            snapCamera(preset)
        }
    }

    @objc private func handleReload() {
        onReload?()
    }

    @objc private func handleOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open 3D Mesh"
        let types = ChatMeshLoader.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        if panel.runModal() == .OK, let url = panel.url {
            onOpenFile?(url)
        }
    }

    @objc private func handleReveal() {
        guard let url = currentURL else { return }
        var existing = url
        while !FileManager.default.fileExists(atPath: existing.path) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { return }
            existing = parent
        }
        NSWorkspace.shared.activateFileViewerSelecting([existing])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard droppedMeshURL(from: sender) != nil else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = droppedMeshURL(from: sender) else { return false }
        onOpenFile?(url)
        return true
    }

    private func droppedMeshURL(from sender: NSDraggingInfo) -> URL? {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              let first = urls.first, ChatMeshLoader.isSupported(path: first.path) else {
            return nil
        }
        return first
    }

    override func layout() {
        super.layout()
        let topH: CGFloat = 38
        let botH: CGFloat = 44
        let w = bounds.width
        let h = bounds.height

        topBar.frame = NSRect(x: 0, y: max(0, h - topH), width: w, height: topH)
        topRule.frame = NSRect(x: 0, y: max(0, h - topH - 1), width: w, height: 1)
        bottomBar.frame = NSRect(x: 0, y: 0, width: w, height: botH)
        bottomRule.frame = NSRect(x: 0, y: botH, width: w, height: 1)

        let viewY = botH + 1
        let viewH = max(0, h - topH - botH - 2)
        let viewportFrame = NSRect(x: 0, y: viewY, width: w, height: viewH)
        scnView.frame = viewportFrame
        statusLabel.frame = viewportFrame.insetBy(dx: 32, dy: max(16, viewH * 0.35))

        var x: CGFloat = 10
        modeControl.sizeToFit()
        modeControl.frame = NSRect(x: x, y: (topH - modeControl.frame.height) / 2, width: modeControl.frame.width, height: modeControl.frame.height)
        x = modeControl.frame.maxX + 10

        for toggle in [wireframeButton, boundsButton, cullButton] {
            toggle.sizeToFit()
            toggle.frame = NSRect(x: x, y: (topH - toggle.frame.height) / 2, width: toggle.frame.width, height: toggle.frame.height)
            x = toggle.frame.maxX + 8
        }

        cameraControl.sizeToFit()
        cameraControl.frame = NSRect(x: x + 2, y: (topH - cameraControl.frame.height) / 2, width: cameraControl.frame.width, height: cameraControl.frame.height)

        var rx = w - 10
        for btn in [revealButton, openButton, reloadButton] {
            btn.sizeToFit()
            let bw = btn.frame.width
            rx -= bw
            btn.frame = NSRect(x: rx, y: (topH - btn.frame.height) / 2, width: bw, height: btn.frame.height)
            rx -= 6
        }
        let trailingOverlap = rx < cameraControl.frame.maxX + 6
        cameraControl.isHidden = trailingOverlap

        countsLabel.frame = NSRect(x: 12, y: 22, width: max(0, w - 24), height: 16)
        topologyLabel.frame = NSRect(x: 12, y: 5, width: max(0, w - 24), height: 15)
    }
}

/// A separate, floating window keeps interactive 3D mesh inspection open while the
/// chat transcript scrolls or streams, without adding attachments or model tokens.
@MainActor final class ChatMeshViewer: NSObject, NSWindowDelegate {
    static let shared = ChatMeshViewer()
    private var window: NSWindow?
    private(set) var canvas: ChatMeshCanvas?
    private var loadGeneration: UInt64 = 0

    static func resolveURL(_ path: String, workspace: String?) -> URL {
        var expanded = path
        if expanded.hasPrefix("~") {
            expanded = (expanded as NSString).expandingTildeInPath
        }
        if !expanded.hasPrefix("/") {
            let root = (workspace?.isEmpty == false) ? workspace! : NSHomeDirectory()
            expanded = (root as NSString).appendingPathComponent(expanded)
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    @discardableResult
    func show(path: String, workspace: String? = nil, title: String? = nil) -> Bool {
        let url = Self.resolveURL(path, workspace: workspace)
        guard ChatMeshLoader.isSupported(path: url.path) else { return false }
        show(url: url, title: title)
        return true
    }

    func show(url: URL, title: String? = nil, synchronous: Bool = false) {
        let resolved = url.standardizedFileURL
        let panel = ensureWindow(title: title ?? resolved.lastPathComponent)
        guard let view = canvas else { return }
        loadGeneration &+= 1
        let generation = loadGeneration

        if synchronous {
            _ = view.loadSynchronously(url: resolved)
            panel.makeKeyAndOrderFront(nil)
            return
        }

        view.showLoading(name: resolved.lastPathComponent, url: resolved)
        panel.makeKeyAndOrderFront(nil)
        Task.detached(priority: .userInitiated) {
            let outcome = Result { try ChatMeshLoader.load(url: resolved) }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, let activeCanvas = self.canvas else { return }
                switch outcome {
                case .success(let mesh):
                    activeCanvas.display(mesh)
                case .failure(let error):
                    let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    activeCanvas.showError(msg, url: resolved)
                }
            }
        }
    }

    private func ensureWindow(title: String) -> NSWindow {
        let panel = window ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 660),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.title = title
        panel.contentMinSize = NSSize(width: 520, height: 380)
        if canvas == nil {
            let view = ChatMeshCanvas(frame: NSRect(x: 0, y: 0, width: 920, height: 660))
            view.onOpenFile = { [weak self] nextURL in
                self?.show(url: nextURL)
            }
            view.onReload = { [weak self] in
                guard let self, let current = self.canvas?.currentURL else { return }
                self.show(url: current)
            }
            canvas = view
            panel.contentView = view
        }
        if window == nil { panel.center() }
        window = panel
        return panel
    }

    func windowWillClose(_ notification: Notification) {
        loadGeneration &+= 1
        canvas = nil
        window = nil
    }
}
#endif
