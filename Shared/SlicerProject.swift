import Foundation
import simd
import ZIPFoundation

/// Bambu Studio and OrcaSlicer keep three things a preview needs *outside* the 3MF model
/// XML, in files of their own under `Metadata/`:
///
/// - the filament palette, in `project_settings.config` (JSON)
/// - each object's filament slot, whether a part is a boolean cutting tool, and which build
///   plate an object sits on, in `model_settings.config` (XML)
/// - once a plate has been sliced, its estimated print time and filament weight, in
///   `slice_info.config` (XML)
///
/// PrusaSlicer keeps its palette and object extruders in files of its own instead,
/// `Slic3r_PE.config` and `Slic3r_PE_model.config`; those are read when the Bambu ones are
/// absent.
///
/// None of this is part of the 3MF spec, so everything here is best-effort: a missing or
/// malformed file yields an empty value and the caller falls back to its previous behaviour.
struct SlicerProject {
    /// Filament colours indexed by `extruder - 1`.
    var filamentColors: [SIMD4<Float>] = []
    /// Object id → 1-based extruder slot.
    var objectExtruder: [Int: Int] = [:]
    /// Object id → part id → 1-based extruder slot, for parts given a filament of their own.
    /// A multi-colour model is often one object whose parts each print in a different
    /// filament; `0` means the part prints with its object's. Part ids are only unique
    /// within their object, so they are kept per object.
    var partExtruder: [Int: [Int: Int]] = [:]
    /// Object id → its PrusaSlicer volumes: the parts that share the object's one mesh.
    var volumes: [Int: [Volume]] = [:]
    /// The slot an object without one of its own prints with. PrusaSlicer only records an
    /// extruder an object was given, and prints the rest with the first.
    var defaultExtruder: Int?
    /// Object id → ids of its parts that are subtractive — boolean cutting tools, not
    /// printed geometry. Part ids are only unique within their object.
    var negativeParts: [Int: Set<Int>] = [:]
    /// Build plates in file order.
    var plates: [Plate] = []
    /// The print profile the project was saved with.
    var printSettings = PrintSettings()
    /// Slicer estimates keyed by 1-based plate id. Only plates that have been sliced appear.
    var sliceEstimates: [Int: SliceEstimate] = [:]

    /// One build plate: the objects placed on it, plus the name the user gave it in the
    /// slicer ("Coin Lid"), which is blank far more often than not.
    struct Plate {
        /// The slicer's 1-based `plater_id`, which is how `slice_info.config` refers to it.
        var id: Int?
        var name: String?
        var objectIDs: [Int]
    }

    /// A PrusaSlicer volume: one part of an object, stored as a run of the object's mesh.
    struct Volume: Equatable {
        /// The file's triangle indices, both ends included (`firstid`…`lastid`).
        var triangles: ClosedRange<Int>
        /// Its own 1-based filament slot; nil or 0 prints with the object's.
        var extruder: Int?
        /// False for modifiers, negative volumes and support blockers or enforcers.
        var isPrinted = true
    }

    var isEmpty: Bool {
        filamentColors.isEmpty && objectExtruder.isEmpty && partExtruder.isEmpty && volumes.isEmpty
            && negativeParts.isEmpty && plates.isEmpty
    }

    /// The filament colour assigned to an object, if the slot resolves to a known filament.
    func color(forObject id: Int) -> SIMD4<Float>? {
        var slot = objectExtruder[id] ?? 0
        if slot == 0, let defaultExtruder { slot = defaultExtruder }
        guard slot >= 1, slot <= filamentColors.count else {
            return nil
        }
        return filamentColors[slot - 1]
    }

    /// The filament colour a part of `objectID` was given in its own right, or nil where it
    /// prints with its object's (slot 0, no slot recorded, or a slot outside the palette).
    func color(forPart partID: Int, ofObject objectID: Int) -> SIMD4<Float>? {
        guard let slot = partExtruder[objectID]?[partID], slot >= 1, slot <= filamentColors.count else {
            return nil
        }
        return filamentColors[slot - 1]
    }

    /// Whether part `partID` of `objectID` is a boolean cutting tool rather than geometry.
    func isNegativePart(_ partID: Int, ofObject objectID: Int) -> Bool {
        negativeParts[objectID]?.contains(partID) ?? false
    }

    /// The slice estimate for the plate at `position` in `plates`. Matched by plate id, not
    /// position, since only sliced plates are listed in `slice_info.config`.
    func estimate(forPlateAt position: Int) -> SliceEstimate? {
        guard plates.indices.contains(position) else { return nil }
        return sliceEstimates[plates[position].id ?? position + 1]
    }

    static func read(from archive: Archive) -> SlicerProject {
        var project = SlicerProject()
        if let data = entryData(archive, "Metadata/project_settings.config") {
            project.filamentColors = filamentColors(fromProjectSettings: data)
            project.printSettings = PrintSettings(projectSettings: data)
        } else if let data = entryData(archive, "Metadata/Slic3r_PE.config") {
            let values = prusaConfigValues(data)
            project.filamentColors = filamentColors(fromPrusaConfig: values)
            project.printSettings = PrintSettings(keyValues: values)
            if !project.filamentColors.isEmpty { project.defaultExtruder = 1 }
        }
        if let data = entryData(archive, "Metadata/model_settings.config")
            ?? entryData(archive, "Metadata/Slic3r_PE_model.config") {
            let delegate = ModelSettingsDelegate()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            if parser.parse() {
                project.objectExtruder = delegate.objectExtruder
                project.partExtruder = delegate.partExtruder
                project.negativeParts = delegate.negativeParts
                project.volumes = delegate.volumes
                project.plates = delegate.plates
            }
        }
        if let data = entryData(archive, "Metadata/slice_info.config") {
            let delegate = SliceInfoDelegate()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            if parser.parse() {
                project.sliceEstimates = delegate.estimates
            }
        }
        // The palette lists every loaded filament slot, not just the ones this model prints
        // with. Narrow the types to slots an object actually uses, when that is known —
        // which it is not where objects can fall back to a default slot unrecorded.
        let usedSlots = Set(project.objectExtruder.values)
            .union(project.partExtruder.values.flatMap(\.values).filter { $0 > 0 })
        if !usedSlots.isEmpty, project.defaultExtruder == nil, project.printSettings.filamentTypes.count > 1 {
            let types = project.printSettings.filamentTypes.enumerated()
                .filter { usedSlots.contains($0.offset + 1) }
                .map(\.element)
            if !types.isEmpty { project.printSettings.filamentTypes = types }
        }
        return project
    }

    private static func entryData(_ archive: Archive, _ path: String) -> Data? {
        guard let entry = archive[path], entry.type == .file else { return nil }
        var data = Data()
        do {
            _ = try archive.extract(entry) { data.append($0) }
        } catch {
            return nil
        }
        return data.isEmpty ? nil : data
    }

    /// A filament slot's colour as the preview draws it. Bambu Studio writes translucent
    /// filaments as `#RRGGBBAA`, and clear ones as `#00000000`: black at zero opacity. The
    /// mesh is meant to read as solid plastic, so alpha is dropped; a colour that is fully
    /// transparent *and* black carries no hue at all, so it gets the default grey instead.
    static func filamentColor(_ hex: String) -> SIMD4<Float> {
        let fallback = SIMD4<Float>(0.75, 0.75, 0.75, 1.0)
        guard var color = FastModelParser.parseDisplayColor(hex) else { return fallback }
        if color.w == 0 && color.x == 0 && color.y == 0 && color.z == 0 { return fallback }
        color.w = 1
        return color
    }

    /// `project_settings.config` is JSON despite the extension. Only `filament_colour` is read;
    /// it is a flat array of `#RRGGBB` strings, one per filament slot.
    private static func filamentColors(fromProjectSettings data: Data) -> [SIMD4<Float>] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["filament_colour"] as? [String] else {
            return []
        }
        // A slot we cannot parse still has to occupy its index, or every later slot shifts.
        return raw.map(filamentColor)
    }

    /// `Slic3r_PE.config` is PrusaSlicer's flat profile, one `; key = value` line per
    /// setting: `; layer_height = 0.2`. Values are kept raw; lists are split by whoever reads
    /// them, as strings are joined by `;` but numbers by `,`.
    static func prusaConfigValues(_ data: Data) -> [String: String] {
        var values: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            var text = Substring(line)
            if text.hasPrefix(";") { text = text.dropFirst() }
            guard let eq = text.firstIndex(of: "=") else { continue }
            let key = text[..<eq].trimmingCharacters(in: .whitespaces)
            values[key] = text[text.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        return values
    }

    /// A PrusaSlicer list of strings, joined by `;` and quoted where they need it:
    /// `"";#FF8000` is a blank entry then `#FF8000`.
    static func prusaStrings(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        return value.split(separator: ";", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
        }
    }

    /// An extruder's colour falls back to its filament's where it is blank, as PrusaSlicer
    /// does.
    static func filamentColors(fromPrusaConfig values: [String: String]) -> [SIMD4<Float>] {
        let extruders = prusaStrings(values["extruder_colour"])
        let filaments = prusaStrings(values["filament_colour"])
        return (0..<max(extruders.count, filaments.count)).map { index in
            let own = index < extruders.count ? extruders[index] : ""
            let fallback = index < filaments.count ? filaments[index] : ""
            return filamentColor(own.isEmpty ? fallback : own)
        }
    }
}

/// The handful of print-profile values worth a glance before opening the slicer, read from
/// `project_settings.config`. Bambu Studio and OrcaSlicer share these keys. Values arrive as
/// strings, or as one-per-extruder arrays of strings.
struct PrintSettings: Equatable {
    var printer: String?
    var nozzleDiameter: String?
    var layerHeight: String?
    /// One entry per filament slot, e.g. `["PLA", "PETG"]`.
    var filamentTypes: [String] = []
    var infillDensity: String?
    var supportsEnabled = false
    /// The printable area's width and depth in millimetres, so the scene can draw the bed
    /// the project was actually sliced for. Not part of `summary` — it is drawn, not read.
    var bedSize: SIMD2<Float>?

    init() {}

    init(projectSettings data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        func first(_ key: String) -> String? {
            let value = (object[key] as? String) ?? (object[key] as? [String])?.first
            guard let value, !value.isEmpty else { return nil }
            return value
        }
        printer = first("printer_model")
        nozzleDiameter = first("nozzle_diameter")
        layerHeight = first("layer_height")
        filamentTypes = ((object["filament_type"] as? [String]) ?? []).filter { !$0.isEmpty }
        infillDensity = first("sparse_infill_density")
        supportsEnabled = first("enable_support") == "1"
        bedSize = Self.bedSize(fromPrintableArea: object["printable_area"] as? [String])
    }

    /// A profile written as `key = value` lines: PrusaSlicer's `Slic3r_PE.config`, and the
    /// settings PrusaSlicer, Bambu Studio and OrcaSlicer list at the end of their G-code.
    /// Where the two families name a setting differently, either is read.
    ///
    /// Bambu's `printer_model` is a proper name ("Bambu Lab P1S"). PrusaSlicer's is only an
    /// id ("MK3S"), so there the printer is named by its profile ("Original Prusa i3 MK3S &
    /// MK3S+ 0.6 nozzle"), less the nozzle shown on its own.
    init(keyValues values: [String: String]) {
        func value(_ key: String) -> String? {
            guard let value = values[key], !value.isEmpty, value != "\"\"" else { return nil }
            return value
        }
        let model = value("printer_model")
        if let model, model.contains(" ") {
            printer = model
        } else if let profile = value("printer_settings_id") {
            let name = profile.replacingOccurrences(of: #"\s*\S*\d\S* nozzle$"#, with: "", options: .regularExpression)
            printer = name.isEmpty ? profile : name
        } else {
            printer = model
        }
        nozzleDiameter = value("nozzle_diameter")?.split(separator: ",").first.map(String.init)
        layerHeight = value("layer_height")
        filamentTypes = SlicerProject.prusaStrings(values["filament_type"]).filter { !$0.isEmpty }
        infillDensity = value("fill_density") ?? value("sparse_infill_density")
        supportsEnabled = (value("support_material") ?? value("enable_support")) == "1"
        let bed = value("bed_shape") ?? value("printable_area")
        bedSize = Self.bedSize(fromPrintableArea: bed?.split(separator: ",").map(String.init))
    }

    /// `printable_area` is the bed outline as `["0x0", "256x0", "256x256", "0x256"]`.
    /// Deltas and custom beds list many more points, so take the bounding box rather than
    /// assuming four corners.
    private static func bedSize(fromPrintableArea points: [String]?) -> SIMD2<Float>? {
        guard let points, points.count >= 3 else { return nil }
        var lower = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var upper = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
        for point in points {
            let parts = point.split(separator: "x")
            guard parts.count == 2,
                  let x = Float(parts[0]), let y = Float(parts[1]),
                  x.isFinite, y.isFinite else { return nil }
            lower = simd_min(lower, SIMD2(x, y))
            upper = simd_max(upper, SIMD2(x, y))
        }
        let size = upper - lower
        guard size.x > 0, size.y > 0 else { return nil }
        return size
    }

    /// A project that carries only a bed size still has something to render, so it must not
    /// be discarded as empty even though the overlay has nothing to show.
    var isEmpty: Bool { summary.isEmpty && bedSize == nil }

    /// Short phrases in reading order: "Bambu Lab P1S", "0.4 mm nozzle", "0.16 mm layers",
    /// "PLA, PETG", "15% infill", "Supports".
    var summary: [String] { summaryParts(priorityFirst: false) }

    var prioritizedSummary: [String] { summaryParts(priorityFirst: true) }

    private func summaryParts(priorityFirst: Bool) -> [String] {
        var seen = Set<String>()
        let types = filamentTypes.filter { seen.insert($0).inserted }
        let filament = types.isEmpty ? nil : types.joined(separator: ", ")
        let layer = layerHeight.map { String(localized: "\($0) mm layers") }
        let infill = infillDensity.map { String(localized: "\($0) infill") }
        let supports = supportsEnabled ? String(localized: "Supports") : nil
        let nozzle = nozzleDiameter.map { String(localized: "\($0) mm nozzle") }

        if priorityFirst {
            return [filament, layer, infill, supports, printer, nozzle].compactMap { $0 }
        }
        return [printer, nozzle, layer, filament, infill, supports].compactMap { $0 }
    }
}

/// Reads `Metadata/model_settings.config`.
///
/// Shape, trimmed to what matters here:
/// ```xml
/// <config>
///   <object id="12">
///     <metadata key="extruder" value="1"/>
///     <part id="10" subtype="negative_part"> … </part>
///   </object>
///   <plate>
///     <metadata key="plater_id" value="1"/>
///     <model_instance><metadata key="object_id" value="2"/></model_instance>
///   </plate>
/// </config>
/// ```
/// A `<part>`'s id is the 3MF object id of the mesh it refers to, which is how a negative
/// part is matched back to geometry. Parts carry their own `extruder` key: read while a part
/// is open it is that part's slot, otherwise the object's.
///
/// PrusaSlicer's `Slic3r_PE_model.config` has the same `<object>` and `extruder` shape, with
/// `<volume>` in place of `<part>` and no plates.
final class ModelSettingsDelegate: NSObject, XMLParserDelegate {
    var objectExtruder: [Int: Int] = [:]
    var partExtruder: [Int: [Int: Int]] = [:]
    var negativeParts: [Int: Set<Int>] = [:]
    var volumes: [Int: [SlicerProject.Volume]] = [:]
    var plates: [SlicerProject.Plate] = []
    private var currentVolume: SlicerProject.Volume?

    private var currentObjectID: Int?
    private var currentPartID: Int?
    private var inVolume = false
    private var inPlate = false
    private var inModelInstance = false
    private var currentPlateObjects: [Int] = []
    private var currentPlateName: String?
    private var currentPlateID: Int?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        switch elementName {
        case "object":
            currentObjectID = attributes["id"].flatMap(Int.init)
            currentPartID = nil
        case "volume":
            inVolume = true
            if let first = attributes["firstid"].flatMap(Int.init), let last = attributes["lastid"].flatMap(Int.init),
               first >= 0, last >= first {
                currentVolume = SlicerProject.Volume(triangles: first...last)
            }
        case "part":
            currentPartID = attributes["id"].flatMap(Int.init)
            if attributes["subtype"] == "negative_part", let object = currentObjectID, let id = currentPartID {
                negativeParts[object, default: []].insert(id)
            }
        case "plate":
            inPlate = true
            currentPlateObjects = []
            currentPlateName = nil
            currentPlateID = nil
        case "model_instance":
            inModelInstance = true
        case "metadata":
            guard let key = attributes["key"], let value = attributes["value"] else { return }
            if key == "extruder", !inVolume, let id = currentObjectID {
                if let part = currentPartID {
                    if let slot = Int(value) { partExtruder[id, default: [:]][part] = slot }
                } else {
                    objectExtruder[id] = Int(value)
                }
            }
            if inVolume, currentVolume != nil {
                switch key {
                case "extruder": currentVolume?.extruder = Int(value)
                case "volume_type": currentVolume?.isPrinted = value == "ModelPart"
                case "modifier": if value == "1" { currentVolume?.isPrinted = false }   // before 2.4
                default: break
                }
            }
            if key == "object_id", inPlate, inModelInstance, let id = Int(value) {
                currentPlateObjects.append(id)
            }
            if key == "plater_name", inPlate, !inModelInstance, !value.isEmpty {
                currentPlateName = value
            }
            if key == "plater_id", inPlate, !inModelInstance {
                currentPlateID = Int(value)
            }
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        switch elementName {
        case "object":
            currentObjectID = nil
            currentPartID = nil
        case "part":
            currentPartID = nil
        case "volume":
            inVolume = false
            if let volume = currentVolume, let id = currentObjectID { volumes[id, default: []].append(volume) }
            currentVolume = nil
        case "model_instance":
            inModelInstance = false
        case "plate":
            plates.append(SlicerProject.Plate(id: currentPlateID, name: currentPlateName,
                                              objectIDs: currentPlateObjects))
            currentPlateObjects = []
            currentPlateName = nil
            currentPlateID = nil
            inPlate = false
        default:
            break
        }
    }
}

/// What the slicer predicted for one sliced plate.
struct SliceEstimate: Equatable {
    var printSeconds: Int?
    var filamentGrams: Double?
    /// Per-filament usage in slot order. Only worth showing when there is more than one.
    var filaments: [FilamentUsage] = []

    /// One filament's share of a plate, e.g. 13.1 g of red PLA from slot 1.
    struct FilamentUsage: Equatable {
        var slot: Int
        var type: String?
        var color: SIMD4<Float>?
        var grams: Double
    }

    var isEmpty: Bool { printSeconds == nil && filamentGrams == nil && filaments.isEmpty }

    /// Labels for a multi-filament breakdown, paired with each filament's colour. The type is
    /// named only when the plate mixes types, since "PLA" three times over is noise. Empty
    /// for a single-filament plate, whose one weight is already the total.
    var filamentBreakdown: [(color: SIMD4<Float>?, label: String)] {
        guard filaments.count > 1 else { return [] }
        let mixedTypes = Set(filaments.map { $0.type ?? "" }).count > 1
        return filaments.map { filament in
            let weight = Self.formatGrams(filament.grams)
            guard mixedTypes, let type = filament.type, !type.isEmpty else {
                return (filament.color, weight)
            }
            return (filament.color, "\(type) \(weight)")
        }
    }

    /// Short phrases in reading order: "2h 14m", "38.2 g".
    var summary: [String] {
        var parts: [String] = []
        if let printSeconds { parts.append(Self.formatDuration(printSeconds)) }
        if let filamentGrams { parts.append(Self.formatGrams(filamentGrams)) }
        return parts
    }

    /// "212 g", "38.2 g".
    static func formatGrams(_ grams: Double) -> String {
        String(format: grams >= 100 ? "%.0f g" : "%.1f g", grams)
    }

    /// Whole minutes, rounded, with hours when there are any: "45m", "2h 14m", "<1m".
    static func formatDuration(_ seconds: Int) -> String {
        let minutes = (seconds + 30) / 60
        guard minutes > 0 else { return String(localized: "<1m") }
        let hours = minutes / 60
        return hours > 0
            ? String(localized: "\(hours)h \(minutes % 60)m")
            : String(localized: "\(minutes)m")
    }
}

/// Reads `Metadata/slice_info.config`, which the slicer fills in only for plates it has sliced.
///
/// Shape, trimmed to what matters here:
/// ```xml
/// <config>
///   <plate>
///     <metadata key="index" value="1"/>
///     <metadata key="prediction" value="8040"/>   <!-- seconds -->
///     <metadata key="weight" value="38.21"/>      <!-- grams -->
///     <filament id="1" type="PLA" color="#C12E1F" used_m="12.7" used_g="38.21"/>
///   </plate>
/// </config>
/// ```
/// An unsliced project still has the file, holding only a `<header>`.
final class SliceInfoDelegate: NSObject, XMLParserDelegate {
    var estimates: [Int: SliceEstimate] = [:]

    private var inPlate = false
    private var currentIndex: Int?
    private var current = SliceEstimate()

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        switch elementName {
        case "plate":
            inPlate = true
            currentIndex = nil
            current = SliceEstimate()
        case "metadata" where inPlate:
            guard let key = attributes["key"], let value = attributes["value"],
                  let number = Double(value), number.isFinite, number > 0 else { return }
            switch key {
            case "index": currentIndex = Int(number)
            case "prediction": current.printSeconds = Int(number.rounded())
            case "weight": current.filamentGrams = number
            default: break
            }
        case "filament" where inPlate:
            guard let slot = attributes["id"].flatMap(Int.init),
                  let grams = attributes["used_g"].flatMap(Double.init),
                  grams.isFinite, grams > 0 else { return }
            current.filaments.append(SliceEstimate.FilamentUsage(
                slot: slot,
                type: attributes["type"].flatMap { $0.isEmpty ? nil : $0 },
                color: attributes["color"].flatMap(FastModelParser.parseDisplayColor),
                grams: grams
            ))
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        guard elementName == "plate" else { return }
        current.filaments.sort { $0.slot < $1.slot }
        if let currentIndex, !current.isEmpty {
            estimates[currentIndex] = current
        }
        inPlate = false
    }
}
