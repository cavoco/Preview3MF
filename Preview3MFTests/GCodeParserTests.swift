import XCTest
import simd
@testable import Preview3MF

final class GCodeParserTests: XCTestCase {
    private func parse(_ gcode: String) throws -> GCodeToolpath {
        try GCodeParser.parse(Data(gcode.utf8))
    }

    private func segment(_ path: GCodeToolpath, _ index: Int) -> (SIMD3<Float>, SIMD3<Float>) {
        (path.points[2 * index], path.points[2 * index + 1])
    }

    // MARK: - Moves

    func testOnlyMovesThatExtrudeAreKept() throws {
        let path = try parse("""
            G90
            M83
            G1 Z0.2 F600
            G0 X10 Y10          ; travel
            G1 X20 Y10 E0.5     ; extrude
            G1 E-0.8 F2100      ; retract, no move
            G1 X30 Y30 F9000    ; travel
            G1 E0.8             ; unretract, no move
            G1 X40 Y30 E0.5
            G1 X50 Y30 E-0.2    ; wipe while retracting
            """)
        XCTAssertEqual(path.segmentCount, 2)
        XCTAssertEqual(segment(path, 0).0, SIMD3(10, 10, 0.2))
        XCTAssertEqual(segment(path, 0).1, SIMD3(20, 10, 0.2))
        XCTAssertEqual(segment(path, 1).0, SIMD3(30, 30, 0.2))
        XCTAssertEqual(segment(path, 1).1, SIMD3(40, 30, 0.2))
    }

    func testAbsoluteExtrusionCountsFromTheLastReset() throws {
        let path = try parse("""
            M82
            G1 Z0.2
            G92 E0
            G1 X10 E1.0
            G1 X20 E2.0
            G1 X20 E1.2         ; retract
            G1 X30 Y5           ; travel
            G1 X30 E2.0         ; unretract in place
            G92 E0
            G1 X40 E0.5
            """)
        XCTAssertEqual(path.segmentCount, 3)
        XCTAssertEqual(segment(path, 2).1, SIMD3(40, 5, 0.2))
    }

    func testRelativePositioning() throws {
        let path = try parse("""
            M83
            G1 X10 Y10 Z0.2
            G91
            G1 X5 E0.3
            G1 Y5 E0.3
            G90
            """)
        XCTAssertEqual(segment(path, 0).1, SIMD3(15, 10, 0.2))
        XCTAssertEqual(segment(path, 1).1, SIMD3(15, 15, 0.2))
    }

    func testInchesAreConverted() throws {
        let path = try parse("""
            G20
            M83
            G1 X1 Y0 Z0.01
            G1 X2 E0.1
            """)
        XCTAssertEqual(segment(path, 0).1.x, 50.8, accuracy: 1e-4)
    }

    func testArcIsFlattenedOntoItsCircle() throws {
        // A clockwise quarter circle about (10, 0) from (0, 0) to (10, 10): it bulges up-left.
        let path = try parse("""
            M83
            G1 X0 Y0 Z0.2
            G2 X10 Y10 I10 J0 E1.0
            """)
        XCTAssertGreaterThan(path.segmentCount, 6)
        XCTAssertEqual(segment(path, 0).0, SIMD3(0, 0, 0.2))
        XCTAssertEqual(segment(path, path.segmentCount - 1).1, SIMD3(10, 10, 0.2))
        for index in 0..<path.segmentCount {
            let point = segment(path, index).1
            XCTAssertEqual(simd_distance(SIMD2(point.x, point.y), SIMD2(10, 0)), 10, accuracy: 1e-3)
        }
        let middle = segment(path, path.segmentCount / 2).0
        XCTAssertLessThan(middle.x, 10 - 10 * Float(0.5).squareRoot() + 0.5)
        XCTAssertGreaterThan(middle.y, 5)
    }

    func testCounterclockwiseArcGoesTheOtherWay() throws {
        // The same end points anticlockwise about (10, 0) go the long way, below the x axis.
        let path = try parse("""
            M83
            G1 X0 Y0 Z0.2
            G3 X10 Y10 I10 J0 E1.0
            """)
        let lowest = path.points.map(\.y).min() ?? 0
        XCTAssertEqual(lowest, -10, accuracy: 0.1)
    }

    // MARK: - Labels, layers and tools

    func testFeatureLabelsFromEachSlicer() throws {
        let path = try parse("""
            M83
            G1 Z0.2
            ;TYPE:External perimeter
            G1 X1 E0.1
            ; FEATURE: Sparse infill
            G1 X2 E0.1
            ;TYPE:WALL-INNER
            G1 X3 E0.1
            ;TYPE:Something new
            G1 X4 E0.1
            ;TYPE:Support material interface
            G1 X5 E0.1
            ; FEATURE: Floating vertical shell
            G1 X6 E0.1
            """)
        XCTAssertEqual(path.features, [.outerWall, .sparseInfill, .innerWall, .other, .supportInterface, .solidInfill])
    }

    func testLayersFollowTheSlicersMarkers() throws {
        // A z-hop between layers doesn't extrude, so it can't start a layer; the markers decide.
        let path = try parse("""
            M83
            ;LAYER_CHANGE
            G1 Z0.2
            G1 X10 E1
            G1 X20 E1
            ;LAYER_CHANGE
            G1 Z0.6
            G1 Z0.4
            G1 X10 E1
            G1 Z0.41 X0 E1     ; vase mode climbs within a layer
            """)
        XCTAssertEqual(path.layers, [.init(z: 0.2, segments: 0..<2), .init(z: 0.4, segments: 2..<4)])
    }

    func testPurgeLineBeforeTheFirstMarkerJoinsTheFirstLayer() throws {
        let path = try parse("""
            M83
            G1 Z0.2
            ;TYPE:Custom
            G1 X60 E9          ; purge
            ;LAYER_CHANGE
            ;TYPE:Skirt/Brim
            G1 X70 Y10 E1
            ;LAYER_CHANGE
            G1 Z0.4
            G1 X80 E1
            """)
        XCTAssertEqual(path.layers, [.init(z: 0.2, segments: 0..<2), .init(z: 0.4, segments: 2..<3)])
    }

    func testLayersFromHeightWithoutMarkers() throws {
        let path = try parse("""
            M83
            G1 Z0.2
            G1 X10 E1
            G1 Z0.8            ; hop
            G1 X0 Y5
            G1 Z0.2
            G1 X10 E1
            G1 Z0.4
            G1 X0 E1
            """)
        XCTAssertEqual(path.layers, [.init(z: 0.2, segments: 0..<2), .init(z: 0.4, segments: 2..<3)])
    }

    func testToolChanges() throws {
        let path = try parse("""
            M83
            G1 Z0.2
            G1 X1 E0.1
            T1
            G1 X2 E0.1
            M620 S2A
            G1 X3 E0.1
            M620 S255
            T255
            G1 X4 E0.1
            """)
        XCTAssertEqual(path.tools, [0, 1, 2, 2])
    }

    // MARK: - What the slicer says

    func testPrusaSlicerFooter() throws {
        let path = try parse("""
            ; generated by PrusaSlicer 2.4.2+win64 on 2022-10-04 at 21:13:16 UTC
            M83
            G1 Z0.2
            ;TYPE:Perimeter
            G1 X10 E1
            ; filament used [g] = 32.50
            ; total filament used [g] = 32.50
            ; estimated printing time (normal mode) = 5h 21m 52s
            ; bed_shape = 5x0,215x0,215x220,5x220
            ; extruder_colour = #FCE94F
            ; filament_colour = #DDDDDD
            ; filament_type = PLA
            ; fill_density = 20%
            ; layer_height = 0.16
            ; nozzle_diameter = 0.4
            ; printer_model = ENDER3V2
            ; printer_settings_id = Creality Ender-3 V2 - CRTouch
            ; support_material = 0
            """)
        XCTAssertEqual(path.slicer, "PrusaSlicer 2.4.2+win64")
        XCTAssertEqual(path.estimate, SliceEstimate(printSeconds: 5 * 3600 + 21 * 60 + 52, filamentGrams: 32.5))
        XCTAssertEqual(path.filamentColors, [SIMD4<Float>(0xFC, 0xE9, 0x4F, 0xFF) / 255])
        XCTAssertEqual(path.printSettings?.summary,
                       ["Creality Ender-3 V2 - CRTouch", "0.4 mm nozzle", "0.16 mm layers", "PLA", "20% infill"])
        XCTAssertEqual(path.printSettings?.bedSize, SIMD2<Float>(210, 220))
    }

    func testBambuStudioHeaderAndConfig() throws {
        let path = try parse("""
            ; HEADER_BLOCK_START
            ; BambuStudio 02.08.02.61
            ; model printing time: 1h 23m 27s; total estimated time: 1h 29m 37s
            ; total filament weight [g] : 41.36
            ; HEADER_BLOCK_END
            ; CONFIG_BLOCK_START
            ; enable_support = 1
            ; extruder_colour = #018001
            ; filament_colour = #FFFF00;#F6F6F2
            ; filament_type = PLA;PETG
            ; layer_height = 0.16
            ; nozzle_diameter = 0.4
            ; printable_area = 0x0,256x0,256x256,0x256
            ; printer_model = Bambu Lab P1S
            ; printer_settings_id = Bambu Lab P1S 0.4HS nozzle - My copy
            ; sparse_infill_density = 15%
            ; CONFIG_BLOCK_END
            M83
            ; CHANGE_LAYER
            G1 Z0.2
            ; FEATURE: Outer wall
            G1 X10 E1
            """)
        XCTAssertEqual(path.slicer, "BambuStudio 02.08.02.61")
        XCTAssertEqual(path.estimate, SliceEstimate(printSeconds: 3600 + 29 * 60 + 37, filamentGrams: 41.36))
        XCTAssertEqual(path.filamentColors, [SIMD4<Float>(1, 1, 0, 1), SIMD4<Float>(0xF6, 0xF6, 0xF2, 0xFF) / 255],
                       "the filaments, not the nozzle's extruder_colour")
        XCTAssertEqual(path.printSettings?.summary,
                       ["Bambu Lab P1S", "0.4 mm nozzle", "0.16 mm layers", "PLA, PETG", "15% infill", "Supports"])
        XCTAssertEqual(path.printSettings?.bedSize, SIMD2<Float>(256, 256))
    }

    func testCuraTime() throws {
        let path = try parse("""
            ;FLAVOR:Marlin
            ;TIME:6023
            ;Generated with Cura_SteamEngine 5.4.0
            M83
            ;LAYER:0
            G1 Z0.2
            ;TYPE:WALL-OUTER
            G1 X10 E1
            """)
        XCTAssertEqual(path.slicer, "Cura 5.4.0")
        XCTAssertEqual(path.estimate?.printSeconds, 6023)
        XCTAssertNil(path.printSettings)
    }

    /// The shape of Cura's output for a Marlin printer: start G-code's purge line before
    /// the first layer and before any label, absolute extrusion reset at every layer,
    /// retractions, and travel as `G0`.
    func testCuraPrint() throws {
        let path = try parse("""
            ;FLAVOR:Marlin
            ;TIME:3723
            ;Filament used: 1.2345m
            ;Layer height: 0.2
            ;MINX:100\r
            ;Generated with Cura_SteamEngine 5.7.1
            M82 ;absolute extrusion mode
            G28
            G92 E0
            G1 Z2.0 F3000
            G1 X0.1 Y20 Z0.3 F5000.0
            G1 X0.1 Y200.0 Z0.3 F1500.0 E15
            G92 E0
            G1 Z2.0 F3000
            G92 E0
            G1 F2700 E-5
            ;LAYER_COUNT:2
            ;LAYER:0
            M107
            G0 F6000 X100 Y100 Z0.2
            ;TYPE:SKIRT
            G1 F2700 E0
            G1 F1200 X110 Y100 E0.5
            G1 X110 Y110 E1.0
            ;MESH:cube.stl
            ;TYPE:WALL-OUTER
            G1 X100 Y110 E1.5
            ;TIME_ELAPSED:12.3
            ;LAYER:1
            G92 E0
            G0 X100 Y100 Z0.4
            ;TYPE:FILL
            G1 X110 Y110 E0.7
            ;TIME_ELAPSED:24.6
            G1 F2700 E-5
            M140 S0
            """)
        XCTAssertEqual(path.slicer, "Cura 5.7.1")
        XCTAssertEqual(path.estimate?.printSeconds, 3723)
        XCTAssertEqual(path.printSettings?.layerHeight, "0.2")
        XCTAssertEqual(path.features, [.other, .skirt, .skirt, .outerWall, .sparseInfill])
        XCTAssertEqual(path.printStart, 1)
        XCTAssertEqual(path.layers.map(\.z), [0.2, 0.4])
        XCTAssertEqual(path.layers.map(\.segments), [0..<4, 4..<5])
        let bounds = try XCTUnwrap(path.bounds)
        XCTAssertEqual(bounds.min, SIMD3(100, 100, 0.2))
        XCTAssertEqual(bounds.max, SIMD3(110, 110, 0.4))
    }

    func testUltiMakerHeader() throws {
        let path = try parse("""
            ;START_OF_HEADER
            ;FLAVOR:Griffin
            ;GENERATOR.NAME:Cura_SteamEngine
            ;PRINT.TIME:5000
            ;EXTRUDER_TRAIN.0.NOZZLE.DIAMETER:0.4
            ;END_OF_HEADER
            ;Generated with Cura_SteamEngine 5.7.1
            """)
        XCTAssertEqual(path.estimate?.printSeconds, 5000)
        XCTAssertEqual(path.printSettings?.nozzleDiameter, "0.4")
    }

    // MARK: Binary G-code

    private func fixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(name)")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "fixture missing at \(url.path)")
        return url
    }

    func testBinaryGCodeMatchesItsTextExport() throws {
        // The same cube sliced twice by PrusaSlicer 2.9.7, as .bgcode (Deflate metadata,
        // heatshrink + MeatPack G-code: the slicer's defaults) and as plain text.
        let binary = try GCodeParser.parse(fileAt: fixture("colour-cube.bgcode"))
        let text = try GCodeParser.parse(fileAt: fixture("colour-cube.gcode"))
        XCTAssertGreaterThan(binary.segmentCount, 1000)
        XCTAssertEqual(binary.points, text.points)
        XCTAssertEqual(binary.features, text.features)
        XCTAssertEqual(binary.layers, text.layers)
        XCTAssertEqual(binary.slicer, "PrusaSlicer 2.9.7")
        XCTAssertEqual(binary.slicer, text.slicer)
        XCTAssertEqual(binary.estimate?.printSeconds, 13 * 60 + 51)
        XCTAssertEqual(binary.estimate, text.estimate)
        XCTAssertEqual(binary.printSettings, text.printSettings)
        XCTAssertEqual(binary.filamentColors, text.filamentColors)
    }

    func testStreamedGCodeMatchesWholeFile() throws {
        // Out of a zip, chunks split lines anywhere, mid-number included.
        let data = try Data(contentsOf: fixture("colour-cube.gcode"))
        let whole = try GCodeParser.parse(data)
        for size in [1, 7, 4096, 65_537] {
            let streamed = try GCodeParser.parse { consume in
                var offset = 0
                while offset < data.count {
                    let end = min(offset + size, data.count)
                    guard consume(data.subdata(in: offset..<end)) else { return }
                    offset = end
                }
            }
            XCTAssertEqual(streamed.points, whole.points, "chunk size \(size)")
            XCTAssertEqual(streamed.layers, whole.layers, "chunk size \(size)")
            XCTAssertEqual(streamed.estimate, whole.estimate, "chunk size \(size)")
        }
    }

    func testStreamedGCodeStopsAtTheSegmentLimit() throws {
        let data = try Data(contentsOf: fixture("colour-cube.gcode"))
        var chunksRead = 0
        XCTAssertThrowsError(try GCodeParser.parse(segmentLimit: 100) { consume in
            var offset = 0
            while offset < data.count {
                let end = min(offset + 4096, data.count)
                chunksRead += 1
                guard consume(data.subdata(in: offset..<end)) else { return }
                offset = end
            }
        }) { error in
            XCTAssertEqual(error as? GCodeParser.ParseError, .tooLarge)
        }
        XCTAssertLessThan(chunksRead, data.count / 4096, "stops reading once over the limit")
    }

    func testBinaryGCodeStopsAtTheSegmentLimit() throws {
        XCTAssertThrowsError(try GCodeParser.parse(fileAt: fixture("colour-cube.bgcode"), segmentLimit: 100)) { error in
            XCTAssertEqual(error as? GCodeParser.ParseError, .tooLarge)
        }
    }

    func testDamagedBinaryGCodeIsUnreadable() throws {
        XCTAssertThrowsError(try GCodeParser.parse(Data("GCDE\u{2}\0\0\0\u{1}\0".utf8))) { error in
            XCTAssertEqual(error as? GCodeParser.ParseError, .unreadable)
        }
        // A file cut short reads as far as it goes rather than failing or crashing.
        let whole = try Data(contentsOf: fixture("colour-cube.bgcode"))
        for length in stride(from: 10, to: whole.count, by: 997) {
            _ = try? GCodeParser.parse(whole.prefix(length))
        }
    }

    /// A .bgcode file with no compression: header, then (type, parameters, data) blocks.
    private func binaryFile(_ blocks: [(type: UInt16, parameters: [UInt16], data: [UInt8])]) -> Data {
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
        var out = Array("GCDE".utf8) + le32(1) + le16(0)
        for block in blocks {
            out += le16(block.type) + le16(0) + le32(block.data.count)
            out += block.parameters.flatMap(le16) + block.data
        }
        return Data(out)
    }

    func testUncompressedBinaryGCode() throws {
        let path = try GCodeParser.parse(binaryFile([
            (0, [0], Array("Producer=PrusaSlicer 2.9.7\n".utf8)),
            (4, [0], Array("estimated printing time (normal mode)=1h 2m 3s\n".utf8)),
            // A line split across two blocks.
            (1, [0], Array(";TYPE:External perimeter\nG1 X0 Y0 Z0.2\nG1 X10 ".utf8)),
            (1, [0], Array("E1\nG1 Y10 E2\n".utf8)),
        ]))
        XCTAssertEqual(path.slicer, "PrusaSlicer 2.9.7")
        XCTAssertEqual(path.estimate?.printSeconds, 3723)
        XCTAssertEqual(path.segmentCount, 2)
        XCTAssertEqual(path.points[1], SIMD3<Float>(10, 0, 0.2))
    }

    func testBinaryGCodeThumbnailIsTheLargestReadableOne() {
        let png = Array("PNG!".utf8), jpeg = Array("JPEG".utf8), qoi = Array("QOI!".utf8)
        let file = binaryFile([
            (0, [0], Array("Producer=PrusaSlicer 2.9.7\n".utf8)),
            (5, [0, 16, 16], png),
            (5, [1, 300, 300], jpeg),
            (5, [2, 480, 480], qoi),         // QOI: ImageIO can't read it
            (1, [0], Array("G1 X1 E1\n".utf8)),
        ])
        XCTAssertEqual(GCodeParser.embeddedThumbnail(in: file),
                       .init(width: 300, height: 300, data: Data(jpeg)))
    }

    func testMeatPack() {
        // Enable packing and no-spaces mode, then "G1X1\n" in packed nibbles, low first:
        // G=0xD 1=0x1, X=0xE 1=0x1, then a line break padded with another.
        let packed: [UInt8] = [0xFF, 0xFF, 251, 0xFF, 0xFF, 247, 0x1D, 0x1E, 0xCC,
                               // "M84\n": M doesn't pack (0xF, whole byte follows), 8 and 4 do.
                               0x8F, 0x4D, 0xC4]
        // 0x8F: low 0xF means the next byte is whole; high 8 is held until after it.
        XCTAssertEqual(String(decoding: MeatPack.decode(packed), as: UTF8.self), "G1 X1\nM84\n")
    }

    func testHeatshrink() {
        // A literal "a", then a match one back, four long: "aaaaa". W=11, L=4.
        var bits = "1" + "01100001" + "0" + "00000000000" + "0011"
        while bits.count % 8 != 0 { bits += "0" }
        let bytes = stride(from: 0, to: bits.count, by: 8).map { start -> UInt8 in
            let s = bits.index(bits.startIndex, offsetBy: start)
            return UInt8(bits[s..<bits.index(s, offsetBy: 8)], radix: 2)!
        }
        let out = bytes.withUnsafeBufferPointer {
            BinaryGCode.heatshrink($0, windowBits: 11, lookaheadBits: 4, size: 5)
        }
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "aaaaa")
    }

    func testDurations() {
        XCTAssertEqual(GCodeParser.parseDuration("1d 2h 3m 4s"), 93_784)
        XCTAssertEqual(GCodeParser.parseDuration("40m 26s"), 2426)
        XCTAssertEqual(GCodeParser.parseDuration(" 33s"), 33)
        XCTAssertNil(GCodeParser.parseDuration("soon"))
    }

    func testCarriageReturnsAndTightlyPackedWords() throws {
        let path = try parse("M83\r\nG1Z0.2\r\nG1X10Y0E1.5\r\n;TYPE:Gap fill\r\nG1X20E.5\r\n")
        XCTAssertEqual(path.segmentCount, 2)
        XCTAssertEqual(path.features.last, .gapFill)
        XCTAssertEqual(segment(path, 1).1, SIMD3(20, 0, 0.2))
    }

    // MARK: - Embedded thumbnails

    /// A thumbnail block holding `bytes`, its base64 split over lines the way slicers wrap it.
    private func thumbnailBlock(_ format: String, _ size: String, _ bytes: String) -> String {
        let base64 = Data(bytes.utf8).base64EncodedString()
        var lines = ["; thumbnail\(format) begin \(size) \(base64.count)"]
        var rest = Substring(base64)
        while !rest.isEmpty {
            lines.append("; " + rest.prefix(8))
            rest = rest.dropFirst(8)
        }
        lines.append("; thumbnail\(format) end")
        return lines.joined(separator: "\n")
    }

    private func thumbnail(_ gcode: String) -> GCodeParser.EmbeddedThumbnail? {
        GCodeParser.embeddedThumbnail(in: Data(gcode.utf8))
    }

    func testLargestReadableThumbnailIsChosen() throws {
        let gcode = [
            "; generated by PrusaSlicer 2.9.0 on 2026-11-13",
            thumbnailBlock("", "16x16", "tiny png"),
            thumbnailBlock("_QOI", "640x480", "qoi is unreadable"),
            thumbnailBlock("_JPG", "300x300", "a jpeg, the biggest readable one"),
            thumbnailBlock("", "220x124", "medium png"),
            "G1 X0 Y0",
        ].joined(separator: "\n")
        let found = try XCTUnwrap(thumbnail(gcode))
        XCTAssertEqual(found.width, 300)
        XCTAssertEqual(found.height, 300)
        XCTAssertEqual(String(decoding: found.data, as: UTF8.self), "a jpeg, the biggest readable one")
    }

    func testBambuThumbnailBlock() throws {
        let gcode = """
            ; HEADER_BLOCK_START
            ; BambuStudio 02.08.02.61
            ; HEADER_BLOCK_END

            ; THUMBNAIL_BLOCK_START
            \(thumbnailBlock("", "512x512", "bambu png"))
            ; THUMBNAIL_BLOCK_END
            """
        XCTAssertEqual(thumbnail(gcode)?.width, 512)
    }

    func testNoThumbnail() {
        XCTAssertNil(thumbnail("; generated by PrusaSlicer\nG28\nG1 X10 E1\n"))
        XCTAssertNil(thumbnail("GCDE binary"))
    }

    func testThumbnailAfterTheMovesBeginIsIgnored() {
        XCTAssertNil(thumbnail("G28\n" + thumbnailBlock("", "300x300", "too late")))
    }

    func testThumbnailWithWindowsLineEndings() throws {
        let gcode = ("; generated by PrusaSlicer\n" + thumbnailBlock("", "300x300", "a png") + "\nG28\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let found = try XCTUnwrap(thumbnail(gcode))
        XCTAssertEqual(String(decoding: found.data, as: UTF8.self), "a png")
    }

    func testOnlyQOIThumbnailIsNone() {
        XCTAssertNil(thumbnail(thumbnailBlock("_QOI", "480x272", "qoi") + "\nG28\n"))
    }

    func testUnfinishedThumbnailIsIgnored() {
        let block = thumbnailBlock("", "300x300", "cut off by the search limit")
        XCTAssertNil(thumbnail(String(block.split(separator: "\n").dropLast().joined(separator: "\n"))))
    }

    func testGCodeFileExtensions() {
        XCTAssertTrue(GCodeParser.isGCode(URL(fileURLWithPath: "/tmp/Benchy.gcode")))
        XCTAssertTrue(GCodeParser.isGCode(URL(fileURLWithPath: "/tmp/BENCHY.GCO")))
        XCTAssertFalse(GCodeParser.isGCode(URL(fileURLWithPath: "/tmp/Benchy.3mf")))
        XCTAssertTrue(GCodeParser.isGCode(URL(fileURLWithPath: "/tmp/Benchy.bgcode")))
    }

    func testPrimingLineIsNotPartOfThePrint() throws {
        let path = try parse("""
            G90
            M83
            ;TYPE:Custom
            G1 X0 Y-3 Z0.3
            G1 X100 E10 ; prime the nozzle
            ;LAYER_CHANGE
            ;TYPE:External perimeter
            G1 X40 Y40 Z0.2
            G1 X50 E1
            G1 Y50 E1
            """)
        XCTAssertEqual(path.segmentCount, 3)
        XCTAssertEqual(path.printStart, 1)
        XCTAssertEqual(path.printedSegments(of: path.layers[0]), 1..<3)
        // The layer takes its height from the print, not the priming line at Z0.3.
        XCTAssertEqual(path.layers[0].z, 0.2)
        // Nor is the priming line drawn: two tubes, one for each wall line.
        XCTAssertEqual(ToolpathGeometry.plan(path).tubeCount, 2)
        let bounds = try XCTUnwrap(path.bounds)
        XCTAssertEqual(bounds.min, SIMD3(40, 40, 0.2))
        XCTAssertEqual(bounds.max, SIMD3(50, 50, 0.2))
    }

    func testUnlabelledPrintIsAllPrinted() throws {
        let path = try parse("G90\nM83\nG1 X0 Y0 Z0.2\nG1 X10 E1\n")
        XCTAssertEqual(path.printStart, 0)
        XCTAssertEqual(path.bounds?.max, SIMD3(10, 0, 0.2))
    }

    // MARK: - Size limit

    func testReadingStopsPastTheSegmentLimit() throws {
        let gcode = "M83\nG1 Z0.2\nG1 X10 E1\nG1 Y10 E1\nG1 X0 E1\n"
        XCTAssertThrowsError(try GCodeParser.parse(Data(gcode.utf8), segmentLimit: 2)) { error in
            XCTAssertEqual(error as? GCodeParser.ParseError, .tooLarge)
        }
        XCTAssertEqual(try GCodeParser.parse(Data(gcode.utf8), segmentLimit: 3).segmentCount, 3)
    }
}
