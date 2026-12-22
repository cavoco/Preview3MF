import XCTest
import simd
@testable import Preview3MF

final class ThreeMFParserTests: XCTestCase {

    // MARK: - MiniZIP Helper

    /// Builds a minimal ZIP archive in memory, stored (uncompressed) unless asked to deflate.
    private struct MiniZIP {
        struct Entry {
            let path: String
            let data: Data
        }

        /// `zip64Sentinels` writes sizes the way some slicers do: 0xFFFFFFFF in the headers,
        /// with the real values in a ZIP64 extra field. `zip64Offsets` goes further, as lib3mf
        /// (Onshape and others) does: local header offsets and the central directory offset
        /// are sentinels too, with a ZIP64 end of central directory record and locator.
        static func createArchive(entries: [Entry], deflate: Bool = false, zip64Sentinels: Bool = false,
                                  zip64Offsets: Bool = false) -> Data {
            let zip64Sentinels = zip64Sentinels || zip64Offsets
            var archive = Data()
            var centralDirectory = Data()
            var localOffsets: [UInt32] = []
            // Foundation's zlib is raw DEFLATE, which is what ZIP method 8 holds.
            let payloads = entries.map { entry in
                deflate ? (try! (entry.data as NSData).compressed(using: .zlib)) as Data : entry.data
            }
            let method: UInt16 = deflate ? 8 : 0
            func sizes(_ i: Int) -> (compressed: UInt32, uncompressed: UInt32, extra: Data) {
                guard zip64Sentinels else {
                    return (UInt32(payloads[i].count), UInt32(entries[i].data.count), Data())
                }
                var extra = Data()
                append16(&extra, 0x0001)    // ZIP64 extended information
                append16(&extra, 16)
                withUnsafeBytes(of: UInt64(entries[i].data.count).littleEndian) { extra.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt64(payloads[i].count).littleEndian) { extra.append(contentsOf: $0) }
                return (0xFFFF_FFFF, 0xFFFF_FFFF, extra)
            }

            for (i, entry) in entries.enumerated() {
                localOffsets.append(UInt32(archive.count))
                let nameData = Data(entry.path.utf8)
                let crc = crc32(entry.data)

                // Local file header
                append32(&archive, 0x04034B50)
                append16(&archive, 20)          // version needed
                append16(&archive, 0)           // flags
                append16(&archive, method)      // compression
                append16(&archive, 0)           // mod time
                append16(&archive, 0)           // mod date
                append32(&archive, crc)
                let size = sizes(i)
                append32(&archive, size.compressed)
                append32(&archive, size.uncompressed)
                append16(&archive, UInt16(nameData.count))
                append16(&archive, UInt16(size.extra.count))
                archive.append(nameData)
                archive.append(size.extra)
                archive.append(payloads[i])
            }

            let cdOffset = UInt32(archive.count)

            for (i, entry) in entries.enumerated() {
                let nameData = Data(entry.path.utf8)
                let crc = crc32(entry.data)

                // Central directory entry
                append32(&centralDirectory, 0x02014B50)
                append16(&centralDirectory, 20)  // version made by
                append16(&centralDirectory, 20)  // version needed
                append16(&centralDirectory, 0)   // flags
                append16(&centralDirectory, method)
                append16(&centralDirectory, 0)   // mod time
                append16(&centralDirectory, 0)   // mod date
                append32(&centralDirectory, crc)
                var size = sizes(i)
                if zip64Offsets {
                    size.extra.replaceSubrange(2..<4, with: [24, 0])
                    append64(&size.extra, UInt64(localOffsets[i]))
                }
                append32(&centralDirectory, size.compressed)
                append32(&centralDirectory, size.uncompressed)
                append16(&centralDirectory, UInt16(nameData.count))
                append16(&centralDirectory, UInt16(size.extra.count))
                append16(&centralDirectory, 0)   // comment length
                append16(&centralDirectory, 0)   // disk number
                append16(&centralDirectory, 0)   // internal attrs
                append32(&centralDirectory, 0)   // external attrs
                append32(&centralDirectory, zip64Offsets ? 0xFFFF_FFFF : localOffsets[i])
                centralDirectory.append(nameData)
                centralDirectory.append(size.extra)
            }

            let cdSize = UInt32(centralDirectory.count)
            archive.append(centralDirectory)

            if zip64Offsets {
                let recordOffset = UInt64(archive.count)
                // ZIP64 end of central directory record
                append32(&archive, 0x06064B50)
                append64(&archive, 44)          // size of the rest of the record
                append16(&archive, 45)          // version made by
                append16(&archive, 45)          // version needed
                append32(&archive, 0)           // disk number
                append32(&archive, 0)           // cd start disk
                append64(&archive, UInt64(entries.count))
                append64(&archive, UInt64(entries.count))
                append64(&archive, UInt64(cdSize))
                append64(&archive, UInt64(cdOffset))
                // ZIP64 end of central directory locator
                append32(&archive, 0x07064B50)
                append32(&archive, 0)           // disk with the record
                append64(&archive, recordOffset)
                append32(&archive, 1)           // total disks
            }

            // End of central directory record
            append32(&archive, 0x06054B50)
            append16(&archive, 0)   // disk number
            append16(&archive, 0)   // cd start disk
            append16(&archive, UInt16(entries.count))
            append16(&archive, UInt16(entries.count))
            append32(&archive, cdSize)
            append32(&archive, zip64Offsets ? 0xFFFF_FFFF : cdOffset)
            append16(&archive, 0)   // comment length

            return archive
        }

        private static func append16(_ data: inout Data, _ value: UInt16) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        private static func append32(_ data: inout Data, _ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        private static func append64(_ data: inout Data, _ value: UInt64) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        private static func crc32(_ data: Data) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in data {
                crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
            return crc ^ 0xFFFF_FFFF
        }

        private static let crc32Table: [UInt32] = (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1 == 1) ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
            return c
        }
    }

    // MARK: - XML Helpers

    private func makeModelXML(vertices: [SIMD3<Float>], triangles: [(Int, Int, Int)]) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
        xml += "<resources><object id=\"1\" type=\"model\"><mesh><vertices>"
        for v in vertices {
            xml += "<vertex x=\"\(v.x)\" y=\"\(v.y)\" z=\"\(v.z)\"/>"
        }
        xml += "</vertices><triangles>"
        for t in triangles {
            xml += "<triangle v1=\"\(t.0)\" v2=\"\(t.1)\" v3=\"\(t.2)\"/>"
        }
        xml += "</triangles></mesh></object></resources>"
        xml += "<build><item objectid=\"1\"/></build></model>"
        return Data(xml.utf8)
    }

    private func makeColorModelXML(
        colors: [(String)],
        vertices: [SIMD3<Float>],
        triangles: [(v1: Int, v2: Int, v3: Int, pid: Int?, p1: Int?, p2: Int?, p3: Int?)],
        objectPID: Int? = nil,
        objectPIndex: Int? = nil
    ) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
        xml += "<resources>"
        xml += "<basematerials id=\"1\">"
        for color in colors {
            xml += "<base displaycolor=\"\(color)\"/>"
        }
        xml += "</basematerials>"

        var objAttrs = "id=\"2\" type=\"model\""
        if let pid = objectPID { objAttrs += " pid=\"\(pid)\"" }
        if let pindex = objectPIndex { objAttrs += " pindex=\"\(pindex)\"" }
        xml += "<object \(objAttrs)><mesh><vertices>"
        for v in vertices {
            xml += "<vertex x=\"\(v.x)\" y=\"\(v.y)\" z=\"\(v.z)\"/>"
        }
        xml += "</vertices><triangles>"
        for t in triangles {
            var triAttrs = "v1=\"\(t.v1)\" v2=\"\(t.v2)\" v3=\"\(t.v3)\""
            if let pid = t.pid { triAttrs += " pid=\"\(pid)\"" }
            if let p1 = t.p1 { triAttrs += " p1=\"\(p1)\"" }
            if let p2 = t.p2 { triAttrs += " p2=\"\(p2)\"" }
            if let p3 = t.p3 { triAttrs += " p3=\"\(p3)\"" }
            xml += "<triangle \(triAttrs)/>"
        }
        xml += "</triangles></mesh></object></resources>"
        xml += "<build><item objectid=\"2\"/></build></model>"
        return Data(xml.utf8)
    }

    /// Builds a model that colours triangles through the Materials & Properties extension
    /// (`<m:colorgroup>`) rather than `<basematerials>` — the standard mechanism for
    /// per-triangle colour in conformant 3MF. `prefix` covers both the usual
    /// namespace-prefixed form and the rarer default-namespaced one.
    private func makeColorGroupModelXML(
        colors: [String],
        vertices: [SIMD3<Float>],
        triangles: [(v1: Int, v2: Int, v3: Int, pid: Int?, p1: Int?, p2: Int?, p3: Int?)],
        objectPID: Int? = nil,
        objectPIndex: Int? = nil,
        prefix: String = "m:",
        groupID: Int = 1,
        extraResources: String = ""
    ) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\""
        xml += " xmlns:m=\"http://schemas.microsoft.com/3dmanufacturing/material/2015/02\">"
        xml += "<resources>"
        xml += extraResources
        xml += "<\(prefix)colorgroup id=\"\(groupID)\">"
        for color in colors {
            xml += "<\(prefix)color color=\"\(color)\"/>"
        }
        xml += "</\(prefix)colorgroup>"

        var objAttrs = "id=\"99\" type=\"model\""
        if let pid = objectPID { objAttrs += " pid=\"\(pid)\"" }
        if let pindex = objectPIndex { objAttrs += " pindex=\"\(pindex)\"" }
        xml += "<object \(objAttrs)><mesh><vertices>"
        for v in vertices {
            xml += "<vertex x=\"\(v.x)\" y=\"\(v.y)\" z=\"\(v.z)\"/>"
        }
        xml += "</vertices><triangles>"
        for t in triangles {
            var triAttrs = "v1=\"\(t.v1)\" v2=\"\(t.v2)\" v3=\"\(t.v3)\""
            if let pid = t.pid { triAttrs += " pid=\"\(pid)\"" }
            if let p1 = t.p1 { triAttrs += " p1=\"\(p1)\"" }
            if let p2 = t.p2 { triAttrs += " p2=\"\(p2)\"" }
            if let p3 = t.p3 { triAttrs += " p3=\"\(p3)\"" }
            xml += "<triangle \(triAttrs)/>"
        }
        xml += "</triangles></mesh></object></resources>"
        xml += "<build><item objectid=\"99\"/></build></model>"
        return Data(xml.utf8)
    }

    private func parseColors(_ xml: Data) throws -> [(SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)]? {
        let zip = MiniZIP.createArchive(entries: [.init(path: "3D/3dmodel.model", data: xml)])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ThreeMFParser.parse(fileAt: url).items[0].mesh.triangleColors
    }

    private func makeMultiObjectModelXML(
        objects: [(vertices: [SIMD3<Float>], triangles: [(Int, Int, Int)])],
        transforms: [String?]? = nil
    ) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
        xml += "<resources>"
        for (idx, obj) in objects.enumerated() {
            xml += "<object id=\"\(idx + 1)\" type=\"model\"><mesh><vertices>"
            for v in obj.vertices {
                xml += "<vertex x=\"\(v.x)\" y=\"\(v.y)\" z=\"\(v.z)\"/>"
            }
            xml += "</vertices><triangles>"
            for t in obj.triangles {
                xml += "<triangle v1=\"\(t.0)\" v2=\"\(t.1)\" v3=\"\(t.2)\"/>"
            }
            xml += "</triangles></mesh></object>"
        }
        xml += "</resources><build>"
        for (idx, _) in objects.enumerated() {
            let transformAttr: String
            if let transforms = transforms, idx < transforms.count, let t = transforms[idx] {
                transformAttr = " transform=\"\(t)\""
            } else {
                transformAttr = ""
            }
            xml += "<item objectid=\"\(idx + 1)\"\(transformAttr)/>"
        }
        xml += "</build></model>"
        return Data(xml.utf8)
    }

    private func writeTempFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".3mf")
        try data.write(to: url)
        return url
    }

    // MARK: - Tests

    func testParseSimpleTriangle() throws {
        let vertices: [SIMD3<Float>] = [
            SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)
        ]
        let triangles: [(Int, Int, Int)] = [(0, 1, 2)]
        let xml = makeModelXML(vertices: vertices, triangles: triangles)
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        XCTAssertEqual(items.count, 1)
        let mesh = items[0].mesh
        XCTAssertEqual(mesh.vertices.count, 3)
        XCTAssertEqual(mesh.triangles.count, 1)
        XCTAssertEqual(mesh.vertices[0], SIMD3(0, 0, 0))
        XCTAssertEqual(mesh.vertices[1], SIMD3(1, 0, 0))
        XCTAssertEqual(mesh.vertices[2], SIMD3(0, 1, 0))
        XCTAssertEqual(mesh.triangles[0].0, 0)
        XCTAssertEqual(mesh.triangles[0].1, 1)
        XCTAssertEqual(mesh.triangles[0].2, 2)
    }

    func testParsesFractionalAndExponentCoordinates() throws {
        // Lock the byte-scanner's number parsing: fractions, negatives, exponents, big values.
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
            + "<resources><object id=\"1\" type=\"model\"><mesh><vertices>"
            + "<vertex x=\"1.5\" y=\"-2.25\" z=\"3.0e1\"/>"
            + "<vertex x=\"0\" y=\"0\" z=\"0\"/>"
            + "<vertex x=\"-0.001\" y=\"1000000\" z=\"2.5\"/>"
            + "</vertices><triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles>"
            + "</mesh></object></resources><build><item objectid=\"1\"/></build></model>"
        let zip = MiniZIP.createArchive(entries: [.init(path: "3D/3dmodel.model", data: Data(xml.utf8))])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let v = result.items[0].mesh.vertices
        XCTAssertEqual(v.count, 3)
        XCTAssertEqual(v[0].x, 1.5, accuracy: 1e-6)
        XCTAssertEqual(v[0].y, -2.25, accuracy: 1e-6)
        XCTAssertEqual(v[0].z, 30, accuracy: 1e-4)
        XCTAssertEqual(v[2].x, -0.001, accuracy: 1e-6)
        XCTAssertEqual(v[2].y, 1_000_000, accuracy: 1)
        XCTAssertEqual(result.items[0].mesh.triangles[0].2, 2)
    }

    // MARK: - Malformed Archive Tests

    func testGarbageDataThrows() throws {
        let url = try writeTempFile(Data([0x50, 0x4B, 0x03, 0x04] + Array(repeating: 0xFF, count: 64)))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ThreeMFParser.parse(fileAt: url),
                             "Garbage data should throw, not crash")
    }

    func testEmptyDataThrows() throws {
        let url = try writeTempFile(Data())
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ThreeMFParser.parse(fileAt: url))
    }

    func testMalformedZIP64ExtraFieldDoesNotCrash() throws {
        // A local file header with ZIP64 sentinel sizes and an extra-field length
        // that claims 20 bytes of ZIP64 extra data the file doesn't actually contain.
        var bytes: [UInt8] = [0x50, 0x4B, 0x03, 0x04] // local file header signature
        bytes += Array(repeating: 0x00, count: 14)    // version…crc (offsets 4–17)
        bytes += [0xFF, 0xFF, 0xFF, 0xFF]             // compressed size = sentinel
        bytes += [0xFF, 0xFF, 0xFF, 0xFF]             // uncompressed size = sentinel
        bytes += [0x00, 0x00]                         // file name length = 0
        bytes += [0x14, 0x00]                         // extra field length = 20 (but absent)
        let url = try writeTempFile(Data(bytes))
        defer { try? FileManager.default.removeItem(at: url) }
        // It must simply fail to open.
        XCTAssertThrowsError(try ThreeMFParser.parse(fileAt: url))
    }

    func testZIP64SentinelSizesAreRead() throws {
        // Both a plain and a multi-file plate project must come out whole.
        let triangle = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        for deflate in [false, true] {
            let plain = try parseArchive(MiniZIP.createArchive(
                entries: [.init(path: "3D/3dmodel.model", data: triangle)],
                deflate: deflate, zip64Sentinels: true
            ))
            XCTAssertEqual(plain.totalTriangles, 1)
        }

        let plates = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: makeProductionRoot([
                (101, "/3D/Objects/a.model", 1), (102, "/3D/Objects/b.model", 2),
            ])),
            .init(path: "3D/Objects/a.model", data: makePartFile(objectID: 1, triangles: 3)),
            .init(path: "3D/Objects/b.model", data: makePartFile(objectID: 2, triangles: 5)),
            .init(path: "Metadata/model_settings.config", data: Data("""
                <config><plate><model_instance><metadata key="object_id" value="101"/></model_instance></plate>\
                <plate><model_instance><metadata key="object_id" value="102"/></model_instance></plate></config>
                """.utf8)),
        ], deflate: true, zip64Sentinels: true)
        let result = try parseArchive(plates)
        XCTAssertEqual(result.totalTriangles, 3)
        XCTAssertEqual(try result.loadingPlate(1)?.totalTriangles, 5)
    }

    func testZIP64SentinelOffsetsAreRead() throws {
        // Upstream ZIPFoundation takes a ZIP64 local header offset of 0 to mean "absent" and
        // falls back to the 32-bit sentinel, finding no entries at all in a package whose
        // first entry has a sentinel offset. The pinned fork (cavoco/ZIPFoundation) fixes it.
        let triangle = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        for deflate in [false, true] {
            let result = try parseArchive(MiniZIP.createArchive(entries: [
                .init(path: "3D/3dmodel.model", data: triangle),
                .init(path: "Metadata/other.txt", data: Data("x".utf8)),
            ], deflate: deflate, zip64Offsets: true))
            XCTAssertEqual(result.totalTriangles, 1)
        }
    }

    func testParseCube() throws {
        let vertices: [SIMD3<Float>] = [
            SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0),
            SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(1, 1, 1), SIMD3(0, 1, 1),
        ]
        let triangles: [(Int, Int, Int)] = [
            (0, 1, 2), (0, 2, 3),
            (4, 6, 5), (4, 7, 6),
            (0, 4, 5), (0, 5, 1),
            (3, 2, 6), (3, 6, 7),
            (0, 3, 7), (0, 7, 4),
            (1, 5, 6), (1, 6, 2),
        ]
        let xml = makeModelXML(vertices: vertices, triangles: triangles)
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].mesh.vertices.count, 8)
        XCTAssertEqual(items[0].mesh.triangles.count, 12)
    }

    func testMultipleObjects() throws {
        let xml = makeMultiObjectModelXML(objects: [
            (vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
             triangles: [(0, 1, 2)]),
            (vertices: [SIMD3(2, 0, 0), SIMD3(3, 0, 0), SIMD3(2, 1, 0)],
             triangles: [(0, 1, 2)]),
        ])
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        XCTAssertEqual(items.count, 2)
        // Each object should have its own vertices and correct triangle indices
        XCTAssertEqual(items[0].mesh.vertices.count, 3)
        XCTAssertEqual(items[0].mesh.triangles.count, 1)
        XCTAssertEqual(items[1].mesh.vertices.count, 3)
        XCTAssertEqual(items[1].mesh.triangles.count, 1)
        // Triangle indices are per-object (not offset)
        XCTAssertEqual(items[1].mesh.triangles[0].0, 0)
        XCTAssertEqual(items[1].mesh.triangles[0].1, 1)
        XCTAssertEqual(items[1].mesh.triangles[0].2, 2)
    }

    func testMultipleModelFiles() throws {
        let xml1 = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let xml2 = makeModelXML(
            vertices: [SIMD3(5, 0, 0), SIMD3(6, 0, 0), SIMD3(5, 1, 0), SIMD3(6, 1, 0)],
            triangles: [(0, 1, 2), (1, 3, 2)]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml1),
            .init(path: "3D/Objects/part.model", data: xml2),
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        // Both files define an object 1. Ids are scoped per file, so each file's build item
        // gets its own mesh rather than one overwriting the other.
        XCTAssertEqual(result.items.count, 2)
        XCTAssertEqual(result.totalVertices, 7)
    }

    /// A root model whose containers pull meshes from other files by `p:path`, the way
    /// Bambu Studio and the 3MF production extension lay a package out.
    private func makeProductionRoot(_ components: [(containerID: Int, path: String?, objectID: Int)]) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\""
        xml += " xmlns:p=\"http://schemas.microsoft.com/3dmanufacturing/production/2015/06\"><resources>"
        for c in components {
            let pathAttr = c.path.map { " p:path=\"\($0)\"" } ?? ""
            xml += "<object id=\"\(c.containerID)\" type=\"model\"><components>"
            xml += "<component\(pathAttr) objectid=\"\(c.objectID)\"/></components></object>"
        }
        xml += "</resources><build>"
        for c in components { xml += "<item objectid=\"\(c.containerID)\"/>" }
        xml += "</build></model>"
        return Data(xml.utf8)
    }

    func testComponentPathsResolveObjectsWithTheSameIdInDifferentFiles() throws {
        // Ids are scoped per file: both part files hold an object 1, and each container
        // must get the mesh from the file it names.
        let triangle = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let square = makeModelXML(
            vertices: [SIMD3(5, 0, 0), SIMD3(6, 0, 0), SIMD3(5, 1, 0), SIMD3(6, 1, 0)],
            triangles: [(0, 1, 2), (1, 3, 2)]
        )
        let result = try parseArchive(MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: makeProductionRoot([
                (10, "/3D/Objects/a.model", 1),
                (11, "/3D/Objects/b.model", 1),
            ])),
            .init(path: "3D/Objects/a.model", data: triangle),
            .init(path: "3D/Objects/b.model", data: square),
        ]))
        // makeModelXML also gives each part file a build item of its own; the root's two
        // containers must still resolve to one triangle and one square.
        let triangleCounts = result.items.map { $0.mesh.triangles.count }.sorted()
        XCTAssertEqual(triangleCounts.filter { $0 == 1 }.count, triangleCounts.filter { $0 == 2 }.count)
        XCTAssertTrue(triangleCounts.contains(1))
        XCTAssertTrue(triangleCounts.contains(2))
    }

    func testComponentWithoutPathFallsBackToObjectInAnotherFile() throws {
        // Not spec-conformant, but seen in the wild: a component naming an id that only
        // exists in another file, with no p:path. It should still find the mesh.
        var part = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        part += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\"><resources>"
        part += "<object id=\"7\" type=\"model\"><mesh><vertices>"
        part += "<vertex x=\"0\" y=\"0\" z=\"0\"/><vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/>"
        part += "</vertices><triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles></mesh></object>"
        part += "</resources><build/></model>"

        let result = try parseArchive(MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: makeProductionRoot([(10, nil, 7)])),
            .init(path: "3D/Objects/part.model", data: Data(part.utf8)),
        ]))
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.totalTriangles, 1)
    }

    func testInvalidArchive() throws {
        let garbage = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01, 0x02, 0x03])
        let url = try writeTempFile(garbage)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try ThreeMFParser.parse(fileAt: url)) { error in
            guard let parserError = error as? ThreeMFParserError else {
                return XCTFail("Expected ThreeMFParserError, got \(error)")
            }
            if case .cannotOpenArchive = parserError { /* expected */ } else {
                XCTFail("Expected cannotOpenArchive, got \(parserError)")
            }
        }
    }

    func testMissingModelEntry() throws {
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "readme.txt", data: Data("hello".utf8))
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try ThreeMFParser.parse(fileAt: url)) { error in
            guard let parserError = error as? ThreeMFParserError else {
                return XCTFail("Expected ThreeMFParserError, got \(error)")
            }
            if case .modelEntryNotFound = parserError { /* expected */ } else {
                XCTFail("Expected modelEntryNotFound, got \(parserError)")
            }
        }
    }

    func testEmptyMesh() throws {
        let xml = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
        <resources><object id="1" type="model"><mesh>
        <vertices></vertices><triangles></triangles>
        </mesh></object></resources>
        <build><item objectid="1"/></build></model>
        """.utf8)
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try ThreeMFParser.parse(fileAt: url)) { error in
            guard let parserError = error as? ThreeMFParserError else {
                return XCTFail("Expected ThreeMFParserError, got \(error)")
            }
            if case .parsingFailed = parserError { /* expected */ } else {
                XCTFail("Expected parsingFailed, got \(parserError)")
            }
        }
    }

    // MARK: - Color Parsing Tests

    func testParseWithColors() throws {
        let xml = makeColorModelXML(
            colors: ["#FF0000", "#00FF00"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 0, p2: 0, p3: 0)]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        let mesh = items[0].mesh
        XCTAssertNotNil(mesh.triangleColors)
        XCTAssertEqual(mesh.triangleColors?.count, 1)

        let (c0, c1, c2) = mesh.triangleColors![0]
        // All three vertices should be red (#FF0000)
        XCTAssertEqual(c0.x, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c0.z, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c1, c0)
        XCTAssertEqual(c2, c0)
    }

    func testParseObjectDefaultColor() throws {
        // Object has pid=1 pindex=1 (green), triangles inherit it
        let xml = makeColorModelXML(
            colors: ["#FF0000", "#00FF00"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: nil, p1: nil, p2: nil, p3: nil)],
            objectPID: 1,
            objectPIndex: 1
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        let mesh = items[0].mesh
        XCTAssertNotNil(mesh.triangleColors)
        let (c0, _, _) = mesh.triangleColors![0]
        // pindex=1 → green
        XCTAssertEqual(c0.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c0.z, 0.0, accuracy: 1e-3)
    }

    func testParsePerTriangleColorOverride() throws {
        // Object default is red (pindex=0), but triangle overrides with green (p1=1)
        let xml = makeColorModelXML(
            colors: ["#FF0000", "#00FF00"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 1, p2: 1, p3: 1)],
            objectPID: 1,
            objectPIndex: 0
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        let mesh = items[0].mesh
        let (c0, c1, c2) = mesh.triangleColors![0]
        // Override: all green
        XCTAssertEqual(c0.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c1, c0)
        XCTAssertEqual(c2, c0)
    }

    func testParseVertexColorInterpolation() throws {
        // p1=0 (red), p2=1 (green), p3=2 (blue) — three different colors per vertex
        let xml = makeColorModelXML(
            colors: ["#FF0000", "#00FF00", "#0000FF"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 0, p2: 1, p3: 2)]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        let mesh = items[0].mesh
        let (c0, c1, c2) = mesh.triangleColors![0]
        // Vertex 0: red
        XCTAssertEqual(c0.x, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c0.z, 0.0, accuracy: 1e-3)
        // Vertex 1: green
        XCTAssertEqual(c1.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c1.y, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c1.z, 0.0, accuracy: 1e-3)
        // Vertex 2: blue
        XCTAssertEqual(c2.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c2.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c2.z, 1.0, accuracy: 1e-3)
    }

    func testParseNoColorsMeansNil() throws {
        // Standard model without any basematerials → triangleColors should be nil
        let xml = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        XCTAssertNil(items[0].mesh.triangleColors)
    }

    // MARK: - Color Group Tests (Materials & Properties extension)

    func testParseColorGroup() throws {
        // Painted multi-colour models use <m:colorgroup>, not <basematerials>.
        let colors = try parseColors(makeColorGroupModelXML(
            colors: ["#FF0000", "#00FF00"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 0, p2: 0, p3: 0)]
        ))
        XCTAssertNotNil(colors)
        XCTAssertEqual(colors?.count, 1)
        let (c0, c1, c2) = colors![0]
        XCTAssertEqual(c0.x, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c0.z, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c1, c0)
        XCTAssertEqual(c2, c0)
    }

    func testParseColorGroupWithoutNamespacePrefix() throws {
        // Same document, default-namespaced rather than prefixed.
        let colors = try parseColors(makeColorGroupModelXML(
            colors: ["#FF0000", "#00FF00"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 1, p2: 1, p3: 1)],
            prefix: ""
        ))
        let (c0, _, _) = try XCTUnwrap(colors?.first)
        XCTAssertEqual(c0.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 1.0, accuracy: 1e-3)
    }

    func testParseColorGroupPerVertexColors() throws {
        // Per-vertex indices are how a paint brush stroke is represented across a triangle.
        let colors = try parseColors(makeColorGroupModelXML(
            colors: ["#FF0000", "#00FF00", "#0000FF"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 0, p2: 1, p3: 2)]
        ))
        let (c0, c1, c2) = try XCTUnwrap(colors?.first)
        XCTAssertEqual(c0.x, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c1.y, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c2.z, 1.0, accuracy: 1e-3)
    }

    func testParseColorGroupObjectLevelDefault() throws {
        // Object-level pid/pindex with no per-triangle override.
        let colors = try parseColors(makeColorGroupModelXML(
            colors: ["#FF0000", "#00FF00"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: nil, p1: nil, p2: nil, p3: nil)],
            objectPID: 1,
            objectPIndex: 1
        ))
        let (c0, _, _) = try XCTUnwrap(colors?.first)
        XCTAssertEqual(c0.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 1.0, accuracy: 1e-3)
    }

    func testParseColorGroupAlpha() throws {
        // #RRGGBBAA — colorgroup entries carry alpha, unlike most displaycolor values.
        let colors = try parseColors(makeColorGroupModelXML(
            colors: ["#FF000080"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 0, p2: 0, p3: 0)]
        ))
        let (c0, _, _) = try XCTUnwrap(colors?.first)
        XCTAssertEqual(c0.x, 1.0, accuracy: 1e-3)
        XCTAssertEqual(c0.w, 128.0 / 255.0, accuracy: 1e-3)
    }

    func testColorGroupCoexistsWithBaseMaterials() throws {
        // Both resource kinds share one id space; a triangle's pid picks between them.
        let baseMaterials = "<basematerials id=\"1\"><base displaycolor=\"#FF0000\"/></basematerials>"
        let colors = try parseColors(makeColorGroupModelXML(
            colors: ["#0000FF"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(1, 1, 0)],
            triangles: [
                (v1: 0, v2: 1, v3: 2, pid: 1, p1: 0, p2: 0, p3: 0),   // basematerials → red
                (v1: 1, v2: 3, v3: 2, pid: 2, p1: 0, p2: 0, p3: 0),   // colorgroup    → blue
            ],
            groupID: 2,
            extraResources: baseMaterials
        ))
        XCTAssertEqual(colors?.count, 2)
        let (red, _, _) = try XCTUnwrap(colors?[0])
        let (blue, _, _) = try XCTUnwrap(colors?[1])
        XCTAssertEqual(red.x, 1.0, accuracy: 1e-3)
        XCTAssertEqual(red.z, 0.0, accuracy: 1e-3)
        XCTAssertEqual(blue.x, 0.0, accuracy: 1e-3)
        XCTAssertEqual(blue.z, 1.0, accuracy: 1e-3)
    }

    func testColorGroupUnknownIndexFallsBackToGray() throws {
        // A p1 past the end of the group must not crash or read out of bounds.
        let colors = try parseColors(makeColorGroupModelXML(
            colors: ["#FF0000"],
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(v1: 0, v2: 1, v3: 2, pid: 1, p1: 7, p2: 7, p3: 7)]
        ))
        let (c0, _, _) = try XCTUnwrap(colors?.first)
        XCTAssertEqual(c0.x, 0.75, accuracy: 1e-3)
        XCTAssertEqual(c0.y, 0.75, accuracy: 1e-3)
        XCTAssertEqual(c0.z, 0.75, accuracy: 1e-3)
    }

    // MARK: - Real File Fixture

    func testParsesRealColourCubeFile() throws {
        // A genuine .3mf on disk — real ZIP container, [Content_Types].xml, OPC
        // relationships — rather than an XML string assembled in the test. Guards the
        // whole path from archive to per-triangle colour. Located via #filePath so the
        // fixture needs no bundle-resource wiring in the project file.
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/colour-cube.3mf")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: fixture.path),
                          "fixture missing at \(fixture.path)")

        let result = try ThreeMFParser.parse(fileAt: fixture)
        XCTAssertEqual(result.metadata.title, "Colour Cube")
        XCTAssertEqual(result.totalTriangles, 12)
        XCTAssertTrue(result.hasColors)

        let dims = try XCTUnwrap(result.dimensions)
        XCTAssertEqual(dims.x, 20, accuracy: 1e-3)
        XCTAssertEqual(dims.y, 20, accuracy: 1e-3)
        XCTAssertEqual(dims.z, 20, accuracy: 1e-3)

        // Six faces, two triangles each, one colour per face in fixture order.
        let expected: [SIMD4<Float>] = [
            SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 1, 1),
            SIMD4(1, 1, 0, 1), SIMD4(1, 0, 1, 1), SIMD4(0, 1, 1, 1),
        ]
        let colors = try XCTUnwrap(result.items[0].mesh.triangleColors)
        XCTAssertEqual(colors.count, 12)
        for (index, tri) in colors.enumerated() {
            let want = expected[index / 2]
            XCTAssertEqual(tri.0, want, "triangle \(index) vertex 0")
            XCTAssertEqual(tri.1, want, "triangle \(index) vertex 1")
            XCTAssertEqual(tri.2, want, "triangle \(index) vertex 2")
        }

        // All six face colours must be distinct — a regression that collapsed everything
        // to one colour would still satisfy a laxer check.
        XCTAssertEqual(Set(colors.map { "\($0.0)" }).count, 6)
    }

    // MARK: - Slicer Project Metadata (Bambu Studio / OrcaSlicer)

    /// Builds a package shaped the way Bambu Studio and OrcaSlicer write one: container
    /// objects whose geometry lives in component meshes, with filament slots, boolean-part
    /// roles and plate assignments held in sidecar files under `Metadata/`.
    private func makeSlicerProjectArchive(
        filamentColours: [String],
        objects: [(id: Int, extruder: Int?, components: [Int])],
        meshes: [Int],
        negativeParts: [Int: [Int]] = [:],
        partExtruders: [Int: [Int: Int]] = [:],
        paints: [Int: [String]] = [:],
        plates: [[Int]],
        plateNames: [String?] = [],
        projectSettings: [String: Any] = [:],
        sliceInfo: String? = nil,
        includeMetadata: Bool = true
    ) -> Data {
        var model = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        model += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
        model += "<resources>"
        for meshID in meshes {
            model += "<object id=\"\(meshID)\" type=\"model\"><mesh><vertices>"
            model += "<vertex x=\"0\" y=\"0\" z=\"0\"/><vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/>"
            model += "</vertices><triangles>"
            // One triangle per paint value ("" for unpainted), or a single plain one.
            for paint in paints[meshID] ?? [""] {
                model += "<triangle v1=\"0\" v2=\"1\" v3=\"2\""
                model += paint.isEmpty ? "/>" : " paint_color=\"\(paint)\"/>"
            }
            model += "</triangles></mesh></object>"
        }
        for object in objects {
            model += "<object id=\"\(object.id)\" type=\"model\"><components>"
            for component in object.components {
                model += "<component objectid=\"\(component)\"/>"
            }
            model += "</components></object>"
        }
        model += "</resources><build>"
        for object in objects {
            model += "<item objectid=\"\(object.id)\"/>"
        }
        model += "</build></model>"

        var entries: [MiniZIP.Entry] = [.init(path: "3D/3dmodel.model", data: Data(model.utf8))]

        if includeMetadata {
            var settings: [String: Any] = ["filament_colour": filamentColours, "filament_type": ["PLA"]]
            settings.merge(projectSettings) { _, new in new }
            let settingsData = try! JSONSerialization.data(withJSONObject: settings)
            entries.append(.init(path: "Metadata/project_settings.config", data: settingsData))

            var config = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><config>"
            for object in objects {
                config += "<object id=\"\(object.id)\">"
                config += "<metadata key=\"name\" value=\"object\(object.id)\"/>"
                if let extruder = object.extruder {
                    config += "<metadata key=\"extruder\" value=\"\(extruder)\"/>"
                }
                for component in object.components {
                    let subtype = negativeParts[object.id]?.contains(component) == true ? "negative_part" : "normal_part"
                    config += "<part id=\"\(component)\" subtype=\"\(subtype)\">"
                    // Parts carry their own extruder key; it must not be read as the object's.
                    let slot = partExtruders[object.id]?[component] ?? 0
                    config += "<metadata key=\"extruder\" value=\"\(slot)\"/>"
                    config += "</part>"
                }
                config += "</object>"
            }
            for (index, plate) in plates.enumerated() {
                config += "<plate><metadata key=\"plater_id\" value=\"\(index + 1)\"/>"
                if index < plateNames.count, let name = plateNames[index] {
                    config += "<metadata key=\"plater_name\" value=\"\(name)\"/>"
                }
                for objectID in plate {
                    config += "<model_instance><metadata key=\"object_id\" value=\"\(objectID)\"/>"
                    config += "<metadata key=\"instance_id\" value=\"0\"/></model_instance>"
                }
                config += "</plate>"
            }
            config += "</config>"
            entries.append(.init(path: "Metadata/model_settings.config", data: Data(config.utf8)))
        }
        if let sliceInfo {
            entries.append(.init(path: "Metadata/slice_info.config", data: Data(sliceInfo.utf8)))
        }

        return MiniZIP.createArchive(entries: entries)
    }

    private func parseArchive(_ data: Data) throws -> ParseResult {
        let url = try writeTempFile(data)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ThreeMFParser.parse(fileAt: url)
    }

    // MARK: - Sliced packages (.gcode.3mf)

    /// Shaped like Bambu Studio's "Export plate sliced file": an empty model, and each
    /// plate's print under Metadata/.
    private func makeSlicedArchive(plates: [Int: Data]) -> Data {
        let model = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<model unit=\"millimeter\" xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
            + "<metadata name=\"Application\">BambuStudio-01.07.08.02</metadata><resources></resources><build/></model>"
        var entries: [MiniZIP.Entry] = [.init(path: "3D/3dmodel.model", data: Data(model.utf8))]
        for (plate, gcode) in plates.sorted(by: { $0.key < $1.key }) {
            entries.append(.init(path: "Metadata/plate_\(plate).gcode", data: gcode))
            entries.append(.init(path: "Metadata/plate_\(plate).gcode.md5", data: Data("0".utf8)))
        }
        return MiniZIP.createArchive(entries: entries)
    }

    private func colourCubeGCode() throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/colour-cube.gcode")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "fixture missing")
        return try Data(contentsOf: url)
    }

    func testSlicedPackageHasNoMeshButCarriesItsPrint() throws {
        let gcode = try colourCubeGCode()
        let url = try writeTempFile(makeSlicedArchive(plates: [1: gcode]))
        defer { try? FileManager.default.removeItem(at: url) }

        // No mesh at all: the model parse fails, and the print is what is left to show.
        XCTAssertThrowsError(try ThreeMFParser.parse(fileAt: url))
        XCTAssertEqual(try ThreeMFParser.slicedPlates(fileAt: url), [1])
        let path = try ThreeMFParser.slicedToolpath(fileAt: url, plate: 1)
        let direct = try GCodeParser.parse(gcode)
        XCTAssertGreaterThan(path.segmentCount, 1000)
        XCTAssertEqual(path.points, direct.points)
        XCTAssertEqual(path.layers, direct.layers)
    }

    func testSlicedPlatesAreNumberedNotListed() throws {
        let gcode = Data("G1 X1 Y1 E1\n".utf8)
        let url = try writeTempFile(makeSlicedArchive(plates: [10: gcode, 2: gcode, 1: gcode]))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try ThreeMFParser.slicedPlates(fileAt: url), [1, 2, 10])
        XCTAssertNil(ThreeMFParser.slicedPlateNumber("Metadata/plate_1.gcode.md5"))
        XCTAssertNil(ThreeMFParser.slicedPlateNumber("Metadata/plate_1.png"))
    }

    func testSlicedPackageOpensOnItsFirstPrintAndPagesPastEmptyPlates() throws {
        let print = Data("G1 X1 Y1 E1\nG1 X2 Y1 E2\n".utf8)
        let nothing = Data("G28\n".utf8)   // homes, and lays down no plastic
        let url = try writeTempFile(makeSlicedArchive(plates: [1: nothing, 2: print, 3: nothing, 5: print]))
        defer { try? FileManager.default.removeItem(at: url) }

        let opened = try XCTUnwrap(ThreeMFParser.SlicedPackage.open(fileAt: url, segmentLimit: .max))
        XCTAssertEqual(opened.package.plates, [1, 2, 3, 5])
        XCTAssertEqual(opened.package.index, 1, "plate 1 prints nothing, so plate 2 is the one on show")
        XCTAssertGreaterThan(opened.path.segmentCount, 0)

        // Forward from plate 2: plate 3 is passed over for plate 5.
        XCTAssertEqual(opened.package.toolpath(at: 2, stepping: 1, segmentLimit: .max)?.index, 3)
        // Back from plate 2: plate 1 is passed over, wrapping round to plate 5.
        XCTAssertEqual(opened.package.toolpath(at: 0, stepping: -1, segmentLimit: .max)?.index, 3)

        // With nowhere else to go, paging stays where it is.
        var alone = opened.package
        alone.index = 3
        XCTAssertEqual(alone.toolpath(at: 0, stepping: 1, segmentLimit: .max)?.index, 1)
        let single = try writeTempFile(makeSlicedArchive(plates: [1: nothing, 2: print]))
        defer { try? FileManager.default.removeItem(at: single) }
        let only = try XCTUnwrap(ThreeMFParser.SlicedPackage.open(fileAt: single, segmentLimit: .max))
        XCTAssertNil(only.package.toolpath(at: 0, stepping: 1, segmentLimit: .max))
    }

    func testSlicedPackageWithNoPrintsIsNotOne() throws {
        let url = try writeTempFile(makeSlicedArchive(plates: [1: Data("G28\n".utf8)]))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(try ThreeMFParser.SlicedPackage.open(fileAt: url, segmentLimit: .max))
    }

    func testSlicedPackageOfALaterPlateUsesThatPlatesPicture() throws {
        let model = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<model unit=\"millimeter\" xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
            + "<resources></resources><build/></model>"
        let url = try writeTempFile(MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: Data(model.utf8)),
            .init(path: "Metadata/plate_3.gcode", data: Data("G1 X1 Y1 E1\n".utf8)),
            .init(path: "Metadata/plate_3_small.png", data: Data("small".utf8)),
            .init(path: "Metadata/plate_3.png", data: Data("three".utf8)),
            .init(path: "Metadata/plate_12.png", data: Data("twelve".utf8)),
        ]))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try ThreeMFParser.extractEmbeddedThumbnail(fileAt: url), Data("three".utf8))
    }

    func testProjectWithoutGCodeHasNoSlicedPlates() throws {
        let url = try writeTempFile(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"], objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10], plates: [[2]]))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try ThreeMFParser.slicedPlates(fileAt: url), [])
    }

    func testPaintColorDecodesToFilamentSlot() {
        func slot(_ value: String) -> UInt8 {
            Array(value.utf8).withUnsafeBufferPointer(FastModelParser.paintSlot)
        }
        XCTAssertEqual(slot("4"), 1)
        XCTAssertEqual(slot("8"), 2)
        XCTAssertEqual(slot("0C"), 3)
        XCTAssertEqual(slot("1C"), 4)
        XCTAssertEqual(slot("EC"), 17)
        XCTAssertEqual(slot("0FC"), 18, "each 0xF adds a further 15")
        XCTAssertEqual(slot("0"), 0, "an unpainted leaf")
        XCTAssertEqual(slot(""), 0)
        // Paint over part of a triangle has no single slot without the triangle to split.
        XCTAssertEqual(slot("8442"), 0)
        XCTAssertEqual(slot("zz"), 0, "not hex")
    }

    func testPartlyPaintedTriangleIsSplitAlongThePaint() {
        let corners = (SIMD3<Float>(0, 0, 0), SIMD3<Float>(2, 0, 0), SIMD3<Float>(0, 2, 0))
        func split(_ value: String) -> (slot: UInt8, pieces: [FastModelParser.PaintPiece]) {
            var pieces: [FastModelParser.PaintPiece] = []
            let slot = Array(value.utf8).withUnsafeBufferPointer {
                FastModelParser.paintSlot($0, corners: corners, pieces: &pieces)
            }
            return (slot, pieces)
        }

        // Read backwards: 2 = the two sides meeting at the first corner are split, then
        // the three parts last first: slot 1, slot 1, slot 2.
        let three = split("8442").pieces
        XCTAssertEqual(three.map(\.slot), [2, 1, 1])
        XCTAssertEqual([three[0].a, three[0].b, three[0].c],
                       [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)], "the corner the split starts from")
        XCTAssertEqual([three[2].a, three[2].b, three[2].c],
                       [SIMD3(2, 0, 0), SIMD3(0, 2, 0), SIMD3(0, 1, 0)])

        // 6 = the same split starting from the second corner.
        let turned = split("8446").pieces
        XCTAssertEqual([turned[0].a, turned[0].b, turned[0].c],
                       [SIMD3(2, 0, 0), SIMD3(1, 1, 0), SIMD3(1, 0, 0)])

        // One side split, and the second half split again: slots 3 and 1 in the quarters.
        let nested = split("80C411").pieces
        XCTAssertEqual(nested.map(\.slot), [3, 1, 2])
        XCTAssertEqual([nested[2].a, nested[2].b, nested[2].c],
                       [SIMD3(0, 0, 0), SIMD3(2, 0, 0), SIMD3(1, 1, 0)], "the unsplit half")

        // Parts that came out the same colour need no splitting.
        let whole = split("84411")
        XCTAssertEqual(whole.slot, 0)
        XCTAssertEqual(whole.pieces.map(\.slot), [2, 1], "one half whole, not its two quarters")
        XCTAssertEqual(split("441").slot, 1)
        XCTAssertTrue(split("441").pieces.isEmpty)
        XCTAssertEqual(split("4443").pieces.map(\.slot), [0, 1, 1, 1], "cut short: unpainted from there")
    }

    func testSplitPaintLeavesTheModelsOwnCountsAlone() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#808000", "#008040", "#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            paints: [10: ["", "8442", "0C"]],
            plates: [[2]]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertEqual(mesh.trianglePaints, [0, 2, 1, 1, 3])
        XCTAssertEqual(mesh.triangles.count, 5)
        XCTAssertEqual(result.totalTriangles, 3)
        XCTAssertEqual(result.totalVertices, 3)
        XCTAssertEqual(mesh.colors(ofTriangle: 1)?.0, SIMD4<Float>(0, 128.0 / 255, 64.0 / 255, 1))
        XCTAssertEqual(mesh.colors(ofTriangle: 2)?.0, SIMD4<Float>(128.0 / 255, 128.0 / 255, 0, 1))
    }

    func testPaintedFilamentOutranksTheObjectsOwn() throws {
        // Filling a whole object with the paint bucket leaves its extruder at 1 and paints
        // every triangle instead. With one slot throughout it stays a single colour.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#808000", "#008040", "#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            paints: [10: ["8", "8"]],
            plates: [[2]]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertNil(mesh.trianglePaints)
        XCTAssertEqual(mesh.uniformColor, SIMD4<Float>(0, 128.0 / 255, 64.0 / 255, 1))
    }

    func testPartlyPaintedMeshKeepsTheObjectsFilamentWhereUnpainted() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#808000", "#008040", "#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            paints: [10: ["", "0C", "8", "7C"]],
            plates: [[2]]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertEqual(mesh.trianglePaints, [0, 3, 2, 10])
        let olive = SIMD4<Float>(128.0 / 255, 128.0 / 255, 0, 1)
        XCTAssertEqual(mesh.colors(ofTriangle: 0)?.0, olive, "unpainted: the object's filament")
        XCTAssertEqual(mesh.colors(ofTriangle: 1)?.0, SIMD4<Float>(1, 0, 0, 1))
        XCTAssertEqual(mesh.colors(ofTriangle: 2)?.0, SIMD4<Float>(0, 128.0 / 255, 64.0 / 255, 1))
        XCTAssertEqual(mesh.colors(ofTriangle: 3)?.0, olive, "a slot the palette lacks")
        XCTAssertTrue(result.hasColors)

        let geometry = SceneBuilder.buildGeometry(from: mesh)
        let source = try XCTUnwrap(geometry.sources.first { $0.semantic == .color })
        XCTAssertEqual(source.vectorCount, 12)
        let stored = source.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        XCTAssertEqual(Array(stored[12..<16]), [1, 0, 0, 1], "the second triangle is red")
    }

    func testPaintIsIgnoredWithoutAPalette() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: [],
            objects: [(id: 2, extruder: nil, components: [10])],
            meshes: [10],
            paints: [10: ["8", "4"]],
            plates: [[2]]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertNil(mesh.trianglePaints)
        XCTAssertFalse(mesh.hasColors)
    }

    // MARK: - PrusaSlicer paint

    /// Builds a package shaped the way PrusaSlicer writes one: each object a single mesh
    /// placed by a build item, paint in `slic3rpe:mmu_segmentation`, the palette in
    /// `Metadata/Slic3r_PE.config` and object extruders in `Metadata/Slic3r_PE_model.config`.
    private func makePrusaProjectArchive(
        config: String,
        objects: [(id: Int, extruder: Int?, paints: [String])],
        volumes: [Int: [(triangles: Int, extruder: Int?, type: String)]] = [:]
    ) -> Data {
        var model = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        model += "<model unit=\"millimeter\" xml:lang=\"en-US\""
        model += " xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\""
        model += " xmlns:slic3rpe=\"http://schemas.slic3r.org/3mf/2017/06\">"
        model += "<metadata name=\"Application\">PrusaSlicer-2.9.0</metadata><resources>"
        for object in objects {
            model += "<object id=\"\(object.id)\" type=\"model\"><mesh><vertices>"
            // A triangle of its own for each, one unit higher than the last, so geometry
            // that should be dropped shows in the bounds.
            for z in object.paints.indices {
                model += "<vertex x=\"0\" y=\"0\" z=\"\(z)\"/><vertex x=\"1\" y=\"0\" z=\"\(z)\"/><vertex x=\"0\" y=\"1\" z=\"\(z)\"/>"
            }
            model += "</vertices><triangles>"
            for (i, paint) in object.paints.enumerated() {
                model += "<triangle v1=\"\(3 * i)\" v2=\"\(3 * i + 1)\" v3=\"\(3 * i + 2)\""
                model += paint.isEmpty ? "/>" : " slic3rpe:mmu_segmentation=\"\(paint)\"/>"
            }
            model += "</triangles></mesh></object>"
        }
        model += "</resources><build>"
        for object in objects {
            model += "<item objectid=\"\(object.id)\" printable=\"1\"/>"
        }
        model += "</build></model>"

        var settings = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<config>\n"
        for object in objects {
            settings += " <object id=\"\(object.id)\" instances_count=\"1\">\n"
            settings += "  <metadata type=\"object\" key=\"name\" value=\"object\(object.id)\"/>\n"
            if let extruder = object.extruder {
                settings += "  <metadata type=\"object\" key=\"extruder\" value=\"\(extruder)\"/>\n"
            }
            var first = 0
            for volume in volumes[object.id] ?? [(object.paints.count, nil, "ModelPart")] {
                settings += "  <volume firstid=\"\(first)\" lastid=\"\(first + volume.triangles - 1)\">\n"
                settings += "   <metadata type=\"volume\" key=\"volume_type\" value=\"\(volume.type)\"/>\n"
                if let extruder = volume.extruder {
                    settings += "   <metadata type=\"volume\" key=\"extruder\" value=\"\(extruder)\"/>\n"
                }
                settings += "  </volume>\n"
                first += volume.triangles
            }
            settings += " </object>\n"
        }
        settings += "</config>\n"

        return MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: Data(model.utf8)),
            .init(path: "Metadata/Slic3r_PE.config", data: Data(config.utf8)),
            .init(path: "Metadata/Slic3r_PE_model.config", data: Data(settings.utf8)),
        ])
    }

    private let prusaConfig = """
        ; generated by PrusaSlicer 2.9.0+MacOS-arm64 on 2026-11-11 at 10:00:00 UTC
        ; extruder_colour = "";#00FF00;""
        ; filament_colour = #FF0000;#0000FF;#FFFF00
        ; filament_settings_id = "Prusament PLA";"Prusament PLA";"Prusament PETG"
        ; layer_height = 0.2
        """

    func testPrusaConfigColoursFallBackToTheFilament() {
        let colours = SlicerProject.filamentColors(fromPrusaConfig: SlicerProject.prusaConfigValues(Data(prusaConfig.utf8)))
        XCTAssertEqual(colours, [SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 1, 0, 1), SIMD4<Float>(1, 1, 0, 1)])
    }

    func testPrusaPrintProfile() throws {
        let config = """
            ; bed_shape = 0x0,248x0,248x205,0x205
            ; filament_type = PETG;PETG;PLA
            ; fill_density = 15%
            ; layer_height = 0.2
            ; nozzle_diameter = 0.4,0.4,0.4
            ; printer_model = COREONE_INDX8T
            ; printer_settings_id = Prusa CORE One INDX 8T HF0.4 nozzle
            ; support_material = 1
            ; filament_colour = #FF8000;#FF8000;#FF8000
            """
        let result = try parseArchive(makePrusaProjectArchive(
            config: config,
            objects: [(id: 1, extruder: nil, paints: [""])]
        ))
        let settings = try XCTUnwrap(result.printSettings)
        XCTAssertEqual(settings.summary, ["Prusa CORE One INDX 8T", "0.4 mm nozzle", "0.2 mm layers",
                                          "PETG, PLA", "15% infill", "Supports"])
        XCTAssertEqual(settings.bedSize, SIMD2<Float>(248, 205))
    }

    func testPrusaPrinterFallsBackToTheModelID() {
        let settings = PrintSettings(keyValues: ["printer_model": "MK3S", "printer_settings_id": "",
                                                   "nozzle_diameter": "0.6"])
        XCTAssertEqual(settings.summary, ["MK3S", "0.6 mm nozzle"])
        let named = PrintSettings(keyValues: ["printer_settings_id": "Original Prusa i3 MK3S & MK3S+ 0.6 nozzle"])
        XCTAssertEqual(named.printer, "Original Prusa i3 MK3S & MK3S+")
    }

    func testPrusaPaintTakesExtruderColours() throws {
        let result = try parseArchive(makePrusaProjectArchive(
            config: prusaConfig,
            objects: [(id: 1, extruder: nil, paints: ["", "8", "0C"])]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertEqual(mesh.trianglePaints, [0, 2, 3])
        XCTAssertEqual(mesh.colors(ofTriangle: 0)?.0, SIMD4<Float>(1, 0, 0, 1), "unpainted: the first extruder")
        XCTAssertEqual(mesh.colors(ofTriangle: 1)?.0, SIMD4<Float>(0, 1, 0, 1), "the extruder's own colour")
        XCTAssertEqual(mesh.colors(ofTriangle: 2)?.0, SIMD4<Float>(1, 1, 0, 1), "a blank extruder takes its filament's")
        XCTAssertTrue(result.hasColors)
    }

    func testPrusaPartlyPaintedTriangleIsSplit() throws {
        // One side split from corner 0, its halves painted slot 1 and slot 2 (children last first).
        let result = try parseArchive(makePrusaProjectArchive(
            config: prusaConfig,
            objects: [(id: 1, extruder: nil, paints: ["841"])]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertEqual(mesh.trianglePaints, [2, 1])
        XCTAssertEqual(mesh.triangles.count, 2)
        XCTAssertEqual(result.totalTriangles, 1, "the file's own triangle count")
    }

    func testPrusaObjectExtruderColoursUnpaintedTriangles() throws {
        let result = try parseArchive(makePrusaProjectArchive(
            config: prusaConfig,
            objects: [(id: 1, extruder: 2, paints: ["", "4"]),
                      (id: 2, extruder: nil, paints: [""])]
        ))
        let painted = try XCTUnwrap(result.items.first { $0.mesh.trianglePaints != nil }?.mesh)
        XCTAssertEqual(painted.colors(ofTriangle: 0)?.0, SIMD4<Float>(0, 1, 0, 1), "the object's extruder")
        XCTAssertEqual(painted.colors(ofTriangle: 1)?.0, SIMD4<Float>(1, 0, 0, 1))
        let plain = try XCTUnwrap(result.items.first { $0.mesh.trianglePaints == nil }?.mesh)
        XCTAssertEqual(plain.uniformColor, SIMD4<Float>(1, 0, 0, 1), "no extruder of its own: the first")
    }

    func testPrusaPartsTakeTheirOwnFilament() throws {
        // One object of two parts: the first given filament 2, the second left on the
        // object's (0 means the object's, as does no key at all).
        let result = try parseArchive(makePrusaProjectArchive(
            config: prusaConfig,
            objects: [(id: 1, extruder: 3, paints: ["", "", "", ""])],
            volumes: [1: [(2, 2, "ModelPart"), (1, 0, "ModelPart"), (1, nil, "ModelPart")]]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertEqual((0..<4).map { mesh.colors(ofTriangle: $0)?.0 }, [
            SIMD4<Float>(0, 1, 0, 1), SIMD4<Float>(0, 1, 0, 1),
            SIMD4<Float>(1, 1, 0, 1), SIMD4<Float>(1, 1, 0, 1),
        ])
    }

    func testPrusaPaintOutranksThePartsFilament() throws {
        let result = try parseArchive(makePrusaProjectArchive(
            config: prusaConfig,
            objects: [(id: 1, extruder: nil, paints: ["", "4"])],
            volumes: [1: [(2, 3, "ModelPart")]]
        ))
        XCTAssertEqual(result.items.first?.mesh.trianglePaints, [3, 1])
    }

    func testPrusaPartsFollowTrianglesThatPaintSplit() throws {
        // The first triangle is painted in two halves, which shifts the second part's
        // triangle along by one.
        let result = try parseArchive(makePrusaProjectArchive(
            config: prusaConfig,
            objects: [(id: 1, extruder: nil, paints: ["841", ""])],
            volumes: [1: [(1, nil, "ModelPart"), (1, 3, "ModelPart")]]
        ))
        XCTAssertEqual(result.items.first?.mesh.trianglePaints, [2, 1, 3])
    }

    func testPrusaModifiersAreNotRendered() throws {
        // Modifiers, negative volumes and support blockers shape the print but aren't
        // printed; drawn, they'd be solid blocks through the model.
        let result = try parseArchive(makePrusaProjectArchive(
            config: prusaConfig,
            objects: [(id: 1, extruder: nil, paints: ["", "", "", "", ""])],
            volumes: [1: [(1, nil, "ParameterModifier"), (2, 2, "ModelPart"), (1, nil, "NegativeVolume"),
                          (1, nil, "SupportBlocker")]]
        ))
        let mesh = try XCTUnwrap(result.items.first?.mesh)
        XCTAssertEqual(mesh.triangles.count, 2)
        XCTAssertEqual(mesh.vertices.map(\.z).max(), 2, "the dropped triangles' vertices go too")
        XCTAssertEqual(mesh.vertices.map(\.z).min(), 1)
        XCTAssertEqual(mesh.uniformColor, SIMD4<Float>(0, 1, 0, 1), "one filament left: no per-triangle colours")
    }

    func testSlicerFilamentColoursApplyPerObject() throws {
        // The filament slot sits on the container object, one level above the mesh, so the
        // colour has to reach the component that actually holds geometry.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 2, components: [11])],
            meshes: [10, 11],
            plates: [[2, 3]]
        ))
        XCTAssertEqual(result.items.count, 2)
        XCTAssertTrue(result.hasColors)
        let first = try XCTUnwrap(result.items[0].mesh.colors(ofTriangle: 0))
        let second = try XCTUnwrap(result.items[1].mesh.colors(ofTriangle: 0))
        XCTAssertEqual(first.0, SIMD4<Float>(1, 0, 0, 1))
        XCTAssertEqual(second.0, SIMD4<Float>(0, 0, 1, 1))
        // Held once per mesh, not spelled out per triangle.
        XCTAssertNil(result.items[0].mesh.triangleColors)
        XCTAssertEqual(result.items[0].mesh.uniformColor, SIMD4<Float>(1, 0, 0, 1))
    }

    func testTranslucentFilamentColoursDrawSolid() throws {
        // Bambu Studio writes clear filament as fully transparent black and translucent ones
        // with partial alpha; drawn as-is, a clear-PETG model vanishes from the preview.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#00000000", "#FF000080"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 2, components: [11])],
            meshes: [10, 11],
            plates: [[2, 3]]
        ))
        XCTAssertEqual(result.items.map(\.mesh.uniformColor), [
            SIMD4<Float>(0.75, 0.75, 0.75, 1),  // clear: no hue to keep, so the default grey
            SIMD4<Float>(1, 0, 0, 1),           // translucent red: its colour, made opaque
        ])
    }

    func testFilamentColourKeepsHueAndDropsAlpha() {
        XCTAssertEqual(SlicerProject.filamentColor("#00FF00"), SIMD4<Float>(0, 1, 0, 1))
        XCTAssertEqual(SlicerProject.filamentColor("#00FF0040"), SIMD4<Float>(0, 1, 0, 1))
        XCTAssertEqual(SlicerProject.filamentColor("#0000FF00"), SIMD4<Float>(0, 0, 1, 1),
                       "zero alpha with a hue keeps the hue")
        XCTAssertEqual(SlicerProject.filamentColor("#00000000"), SIMD4<Float>(0.75, 0.75, 0.75, 1))
        XCTAssertEqual(SlicerProject.filamentColor("#000000"), SIMD4<Float>(0, 0, 0, 1),
                       "opaque black filament stays black")
        XCTAssertEqual(SlicerProject.filamentColor("not a colour"), SIMD4<Float>(0.75, 0.75, 0.75, 1))
    }

    func testPartFilamentColoursOutrankTheObjects() throws {
        // One object printed in three filaments: each part names its own slot, and a part
        // left at 0 prints with the object's.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF", "#00FF00"],
            objects: [(id: 2, extruder: 1, components: [10, 11, 12])],
            meshes: [10, 11, 12],
            partExtruders: [2: [10: 0, 11: 2, 12: 3]],
            plates: [[2]]
        ))
        XCTAssertEqual(result.items.map(\.mesh.uniformColor), [
            SIMD4<Float>(1, 0, 0, 1),
            SIMD4<Float>(0, 0, 1, 1),
            SIMD4<Float>(0, 1, 0, 1),
        ])
    }

    func testPartFilamentColoursApplyWhenTheObjectHasNoSlot() throws {
        // OrcaSlicer writes extruder 0 on an object whose parts each carry a filament.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF"],
            objects: [(id: 34, extruder: 0, components: [1, 2])],
            meshes: [1, 2],
            partExtruders: [34: [1: 1, 2: 2]],
            plates: [[34]]
        ))
        XCTAssertEqual(result.items.map(\.mesh.uniformColor), [
            SIMD4<Float>(1, 0, 0, 1),
            SIMD4<Float>(0, 0, 1, 1),
        ])
    }

    func testPartIdsAreScopedToTheirObject() throws {
        // Bambu Studio numbers parts per object, so two objects can both have a part 10
        // in different filaments.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 1, components: [10])],
            meshes: [10],
            partExtruders: [2: [10: 1], 3: [10: 2]],
            plates: [[2, 3]]
        ))
        XCTAssertEqual(result.items.map(\.mesh.uniformColor), [
            SIMD4<Float>(1, 0, 0, 1),
            SIMD4<Float>(0, 0, 1, 1),
        ])
    }

    func testPrintSettingsCountFilamentsGivenToParts() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF", "#00FF00"],
            objects: [(id: 2, extruder: 0, components: [10, 11])],
            meshes: [10, 11],
            partExtruders: [2: [10: 2, 11: 3]],
            plates: [[2]],
            projectSettings: ["filament_type": ["PLA", "PETG", "ABS"], "enable_support": "0"]
        ))
        XCTAssertEqual(result.printSettings?.summary, ["PETG, ABS"])
    }

    func testOnlyFirstPlateIsRendered() throws {
        // Plates share one coordinate space, so rendering them all scatters the model.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 1, components: [11]),
                      (id: 4, extruder: 1, components: [12])],
            meshes: [10, 11, 12],
            plates: [[2, 3], [4]]
        ))
        XCTAssertEqual(result.plateCount, 2)
        XCTAssertEqual(result.plateIndex, 0)
        XCTAssertEqual(result.items.count, 2, "only plate 1's two objects should render")
    }

    func testNegativePartsAreNotRendered() throws {
        // A negative part is a boolean cutting tool; rendering it puts a solid block
        // through the model.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10, 11])],
            meshes: [10, 11],
            negativeParts: [2: [11]],
            plates: [[2]]
        ))
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.totalTriangles, 1)
    }

    func testNegativePartIdsAreScopedToTheirObject() throws {
        // Bambu Studio numbers parts per object, so a cutting tool in one object can share
        // its id with a printed part of another, which must still render.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10, 11]),
                      (id: 3, extruder: 1, components: [11])],
            meshes: [10, 11],
            negativeParts: [2: [11]],
            plates: [[2, 3]]
        ))
        XCTAssertEqual(result.items.count, 2, "object 2's part 10 and object 3's part 11")
    }

    func testPlateWithNoMatchingBuildItemsIsSkipped() throws {
        // First plate references an object that never made it into <build>; fall through
        // to the first plate that actually has something on it.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 3, extruder: 1, components: [11])],
            meshes: [11],
            plates: [[99], [3]]
        ))
        XCTAssertEqual(result.plateIndex, 1)
        XCTAssertEqual(result.items.count, 1)
    }

    func testPrintSettingsAreReadFromProjectSettings() throws {
        // Shaped like a real Bambu Studio file: most values are strings, nozzle is per-extruder.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            plates: [[2]],
            projectSettings: [
                "printer_model": "Bambu Lab P1S",
                "nozzle_diameter": ["0.4"],
                "layer_height": "0.16",
                "filament_type": ["PLA", "PETG"],
                "sparse_infill_density": "15%",
                "enable_support": "1",
            ]
        ))
        let settings = try XCTUnwrap(result.printSettings)
        XCTAssertEqual(settings.summary, [
            "Bambu Lab P1S", "0.4 mm nozzle", "0.16 mm layers", "PLA", "15% infill", "Supports",
        ], "PETG is loaded in slot 2 but nothing prints with it, so it should not be listed")
    }

    func testPrintSettingsListEachUsedFilamentTypeOnce() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF", "#00FF00"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 2, components: [11]),
                      (id: 4, extruder: 3, components: [12])],
            meshes: [10, 11, 12],
            plates: [[2, 3, 4]],
            projectSettings: ["filament_type": ["PLA", "PETG", "PLA"], "enable_support": "0"]
        ))
        XCTAssertEqual(result.printSettings?.summary, ["PLA, PETG"])
    }

    func testPrintSettingsReadBedSizeFromPrintableArea() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: [],
            objects: [(id: 2, extruder: nil, components: [10])],
            meshes: [10],
            plates: [[2]],
            projectSettings: ["printable_area": ["0x0", "256x0", "256x256", "0x256"]]
        ))
        let bed = try XCTUnwrap(result.printSettings?.bedSize)
        XCTAssertEqual(bed.x, 256, accuracy: 0.01)
        XCTAssertEqual(bed.y, 256, accuracy: 0.01)
    }

    func testBedSizeUsesBoundingBoxOfNonRectangularBed() throws {
        // A delta's printable area is a many-sided polygon approximating a circle; the
        // bounding box is what the plate needs.
        let octagon = ["50x0", "150x0", "200x50", "200x150",
                       "150x200", "50x200", "0x150", "0x50"]
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: [],
            objects: [(id: 2, extruder: nil, components: [10])],
            meshes: [10],
            plates: [[2]],
            projectSettings: ["printable_area": octagon]
        ))
        let bed = try XCTUnwrap(result.printSettings?.bedSize)
        XCTAssertEqual(bed.x, 200, accuracy: 0.01)
        XCTAssertEqual(bed.y, 200, accuracy: 0.01)
    }

    func testBedSizeIgnoresUnusablePrintableArea() throws {
        for area in [["0x0", "256x0"], ["0x0", "0x0", "0x0"], ["0x0", "junk", "256x256"]] {
            let result = try parseArchive(makeSlicerProjectArchive(
                filamentColours: [],
                objects: [(id: 2, extruder: nil, components: [10])],
                meshes: [10],
                plates: [[2]],
                projectSettings: ["printable_area": area]
            ))
            XCTAssertNil(result.printSettings?.bedSize,
                         "Unusable printable_area \(area) should leave the bed size unset")
        }
    }

    func testPrintSettingsSurviveWithBedSizeAlone() throws {
        // Nothing here reaches the overlay, but the bed still has to reach the scene —
        // settings carrying only a printable area must not be discarded as empty.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: [],
            objects: [(id: 2, extruder: nil, components: [10])],
            meshes: [10],
            plates: [[2]],
            projectSettings: ["printable_area": ["0x0", "180x0", "180x180", "0x180"],
                              "filament_type": [String]()]
        ))
        let settings = try XCTUnwrap(result.printSettings)
        XCTAssertTrue(settings.summary.isEmpty)
        XCTAssertEqual(settings.bedSize?.x, 180)
    }

    func testNoPrintSettingsWithoutSlicerMetadata() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: [],
            objects: [(id: 2, extruder: nil, components: [10])],
            meshes: [10],
            plates: [[2]],
            includeMetadata: false
        ))
        XCTAssertNil(result.printSettings)
    }

    func testModelXMLColoursOutrankSlicerMetadata() throws {
        // A file carrying standard colour data should keep it, not have the slicer's
        // sidecar palette painted over the top.
        var model = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        model += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\""
        model += " xmlns:m=\"http://schemas.microsoft.com/3dmanufacturing/material/2015/02\">"
        model += "<resources><m:colorgroup id=\"1\"><m:color color=\"#00FF00\"/></m:colorgroup>"
        model += "<object id=\"2\" type=\"model\"><mesh><vertices>"
        model += "<vertex x=\"0\" y=\"0\" z=\"0\"/><vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/>"
        model += "</vertices><triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\" pid=\"1\" p1=\"0\" p2=\"0\" p3=\"0\"/>"
        model += "</triangles></mesh></object></resources><build><item objectid=\"2\"/></build></model>"

        let settings = "{\"filament_colour\": [\"#FF0000\"]}"
        var config = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><config>"
        config += "<object id=\"2\"><metadata key=\"extruder\" value=\"1\"/></object>"
        config += "<plate><model_instance><metadata key=\"object_id\" value=\"2\"/></model_instance></plate>"
        config += "</config>"

        let result = try parseArchive(MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: Data(model.utf8)),
            .init(path: "Metadata/project_settings.config", data: Data(settings.utf8)),
            .init(path: "Metadata/model_settings.config", data: Data(config.utf8)),
        ]))
        let colour = try XCTUnwrap(result.items[0].mesh.colors(ofTriangle: 0))
        XCTAssertEqual(colour.0, SIMD4<Float>(0, 1, 0, 1), "colorgroup green must win over filament red")
    }

    func testPackageWithoutSlicerMetadataIsUnchanged() throws {
        // A spec-only 3MF must be unaffected by any of this.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: [],
            objects: [(id: 2, extruder: nil, components: [10]),
                      (id: 3, extruder: nil, components: [11])],
            meshes: [10, 11],
            plates: [],
            includeMetadata: false
        ))
        XCTAssertEqual(result.plateCount, 0)
        XCTAssertNil(result.plateIndex)
        XCTAssertEqual(result.items.count, 2)
        XCTAssertFalse(result.hasColors)
    }

    func testMalformedSlicerMetadataIsIgnored() throws {
        // Truncated JSON and XML must degrade to "no slicer metadata", not throw.
        var model = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        model += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
        model += "<resources><object id=\"2\" type=\"model\"><mesh><vertices>"
        model += "<vertex x=\"0\" y=\"0\" z=\"0\"/><vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/>"
        model += "</vertices><triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles></mesh></object>"
        model += "</resources><build><item objectid=\"2\"/></build></model>"

        let result = try parseArchive(MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: Data(model.utf8)),
            .init(path: "Metadata/project_settings.config", data: Data("{\"filament_colour\": [".utf8)),
            .init(path: "Metadata/model_settings.config", data: Data("<config><object id=".utf8)),
        ]))
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.plateCount, 0)
        XCTAssertFalse(result.hasColors)
    }

    func testPlatesRecordTheModelFilesTheyNeed() throws {
        let result = try parseArchive(makeMultiPlateProject(plates: 3, trianglesPerPlate: 1))
        XCTAssertEqual(result.plates.map(\.modelPaths), (1...3).map {
            ["3D/3dmodel.model", "3D/Objects/object_\($0).model"]
        })
    }

    func testSingleFilePlatesNeedOnlyTheRootModel() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [1])],
            meshes: [1],
            plates: [[2]]
        ))
        XCTAssertEqual(result.plates.map(\.modelPaths), [["3D/3dmodel.model"]])
    }

    // MARK: - Streaming

    func testParsingInChunksMatchesParsingWhole() throws {
        // Chunk boundaries can fall anywhere: inside a tag, a number, or metadata text —
        // which may even hold a bare '>', where the scanner stops a chunk short.
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\""
        xml += " xmlns:p=\"http://schemas.microsoft.com/3dmanufacturing/production/2015/06\">"
        xml += "<metadata name=\"Title\">Tall &amp; thin: height > width</metadata>"
        xml += "<metadata name=\"Designer\">  Someone  </metadata><metadata name=\"Empty\"/>"
        xml += "<resources><basematerials id=\"5\"><base displaycolor=\"#FF0000\"/><base displaycolor=\"#00FF00\"/></basematerials>"
        xml += "<object id=\"1\" type=\"model\"><mesh><vertices>"
        for v in 0..<40 { xml += "<vertex x=\"\(Float(v) * 1.25)\" y=\"-\(v).5e-1\" z=\"\(v % 3)\"/>" }
        xml += "</vertices><triangles>"
        for t in 0..<38 { xml += "<triangle v1=\"\(t)\" v2=\"\(t + 1)\" v3=\"\(t + 2)\" pid=\"5\" p1=\"\(t % 2)\"/>" }
        xml += "</triangles></mesh></object>"
        xml += "<object id=\"2\" type=\"model\"><components>"
        xml += "<component p:path=\"/3D/Objects/part.model\" objectid=\"9\" transform=\"1 0 0 0 1 0 0 0 1 4 5 6\"/>"
        xml += "</components></object></resources>"
        xml += "<build><item objectid=\"2\"/><item objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 0 0 2\"/></build></model>"
        let data = Data(xml.utf8)

        let whole = FastModelParser()
        _ = whole.parse(data)

        for size in [1, 2, 7, 64, 1000] {
            let chunked = FastModelParser()
            var offset = 0
            while offset < data.count {
                chunked.feed(data.subdata(in: offset..<min(offset + size, data.count)))
                offset += size
            }
            XCTAssertEqual(chunked.metadata, whole.metadata, "chunk size \(size)")
            XCTAssertEqual(chunked.metadata["Title"], "Tall & thin: height > width")
            XCTAssertEqual(chunked.objects[1]?.vertices, whole.objects[1]?.vertices, "chunk size \(size)")
            XCTAssertEqual(chunked.objects[1]?.triangles.count, 38)
            XCTAssertEqual(
                chunked.objects[1]?.triangleColors?.map { [$0.0, $0.1, $0.2] },
                whole.objects[1]?.triangleColors?.map { [$0.0, $0.1, $0.2] }
            )
            XCTAssertEqual(chunked.objects[2]?.components.first?.path, "3D/Objects/part.model")
            XCTAssertEqual(chunked.objects[2]?.components.first?.transform, whole.objects[2]?.components.first?.transform)
            XCTAssertEqual(chunked.buildItems.map(\.objectID), [2, 1])
        }
    }

    // MARK: - Lazy Plate Loading

    /// A slicer project from explicit parts: `makeProductionRoot` containers, each on the
    /// plate listed for it, plus whatever part files the test supplies.
    private func makePlateProject(
        root: [(containerID: Int, path: String?, objectID: Int)],
        files: [String: Data],
        plates: [[Int]]
    ) -> Data {
        var config = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><config>"
        for (index, plate) in plates.enumerated() {
            config += "<plate><metadata key=\"plater_id\" value=\"\(index + 1)\"/>"
            for objectID in plate {
                config += "<model_instance><metadata key=\"object_id\" value=\"\(objectID)\"/></model_instance>"
            }
            config += "</plate>"
        }
        config += "</config>"
        var entries: [MiniZIP.Entry] = [.init(path: "3D/3dmodel.model", data: makeProductionRoot(root))]
        entries += files.keys.sorted().map { .init(path: $0, data: files[$0]!) }
        entries.append(.init(path: "Metadata/model_settings.config", data: Data(config.utf8)))
        return MiniZIP.createArchive(entries: entries)
    }

    /// A part file holding one object: a mesh of `triangles` triangles, or none at all.
    private func makePartFile(objectID: Int, triangles: Int) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\"><resources>"
        xml += "<object id=\"\(objectID)\" type=\"model\"><mesh><vertices>"
        if triangles > 0 {
            for v in 0..<(triangles + 2) { xml += "<vertex x=\"\(v)\" y=\"\(v % 2)\" z=\"0\"/>" }
        }
        xml += "</vertices><triangles>"
        for t in 0..<triangles { xml += "<triangle v1=\"\(t)\" v2=\"\(t + 1)\" v3=\"\(t + 2)\"/>" }
        xml += "</triangles></mesh></object></resources><build/></model>"
        return Data(xml.utf8)
    }

    func testOnlyTheShownPlateIsLoaded() throws {
        let result = try parseArchive(makeMultiPlateProject(plates: 3, trianglesPerPlate: 5))
        XCTAssertEqual(result.plateIndex, 0)
        XCTAssertEqual(result.plates.map(\.isLoaded), [true, false, false])
        XCTAssertEqual(result.plates.map(\.items.count), [1, 0, 0])
        // Unloaded plates still count for paging, and already know their files.
        XCTAssertEqual(result.plates.map(\.hasGeometry), [true, true, true])
        XCTAssertEqual(result.plates[2].modelPaths, ["3D/3dmodel.model", "3D/Objects/object_3.model"])
        XCTAssertNotNil(result.package)
    }

    func testLoadingAPlateUnloadsTheOneBefore() throws {
        let result = try parseArchive(makeMultiPlateProject(plates: 3, trianglesPerPlate: 5))

        let third = try XCTUnwrap(result.loadingPlate(2))
        XCTAssertEqual(third.plateIndex, 2)
        XCTAssertEqual(third.totalTriangles, 5)
        XCTAssertEqual(third.plates.map(\.isLoaded), [false, false, true])
        // Plate 3's mesh sits at z = 3 in the fixture, so this is plate 3's geometry.
        XCTAssertEqual(third.items.first?.mesh.vertices.first?.z, 3)

        let back = try XCTUnwrap(third.loadingPlate(0))
        XCTAssertEqual(back.totalTriangles, 5)
        XCTAssertEqual(back.items.first?.mesh.vertices.first?.z, 1)
        XCTAssertEqual(back.plates.map(\.isLoaded), [true, false, false])
    }

    func testFirstPlateThatTurnsOutEmptyIsSkippedAndRemembered() throws {
        // Plate 1 references a real file, so it can't be ruled out until parsed — and then
        // holds no mesh. Plate 2 should open, and paging should still skip plate 1.
        let result = try parseArchive(makePlateProject(
            root: [(101, "/3D/Objects/a.model", 1), (102, "/3D/Objects/b.model", 2)],
            files: [
                "3D/Objects/a.model": makePartFile(objectID: 1, triangles: 0),
                "3D/Objects/b.model": makePartFile(objectID: 2, triangles: 4),
            ],
            plates: [[101], [102]]
        ))
        XCTAssertEqual(result.plateIndex, 1)
        XCTAssertEqual(result.totalTriangles, 4)
        XCTAssertFalse(result.plates[0].isLoaded)
        XCTAssertFalse(result.plates[0].hasGeometry)
    }

    func testPlateWithUnnamedCrossFileReferenceLoadsEverything() throws {
        // The component names no file and its id isn't in the root, so there is no telling
        // which file holds it without parsing them all.
        let result = try parseArchive(makePlateProject(
            root: [(101, nil, 7)],
            files: ["3D/Objects/part.model": makePartFile(objectID: 7, triangles: 3)],
            plates: [[101]]
        ))
        XCTAssertEqual(result.plateIndex, 0)
        XCTAssertEqual(result.totalTriangles, 3)
        XCTAssertTrue(result.plates[0].isLoaded)
    }

    func testPrefetchedPlateNeedsNoParsingWhenPagedTo() throws {
        let result = try parseArchive(makeMultiPlateProject(plates: 3, trianglesPerPlate: 5))
        let package = try XCTUnwrap(result.package)
        let parsedAtOpen = package.filesParsed

        package.prefetchPlate(1)
        package.waitForPrefetch()
        XCTAssertEqual(package.filesParsed, parsedAtOpen + 1, "plate 2's one model file")

        let second = try XCTUnwrap(result.loadingPlate(1))
        XCTAssertEqual(package.filesParsed, parsedAtOpen + 1, "already parsed, so paging parses nothing")
        XCTAssertEqual(second.totalTriangles, 5)
        XCTAssertEqual(second.items.first?.mesh.vertices.first?.z, 2)
        // Showing plate 2 drops plate 1's files, so memory holds one plate plus a prefetch.
        XCTAssertEqual(second.plates.map(\.isLoaded), [false, true, false])
    }

    func testPrefetchPastBudgetIsSkipped() throws {
        let result = try parseArchive(makeMultiPlateProject(plates: 2, trianglesPerPlate: 5))
        let package = try XCTUnwrap(result.package)
        let parsedAtOpen = package.filesParsed
        package.prefetchBudget = 10

        package.prefetchPlate(1)
        package.waitForPrefetch()
        XCTAssertEqual(package.filesParsed, parsedAtOpen)
        // Paging still gets there; it just parses on demand.
        XCTAssertEqual(try result.loadingPlate(1)?.totalTriangles, 5)
    }

    func testPagingDuringPrefetchStillShowsTheRightPlate() throws {
        // Whether the page lands before, during or after the prefetch, the result must be
        // the plate asked for.
        let data = makeMultiPlateProject(plates: 3, trianglesPerPlate: 20_000)
        for _ in 0..<5 {
            let result = try parseArchive(data)
            let package = try XCTUnwrap(result.package)
            package.prefetchPlate(1)
            let third = try XCTUnwrap(result.loadingPlate(2))
            XCTAssertEqual(third.totalTriangles, 20_000)
            XCTAssertEqual(third.items.first?.mesh.vertices.first?.z, 3)
            package.waitForPrefetch()
            let second = try XCTUnwrap(third.loadingPlate(1))
            XCTAssertEqual(second.items.first?.mesh.vertices.first?.z, 2)
        }
    }

    func testSingleFileProjectLoadsEveryPlateUpFront() throws {
        // Everything is in the root model, so every plate is complete as soon as it's parsed.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [1]), (id: 4, extruder: 1, components: [3])],
            meshes: [1, 3],
            plates: [[2], [4]]
        ))
        XCTAssertEqual(result.plates.map(\.isLoaded), [true, true])
        XCTAssertEqual(result.plates[1].items.count, 1)
    }

    func testAllPlatesAreAvailableForPaging() throws {
        // The other plates must survive parsing, or there is nothing to page to.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 2, components: [11]),
                      (id: 4, extruder: 1, components: [12])],
            meshes: [10, 11, 12],
            plates: [[2], [3, 4]],
            plateNames: ["Box", nil]
        ))
        XCTAssertEqual(result.plateCount, 2)
        XCTAssertEqual(result.plateIndex, 0)
        XCTAssertEqual(result.items.count, 1)

        XCTAssertEqual(result.plates[0].name, "Box")
        XCTAssertNil(result.plates[1].name, "an unnamed plate should stay nil, not empty string")
        XCTAssertEqual(result.plates[1].items.count, 2)
    }

    func testShowingPlateSwitchesGeometry() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000", "#0000FF"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 2, components: [11])],
            meshes: [10, 11],
            plates: [[2], [3]]
        ))
        let second = try XCTUnwrap(result.showingPlate(1))
        XCTAssertEqual(second.plateIndex, 1)
        XCTAssertEqual(second.items.count, 1)
        let colour = try XCTUnwrap(second.items[0].mesh.colors(ofTriangle: 0))
        XCTAssertEqual(colour.0, SIMD4<Float>(0, 0, 1, 1), "plate 2's object is on filament 2")
        // Metadata is a property of the file, not the plate, so it must carry across.
        XCTAssertEqual(second.metadata.title, result.metadata.title)
    }

    func testShowingPlateRejectsOutOfRange() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            plates: [[2]]
        ))
        XCTAssertNil(result.showingPlate(1))
        XCTAssertNil(result.showingPlate(-1))
        XCTAssertNotNil(result.showingPlate(0))
    }

    func testEmptyPlatesAreKeptSoNumberingMatchesTheSlicer() throws {
        // Plate 1 holds an object that never reached <build>. It stays in the list as an
        // empty plate so "plate 2 of 2" still lines up with what the slicer shows.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 3, extruder: 1, components: [11])],
            meshes: [11],
            plates: [[99], [3]]
        ))
        XCTAssertEqual(result.plateCount, 2)
        XCTAssertTrue(result.plates[0].items.isEmpty)
        XCTAssertEqual(result.plateIndex, 1, "should open on the first plate with content")
    }

    // MARK: - Slice Estimates

    /// `slice_info.config` as Bambu Studio writes it, with one `<plate>` per sliced plate.
    private func makeSliceInfo(_ plates: [(index: Int, seconds: String, grams: String)]) -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><config><header>"
        xml += "<header_item key=\"X-BBL-Client-Type\" value=\"slicer\"/></header>"
        for plate in plates {
            xml += "<plate><metadata key=\"index\" value=\"\(plate.index)\"/>"
            xml += "<metadata key=\"nozzle_diameters\" value=\"0.4\"/>"
            xml += "<metadata key=\"prediction\" value=\"\(plate.seconds)\"/>"
            xml += "<metadata key=\"weight\" value=\"\(plate.grams)\"/>"
            xml += "<object identify_id=\"100\" name=\"part\" skipped=\"false\"/>"
            xml += "<filament id=\"1\" type=\"PLA\" color=\"#FFFFFF\" used_m=\"12.7\" used_g=\"\(plate.grams)\"/>"
            xml += "</plate>"
        }
        return xml + "</config>"
    }

    func testSliceEstimateFollowsPlatePaging() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 1, components: [11])],
            meshes: [10, 11],
            plates: [[2], [3]],
            sliceInfo: makeSliceInfo([(1, "8040", "38.21"), (2, "900", "4.5")])
        ))
        XCTAssertEqual(result.sliceEstimate?.printSeconds, 8040)
        XCTAssertEqual(result.sliceEstimate?.filamentGrams, 38.21)
        XCTAssertEqual(result.sliceEstimate?.summary, ["2h 14m", "38.2 g"])
        let second = try XCTUnwrap(result.showingPlate(1))
        XCTAssertEqual(second.sliceEstimate?.summary, ["15m", "4.5 g"])
    }

    func testSliceEstimateMatchesPlateByIndexNotPosition() throws {
        // Only plate 2 was sliced; its entry is the first and only one in slice_info.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10]),
                      (id: 3, extruder: 1, components: [11])],
            meshes: [10, 11],
            plates: [[2], [3]],
            sliceInfo: makeSliceInfo([(2, "600", "3")])
        ))
        XCTAssertNil(result.sliceEstimate, "plate 1 was never sliced")
        XCTAssertEqual(result.showingPlate(1)?.sliceEstimate?.printSeconds, 600)
    }

    func testUnslicedProjectHasNoEstimate() throws {
        // An unsliced project still carries slice_info.config, holding only a header.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            plates: [[2]],
            sliceInfo: makeSliceInfo([])
        ))
        XCTAssertNil(result.sliceEstimate)
        XCTAssertNil(result.plates[0].estimate)
    }

    func testSliceEstimateWithoutPlateAssignments() throws {
        // No plates in model_settings.config, but a single sliced plate: still worth showing.
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            plates: [],
            sliceInfo: makeSliceInfo([(1, "45", "0.8")])
        ))
        XCTAssertEqual(result.sliceEstimate?.summary, ["1m", "0.8 g"])
    }

    func testSliceEstimateIgnoresZeroAndGarbage() throws {
        let result = try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            plates: [[2]],
            sliceInfo: makeSliceInfo([(1, "0", "n/a")])
        ))
        XCTAssertNil(result.sliceEstimate)
    }

    /// One sliced plate using the given filaments, as Bambu Studio lists them.
    private func makeSliceInfo(filaments: [(slot: Int, type: String, color: String, grams: String)]) -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><config><plate>"
        xml += "<metadata key=\"index\" value=\"1\"/><metadata key=\"prediction\" value=\"4706\"/>"
        xml += "<metadata key=\"weight\" value=\"19.14\"/>"
        for filament in filaments {
            xml += "<filament id=\"\(filament.slot)\" tray_info_idx=\"GFA00\" type=\"\(filament.type)\" "
            xml += "color=\"\(filament.color)\" used_m=\"1.0\" used_g=\"\(filament.grams)\" group_id=\"0\"/>"
        }
        return xml + "</plate></config>"
    }

    private func parseSingleSlicedPlate(_ sliceInfo: String) throws -> ParseResult {
        try parseArchive(makeSlicerProjectArchive(
            filamentColours: ["#FF0000"],
            objects: [(id: 2, extruder: 1, components: [10])],
            meshes: [10],
            plates: [[2]],
            sliceInfo: sliceInfo
        ))
    }

    func testFilamentBreakdownForMultiFilamentPlate() throws {
        // Listed out of order to check the breakdown follows slot order.
        let result = try parseSingleSlicedPlate(makeSliceInfo(filaments: [
            (3, "PLA", "#0086D6", "3.18"), (1, "PLA", "#C12E1F", "13.07"), (2, "PLA", "#FFFFFF", "2.88"),
        ]))
        let estimate = try XCTUnwrap(result.sliceEstimate)
        XCTAssertEqual(estimate.filaments.map(\.slot), [1, 2, 3])
        XCTAssertEqual(estimate.filaments[1].color, SIMD4<Float>(1, 1, 1, 1))
        XCTAssertEqual(estimate.filamentBreakdown.map(\.label), ["13.1 g", "2.9 g", "3.2 g"],
                       "all PLA, so the type is left out")
    }

    func testFilamentBreakdownNamesTypesWhenMixed() throws {
        let result = try parseSingleSlicedPlate(makeSliceInfo(filaments: [
            (1, "PLA", "#C12E1F", "13.07"), (2, "PETG", "#FFFFFF", "2.88"),
        ]))
        XCTAssertEqual(result.sliceEstimate?.filamentBreakdown.map(\.label), ["PLA 13.1 g", "PETG 2.9 g"])
    }

    func testSingleFilamentPlateHasNoBreakdown() throws {
        // The one weight is already the total; a breakdown would only repeat it.
        let result = try parseSingleSlicedPlate(makeSliceInfo(filaments: [(1, "PLA", "#C12E1F", "35.00")]))
        XCTAssertEqual(result.sliceEstimate?.filaments.count, 1)
        XCTAssertEqual(result.sliceEstimate?.filamentBreakdown.isEmpty, true)
    }

    func testUnusedFilamentIsLeftOutOfBreakdown() throws {
        let result = try parseSingleSlicedPlate(makeSliceInfo(filaments: [
            (1, "PLA", "#C12E1F", "13.07"), (2, "PLA", "#FFFFFF", "0.00"), (3, "PLA", "not-a-colour", "3.18"),
        ]))
        let estimate = try XCTUnwrap(result.sliceEstimate)
        XCTAssertEqual(estimate.filaments.map(\.slot), [1, 3])
        XCTAssertNil(estimate.filaments[1].color, "an unparseable colour is kept as unknown, not dropped")
    }

    func testSliceEstimateFormatting() {
        XCTAssertEqual(SliceEstimate.formatDuration(20), "<1m")
        XCTAssertEqual(SliceEstimate.formatDuration(2700), "45m")
        XCTAssertEqual(SliceEstimate.formatDuration(3600), "1h 0m")
        XCTAssertEqual(SliceEstimate.formatDuration(94_000), "26h 7m")
        XCTAssertEqual(SliceEstimate(printSeconds: nil, filamentGrams: 212.4).summary, ["212 g"])
    }

    // MARK: - Build Item Transform Tests

    func testBuildItemWithTransform() throws {
        let xml = makeMultiObjectModelXML(
            objects: [
                (vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                 triangles: [(0, 1, 2)]),
            ],
            transforms: ["1 0 0 0 1 0 0 0 1 10 20 30"]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        XCTAssertEqual(items.count, 1)
        // Identity rotation with translation (10, 20, 30)
        let t = items[0].transform
        XCTAssertEqual(t.columns.0.x, 1, accuracy: 1e-5)
        XCTAssertEqual(t.columns.1.y, 1, accuracy: 1e-5)
        XCTAssertEqual(t.columns.2.z, 1, accuracy: 1e-5)
        // Transposed to column-vector form → translation lives in the last column.
        XCTAssertEqual(t.columns.3.x, 10, accuracy: 1e-5)
        XCTAssertEqual(t.columns.3.y, 20, accuracy: 1e-5)
        XCTAssertEqual(t.columns.3.z, 30, accuracy: 1e-5)
    }

    func testBuildItemsWithoutTransform() throws {
        let xml = makeMultiObjectModelXML(
            objects: [
                (vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                 triangles: [(0, 1, 2)]),
            ]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        XCTAssertEqual(items.count, 1)
        // Should be identity transform
        XCTAssertEqual(items[0].transform, matrix_identity_float4x4)
    }

    func testMultipleObjectsWithDifferentTransforms() throws {
        let xml = makeMultiObjectModelXML(
            objects: [
                (vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                 triangles: [(0, 1, 2)]),
                (vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                 triangles: [(0, 1, 2)]),
            ],
            transforms: [
                "1 0 0 0 1 0 0 0 1 0 0 0",
                "1 0 0 0 1 0 0 0 1 50 0 0",
            ]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        let items = result.items
        XCTAssertEqual(items.count, 2)
        // First item at origin
        XCTAssertEqual(items[0].transform.columns.3.x, 0, accuracy: 1e-5)
        // Second item translated 50 units on X
        XCTAssertEqual(items[1].transform.columns.3.x, 50, accuracy: 1e-5)
    }

    // MARK: - Component / Assembly Tests

    /// A standalone single-triangle mesh `<object>` with the given id.
    private func meshObjectXML(id: Int) -> String {
        "<object id=\"\(id)\" type=\"model\"><mesh>"
        + "<vertices><vertex x=\"0\" y=\"0\" z=\"0\"/><vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/></vertices>"
        + "<triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles>"
        + "</mesh></object>"
    }

    /// Wrap `<resources>`/`<build>` bodies into a model, zip it, and parse.
    private func parseModel(resources: String, build: String) throws -> ParseResult {
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<model unit=\"millimeter\" xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
            + "<resources>\(resources)</resources><build>\(build)</build></model>"
        let zip = MiniZIP.createArchive(entries: [.init(path: "3D/3dmodel.model", data: Data(xml.utf8))])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }
        return try ThreeMFParser.parse(fileAt: url)
    }

    func testComponentAssemblyResolvesReferencedMesh() throws {
        // Object 2 is a pure container that references mesh object 1 with a translation.
        let resources = meshObjectXML(id: 1)
            + "<object id=\"2\" type=\"model\"><components>"
            + "<component objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 10 20 30\"/>"
            + "</components></object>"
        let result = try parseModel(resources: resources, build: "<item objectid=\"2\"/>")

        // The container resolves to exactly its one referenced mesh — not rendered
        // twice, and not dropped (which was the pre-fix behavior).
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items[0].mesh.vertices.count, 3)
        let t = result.items[0].transform
        XCTAssertEqual(t.columns.3.x, 10, accuracy: 1e-5)
        XCTAssertEqual(t.columns.3.y, 20, accuracy: 1e-5)
        XCTAssertEqual(t.columns.3.z, 30, accuracy: 1e-5)
    }

    func testComponentTransformComposesWithBuildItem() throws {
        // Build item translates +5 on X; the component translates +7 on Y. They add.
        let resources = meshObjectXML(id: 1)
            + "<object id=\"2\" type=\"model\"><components>"
            + "<component objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 0 7 0\"/>"
            + "</components></object>"
        let result = try parseModel(
            resources: resources,
            build: "<item objectid=\"2\" transform=\"1 0 0 0 1 0 0 0 1 5 0 0\"/>"
        )

        XCTAssertEqual(result.items.count, 1)
        let t = result.items[0].transform
        XCTAssertEqual(t.columns.3.x, 5, accuracy: 1e-5)
        XCTAssertEqual(t.columns.3.y, 7, accuracy: 1e-5)
    }

    func testNestedComponentsCompose() throws {
        // 3 → 2 → 1(mesh); each level adds a translation on a different axis.
        let resources = meshObjectXML(id: 1)
            + "<object id=\"2\" type=\"model\"><components>"
            + "<component objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 1 0 0\"/></components></object>"
            + "<object id=\"3\" type=\"model\"><components>"
            + "<component objectid=\"2\" transform=\"1 0 0 0 1 0 0 0 1 0 2 0\"/></components></object>"
        let result = try parseModel(resources: resources, build: "<item objectid=\"3\"/>")

        XCTAssertEqual(result.items.count, 1)
        let t = result.items[0].transform
        XCTAssertEqual(t.columns.3.x, 1, accuracy: 1e-5)
        XCTAssertEqual(t.columns.3.y, 2, accuracy: 1e-5)
    }

    func testComponentCycleTerminates() throws {
        // Objects 1 and 2 reference each other and both hold a mesh. Resolution must
        // terminate, rendering each mesh once rather than recursing forever.
        let mesh = "<mesh><vertices>"
            + "<vertex x=\"0\" y=\"0\" z=\"0\"/><vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/>"
            + "</vertices><triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles></mesh>"
        let resources =
            "<object id=\"1\" type=\"model\">\(mesh)<components><component objectid=\"2\"/></components></object>"
            + "<object id=\"2\" type=\"model\">\(mesh)<components><component objectid=\"1\"/></components></object>"
        let result = try parseModel(resources: resources, build: "<item objectid=\"1\"/>")

        XCTAssertEqual(result.items.count, 2, "Each mesh in the cycle should render exactly once")
    }

    func testComponentPlacementMatchesBambuLayout() throws {
        // Real values from a Bambu Studio export (error.3mf): a build item places the
        // assembly on the plate, and a component offsets a part within it. The part's
        // world position must be the sum of both translations — the regression that
        // made multi-part plates collapse to the origin.
        let resources = meshObjectXML(id: 1)
            + "<object id=\"3\" type=\"model\"><components>"
            + "<component objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 -55.5084801 2.99727535 0\"/>"
            + "</components></object>"
        let result = try parseModel(
            resources: resources,
            build: "<item objectid=\"3\" transform=\"1 0 0 0 1 0 0 0 1 146.72148 99.74836 4.40000021\"/>"
        )

        XCTAssertEqual(result.items.count, 1)
        let t = result.items[0].transform
        XCTAssertEqual(t.columns.3.x, 146.72148 - 55.5084801, accuracy: 1e-3)
        XCTAssertEqual(t.columns.3.y, 99.74836 + 2.99727535, accuracy: 1e-3)
        XCTAssertEqual(t.columns.3.z, 4.40000021, accuracy: 1e-3)
    }

    // MARK: - Transform Parsing

    func testParseTransformIdentity() {
        let t = FastModelParser.parseTransform("1 0 0 0 1 0 0 0 1 0 0 0")
        XCTAssertEqual(t, matrix_identity_float4x4)
    }

    func testParseTransformInvalid() {
        // Too few values → should return identity
        let t = FastModelParser.parseTransform("1 0 0")
        XCTAssertEqual(t, matrix_identity_float4x4)
    }

    // MARK: - Metadata Tests

    func testParseMetadata() throws {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        xml += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
        xml += "<metadata name=\"Title\">Test Cube</metadata>"
        xml += "<metadata name=\"Designer\">Jane Doe</metadata>"
        xml += "<metadata name=\"Description\">A simple test cube</metadata>"
        xml += "<resources><object id=\"1\" type=\"model\"><mesh><vertices>"
        xml += "<vertex x=\"0\" y=\"0\" z=\"0\"/><vertex x=\"1\" y=\"0\" z=\"0\"/><vertex x=\"0\" y=\"1\" z=\"0\"/>"
        xml += "</vertices><triangles>"
        xml += "<triangle v1=\"0\" v2=\"1\" v3=\"2\"/>"
        xml += "</triangles></mesh></object></resources>"
        xml += "<build><item objectid=\"1\"/></build></model>"

        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: Data(xml.utf8))
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        XCTAssertEqual(result.metadata.title, "Test Cube")
        XCTAssertEqual(result.metadata.designer, "Jane Doe")
        XCTAssertEqual(result.metadata.description, "A simple test cube")
    }

    func testParseNoMetadata() throws {
        let xml = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        XCTAssertNil(result.metadata.title)
        XCTAssertNil(result.metadata.designer)
        XCTAssertNil(result.metadata.description)
    }

    // MARK: - Stats Tests

    func testParseResultStats() throws {
        let xml = makeMultiObjectModelXML(objects: [
            (vertices: [SIMD3(0, 0, 0), SIMD3(10, 0, 0), SIMD3(0, 20, 0)],
             triangles: [(0, 1, 2)]),
            (vertices: [SIMD3(0, 0, 0), SIMD3(5, 0, 0), SIMD3(0, 5, 30)],
             triangles: [(0, 1, 2)]),
        ])
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.parse(fileAt: url)
        XCTAssertEqual(result.objectCount, 2)
        XCTAssertEqual(result.totalTriangles, 2)
        XCTAssertEqual(result.totalVertices, 6)
        XCTAssertFalse(result.hasColors)

        let dims = result.dimensions!
        XCTAssertEqual(dims.x, 10, accuracy: 1e-3)
        XCTAssertEqual(dims.y, 20, accuracy: 1e-3)
        XCTAssertEqual(dims.z, 30, accuracy: 1e-3)
    }

    // MARK: - Embedded Thumbnail Tests

    /// Smallest possible PNG: the 8-byte PNG signature plus a single IHDR chunk would not
    /// actually decode, but the parser only needs to round-trip bytes. We use distinctive
    /// payloads so each test can assert which file was returned.
    private func fakePNG(tag: String) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        data.append(Data(tag.utf8))
        return data
    }

    private func makeRelsXML(thumbnailTarget: String) -> Data {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rel-1" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail" Target="\(thumbnailTarget)"/>
          <Relationship Id="rel-2" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel" Target="/3D/3dmodel.model"/>
        </Relationships>
        """
        return Data(xml.utf8)
    }

    func testExtractEmbeddedThumbnailReturnsNilWhenAbsent() throws {
        let xml = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: xml)
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.extractEmbeddedThumbnail(fileAt: url)
        XCTAssertNil(result)
    }

    func testExtractEmbeddedThumbnailFromKnownPath() throws {
        let modelXML = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let png = fakePNG(tag: "plate-1-bytes")
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "3D/3dmodel.model", data: modelXML),
            .init(path: "Metadata/plate_1.png", data: png),
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.extractEmbeddedThumbnail(fileAt: url)
        XCTAssertEqual(result, png)
    }

    func testExtractEmbeddedThumbnailPrefersRelationshipTarget() throws {
        // When _rels/.rels declares a thumbnail target, that should win even if a higher-priority
        // known path also exists. Slicers vary, and an explicit relationship is authoritative.
        let modelXML = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let plateBytes = fakePNG(tag: "plate-1")
        let relsBytes = fakePNG(tag: "rels-target")
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "_rels/.rels", data: makeRelsXML(thumbnailTarget: "/Metadata/custom.png")),
            .init(path: "3D/3dmodel.model", data: modelXML),
            .init(path: "Metadata/plate_1.png", data: plateBytes),
            .init(path: "Metadata/custom.png", data: relsBytes),
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.extractEmbeddedThumbnail(fileAt: url)
        XCTAssertEqual(result, relsBytes)
    }

    func testExtractEmbeddedThumbnailFallsBackWhenRelationshipTargetMissing() throws {
        // _rels/.rels points at a file that isn't actually in the archive — fall back to known paths.
        let modelXML = makeModelXML(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)]
        )
        let thumbBytes = fakePNG(tag: "opc-thumbnail")
        let zip = MiniZIP.createArchive(entries: [
            .init(path: "_rels/.rels", data: makeRelsXML(thumbnailTarget: "/Metadata/missing.png")),
            .init(path: "3D/3dmodel.model", data: modelXML),
            .init(path: "Metadata/thumbnail.png", data: thumbBytes),
        ])
        let url = try writeTempFile(zip)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try ThreeMFParser.extractEmbeddedThumbnail(fileAt: url)
        XCTAssertEqual(result, thumbBytes)
    }

    // MARK: - Metadata Sanitisation Tests

    func testSanitizeStripsTagsAndDecodesDoubleEncodedEntities() {
        // Real-world slicer description: HTML with double-encoded entities.
        let raw = "<p>I haven&amp;#39;t seen a clip I liked so I designed one.</p>"
            + "<p>&amp;nbsp;</p><p>Printed in PETG. No supports required.</p>"
        let cleaned = ThreeMFParser.sanitizeMetadataText(raw)
        XCTAssertEqual(
            cleaned,
            "I haven't seen a clip I liked so I designed one.\nPrinted in PETG. No supports required."
        )
    }

    func testSanitizeDecodesNamedNumericAndHexEntities() {
        XCTAssertEqual(
            ThreeMFParser.sanitizeMetadataText("Bob&#x27;s &lt;cool&gt; part&nbsp;v2 &amp; more"),
            "Bob's <cool> part v2 & more"
        )
    }

    func testSanitizeLeavesPlainTextUntouched() {
        XCTAssertEqual(ThreeMFParser.sanitizeMetadataText("A simple part"), "A simple part")
    }

    func testCleanMetadataReturnsNilForEmptyOrMarkupOnlyValues() {
        XCTAssertNil(ThreeMFParser.cleanMetadata(nil))
        XCTAssertNil(ThreeMFParser.cleanMetadata("<p>&amp;nbsp;</p>"))
        XCTAssertNil(ThreeMFParser.cleanMetadata("   "))
    }

    // MARK: - Benchmarks
    //
    // Baseline for lazy per-plate loading. The parser currently extracts and parses every
    // `.model` entry in the package, though only one plate is shown, so peak memory grows
    // with the whole project rather than with the plate on screen. These log parse time and
    // peak physical footprint; once plates load lazily, the synthetic comparison becomes an
    // assertion. Times come from the Debug build that tests run in, so compare them with
    // each other rather than with Release.

    /// Builds a package shaped like a Bambu Studio project: root containers whose meshes
    /// live in per-object files under `3D/Objects/`, referenced by `p:path`, one container
    /// per plate. Every plate carries the same triangle count, so a result can be checked
    /// against a single plate's worth of geometry.
    private func makeMultiPlateProject(plates: Int, trianglesPerPlate: Int, deflate: Bool = false) -> Data {
        var root = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        root += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\""
        root += " xmlns:p=\"http://schemas.microsoft.com/3dmanufacturing/production/2015/06\""
        root += " requiredextensions=\"p\"><resources>"
        var entries: [MiniZIP.Entry] = []
        var config = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><config>"

        for plate in 1...plates {
            let meshID = plate
            let containerID = 100 + plate
            let path = "3D/Objects/object_\(plate).model"
            root += "<object id=\"\(containerID)\" type=\"model\"><components>"
            root += "<component p:path=\"/\(path)\" objectid=\"\(meshID)\"/>"
            root += "</components></object>"

            // A triangle strip: every vertex after the first two closes a new triangle.
            var mesh = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            mesh += "<model xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">"
            mesh += "<resources><object id=\"\(meshID)\" type=\"model\"><mesh><vertices>"
            for v in 0..<(trianglesPerPlate + 2) {
                mesh += "<vertex x=\"\(Float(v / 2) * 0.1)\" y=\"\(Float(v % 2))\" z=\"\(Float(plate))\"/>"
            }
            mesh += "</vertices><triangles>"
            for t in 0..<trianglesPerPlate {
                mesh += "<triangle v1=\"\(t)\" v2=\"\(t + 1)\" v3=\"\(t + 2)\"/>"
            }
            mesh += "</triangles></mesh></object></resources><build/></model>"
            entries.append(.init(path: path, data: Data(mesh.utf8)))

            config += "<object id=\"\(containerID)\"><metadata key=\"name\" value=\"part\(plate)\"/></object>"
        }
        root += "</resources><build>"
        for plate in 1...plates {
            root += "<item objectid=\"\(100 + plate)\"/>"
        }
        root += "</build></model>"

        for plate in 1...plates {
            config += "<plate><metadata key=\"plater_id\" value=\"\(plate)\"/>"
            config += "<model_instance><metadata key=\"object_id\" value=\"\(100 + plate)\"/>"
            config += "<metadata key=\"instance_id\" value=\"0\"/></model_instance></plate>"
        }
        config += "</config>"

        entries.insert(.init(path: "3D/3dmodel.model", data: Data(root.utf8)), at: 0)
        entries.append(.init(path: "Metadata/model_settings.config", data: Data(config.utf8)))
        return MiniZIP.createArchive(entries: entries, deflate: deflate)
    }

    /// Current physical footprint — the figure the system's memory limits are judged on.
    private static func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Bytes in live malloc allocations. Unlike the footprint, this ignores pages that
    /// earlier work freed but the allocator kept, so it isolates what one parse holds.
    private static func heapInUse() -> UInt64 {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return UInt64(stats.size_in_use)
    }

    private struct ParseMeasurement {
        let result: ParseResult
        let seconds: Double
        /// Peak live heap above what the process held before parsing began — the figure to
        /// compare between parses.
        let heapPeakBytes: UInt64
        /// Peak footprint above the starting footprint. Understated when the parse reuses
        /// pages freed by earlier work, but it is what the system's memory limits judge.
        let footprintPeakBytes: UInt64

        var heapPeakMB: Double { Double(heapPeakBytes) / 1_048_576 }
        var footprintPeakMB: Double { Double(footprintPeakBytes) / 1_048_576 }
    }

    private func measureParse(of url: URL) throws -> ParseMeasurement {
        try measure { try ThreeMFParser.parse(fileAt: url) }
    }

    /// Runs `work` once, sampling memory every millisecond on a background thread. The
    /// kernel's own peak counter can't be reset, so sampling is what lets one test compare
    /// two parses. The parser's large buffers live for tens of milliseconds at least, so a
    /// 1 ms interval sees them.
    private func measure(_ work: () throws -> ParseResult) throws -> ParseMeasurement {
        malloc_zone_pressure_relief(nil, 0)
        let heapBaseline = Self.heapInUse()
        let footprintBaseline = Self.physFootprint()
        let lock = NSLock()
        var heapPeak = heapBaseline
        var footprintPeak = footprintBaseline
        var sampling = true

        func sample() {
            let heap = Self.heapInUse()
            let footprint = Self.physFootprint()
            lock.withLock {
                heapPeak = max(heapPeak, heap)
                footprintPeak = max(footprintPeak, footprint)
            }
        }

        let sampler = Thread {
            while lock.withLock({ sampling }) {
                sample()
                usleep(1_000)
            }
        }
        sampler.start()

        let start = Date()
        let result = try work()
        let seconds = Date().timeIntervalSince(start)

        sample()
        lock.withLock { sampling = false }
        return lock.withLock {
            ParseMeasurement(
                result: result,
                seconds: seconds,
                heapPeakBytes: heapPeak - heapBaseline,
                footprintPeakBytes: footprintPeak - footprintBaseline
            )
        }
    }

    private func log(_ label: String, _ m: ParseMeasurement) {
        report(String(
            format: "[benchmark] %@: %.3f s, heap peak +%.1f MB, footprint peak +%.1f MB, %d plates, %d triangles shown",
            label, m.seconds, m.heapPeakMB, m.footprintPeakMB, m.result.plateCount, m.result.totalTriangles
        ))
    }

    /// Prints for the Xcode console, and records an activity so the line also survives in
    /// the result bundle, where xcodebuild runs can read it back
    /// (`xcrun xcresulttool get test-results activities`).
    private func report(_ line: String) {
        print(line)
        XCTContext.runActivity(named: line) { _ in }
    }

    func testBenchmarkPeakMemoryAgainstPlateCount() throws {
        // ~25 MB of model XML per plate: big enough that the parser's buffers dwarf the
        // sampling noise.
        let trianglesPerPlate = 250_000
        let plateCounts = [1, 4]
        // Write every fixture before measuring anything, so building one isn't counted.
        var urls: [Int: URL] = [:]
        for plates in plateCounts {
            urls[plates] = try autoreleasepool {
                // Deflated, as slicers write them: a stored archive is several times the size
                // and the parser holds the archive in memory, which would swamp the comparison.
                try writeTempFile(makeMultiPlateProject(plates: plates, trianglesPerPlate: trianglesPerPlate, deflate: true))
            }
        }
        defer { urls.values.forEach { try? FileManager.default.removeItem(at: $0) } }

        // The peak is sampled, and one run's reading moves by a couple of MB with nothing
        // changed, so each count is measured a few times and the middle reading kept.
        var measurements: [Int: ParseMeasurement] = [:]
        for plates in plateCounts {
            let url = try XCTUnwrap(urls[plates])
            let runs = try (0..<3).map { _ in try measureParse(of: url) }.sorted { $0.heapPeakMB < $1.heapPeakMB }
            let m = runs[1]
            log("synthetic \(plates)-plate", m)

            XCTAssertEqual(m.result.plateCount, plates)
            XCTAssertEqual(m.result.plateIndex, 0)
            XCTAssertEqual(m.result.totalTriangles, trianglesPerPlate, "only the first plate should be shown")
            // Paging must still reach the last plate's full geometry.
            let last = try XCTUnwrap(m.result.loadingPlate(plates - 1))
            XCTAssertEqual(last.totalTriangles, trianglesPerPlate)
            measurements[plates] = m
        }

        let one = try XCTUnwrap(measurements[1]).heapPeakMB
        let four = try XCTUnwrap(measurements[4]).heapPeakMB
        report(String(format: "[benchmark] 4-plate / 1-plate heap peak ratio: %.2f", four / max(one, 0.1)))
        // Only the shown plate is parsed, so more plates shouldn't cost more to open. Before
        // plates loaded lazily this ratio was 3.4. Opening is now cheap enough (~10 MB) that
        // sampling noise matters, hence the loose bound and the absolute allowance.
        XCTAssertLessThan(four, one * 2 + 5, "1 plate +\(one) MB, 4 plates +\(four) MB")
    }

    /// Runs against a real, large project when one is to hand: the file named by
    /// `PREVIEW3MF_BENCHMARK_FILE`, else `large.3mf` at the repo root. Neither is
    /// committed — third-party models aren't ours to redistribute — so this skips in CI.
    func testBenchmarkLocalLargeProject() throws {
        let url: URL
        if let path = ProcessInfo.processInfo.environment["PREVIEW3MF_BENCHMARK_FILE"] {
            url = URL(fileURLWithPath: path)
        } else {
            url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("large.3mf")
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("No local benchmark file at \(url.path)")
        }

        let m = try measureParse(of: url)
        log(url.lastPathComponent, m)
        XCTAssertGreaterThan(m.result.totalTriangles, 0)
        var result = m.result
        for index in result.plates.indices where result.plates[index].hasGeometry {
            let page = try measure { try XCTUnwrap(result.loadingPlate(index)) }
            log("\(url.lastPathComponent) paging to plate \(index + 1) (\(page.result.plates[index].modelPaths.count) model files)", page)
            XCTAssertTrue(page.result.plates[index].isLoaded)
            result = page.result
        }

        // Again, with each plate prefetched while the one before is on screen, as the
        // preview does: paging then only has to assemble what's already parsed.
        result = try XCTUnwrap(result.loadingPlate(0))
        for index in result.plates.indices.dropFirst() where result.plates[index].hasGeometry {
            let package = try XCTUnwrap(result.package)
            let parsedBefore = package.filesParsed
            package.prefetchPlate(index)
            package.waitForPrefetch()
            let prefetched = package.filesParsed - parsedBefore
            let page = try measure { try XCTUnwrap(result.loadingPlate(index)) }
            log("\(url.lastPathComponent) paging to prefetched plate \(index + 1) (\(prefetched) files prefetched)", page)
            result = page.result
        }
    }
}
