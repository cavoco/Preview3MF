import Foundation
import simd
import ZIPFoundation

struct MeshData {
    var vertices: [SIMD3<Float>]
    var triangles: [(UInt32, UInt32, UInt32)]
    /// Per-triangle vertex colors (one RGBA tuple per triangle, three colors per vertex).
    /// `nil` means no color data — use default gray.
    var triangleColors: [(SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)]?
    /// One colour for the whole mesh, used when `triangleColors` is nil. Slicer filament
    /// colours arrive this way, and spelling one out per triangle cost 48 bytes a triangle —
    /// 180 MB for a 3.8M-triangle plate.
    var uniformColor: SIMD4<Float>? = nil
    /// The filament slot Bambu Studio / OrcaSlicer painted each triangle with, 0 where a
    /// triangle is unpainted. A byte a triangle; `paintColors` turns a slot into a colour.
    var trianglePaints: [UInt8]? = nil
    /// The colours `trianglePaints` indexes: the unpainted colour first, then the filament
    /// palette. Empty until the mesh is placed in a project whose palette is known.
    var paintColors: [SIMD4<Float>] = []
    /// How many triangles and vertices were added to draw paint that covers only part of
    /// a triangle, so the totals shown can stay those of the model itself.
    var paintAddedTriangles = 0
    var paintAddedVertices = 0
    /// The file's triangles that paint split, in order, with how many triangles each gained.
    var paintSplits: [(triangle: Int, added: Int)] = []

    var hasColors: Bool { triangleColors != nil || uniformColor != nil || paintedColors != nil }

    /// `trianglePaints`, once there is a palette to read it with.
    var paintedColors: [UInt8]? { paintColors.isEmpty ? nil : trianglePaints }

    /// The colour of a painted triangle's filament slot; a slot the palette lacks reads as unpainted.
    func paintColor(_ slot: UInt8) -> SIMD4<Float> {
        paintColors[Int(slot) < paintColors.count ? Int(slot) : 0]
    }

    /// Where the file's triangles `range` sit in `triangles`, which paint splits renumber.
    func triangles(fromFile range: ClosedRange<Int>) -> Range<Int> {
        var before = 0, within = 0
        for split in paintSplits {
            if split.triangle < range.lowerBound { before += split.added }
            else if split.triangle <= range.upperBound { within += split.added }
            else { break }
        }
        let lower = min(range.lowerBound + before, triangles.count)
        return lower..<min(max(range.upperBound + 1 + before + within, lower), triangles.count)
    }

    /// Drops the triangles in `ranges`, and the vertices only they used, which would
    /// otherwise still count towards the model's bounds.
    mutating func removeTriangles(in ranges: [Range<Int>]) {
        var keep = [Bool](repeating: true, count: triangles.count)
        for range in ranges { for i in range { keep[i] = false } }
        var vertexMap = [UInt32](repeating: .max, count: vertices.count)
        var newVertices: [SIMD3<Float>] = []
        var newTriangles: [(UInt32, UInt32, UInt32)] = []
        func remap(_ v: UInt32) -> UInt32 {
            if vertexMap[Int(v)] == .max {
                vertexMap[Int(v)] = UInt32(newVertices.count)
                newVertices.append(vertices[Int(v)])
            }
            return vertexMap[Int(v)]
        }
        for (i, t) in triangles.enumerated() where keep[i] {
            guard Int(max(t.0, t.1, t.2)) < vertices.count else { continue }
            newTriangles.append((remap(t.0), remap(t.1), remap(t.2)))
        }
        func kept<T>(_ values: [T]) -> [T] { values.indices.filter { keep[$0] }.map { values[$0] } }
        if let colors = triangleColors { triangleColors = kept(colors) }
        if let paints = trianglePaints { trianglePaints = kept(paints) }
        vertices = newVertices
        triangles = newTriangles
        paintSplits = []
    }

    /// The colours of triangle `index`'s three vertices, or nil for an uncoloured mesh.
    func colors(ofTriangle index: Int) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)? {
        if let triangleColors { return triangleColors[index] }
        if let paints = paintedColors {
            let color = paintColor(paints[index])
            return (color, color, color)
        }
        return uniformColor.map { ($0, $0, $0) }
    }
}

struct BuildItem {
    var mesh: MeshData
    var transform: simd_float4x4
}

struct ModelMetadata {
    var title: String?
    var designer: String?
    var description: String?
    var copyright: String?
    var application: String?
}

/// One build plate's worth of geometry, ready to render.
struct PlateContents {
    /// The name given in the slicer, when the user set one ("Coin Lid").
    var name: String?
    var items: [BuildItem]
    /// Print time and filament weight, once the plate has been sliced.
    var estimate: SliceEstimate?
    /// Package paths of the model files holding this plate's geometry, sorted — the root
    /// model plus whichever `3D/Objects/*.model` files its objects reference.
    var modelPaths: [String] = []
    /// False until the plate's model files are parsed; `items` stays empty until then.
    /// Only the plate on screen is kept loaded in a multi-file slicer project.
    var isLoaded = true
    /// Whether the plate has anything to show. Exact once loaded; before that, a plate that
    /// places anything at all counts, so paging doesn't skip over it.
    var hasGeometry: Bool
}

struct ParseResult {
    /// Geometry for the plate currently being shown — or everything, for a file that has
    /// no plates.
    var items: [BuildItem]
    var metadata: ModelMetadata
    /// Every plate in the project, in slicer order. Empty when the file is not a
    /// multi-plate slicer project.
    var plates: [PlateContents] = []
    /// Index into `plates` that `items` came from.
    var plateIndex: Int?
    /// The slicer print profile, for Bambu Studio / OrcaSlicer projects.
    var printSettings: PrintSettings?
    /// The slicer's estimate for the plate being shown, if it has been sliced.
    var sliceEstimate: SliceEstimate?
    /// The open package, kept for parsing plates that aren't loaded yet. Nil when every
    /// plate was loaded up front.
    var package: ThreeMFPackage?

    var plateCount: Int { plates.count }

    /// The same result showing a different plate, parsing that plate's model files first
    /// if they aren't loaded — which can take seconds for a big plate, so call this off the
    /// main thread. It may unload other plates, so page onward from the returned result.
    /// Returns nil for an out-of-range index.
    func loadingPlate(_ index: Int) throws -> ParseResult? {
        guard plates.indices.contains(index) else { return nil }
        guard !plates[index].isLoaded, let package else { return showingPlate(index) }
        return try package.result(showingPlate: index)
    }

    /// The same result showing a different, already loaded plate. Returns nil for an
    /// out-of-range index, so callers can wrap or clamp as they prefer.
    func showingPlate(_ index: Int) -> ParseResult? {
        guard plates.indices.contains(index) else { return nil }
        var copy = self
        copy.items = plates[index].items
        copy.plateIndex = index
        copy.sliceEstimate = plates[index].estimate
        return copy
    }

    var totalTriangles: Int {
        items.reduce(0) { $0 + $1.mesh.triangles.count - $1.mesh.paintAddedTriangles }
    }

    var totalVertices: Int {
        items.reduce(0) { $0 + $1.mesh.vertices.count - $1.mesh.paintAddedVertices }
    }

    var objectCount: Int {
        items.count
    }

    var hasColors: Bool {
        items.contains { $0.mesh.hasColors }
    }

    /// Bounding box dimensions in model units (mm), accounting for transforms.
    var boundingBox: (min: SIMD3<Float>, max: SIMD3<Float>)? {
        guard !items.isEmpty else { return nil }
        var bbMin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var bbMax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for item in items {
            for vertex in item.mesh.vertices {
                let v = SIMD4<Float>(vertex.x, vertex.y, vertex.z, 1.0)
                let transformed = item.transform * v
                let p = SIMD3<Float>(transformed.x, transformed.y, transformed.z)
                bbMin = simd_min(bbMin, p)
                bbMax = simd_max(bbMax, p)
            }
        }
        return (bbMin, bbMax)
    }

    var dimensions: SIMD3<Float>? {
        guard let bb = boundingBox else { return nil }
        return bb.max - bb.min
    }
}

enum ThreeMFParserError: Error, LocalizedError {
    case cannotOpenArchive
    case modelEntryNotFound
    case parsingFailed(String)

    var errorDescription: String? {
        switch self {
        case .cannotOpenArchive:
            return String(localized: "Cannot open .3mf archive")
        case .modelEntryNotFound:
            return String(localized: "3D/3dmodel.model not found in archive")
        case .parsingFailed(let reason):
            return String(localized: "XML parsing failed: \(reason)")
        }
    }
}

final class ThreeMFParser {

    /// Parses a package for display. A multi-file slicer project only has its first
    /// populated plate parsed; the rest load on demand through `ParseResult.loadingPlate`.
    static func parse(fileAt url: URL) throws -> ParseResult {
        try ThreeMFPackage(fileAt: url).firstResult()
    }

    /// Extract a pre-rendered preview image embedded in the .3mf archive without parsing geometry.
    ///
    /// Slicers (Bambu Studio, OrcaSlicer, PrusaSlicer) bake a rendered PNG into the package.
    /// This is much cheaper than parsing the mesh and rendering with SceneKit, and at thumbnail
    /// sizes the slicer's render is typically nicer than what we can produce ourselves.
    ///
    /// Lookup order: OPC relationship (`_rels/.rels`) first, then known slicer paths.
    /// Returns the raw image bytes (typically PNG), or nil if no embedded thumbnail is present.
    static func extractEmbeddedThumbnail(fileAt url: URL) throws -> Data? {
        let archive = try openArchive(fileAt: url)

        var candidates: [String] = []
        if let target = thumbnailTargetFromRelationships(in: archive) {
            candidates.append(target)
        }
        // Bambu/Orca high-quality plate render comes first — bigger and prettier than the
        // OPC thumbnail when both exist.
        candidates.append(contentsOf: [
            "Metadata/plate_1.png",
            "Metadata/thumbnail.png",
            "Metadata/plate_no_light_1.png",
            "Metadata/top_1.png",
        ])
        // A package holding only a later plate (one plate of a project, exported sliced)
        // has that plate's render and no plate_1.
        let laterPlates = archive.compactMap { entry -> Int? in
            let prefix = "Metadata/plate_", suffix = ".png"
            guard entry.path.hasPrefix(prefix), entry.path.hasSuffix(suffix) else { return nil }
            return Int(entry.path.dropFirst(prefix.count).dropLast(suffix.count))
        }.sorted()
        candidates.append(contentsOf: laterPlates.map { "Metadata/plate_\($0).png" })

        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted {
            guard let entry = archive[path], entry.type == .file else { continue }
            var data = Data()
            do {
                _ = try archive.extract(entry) { data.append($0) }
            } catch {
                continue
            }
            if !data.isEmpty { return data }
        }
        return nil
    }

    // MARK: - Sliced packages

    /// The plates a sliced package carries G-code for, in order.
    ///
    /// Bambu Studio and OrcaSlicer write each sliced plate's print as `Metadata/plate_N.gcode`.
    /// A `.gcode.3mf` (what is sent to the printer, and kept on its SD card) usually holds
    /// that and no mesh at all, so the print is the only thing there is to show.
    static func slicedPlates(fileAt url: URL) throws -> [Int] {
        try openArchive(fileAt: url).compactMap { entry in
            entry.type == .file ? slicedPlateNumber(entry.path) : nil
        }.sorted()
    }

    /// `Metadata/plate_3.gcode` → 3.
    static func slicedPlateNumber(_ path: String) -> Int? {
        let prefix = "Metadata/plate_", suffix = ".gcode"
        guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return nil }
        return Int(path.dropFirst(prefix.count).dropLast(suffix.count))
    }

    /// The print on plate `plate`, read straight out of the package without unpacking it.
    static func slicedToolpath(fileAt url: URL, plate: Int,
                               segmentLimit: Int = .max) throws -> GCodeToolpath {
        let archive = try openArchive(fileAt: url)
        guard let entry = archive["Metadata/plate_\(plate).gcode"], entry.type == .file else {
            throw GCodeParser.ParseError.unreadable
        }
        /// Ends the extraction early once the parser has seen enough.
        struct Stop: Error {}
        return try GCodeParser.parse(segmentLimit: segmentLimit) { consume in
            do {
                _ = try archive.extract(entry, bufferSize: 1 << 20) { chunk in
                    if !consume(chunk) { throw Stop() }
                }
            } catch is Stop {
            } catch {
                throw GCodeParser.ParseError.unreadable
            }
        }
    }

    /// A sliced package being looked at: a print a plate and no mesh, each print parsed when
    /// it is reached rather than all up front.
    struct SlicedPackage {
        let url: URL
        /// The plates that carry a print, by the slicer's number for them, in order.
        let plates: [Int]
        /// Where in `plates` the print on show is.
        var index: Int

        /// The package at `url` with the first of its prints that can be drawn, for a file
        /// with no mesh to show. Nil when it carries none; if the only thing wrong is that
        /// its prints are too big, that still throws.
        static func open(fileAt url: URL,
                         segmentLimit: Int) throws -> (package: SlicedPackage, path: GCodeToolpath)? {
            guard let plates = try? ThreeMFParser.slicedPlates(fileAt: url) else { return nil }
            var tooLarge = false
            for (index, plate) in plates.enumerated() {
                do {
                    let path = try ThreeMFParser.slicedToolpath(
                        fileAt: url, plate: plate, segmentLimit: segmentLimit)
                    if path.segmentCount > 0 {
                        return (SlicedPackage(url: url, plates: plates, index: index), path)
                    }
                } catch GCodeParser.ParseError.tooLarge {
                    tooLarge = true
                } catch {
                    continue
                }
            }
            if tooLarge { throw GCodeParser.ParseError.tooLarge }
            return nil
        }

        /// The print on the plate at `target`. One that can't be drawn is passed over for
        /// the next plate `step` away, wrapping at the ends; nil when that comes back round
        /// to the plate already on show.
        func toolpath(at target: Int, stepping step: Int,
                      segmentLimit: Int) -> (index: Int, path: GCodeToolpath)? {
            let count = plates.count
            guard count > 0, step != 0, plates.indices.contains(target) else { return nil }
            var position = target
            for _ in 0..<count where position != index {
                if let path = try? ThreeMFParser.slicedToolpath(
                    fileAt: url, plate: plates[position], segmentLimit: segmentLimit),
                   path.segmentCount > 0 {
                    return (position, path)
                }
                position = ((position + step) % count + count) % count
            }
            return nil
        }
    }

    fileprivate static func openArchive(fileAt url: URL) throws -> Archive {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        // Read from disk as needed, so the package isn't held in memory for as long as it
        // is previewed.
        do {
            return try Archive(url: url, accessMode: .read)
        } catch {
            throw ThreeMFParserError.cannotOpenArchive
        }
    }

    private static func thumbnailTargetFromRelationships(in archive: Archive) -> String? {
        guard let entry = archive["_rels/.rels"], entry.type == .file else { return nil }
        var data = Data()
        do {
            _ = try archive.extract(entry) { data.append($0) }
        } catch {
            return nil
        }
        guard !data.isEmpty else { return nil }

        let delegate = RelationshipsXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.thumbnailTarget
    }

    // MARK: - Metadata sanitisation

    /// Cleans a raw metadata value to plain text, returning nil if nothing is left.
    static func cleanMetadata(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = sanitizeMetadataText(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Strips HTML tags and decodes entities (including double-encoded ones like
    /// `&amp;#39;`) so slicer descriptions read as plain text.
    static func sanitizeMetadataText(_ raw: String) -> String {
        var text = raw

        // Turn line/paragraph breaks into newlines before removing the rest of the markup.
        for tag in ["<br>", "<br/>", "<br />", "</p>", "</P>", "</div>", "</li>"] {
            text = text.replacingOccurrences(of: tag, with: "\n")
        }
        // Remove any remaining tags.
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)

        // Decode entities, repeating to unwind double-encoding (e.g. "&amp;#39;" -> "'").
        for _ in 0..<3 {
            let decoded = decodeHTMLEntities(text)
            if decoded == text { break }
            text = decoded
        }

        // Collapse whitespace: runs of spaces/tabs to one space, blank lines to one break.
        text = text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: " *\\n[ \\n]*", with: "\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Decodes the common named entities plus numeric (`&#39;`) and hex (`&#x27;`) forms.
    private static func decodeHTMLEntities(_ s: String) -> String {
        var result = s
        let named: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&apos;", "'"), ("&nbsp;", " "),
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return decodeNumericEntities(result)
    }

    /// Replaces `&#nnn;` / `&#xhhh;` character references with their Unicode scalars.
    private static func decodeNumericEntities(_ s: String) -> String {
        guard s.contains("&#") else { return s }
        guard let regex = try? NSRegularExpression(pattern: "&#(x?)([0-9A-Fa-f]+);") else { return s }
        let ns = s as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let isHex = ns.substring(with: match.range(at: 1)) == "x"
            let digits = ns.substring(with: match.range(at: 2))
            if let code = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(code) {
                result += String(scalar)
            } else {
                result += ns.substring(with: match.range)   // leave invalid refs untouched
            }
            last = match.range.location + match.range.length
        }
        result += ns.substring(from: last)
        return result
    }
}

// MARK: - XML Parsing

/// An open .3mf package that parses model files on demand.
///
/// Bambu Studio and OrcaSlicer keep each object's geometry in a file of its own under
/// `3D/Objects/`, and only one plate is on screen at a time. So only the root model and the
/// shown plate's files are parsed; paging parses the next plate's and drops the last's.
/// Memory then follows the plate on screen rather than the whole project, which matters in
/// Quick Look, where an extension over its memory limit is killed and the preview is blank.
///
/// Anything that can't be split safely — no plates, no root model, a reference that doesn't
/// say which file its object is in — has every file parsed, as before.
final class ThreeMFPackage {
    private static let rootPath = "3D/3dmodel.model"

    let project: SlicerProject
    private let archive: Archive
    /// Every `.model` entry by package path, and the paths in archive order.
    private let entries: [String: Entry]
    private let order: [String]
    /// The model files currently parsed.
    private var files: [String: ModelFile] = [:]
    private var assembly: Assembly
    private var metadata = ModelMetadata()
    /// Plates found to hold nothing once parsed. Remembered after their files are dropped,
    /// so paging keeps skipping them.
    private var emptyPlates = Set<Int>()
    /// Paging parses on a background queue; this keeps two pages from interleaving.
    private let lock = NSLock()

    /// Uncompressed model XML a prefetch may take on: about 65 MB once parsed, next to the
    /// few hundred MB the plate on screen can take as a scene.
    var prefetchBudget: UInt64 = 256 << 20
    private let prefetchQueue = DispatchQueue(label: "Preview3MF.prefetch", qos: .utility)
    /// Bumped by paging, which abandons any prefetch in flight. Guarded by its own lock
    /// because a running prefetch holds `lock`.
    private var prefetchGeneration = 0
    private let generationLock = NSLock()
    /// Model files parsed so far, for tests to tell a prefetched plate from a parsed one.
    private(set) var filesParsed = 0

    init(fileAt url: URL) throws {
        archive = try ThreeMFParser.openArchive(fileAt: url)
        // Bambu/Orca keep colour, plate layout and boolean-part roles in their own files
        // under Metadata/. Absent for spec-only 3MFs, in which case this is all no-ops.
        project = SlicerProject.read(from: archive)

        // Mesh may be in 3D/3dmodel.model or 3D/Objects/*.model
        var entries: [String: Entry] = [:]
        var order: [String] = []
        for entry in archive where entry.path.hasSuffix(".model") && entry.type == .file {
            let path = ObjectReference.normalizedPath(entry.path)
            entries[path] = entry
            order.append(path)
        }
        guard !order.isEmpty else {
            throw ThreeMFParserError.modelEntryNotFound
        }
        self.entries = entries
        self.order = order
        assembly = Assembly(project: project, files: [], allPaths: Set(order))
    }

    /// The result to open on: the first plate with anything on it, having parsed only what
    /// that plate needs — or, for a package without plates, everything.
    func firstResult() throws -> ParseResult {
        lock.lock()
        defer { lock.unlock() }

        if !project.plates.isEmpty, entries[Self.rootPath] != nil {
            try load([Self.rootPath])
            for index in project.plates.indices where assembly.needs(of: project.plates[index]).mayHaveGeometry {
                try loadPlate(index)
                if !plateItems(index).isEmpty {
                    metadata = mergedMetadata()
                    return try result(showing: index, lazy: true)
                }
                emptyPlates.insert(index)
            }
        }

        try load(Set(order))
        metadata = mergedMetadata()
        let first = project.plates.indices.first { !plateItems($0).isEmpty }
        return try result(showing: first, lazy: false)
    }

    /// A result showing plate `index`, parsing its model files if they aren't already.
    func result(showingPlate index: Int) throws -> ParseResult {
        cancelPrefetch()
        lock.lock()
        defer { lock.unlock() }
        try loadPlate(index)
        // Drop what this plate doesn't need — the last plate's files, or a prefetch that
        // guessed the wrong way.
        try load(assembly.needs(of: project.plates[index]).paths.union([Self.rootPath]))
        if plateItems(index).isEmpty { emptyPlates.insert(index) }
        return try result(showing: index, lazy: true)
    }

    /// Parse plate `index`'s model files in the background, keeping the shown plate's, so
    /// paging to it only has to build the scene. Skipped when the files would run past
    /// `prefetchBudget`, and abandoned as soon as a page is asked for.
    func prefetchPlate(_ index: Int) {
        let generation = generationLock.withLock { prefetchGeneration }
        prefetchQueue.async { [self] in
            let cancelled = { self.generationLock.withLock { self.prefetchGeneration != generation } }
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled(), project.plates.indices.contains(index) else { return }
            // Cancellation surfaces as a thrown error; whatever finished parsing is kept.
            try? loadPlate(index, prefetching: cancelled)
        }
    }

    /// Blocks until any prefetch already asked for has finished. For tests.
    func waitForPrefetch() {
        prefetchQueue.sync {}
    }

    private func cancelPrefetch() {
        generationLock.withLock { prefetchGeneration += 1 }
    }

    /// Parse whatever plate `index` needs. Repeats because a file can only be looked inside
    /// once parsed, and it may reference further files. Paging drops files the plate
    /// doesn't need as it goes; a prefetch keeps them, and stays within its budget.
    private func loadPlate(_ index: Int, prefetching cancelled: (() -> Bool)? = nil) throws {
        let plate = project.plates[index]
        for _ in 0..<8 {
            let needs = assembly.needs(of: plate)
            if needs.isComplete { return }
            guard let cancelled else {
                try load(needs.paths.union([Self.rootPath]))
                continue
            }
            let missing = needs.paths.subtracting(files.keys)
            let size = missing.reduce(UInt64(0)) { $0 + (entries[$1]?.uncompressedSize ?? 0) }
            guard size <= prefetchBudget else { return }
            try load(needs.paths.union(files.keys), cancelled: cancelled)
        }
    }

    /// Make `paths` exactly the set of parsed files: parse the missing, drop the rest.
    /// `cancelled` is checked as each chunk streams in; a file cut short is discarded.
    private func load(_ paths: Set<String>, cancelled: (() -> Bool)? = nil) throws {
        guard Set(files.keys) != paths else { return }
        files = files.filter { paths.contains($0.key) }
        defer {
            assembly = Assembly(
                project: project,
                files: order.compactMap { path in files[path].map { (path, $0) } },
                allPaths: Set(order)
            )
        }
        for path in paths where files[path] == nil {
            guard let entry = entries[path] else { continue }
            // Streamed straight from the zip into the parser; the XML is never held whole.
            let parser = FastModelParser()
            _ = try archive.extract(entry, bufferSize: 256 * 1024) { chunk in
                if let cancelled, cancelled() { throw CancellationError() }
                parser.feed(chunk)
            }
            files[path] = ModelFile(parser)
            filesParsed += 1
        }
    }

    private func plateItems(_ index: Int) -> [BuildItem] {
        let members = Set(project.plates[index].objectIDs)
        return assembly.expanded.filter { members.contains($0.object.id) }.flatMap { $0.items }
    }

    /// First non-nil value wins, in archive order. Slicer descriptions often arrive as
    /// (sometimes double-encoded) HTML, so every field is cleaned to plain text.
    private func mergedMetadata() -> ModelMetadata {
        var metadata = ModelMetadata()
        for path in order {
            guard let raw = files[path]?.metadata else { continue }
            if metadata.title == nil { metadata.title = ThreeMFParser.cleanMetadata(raw["Title"]) }
            if metadata.designer == nil { metadata.designer = ThreeMFParser.cleanMetadata(raw["Designer"]) }
            if metadata.description == nil { metadata.description = ThreeMFParser.cleanMetadata(raw["Description"]) }
            if metadata.copyright == nil { metadata.copyright = ThreeMFParser.cleanMetadata(raw["Copyright"]) }
            if metadata.application == nil { metadata.application = ThreeMFParser.cleanMetadata(raw["Application"]) }
        }
        return metadata
    }

    private func result(showing index: Int?, lazy: Bool) throws -> ParseResult {
        // Every plate shares one coordinate space, laid out side by side, so rendering them
        // together scatters the model across the bed and makes the dimensions meaningless.
        // Group by plate and show one; the caller can page through the rest. Plates the
        // slicer declared but left empty are kept, so plate numbering matches the slicer's.
        let plates: [PlateContents] = project.plates.enumerated().map { position, plate in
            let needs = assembly.needs(of: plate)
            let items = needs.isComplete ? plateItems(position) : []
            return PlateContents(
                name: plate.name,
                items: items,
                estimate: project.estimate(forPlateAt: position),
                modelPaths: needs.paths.sorted(),
                isLoaded: needs.isComplete,
                hasGeometry: needs.isComplete ? !items.isEmpty : needs.mayHaveGeometry && !emptyPlates.contains(position)
            )
        }

        let items: [BuildItem]
        if let index {
            items = plates[index].items
        } else {
            items = assembly.everything()
            guard !items.isEmpty else {
                throw ThreeMFParserError.parsingFailed("No mesh data found in any model file")
            }
        }
        // A file without plate assignments but with exactly one sliced plate still gets it.
        let estimate = index.flatMap { plates[$0].estimate }
            ?? (plates.isEmpty && project.sliceEstimates.count == 1 ? project.sliceEstimates.first?.value : nil)

        return ParseResult(
            items: items,
            metadata: metadata,
            plates: plates,
            plateIndex: index,
            printSettings: project.printSettings.isEmpty ? nil : project.printSettings,
            sliceEstimate: estimate,
            package: lazy ? self : nil
        )
    }
}

/// One parsed `.model` file, before its objects are assembled into build items.
private struct ModelFile {
    var meshes: [Int: MeshData] = [:]
    var components: [Int: [ObjectReference]] = [:]
    var buildItems: [ObjectReference] = []
    var metadata: [String: String] = [:]

    /// From a parser that has been fed the whole file.
    init(_ parser: FastModelParser) {
        for (id, object) in parser.objects {
            if !object.vertices.isEmpty {
                meshes[id] = MeshData(
                    vertices: object.vertices,
                    triangles: object.triangles,
                    triangleColors: object.triangleColors,
                    trianglePaints: object.trianglePaints,
                    paintAddedTriangles: object.paintAddedTriangles,
                    paintAddedVertices: object.paintAddedVertices,
                    paintSplits: object.paintSplits
                )
            }
            // Retain assembly containers even though they carry no mesh of their own.
            if !object.components.isEmpty {
                components[id] = object.components
            }
        }
        buildItems = parser.buildItems
        metadata = parser.metadata
    }
}

/// An object's identity: ids are only unique within the model file that defines them.
private struct ObjectKey: Hashable, Comparable {
    let path: String
    let id: Int

    /// By id first, so a single-file package keeps the id order it always had.
    static func < (a: ObjectKey, b: ObjectKey) -> Bool {
        (a.id, a.path) < (b.id, b.path)
    }
}

/// The parsed model files assembled into renderable geometry. Built over whichever files
/// are parsed: a reference into a file that isn't is left dangling, not followed.
private struct Assembly {
    let project: SlicerProject
    /// Every model file in the package, parsed or not.
    let allPaths: Set<String>
    let loadedPaths: Set<String>
    private(set) var meshes: [ObjectKey: MeshData] = [:]
    private(set) var components: [ObjectKey: [ObjectReference]] = [:]
    private var keysByID: [Int: ObjectKey] = [:]
    private var buildItemKeys = Set<ObjectKey>()
    private var componentChildKeys = Set<ObjectKey>()
    /// Each build item expanded exactly once; plates are then just groupings of these.
    private(set) var expanded: [(object: ObjectKey, items: [BuildItem])] = []

    /// `files` in archive order, which sets the order build items render in.
    init(project: SlicerProject, files: [(path: String, file: ModelFile)], allPaths: Set<String>) {
        self.project = project
        self.allPaths = allPaths
        loadedPaths = Set(files.map { $0.path })

        // Object ids are scoped to the file that defines them, so objects are keyed by
        // (file, id): two files may both hold an object 1.
        var buildReferences: [(reference: ObjectReference, file: String)] = []
        for (path, file) in files {
            for (id, mesh) in file.meshes { meshes[ObjectKey(path: path, id: id)] = mesh }
            for (id, references) in file.components { components[ObjectKey(path: path, id: id)] = references }
            buildReferences += file.buildItems.map { ($0, path) }
        }

        // Merge color data across objects: if any object has colors, the rest are gray
        if meshes.values.contains(where: { $0.triangleColors != nil }) {
            for key in meshes.keys where meshes[key]!.triangleColors == nil {
                meshes[key]!.uniformColor = SIMD4<Float>(0.75, 0.75, 0.75, 1.0)
            }
        }

        for key in Set(meshes.keys).union(components.keys).sorted() where keysByID[key.id] == nil {
            keysByID[key.id] = key
        }

        var buildItems = buildReferences.map {
            (object: resolve($0.reference, in: $0.file), transform: $0.reference.transform)
        }
        buildItemKeys = Set(buildItems.map { $0.object })

        // Objects referenced by a <component> are assembly parts, not standalone roots.
        componentChildKeys = Set(components.flatMap { parent, references in
            references.map { resolve($0, in: parent.path) }
        })

        // If no build items were specified, render every top-level object — i.e. one
        // that isn't itself a component of another object — with an identity transform.
        if buildItems.isEmpty {
            let rootKeys = Set(meshes.keys).union(components.keys).subtracting(componentChildKeys)
            for key in rootKeys.sorted() {
                buildItems.append((object: key, transform: matrix_identity_float4x4))
            }
        }

        expanded = buildItems.map { ($0.object, expand($0.object, $0.transform, [], nil)) }
    }

    /// Some writers reference an object in another file without naming the file. When the
    /// id isn't in the referencing file, match it anywhere in the package, first file in
    /// path order winning. An explicit `p:path` is always taken at its word.
    func resolve(_ reference: ObjectReference, in path: String) -> ObjectKey {
        let key = ObjectKey(path: reference.path ?? path, id: reference.objectID)
        guard reference.path == nil, meshes[key] == nil, components[key] == nil else { return key }
        return keysByID[reference.objectID] ?? key
    }

    /// Flatten an object into (mesh, world-transform) pairs, following <component>
    /// references. `visited` breaks reference cycles in malformed files.
    /// `inheritedColor` carries an object's filament colour down to the component meshes
    /// that actually hold its geometry — the slicer records the filament slot on the
    /// container object, one level above the mesh. `partColor` is the filament the
    /// container gave this component as one of its parts, which outranks both.
    func expand(
        _ key: ObjectKey,
        _ transform: simd_float4x4,
        _ visited: Set<ObjectKey>,
        _ inheritedColor: SIMD4<Float>?,
        partColor: SIMD4<Float>? = nil
    ) -> [BuildItem] {
        guard !visited.contains(key), visited.count < 64 else { return [] }

        let color = partColor ?? project.color(forObject: key.id) ?? inheritedColor
        var out: [BuildItem] = []
        if var mesh = meshes[key] {
            if let volumes = project.volumes[key.id] { applyVolumes(volumes, to: &mesh) }
            // Only where the model XML carried no colour of its own — the standard
            // material extensions outrank the slicer's sidecar metadata.
            if !mesh.hasColors, let color {
                mesh.uniformColor = color
            }
            applyPaint(to: &mesh, unpainted: color)
            out.append(BuildItem(mesh: mesh, transform: transform))
        }
        if let references = components[key] {
            var nextVisited = visited
            nextVisited.insert(key)
            for reference in references {
                // Negative parts are boolean cutting tools. They shape other geometry and
                // are never printed, so rendering them puts solid blocks through the model.
                // The slicer names them as parts of this container, by the id referenced.
                if project.isNegativePart(reference.objectID, ofObject: key.id) { continue }
                // Column-vector nesting: world = parent · component (parent on the left).
                // A component is one of the container's parts in the slicer's metadata, under
                // the id it references, and may have a filament of its own there.
                let part = project.color(forPart: reference.objectID, ofObject: key.id)
                out += expand(resolve(reference, in: key.path), transform * reference.transform, nextVisited, color,
                              partColor: part)
            }
        }
        return out
    }

    /// PrusaSlicer keeps an object's parts in one mesh, each a run of its triangles. A part
    /// given a filament of its own colours its unpainted triangles; modifiers, negative
    /// volumes and support blockers or enforcers aren't printed, so they're dropped.
    private func applyVolumes(_ volumes: [SlicerProject.Volume], to mesh: inout MeshData) {
        var hidden: [Range<Int>] = []
        for volume in volumes {
            let range = mesh.triangles(fromFile: volume.triangles)
            guard !range.isEmpty else { continue }
            guard volume.isPrinted else { hidden.append(range); continue }
            guard mesh.triangleColors == nil, let slot = volume.extruder,
                  slot >= 1, slot <= min(project.filamentColors.count, 255) else { continue }
            var paints = mesh.trianglePaints ?? Array(repeating: 0, count: mesh.triangles.count)
            for i in range where paints[i] == 0 { paints[i] = UInt8(slot) }
            mesh.trianglePaints = paints
        }
        // Everything hidden would leave nothing to show: more likely a misread file.
        if !hidden.isEmpty, hidden.reduce(0, { $0 + $1.count }) < mesh.triangles.count {
            mesh.removeTriangles(in: hidden)
        }
    }

    /// Resolves filament slots painted onto a mesh's triangles against the project's
    /// palette. Paint outranks the object's own filament, which only shows through where
    /// a triangle is unpainted; colours from the model XML outrank both.
    private func applyPaint(to mesh: inout MeshData, unpainted: SIMD4<Float>?) {
        guard let paints = mesh.trianglePaints else { return }
        guard mesh.triangleColors == nil, !project.filamentColors.isEmpty, let first = paints.first else {
            mesh.trianglePaints = nil
            return
        }
        mesh.paintColors = [unpainted ?? SIMD4<Float>(0.75, 0.75, 0.75, 1.0)] + project.filamentColors
        // A whole object filled with one filament is the common case, and needs no
        // per-triangle colours at all.
        if paints.allSatisfy({ $0 == first }) {
            mesh.uniformColor = mesh.paintColor(first)
            mesh.trianglePaints = nil
            mesh.paintColors = []
        }
    }

    /// Everything, as for a package without plates: each build item, plus any mesh that
    /// neither a build item nor a component reaches.
    func everything() -> [BuildItem] {
        var result = expanded.flatMap { $0.items }
        for key in meshes.keys.sorted() where !buildItemKeys.contains(key) && !componentChildKeys.contains(key) {
            result += expand(key, matrix_identity_float4x4, [], nil)
        }
        return result
    }

    struct PlateNeeds {
        /// Model files the plate's geometry is spread across, as far as can be seen.
        var paths = Set<String>()
        /// Every file the plate needs is parsed, so its items are final.
        var isComplete = true
        /// Reaches a mesh, or a file not yet parsed that might hold one.
        var mayHaveGeometry = false
    }

    /// What it takes to show `plate`, walking its objects' components through the parsed
    /// files. A file not yet parsed can't be looked inside, so its own references only
    /// come to light once it is.
    func needs(of plate: SlicerProject.Plate) -> PlateNeeds {
        let members = Set(plate.objectIDs)
        let allLoaded = loadedPaths.isSuperset(of: allPaths)
        var needs = PlateNeeds()
        var visited = Set<ObjectKey>()

        func walk(_ key: ObjectKey) {
            guard visited.insert(key).inserted else { return }
            guard loadedPaths.contains(key.path) else {
                if allPaths.contains(key.path) {
                    needs.paths.insert(key.path)
                    needs.isComplete = false
                    needs.mayHaveGeometry = true
                }
                return
            }
            needs.paths.insert(key.path)
            if meshes[key] != nil { needs.mayHaveGeometry = true }
            for reference in components[key] ?? [] {
                // Negative parts aren't rendered, so their files needn't be parsed.
                if project.isNegativePart(reference.objectID, ofObject: key.id) { continue }
                let named = ObjectKey(path: reference.path ?? key.path, id: reference.objectID)
                if reference.path == nil, !allLoaded, meshes[named] == nil, components[named] == nil {
                    // In another file that the reference doesn't name: only parsing
                    // everything can say which.
                    needs.paths.formUnion(allPaths)
                    needs.isComplete = false
                    needs.mayHaveGeometry = true
                    continue
                }
                walk(resolve(reference, in: key.path))
            }
        }

        for entry in expanded where members.contains(entry.object.id) {
            walk(entry.object)
        }
        return needs
    }
}

/// Parsed data for a single `<object>` element.
///
/// An object is either a `<mesh>` (vertices/triangles) or a `<components>`
/// container that references other objects by id with a transform — slicers use
/// the latter for assemblies. Both can be empty; `components` drives expansion.
struct ParsedObject {
    var vertices: [SIMD3<Float>] = []
    var triangles: [(UInt32, UInt32, UInt32)] = []
    var triangleColors: [(SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)]?
    /// Painted filament slot per triangle, when any triangle carries a `paint_color`.
    var trianglePaints: [UInt8]?
    /// Triangles and vertices beyond the file's own, from splitting partly painted triangles.
    var paintAddedTriangles = 0
    var paintAddedVertices = 0
    var paintSplits: [(triangle: Int, added: Int)] = []
    var components: [ObjectReference] = []
}

/// A `<component>` or build `<item>`: a placement of an object, which may live in another
/// model file.
struct ObjectReference {
    var objectID: Int
    /// Package path of the model file holding the object — the production extension's
    /// `p:path`, without its leading slash. `nil` means the file the reference sits in.
    var path: String?
    var transform: simd_float4x4

    static func normalizedPath(_ raw: String) -> String {
        raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
    }
}

/// Attribute parsing shared with the slicer sidecar readers.
extension FastModelParser {
    /// Parse a 3MF `transform` attribute (12 space-separated floats) into a 4x4 matrix.
    /// Format: "m00 m01 m02 m10 m11 m12 m20 m21 m22 m30 m31 m32".
    ///
    /// 3MF uses a row-vector convention — a point is transformed as `p · M`, so the
    /// translation lives in the bottom row (m30 m31 m32). SceneKit's `simdTransform`
    /// is column-major and applies `M · p`, with translation in the last column.
    /// We therefore transpose into:
    /// | m00 m10 m20 m30 |
    /// | m01 m11 m21 m31 |
    /// | m02 m12 m22 m32 |
    /// |  0   0   0   1  |
    /// so the matrix can be assigned directly to a node's transform.
    static func parseTransform(_ str: String) -> simd_float4x4 {
        let values = str.split(separator: " ").compactMap { Float($0) }
        guard values.count == 12 else { return matrix_identity_float4x4 }

        return simd_float4x4(
            SIMD4(values[0], values[1], values[2], 0),       // column 0
            SIMD4(values[3], values[4], values[5], 0),       // column 1
            SIMD4(values[6], values[7], values[8], 0),       // column 2
            SIMD4(values[9], values[10], values[11], 1)      // column 3 (translation)
        )
    }

    /// Parse a `#RRGGBB` or `#RRGGBBAA` hex color string into RGBA floats.
    static func parseDisplayColor(_ hex: String) -> SIMD4<Float>? {
        var str = hex
        if str.hasPrefix("#") { str.removeFirst() }
        guard str.count == 6 || str.count == 8 else { return nil }
        guard let value = UInt64(str, radix: 16) else { return nil }

        if str.count == 6 {
            let r = Float((value >> 16) & 0xFF) / 255.0
            let g = Float((value >> 8) & 0xFF) / 255.0
            let b = Float(value & 0xFF) / 255.0
            return SIMD4(r, g, b, 1.0)
        } else {
            let r = Float((value >> 24) & 0xFF) / 255.0
            let g = Float((value >> 16) & 0xFF) / 255.0
            let b = Float((value >> 8) & 0xFF) / 255.0
            let a = Float(value & 0xFF) / 255.0
            return SIMD4(r, g, b, a)
        }
    }
}

/// A hand-written scanner for 3MF `<model>` XML.
///
/// Foundation's `XMLParser` builds a bridged `[String: String]` attribute dictionary
/// for every element; with millions of `<vertex>`/`<triangle>` elements that allocation
/// dominates parse time. This walks the raw UTF-8 bytes and reads numbers directly with
/// `strtod`/`strtol`, allocating nothing per element. (3MF always uses `.` as the decimal
/// separator, matching the process's default C numeric locale.)
///
/// Input can arrive in chunks through `feed`, straight from the zip, so a model file is
/// never held whole — the largest in a big Bambu project runs past 100 MB of XML.
final class FastModelParser {
    var objects: [Int: ParsedObject] = [:]
    var buildItems: [ObjectReference] = []
    var metadata: [String: String] = [:]

    private var materialGroups: [Int: [SIMD4<Float>]] = [:]
    private var currentGroupID: Int?
    private var currentGroupColors: [SIMD4<Float>] = []

    private var currentObjectID: Int?
    private var currentVertices: [SIMD3<Float>] = []
    private var currentTriangles: [(UInt32, UInt32, UInt32)] = []
    private var currentTriangleColors: [(SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)]?
    private var currentTrianglePaints: [UInt8]?
    private var currentPaintAddedTriangles = 0
    private var currentPaintSplits: [(triangle: Int, added: Int)] = []
    private var currentPaintAddedVertices = 0
    /// The pieces of the triangle being read, when paint covers only part of it.
    private var paintPieces: [PaintPiece] = []
    private var currentComponents: [ObjectReference] = []
    private var objectPID: Int?
    private var objectPIndex: Int?
    private var inBuild = false

    /// The open `<metadata>` element's name, and its text so far from earlier chunks.
    private var metaName: String?
    private var metaCarriedText: [UInt8] = []
    /// Input after the last complete tag, waiting for the rest of it.
    private var pending = Data()

    private let defaultGray = SIMD4<Float>(0.75, 0.75, 0.75, 1.0)

    /// Parses a whole document at once.
    func parse(_ data: Data) -> Bool {
        feed(data)
        return true
    }

    /// Parses the next chunk of the document. Everything up to the last `>` is made of
    /// complete tags and is scanned now; the tail waits for the next chunk.
    func feed(_ chunk: Data) {
        pending.append(chunk)
        let end: Int? = pending.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var e = bytes.count - 1
            while e >= 0, bytes[e] != UInt8(ascii: ">") { e -= 1 }
            guard e >= 0 else { return nil }
            scan(UnsafeRawBufferPointer(rebasing: raw[0...e]))
            return e + 1
        }
        if let end {
            pending = pending.subdata(in: pending.startIndex + end..<pending.endIndex)
        }
    }

    private func scan(_ raw: UnsafeRawBufferPointer) {
        do {
            let bytes = raw.bindMemory(to: UInt8.self)
            let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
            let n = bytes.count

            let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">"), slash = UInt8(ascii: "/")
            let quote = UInt8(ascii: "\""), eq = UInt8(ascii: "="), colon = UInt8(ascii: ":")
            @inline(__always) func isSpace(_ b: UInt8) -> Bool {
                b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
            }
            @inline(__always) func f(_ vs: Int) -> Float { Float(strtod(base + vs, nil)) }
            @inline(__always) func d(_ vs: Int) -> Int { strtol(base + vs, nil, 10) }
            @inline(__always) func nameIs(_ ns: Int, _ nl: Int, _ s: StaticString) -> Bool {
                guard nl == s.utf8CodeUnitCount else { return false }
                let p = s.utf8Start
                var k = 0
                while k < nl { if bytes[ns + k] != p[k] { return false }; k += 1 }
                return true
            }

            // Visit each `name="value"` in the attribute region [start, end).
            @inline(__always) func forEachAttr(_ start: Int, _ end: Int, _ body: (Int, Int, Int) -> Void) {
                var p = start
                while p < end {
                    while p < end, isSpace(bytes[p]) { p += 1 }
                    if p >= end || bytes[p] == slash || bytes[p] == gt { break }
                    let ns = p
                    while p < end, bytes[p] != eq, !isSpace(bytes[p]) { p += 1 }
                    let nl = p - ns
                    while p < end, bytes[p] != quote { p += 1 }
                    if p >= end { break }
                    p += 1
                    let vs = p
                    while p < end, bytes[p] != quote { p += 1 }
                    body(ns, nl, vs)
                    p += 1
                }
            }
            // The production extension's `p:path`. The prefix is the writer's choice, so match
            // any prefixed attribute whose local name is `path`; the core spec has none.
            @inline(__always) func isPathAttribute(_ an: Int, _ al: Int) -> Bool {
                guard al > 5, bytes[an + al - 5] == colon else { return false }
                return nameIs(an + al - 4, 4, "path")
            }
            // PrusaSlicer's `slic3rpe:mmu_segmentation`, which holds paint in the same encoding
            // as Bambu's `paint_color`. Matched by local name, as the prefix is the writer's.
            @inline(__always) func isPaintSegmentationAttribute(_ an: Int, _ al: Int) -> Bool {
                guard al > 17, bytes[an + al - 17] == colon else { return false }
                return nameIs(an + al - 16, 16, "mmu_segmentation")
            }
            @inline(__always) func str(_ vs: Int, _ ve: Int) -> String {
                String(decoding: UnsafeBufferPointer(rebasing: bytes[vs..<ve]), as: UTF8.self)
            }
            @inline(__always) func valueEnd(_ vs: Int) -> Int {
                var e = vs; while e < n, bytes[e] != quote { e += 1 }; return e
            }

            var i = 0
            // Text of a <metadata> opened in an earlier chunk resumes at the start of this one.
            var metaTextStart = 0

            while i < n {
                if bytes[i] != lt { i += 1; continue }
                let after = i + 1
                if after >= n { break }
                let c0 = bytes[after]
                if c0 == UInt8(ascii: "!") || c0 == UInt8(ascii: "?") {
                    var k = after; while k < n, bytes[k] != gt { k += 1 }; i = k + 1; continue
                }
                let isClose = c0 == slash
                var ns = isClose ? after + 1 : after
                var j = ns
                while j < n {
                    let b = bytes[j]
                    if b == gt || b == slash || isSpace(b) { break }
                    j += 1
                }
                // Match on the local name. The Materials & Properties extension is written
                // with a namespace prefix (<m:colorgroup>) whose spelling is up to the writer,
                // so skip past any prefix before comparing.
                var localStart = ns
                while localStart < j, bytes[localStart] != colon { localStart += 1 }
                if localStart < j { ns = localStart + 1 }
                let nl = j - ns
                var k = j
                while k < n, bytes[k] != gt { k += 1 }   // k at '>'
                let attrEnd = k

                if isClose {
                    if nameIs(ns, nl, "object") {
                        if let id = currentObjectID {
                            objects[id] = ParsedObject(vertices: currentVertices,
                                                       triangles: currentTriangles,
                                                       triangleColors: currentTriangleColors,
                                                       trianglePaints: currentTrianglePaints,
                                                       paintAddedTriangles: currentPaintAddedTriangles,
                                                       paintAddedVertices: currentPaintAddedVertices,
                                                       paintSplits: currentPaintSplits,
                                                       components: currentComponents)
                        }
                        currentObjectID = nil; currentVertices = []; currentTriangles = []
                        currentTriangleColors = nil; currentTrianglePaints = nil; currentComponents = []
                        currentPaintAddedTriangles = 0; currentPaintAddedVertices = 0; currentPaintSplits = []
                        objectPID = nil; objectPIndex = nil
                    } else if nameIs(ns, nl, "basematerials") || nameIs(ns, nl, "colorgroup") {
                        if let id = currentGroupID { materialGroups[id] = currentGroupColors }
                        currentGroupID = nil; currentGroupColors = []
                    } else if nameIs(ns, nl, "metadata") {
                        if let name = metaName {
                            metaCarriedText.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[metaTextStart..<i]))
                            let text = String(decoding: metaCarriedText, as: UTF8.self)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if !text.isEmpty { metadata[name] = Self.decodeEntities(text) }
                        }
                        metaName = nil
                        metaCarriedText = []
                    } else if nameIs(ns, nl, "build") {
                        inBuild = false
                    }
                    i = k + 1
                    continue
                }

                if nameIs(ns, nl, "vertex") {
                    var x: Float = 0, y: Float = 0, z: Float = 0
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if al == 1 {
                            switch bytes[an] {
                            case 0x78: x = f(vs); case 0x79: y = f(vs); case 0x7A: z = f(vs)
                            default: break
                            }
                        }
                    }
                    currentVertices.append(SIMD3(x, y, z))
                } else if nameIs(ns, nl, "triangle") {
                    var v1 = -1, v2 = -1, v3 = -1
                    var pid: Int? = nil, p1: Int? = nil, p2: Int? = nil, p3: Int? = nil
                    var paintStart = 0, paintEnd = 0
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if al == 2, bytes[an] == 0x76 {           // v1/v2/v3
                            switch bytes[an + 1] { case 0x31: v1 = d(vs); case 0x32: v2 = d(vs); case 0x33: v3 = d(vs); default: break }
                        } else if al == 2, bytes[an] == 0x70 {    // p1/p2/p3
                            switch bytes[an + 1] { case 0x31: p1 = d(vs); case 0x32: p2 = d(vs); case 0x33: p3 = d(vs); default: break }
                        } else if al == 3, nameIs(an, al, "pid") {
                            pid = d(vs)
                        } else if al == 11, nameIs(an, al, "paint_color") {
                            paintStart = vs; paintEnd = valueEnd(vs)
                        } else if isPaintSegmentationAttribute(an, al) {
                            paintStart = vs; paintEnd = valueEnd(vs)
                        }
                    }
                    if v1 >= 0, v2 >= 0, v3 >= 0 {
                        var paint: UInt8 = 0
                        paintPieces.removeAll(keepingCapacity: true)
                        if paintEnd > paintStart {
                            let hex = UnsafeBufferPointer(rebasing: bytes[paintStart..<paintEnd])
                            let count = currentVertices.count
                            // Paint over part of a triangle needs its corners, which a
                            // malformed file may not have given.
                            if v1 < count, v2 < count, v3 < count {
                                paint = Self.paintSlot(hex, corners: (currentVertices[v1], currentVertices[v2], currentVertices[v3]),
                                                       pieces: &paintPieces)
                            } else {
                                paint = Self.paintSlot(hex)
                            }
                        }
                        let added = max(paintPieces.count, 1)
                        if paintPieces.isEmpty {
                            currentTriangles.append((UInt32(v1), UInt32(v2), UInt32(v3)))
                        } else {
                            for piece in paintPieces {
                                let first = UInt32(currentVertices.count)
                                currentVertices.append(piece.a); currentVertices.append(piece.b); currentVertices.append(piece.c)
                                currentTriangles.append((first, first + 1, first + 2))
                            }
                            // The file's own number for this triangle, before this split.
                            let fileIndex = currentTriangles.count - added - currentPaintAddedTriangles
                            currentPaintSplits.append((fileIndex, added - 1))
                            currentPaintAddedTriangles += added - 1
                            currentPaintAddedVertices += added * 3
                        }
                        if currentTrianglePaints == nil, paint != 0 || !paintPieces.isEmpty {
                            currentTrianglePaints = Array(repeating: 0, count: currentTriangles.count - added)
                        }
                        if paintPieces.isEmpty {
                            currentTrianglePaints?.append(paint)
                        } else {
                            for piece in paintPieces { currentTrianglePaints!.append(piece.slot) }
                        }
                        if !materialGroups.isEmpty {
                            if currentTriangleColors == nil {
                                currentTriangleColors = Array(repeating: (defaultGray, defaultGray, defaultGray),
                                                              count: currentTriangles.count - added)
                            }
                            let triPID = pid ?? objectPID
                            var c0 = defaultGray, c1 = defaultGray, c2 = defaultGray
                            if let pid = triPID, let group = materialGroups[pid] {
                                let i1 = p1 ?? objectPIndex
                                let i2 = p2 ?? i1
                                let i3 = p3 ?? i1
                                if let idx = i1, idx >= 0, idx < group.count { c0 = group[idx] }
                                if let idx = i2, idx >= 0, idx < group.count { c1 = group[idx] }
                                if let idx = i3, idx >= 0, idx < group.count { c2 = group[idx] }
                            }
                            // Model colours outrank paint, so the pieces of a split triangle
                            // only need something of the right length here.
                            for _ in 0..<added { currentTriangleColors!.append((c0, c1, c2)) }
                        }
                    }
                } else if nameIs(ns, nl, "object") {
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if nameIs(an, al, "id") { currentObjectID = d(vs) }
                        else if nameIs(an, al, "pid") { objectPID = d(vs) }
                        else if nameIs(an, al, "pindex") { objectPIndex = d(vs) }
                    }
                    currentVertices = []; currentTriangles = []; currentTriangleColors = nil
                    currentTrianglePaints = nil; currentComponents = []
                    currentPaintAddedTriangles = 0; currentPaintAddedVertices = 0
                } else if nameIs(ns, nl, "component") || nameIs(ns, nl, "item") {
                    // Both place an object, optionally one in another model file.
                    let isItem = nameIs(ns, nl, "item")
                    if isItem ? inBuild : currentObjectID != nil {
                        var objectID: Int? = nil
                        var path: String? = nil
                        var transform = matrix_identity_float4x4
                        forEachAttr(j, attrEnd) { an, al, vs in
                            if nameIs(an, al, "objectid") { objectID = d(vs) }
                            else if nameIs(an, al, "transform") { transform = Self.parseTransform(str(vs, valueEnd(vs))) }
                            else if isPathAttribute(an, al) { path = ObjectReference.normalizedPath(str(vs, valueEnd(vs))) }
                        }
                        if let objectID {
                            let reference = ObjectReference(objectID: objectID, path: path, transform: transform)
                            if isItem { buildItems.append(reference) } else { currentComponents.append(reference) }
                        }
                    }
                } else if nameIs(ns, nl, "build") {
                    inBuild = true
                } else if nameIs(ns, nl, "base") {
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if nameIs(an, al, "displaycolor"),
                           let color = Self.parseDisplayColor(str(vs, valueEnd(vs))) {
                            currentGroupColors.append(color)
                        }
                    }
                } else if nameIs(ns, nl, "basematerials") {
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if nameIs(an, al, "id") { currentGroupID = d(vs); currentGroupColors = [] }
                    }
                } else if nameIs(ns, nl, "colorgroup") {
                    // Materials & Properties extension — the standard way to carry
                    // per-triangle colour, used by 3D Builder, Fusion and anything exporting
                    // conformant 3MF. (Bambu Studio, OrcaSlicer and PrusaSlicer instead paint
                    // via proprietary triangle attributes; see `paintSlot`.)
                    // Resource ids share a single space with <basematerials>, so triangles
                    // resolve to these through the same pid / p1..p3 lookup, no special casing.
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if nameIs(an, al, "id") { currentGroupID = d(vs); currentGroupColors = [] }
                    }
                } else if nameIs(ns, nl, "color"), currentGroupID != nil {
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if nameIs(an, al, "color"),
                           let color = Self.parseDisplayColor(str(vs, valueEnd(vs))) {
                            currentGroupColors.append(color)
                        }
                    }
                } else if nameIs(ns, nl, "metadata") {
                    var name: String?
                    forEachAttr(j, attrEnd) { an, al, vs in
                        if nameIs(an, al, "name") { name = str(vs, valueEnd(vs)) }
                    }
                    // Self-closing (<metadata .../>) carries no text.
                    if attrEnd > j, bytes[attrEnd - 1] != slash {
                        metaName = name
                        metaCarriedText = []
                        metaTextStart = k + 1
                    }
                }

                i = k + 1
            }

            // Metadata text running on into the next chunk.
            if metaName != nil, metaTextStart < n {
                metaCarriedText.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[metaTextStart..<n]))
            }
        }
    }

    /// A piece of a triangle that paint covers only part of, and the filament slot it is in.
    struct PaintPiece {
        var a, b, c: SIMD3<Float>
        var slot: UInt8
    }

    /// The filament slot a Bambu Studio / OrcaSlicer `paint_color`, or a PrusaSlicer
    /// `slic3rpe:mmu_segmentation`, gives a triangle, or 0 for none.
    ///
    /// The value is hex, one nibble per node of a tree, read from the end of the string
    /// backwards. A node's low two bits say how many of its sides are split (so it has one
    /// more child than that); a node with none is a leaf and its high two bits are the
    /// slot, with 3 meaning "3 plus the next nibble", and each 0xF there a further 15. So
    /// "4" is slot 1, "8" slot 2, "0C" slot 3, "1C" slot 4.
    ///
    /// A triangle the brush only partly covered is split into smaller ones, each a leaf.
    /// Given the triangle's `corners`, those are rebuilt into `pieces` and the result is 0;
    /// `pieces` stays empty when one slot covers the whole triangle. A split node's high
    /// two bits name the corner the split starts from: one side split halves the side
    /// opposite it, two split the sides meeting at it, three split them all into four.
    /// Its children are written last first.
    static func paintSlot(_ hex: UnsafeBufferPointer<UInt8>,
                          corners: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? = nil,
                          pieces: inout [PaintPiece]) -> UInt8 {
        var position = hex.count
        func nibble() -> Int? {
            guard position > 0 else { return nil }
            position -= 1
            switch hex[position] {
            case 0x30...0x39: return Int(hex[position]) - 0x30
            case 0x41...0x46: return Int(hex[position]) - 0x41 + 10
            case 0x61...0x66: return Int(hex[position]) - 0x61 + 10
            default: return nil
            }
        }
        func leafSlot(_ code: Int) -> UInt8 {
            var slot = code >> 2
            guard slot == 3 else { return UInt8(slot) }
            var next = nibble() ?? 0
            while next == 15 {
                slot += 15
                next = nibble() ?? 0
            }
            return UInt8(clamping: slot + next)
        }

        guard let root = nibble() else { return 0 }
        guard root & 3 != 0, let corners else { return root & 3 == 0 ? leafSlot(root) : 0 }

        typealias Corners = (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)
        /// The slot covering all of this node, or nil once its parts have gone to `pieces`.
        /// Parts in the same slot are left whole, so a brush stroke only splits the
        /// triangles along its edge.
        func visit(_ code: Int, _ t: Corners, depth: Int) -> UInt8? {
            let sides = code & 3
            guard sides > 0 else { return leafSlot(code) }
            guard depth < 32 else { return 0 }
            let v0: SIMD3<Float>, v1: SIMD3<Float>, v2: SIMD3<Float>
            switch code >> 2 {
            case 1: (v0, v1, v2) = (t.1, t.2, t.0)
            case 2: (v0, v1, v2) = (t.2, t.0, t.1)
            default: (v0, v1, v2) = t
            }
            let children: [Corners]
            switch sides {
            case 1:
                let m = (v1 + v2) / 2
                children = [(v0, v1, m), (m, v2, v0)]
            case 2:
                let m01 = (v0 + v1) / 2, m02 = (v0 + v2) / 2
                children = [(v0, m01, m02), (m01, v1, m02), (v1, v2, m02)]
            default:
                let m01 = (v0 + v1) / 2, m12 = (v1 + v2) / 2, m20 = (v2 + v0) / 2
                children = [(v0, m01, m20), (m01, v1, m12), (m12, v2, m20), (m01, m12, m20)]
            }
            var slots = [UInt8?](repeating: 0, count: children.count)
            for index in children.indices.reversed() {
                slots[index] = visit(nibble() ?? 0, children[index], depth: depth + 1)
            }
            if let first = slots[0], slots.allSatisfy({ $0 == first }) { return first }
            for (child, slot) in zip(children, slots) {
                if let slot { pieces.append(PaintPiece(a: child.0, b: child.1, c: child.2, slot: slot)) }
            }
            return nil
        }
        return visit(root, corners, depth: 0) ?? 0
    }

    /// The slot of a `paint_color` without a triangle to split: 0 where paint covers only part.
    static func paintSlot(_ hex: UnsafeBufferPointer<UInt8>) -> UInt8 {
        var none: [PaintPiece] = []
        return paintSlot(hex, corners: nil, pieces: &none)
    }

    /// Minimal XML entity decode for metadata text (not in the hot path).
    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var r = s
        for (e, c) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
                       ("&apos;", "'"), ("&#34;", "\""), ("&#39;", "'")] {
            r = r.replacingOccurrences(of: e, with: c)
        }
        return r
    }
}

/// Parses an OPC `_rels/.rels` file looking for the package-level thumbnail relationship.
final class RelationshipsXMLDelegate: NSObject, XMLParserDelegate {
    var thumbnailTarget: String?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        guard elementName == "Relationship" else { return }
        guard let type = attributes["Type"], type.hasSuffix("/thumbnail") else { return }
        guard var target = attributes["Target"] else { return }
        if target.hasPrefix("/") { target.removeFirst() }
        thumbnailTarget = target
    }
}
