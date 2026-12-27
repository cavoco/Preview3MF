import SwiftUI
import UniformTypeIdentifiers
import SceneKit
import AppKit

struct ContentView: View {
    @State private var droppedFileURL: URL?
    @State private var scene: SCNScene?
    @State private var parseResult: ParseResult?
    /// The print on show and its drawn toolpath, when the file is G-code or a sliced package.
    @State private var toolpath: GCodeToolpath?
    @State private var toolpathModel: ToolpathGeometry.Model?
    /// The layer the print is drawn up to, from the layer slider.
    @State private var layer = 0.0
    @State private var sliced: ThreeMFParser.SlicedPackage?
    @State private var errorMessage: String?
    @State private var isSpinning = true
    @AppStorage(SharedPreferences.autoRotateByDefaultKey, store: SharedPreferences.defaults)
    private var autoRotateByDefault = true
    @AppStorage(SharedPreferences.showModelInfoKey, store: SharedPreferences.defaults)
    private var showModelInfo = true
    /// The plate paging is heading for while its model files load; nil once it's shown.
    @State private var targetPlate: Int?
    @State private var isLoadingPlate = false
    /// Bumped per file, so a plate load that finishes after another file opened is dropped.
    @State private var fileGeneration = 0
    /// The way paging last went (+1 or -1), so the plate that way is the one parsed ahead.
    @State private var pagingDirection = 1
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 16) {
            Text(verbatim: "Preview3MF")
                .font(.largeTitle.bold())

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.accentColor)
                    Text("Enable both extensions to use Preview3MF")
                        .font(.headline)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("**PreviewExtension** — Space-bar 3D preview")
                    } icon: {
                        Image(systemName: "eye")
                            .foregroundColor(.secondary)
                    }
                    Label {
                        Text("**ThumbnailExtension** — Finder icon previews")
                    } icon: {
                        Image(systemName: "photo")
                            .foregroundColor(.secondary)
                    }
                }
                .font(.callout)

                Button("Open Quick Look Extensions in System Settings") {
                    // macOS 15 moved extensions out of Privacy & Security into General →
                    // Login Items & Extensions, and the old address no longer lands there.
                    let address: String
                    if #available(macOS 15, *) {
                        address = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension?ExtensionItems"
                    } else {
                        address = "x-apple.systempreferences:com.apple.preferences.extensions?Quick Look"
                    }
                    if let url = URL(string: address) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Text("Then press Space on any .3mf file in Finder.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            if let scene = scene {
                ZoomableSceneView(scene: scene, isSpinning: isSpinning, onHorizontalArrow: stepPlate)
                    .frame(minHeight: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(alignment: .topLeading) {
                        ViewControls(isSpinning: $isSpinning, showInfo: $showModelInfo, scene: scene)
                            .padding(12)
                    }
                    .overlay(alignment: .topTrailing) {
                        // The layer slider sits under the plate control when a sliced
                        // package has both.
                        VStack(alignment: .trailing, spacing: 8) {
                            if let result = parseResult, populatedPlateCount(result) > 1 {
                                PlateSwitcher(label: Self.plateLabel(result, index: targetPlate ?? result.plateIndex),
                                              step: stepPlate)
                            } else if let sliced, sliced.plates.count > 1 {
                                PlateSwitcher(label: Self.plateLabel(sliced, index: targetPlate ?? sliced.index),
                                              step: stepPlate)
                            }
                            if let toolpath, toolpathModel != nil, toolpath.layers.count > 1 {
                                LayerControl(toolpath: toolpath, layer: $layer)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: layer) { newValue in
                        toolpathModel?.show(throughLayer: Int(newValue.rounded()))
                    }
                    .overlay {
                        if isLoadingPlate {
                            ProgressView()
                                .controlSize(.regular)
                                .padding(12)
                                .background(.regularMaterial, in: Circle())
                        }
                    }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
                        .foregroundColor(.secondary.opacity(0.5))
                    VStack(spacing: 8) {
                        Image(systemName: "cube.transparent")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text("Drop a .3mf file here to preview")
                            .foregroundColor(.secondary)
                    }
                }
                .frame(minHeight: 300)
            }

            if showModelInfo, let result = parseResult {
                ModelInfoView(result: result)
            } else if showModelInfo, let toolpath {
                PrintInfoView(path: toolpath, omissions: toolpathModel?.plan.omissions ?? [])
            }

            if let errorMessage = errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
            }

            HStack(spacing: 16) {
                Link("Star on GitHub", destination: ProjectLinks.repository)
                Link("Report a problem", destination: ProjectLinks.reportProblem)
            }
            .font(.caption)
        }
        .padding(24)
        .frame(minWidth: 500, minHeight: 500)
        .onAppear {
            isSpinning = autoRotateByDefault
        }
        .onChange(of: autoRotateByDefault) { newValue in
            isSpinning = newValue
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url = url,
                      url.pathExtension.lowercased() == "3mf" || GCodeParser.isGCode(url) else { return }
                DispatchQueue.main.async {
                    loadFile(at: url)
                }
            }
            return true
        }
    }

    private func populatedPlateCount(_ result: ParseResult) -> Int {
        result.plates.filter { $0.hasGeometry }.count
    }

    private static func plateLabel(_ result: ParseResult, index: Int?) -> String {
        guard let index else { return "" }
        let counter = String(localized: "Plate \(index + 1)/\(result.plateCount)")
        if let name = result.plates[index].name, !name.isEmpty {
            return "\(counter) · \(name)"
        }
        return counter
    }

    /// A sliced package's plates keep the slicer's numbers, so one it left unsliced shows as
    /// a gap, the way an empty plate does in a project.
    private static func plateLabel(_ sliced: ThreeMFParser.SlicedPackage, index: Int) -> String {
        let number = sliced.plates[index]
        return String(localized: "Plate \(number)/\(sliced.plates.last ?? number)")
    }

    /// Page a sliced package to its next print, wrapping at the ends.
    private func stepSlicedPlate(_ delta: Int, in sliced: ThreeMFParser.SlicedPackage) {
        let count = sliced.plates.count
        guard count > 1 else { return }
        pagingDirection = delta
        targetPlate = ((targetPlate ?? sliced.index) + delta + count) % count
        showTargetSlicedPlate()
    }

    /// Parse the print on `targetPlate` off the main thread and show it. As with a project's
    /// plates, steps taken mid-load only move the target.
    private func showTargetSlicedPlate() {
        guard !isLoadingPlate, let sliced, let target = targetPlate else { return }
        guard target != sliced.index else {
            targetPlate = nil
            return
        }

        isLoadingPlate = true
        let generation = fileGeneration
        let step = pagingDirection
        DispatchQueue.global(qos: .userInitiated).async {
            let found = sliced.toolpath(at: target, stepping: step,
                                        segmentLimit: GCodeParser.previewSegmentLimit)
            DispatchQueue.main.async {
                guard generation == fileGeneration else { return }
                isLoadingPlate = false
                guard let found else {
                    targetPlate = nil
                    return
                }
                let movedOn = targetPlate != target
                if !movedOn { targetPlate = nil }
                self.sliced?.index = found.index
                show(found.path, settling: false)
                if movedOn { showTargetSlicedPlate() }
            }
        }
    }

    /// Put a print on show: a G-code file, or one plate of a sliced package.
    private func show(_ path: GCodeToolpath, settling: Bool = true) {
        let appearance: SceneBuilder.Appearance = colorScheme == .dark ? .dark : .light
        let (newScene, model) = SceneBuilder.buildToolpathScene(from: path, appearance: appearance)
        if settling {
            newScene.isPaused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { newScene.isPaused = false }
        }
        scene = newScene
        parseResult = nil
        toolpath = path
        toolpathModel = model
        layer = Double(max(path.layers.count - 1, 0))
    }

    /// Page to the next plate holding geometry, wrapping at the ends.
    private func stepPlate(_ delta: Int) {
        if let sliced {
            stepSlicedPlate(delta, in: sliced)
            return
        }
        guard let current = parseResult, let index = targetPlate ?? current.plateIndex,
              let next = Self.plate(after: index, step: delta, in: current) else { return }
        pagingDirection = delta
        targetPlate = next
        showTargetPlate(from: current)
    }

    /// The next plate with geometry from `index`, stepping by `step` and wrapping at the
    /// ends, or nil if there is nowhere else to go.
    private static func plate(after index: Int, step: Int, in result: ParseResult) -> Int? {
        guard result.plateCount > 1 else { return nil }
        var next = index
        for _ in 0..<result.plateCount {
            next = (next + step + result.plateCount) % result.plateCount
            if result.plates[next].hasGeometry { break }
        }
        return next == index ? nil : next
    }

    /// Start parsing the plate paging is likeliest to reach next, while this one is looked at.
    private func prefetchNextPlate(_ result: ParseResult) {
        guard let package = result.package, let current = result.plateIndex,
              let next = Self.plate(after: current, step: pagingDirection, in: result),
              !result.plates[next].isLoaded else { return }
        package.prefetchPlate(next)
    }

    /// Show `targetPlate`, first parsing its model files off the main thread if they aren't
    /// loaded. Steps taken mid-load only move the target; it is loaded once this one ends.
    private func showTargetPlate(from base: ParseResult) {
        guard !isLoadingPlate, let target = targetPlate else { return }
        if base.plates[target].isLoaded, let updated = base.showingPlate(target) {
            targetPlate = nil
            parseResult = updated
            let appearance: SceneBuilder.Appearance = colorScheme == .dark ? .dark : .light
            scene = SceneBuilder.buildScene(from: updated.items, appearance: appearance,
                                            bedSize: updated.printSettings?.bedSize)
            prefetchNextPlate(updated)
            return
        }

        isLoadingPlate = true
        let generation = fileGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = try? base.loadingPlate(target)
            DispatchQueue.main.async {
                guard generation == fileGeneration else { return }
                isLoadingPlate = false
                if let loaded {
                    showTargetPlate(from: loaded)
                } else {
                    targetPlate = nil
                }
            }
        }
    }

    private func loadFile(at url: URL) {
        errorMessage = nil
        fileGeneration += 1
        targetPlate = nil
        isLoadingPlate = false
        isSpinning = autoRotateByDefault
        sliced = nil
        do {
            if GCodeParser.isGCode(url) {
                let path = try GCodeParser.parse(fileAt: url, segmentLimit: GCodeParser.previewSegmentLimit)
                guard path.segmentCount > 0 else { throw GCodeParser.ParseError.nothingPrinted }
                show(path)
                return
            }
            // A sliced package (.gcode.3mf) has no mesh; its print is what there is to show.
            let result: ParseResult
            do {
                result = try ThreeMFParser.parse(fileAt: url)
            } catch {
                guard let opened = try ThreeMFParser.SlicedPackage.open(
                    fileAt: url, segmentLimit: GCodeParser.previewSegmentLimit) else { throw error }
                sliced = opened.package
                show(opened.path)
                return
            }
            if result.items.isEmpty, let opened = try ThreeMFParser.SlicedPackage.open(
                fileAt: url, segmentLimit: GCodeParser.previewSegmentLimit) {
                sliced = opened.package
                show(opened.path)
                return
            }
            let appearance: SceneBuilder.Appearance = colorScheme == .dark ? .dark : .light
            let newScene = SceneBuilder.buildScene(from: result.items, appearance: appearance,
                                                   bedSize: result.printSettings?.bedSize)
            // Hold the spin still briefly so the first-frame upload doesn't jump (as in the preview).
            newScene.isPaused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { newScene.isPaused = false }
            scene = newScene
            parseResult = result
            toolpath = nil
            toolpathModel = nil
            pagingDirection = 1
            prefetchNextPlate(result)
        } catch {
            errorMessage = error.localizedDescription
            scene = nil
            parseResult = nil
            toolpath = nil
            toolpathModel = nil
        }
    }
}

struct ModelInfoView: View {
    let result: ParseResult

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Metadata
            if let title = result.metadata.title {
                LabeledContent("Title", value: title)
            }
            if let designer = result.metadata.designer {
                LabeledContent("Designer", value: designer)
            }
            if let description = result.metadata.description {
                LabeledContent("Description", value: description)
            }
            if let settings = result.printSettings?.summary, !settings.isEmpty {
                LabeledContent("Print", value: settings.joined(separator: " · "))
            }
            if let estimate = result.sliceEstimate?.summary, !estimate.isEmpty {
                LabeledContent("Estimate", value: estimate.joined(separator: " · "))
            }
            if let breakdown = result.sliceEstimate?.filamentBreakdown, !breakdown.isEmpty {
                LabeledContent("Filament") {
                    HStack(spacing: 12) {
                        ForEach(breakdown.indices, id: \.self) { index in
                            HStack(spacing: 4) {
                                FilamentSwatch(color: breakdown[index].color)
                                Text(breakdown[index].label)
                            }
                        }
                    }
                }
            }

            Divider()

            // Stats
            HStack(spacing: 24) {
                StatItem(label: "Objects", value: "\(result.objectCount)")
                StatItem(label: "Triangles", value: Self.formatNumber(result.totalTriangles))
                if let dims = result.dimensions {
                    StatItem(label: "Size (mm)",
                             value: "\(Self.formatDim(dims.x)) x \(Self.formatDim(dims.y)) x \(Self.formatDim(dims.z))")
                }
                if result.hasColors {
                    StatItem(label: "Colors", value: String(localized: "Yes"))
                }
            }
        }
        .font(.caption)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private static func formatNumber(_ n: Int) -> String {
        if n >= 1_000_000 {
            return String(format: "%.1fM", Double(n) / 1_000_000)
        } else if n >= 1_000 {
            return String(format: "%.1fK", Double(n) / 1_000)
        }
        return "\(n)"
    }

    private static func formatDim(_ v: Float) -> String {
        if v >= 100 { return String(format: "%.0f", v) }
        return String(format: "%.1f", v)
    }
}

/// A filament's colour as a small dot. The outline keeps white filament visible on a light
/// background; an unknown colour is drawn hollow.
struct FilamentSwatch: View {
    let color: SIMD4<Float>?

    var body: some View {
        Circle()
            .fill(color.map { Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z)) } ?? .clear)
            .overlay(Circle().strokeBorder(.secondary, lineWidth: 0.5))
            .frame(width: 8, height: 8)
    }
}

/// Pause/resume for the auto-rotation, top-left of the scene.
struct ViewControls: View {
    @Binding var isSpinning: Bool
    @Binding var showInfo: Bool
    let scene: SCNScene
    @AppStorage(SharedPreferences.tumbleKey, store: SharedPreferences.viewStore)
    private var tumble = false
    @AppStorage(SharedPreferences.startSideAngleKey, store: SharedPreferences.viewStore)
    private var sideAngle = SharedPreferences.defaultStartSideAngle
    @AppStorage(SharedPreferences.startHeightAngleKey, store: SharedPreferences.viewStore)
    private var heightAngle = SharedPreferences.defaultStartHeightAngle
    @State private var showAngles = false

    var body: some View {
        HStack(spacing: 6) {
            Button { isSpinning.toggle() } label: {
                Image(systemName: isSpinning ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .help(isSpinning ? String(localized: "Pause rotation") : String(localized: "Resume rotation"))
            .accessibilityLabel(isSpinning ? String(localized: "Pause rotation") : String(localized: "Resume rotation"))

            Button { showInfo.toggle() } label: {
                Image(systemName: showInfo ? "info.circle.fill" : "info.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .help(showInfo ? String(localized: "Hide model info") : String(localized: "Show model info"))
            .accessibilityLabel(showInfo ? String(localized: "Hide model info") : String(localized: "Show model info"))

            Button {
                tumble.toggle()
                SceneBuilder.setTumble(tumble, in: scene)
            } label: {
                Image(systemName: tumble ? "rotate.3d.fill" : "rotate.3d")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .help(tumble ? String(localized: "Stop tumbling") : String(localized: "Tumble while rotating"))
            .accessibilityLabel(tumble ? String(localized: "Stop tumbling") : String(localized: "Tumble while rotating"))

            Button { showAngles.toggle() } label: {
                Image(systemName: showAngles ? "camera.fill" : "camera")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .help(showAngles ? String(localized: "Hide view angles") : String(localized: "Show view angles"))
            .accessibilityLabel(showAngles ? String(localized: "Hide view angles") : String(localized: "Show view angles"))
            .popover(isPresented: $showAngles, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    angleRow(String(localized: "Side"), value: $sideAngle, range: 0...45)
                    angleRow(String(localized: "Height"), value: $heightAngle, range: 0...80)
                    Button(String(localized: "Reset")) {
                        sideAngle = SharedPreferences.defaultStartSideAngle
                        heightAngle = SharedPreferences.defaultStartHeightAngle
                    }
                    .controlSize(.small)
                }
                .padding(12)
            }
            .onChange(of: sideAngle) { _ in moveCamera() }
            .onChange(of: heightAngle) { _ in moveCamera() }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(.regularMaterial, in: Capsule())
    }
}

extension ViewControls {
    private func angleRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 44, alignment: .leading)
            Slider(value: value, in: range, step: 1)
                .controlSize(.small)
                .frame(width: 120)
            Text(verbatim: "\(Int(value.wrappedValue.rounded()))°")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .frame(width: 30, alignment: .trailing)
        }
    }

    private func moveCamera() {
        if let camera = scene.rootNode.childNode(withName: SceneBuilder.cameraNodeName, recursively: false) {
            SceneBuilder.setViewAngles(side: sideAngle, height: heightAngle, camera: camera)
        }
    }
}

/// A print's details: what printing it takes, then the toolpath and how it was drawn.
struct PrintInfoView: View {
    let path: GCodeToolpath
    /// What was left out of a print thinned to stay quick.
    let omissions: [String]

    var body: some View {
        let settings = path.printSettings?.summary ?? []
        let estimate = path.estimate?.summary ?? []
        VStack(alignment: .leading, spacing: 8) {
            if !settings.isEmpty {
                LabeledContent("Print", value: settings.joined(separator: " · "))
            }
            if !estimate.isEmpty {
                LabeledContent("Estimate", value: estimate.joined(separator: " · "))
            }
            if !settings.isEmpty || !estimate.isEmpty {
                Divider()
            }
            Text(verbatim: details.joined(separator: "  ·  "))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private var details: [String] {
        var items = [String(localized: "\(path.layers.count) layers")]
        if let (lower, upper) = path.bounds {
            let size = upper - lower
            items.append("\(Self.formatDim(size.x)) x \(Self.formatDim(size.y)) x \(Self.formatDim(upper.z)) mm")
        }
        if let slicer = path.slicer { items.append(slicer) }
        if !omissions.isEmpty {
            let list = omissions.joined(separator: ", ")
            items.append(String(localized: "simplified: \(list)"))
        }
        return items
    }

    private static func formatDim(_ v: Float) -> String {
        if v >= 100 { return String(format: "%.0f", v) }
        return String(format: "%.1f", v)
    }
}

/// Drag down to see the print as it stood at an earlier layer, as in the slicers' previews.
struct LayerControl: View {
    let toolpath: GCodeToolpath
    @Binding var layer: Double

    var body: some View {
        let top = toolpath.layers.count - 1
        let index = min(max(Int(layer.rounded()), 0), top)
        VStack(spacing: 6) {
            Text(verbatim: "\(index + 1)/\(top + 1)\n" + String(format: "%.2f mm", toolpath.layers[index].z))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .multilineTextAlignment(.center)
            VerticalSlider(value: $layer, maxValue: Double(top))
                .frame(width: 22)
                .frame(maxHeight: .infinity)
                .accessibilityLabel(String(localized: "Layer"))
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(minWidth: 64)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// SwiftUI's `Slider` only runs sideways.
struct VerticalSlider: NSViewRepresentable {
    @Binding var value: Double
    let maxValue: Double

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeNSView(context: Context) -> NSSlider {
        let slider = ScrollSteppingSlider(value: value, minValue: 0, maxValue: maxValue,
                                          target: context.coordinator,
                                          action: #selector(Coordinator.moved(_:)))
        slider.isVertical = true
        slider.isContinuous = true
        slider.controlSize = .small
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.value = $value
        if slider.maxValue != maxValue { slider.maxValue = maxValue }
        if slider.doubleValue != value { slider.doubleValue = value }
    }

    final class Coordinator: NSObject {
        var value: Binding<Double>
        init(value: Binding<Double>) { self.value = value }
        @objc func moved(_ sender: NSSlider) { value.wrappedValue = sender.doubleValue.rounded() }
    }
}

/// Scrolling over the slider steps a layer at a time, for finer control than dragging over
/// a print of hundreds of layers.
final class ScrollSteppingSlider: NSSlider {
    /// Scroll not yet amounting to a whole step.
    private var pendingSteps: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        pendingSteps += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 4 : event.scrollingDeltaY
        let steps = pendingSteps.rounded(.towardZero)
        guard steps != 0 else { return }
        pendingSteps -= steps
        let newValue = min(max(doubleValue + Double(steps), minValue), maxValue)
        guard newValue != doubleValue else { return }
        doubleValue = newValue
        sendAction(action, to: target)
    }
}

/// Pages between the build plates of a multi-plate slicer project or sliced package.
struct PlateSwitcher: View {
    /// Names the plate on show, or the one being paged to while it loads.
    let label: String
    let step: (Int) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button { step(-1) } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .accessibilityLabel(String(localized: "Previous plate"))
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .monospacedDigit()
            Button { step(1) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .accessibilityLabel(String(localized: "Next plate"))
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(.regularMaterial, in: Capsule())
    }
}

struct StatItem: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        VStack(spacing: 2) {
            Text(verbatim: value)
                .fontWeight(.medium)
            Text(label)
                .foregroundColor(.secondary)
        }
    }
}

/// Hosts a SceneKit scene with orbit + pinch (built-in) plus scroll-wheel zoom.
/// SwiftUI's `SceneView` doesn't expose the underlying `SCNView`, so we wrap our own
/// `ZoomableSCNView` to intercept the scroll wheel.
struct ZoomableSceneView: NSViewRepresentable {
    let scene: SCNScene
    var isSpinning = true
    var onHorizontalArrow: ((Int) -> Void)?

    func makeNSView(context: Context) -> ZoomableSCNView {
        let view = ZoomableSCNView()
        view.onHorizontalArrow = onHorizontalArrow
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = .clear
        view.isPlaying = true   // keep rendering so the model keeps auto-rotating
        view.scene = scene
        SceneBuilder.setSpinning(isSpinning, in: scene)
        return view
    }

    func updateNSView(_ nsView: ZoomableSCNView, context: Context) {
        nsView.onHorizontalArrow = onHorizontalArrow
        if nsView.scene !== scene {
            nsView.scene = scene
        }
        SceneBuilder.setSpinning(isSpinning, in: scene)
    }
}

/// An `SCNView` that adds scroll-wheel zoom on top of SceneKit's built-in camera control.
/// The default controller handles orbit (drag) and trackpad pinch, but ignores the scroll
/// wheel — this dollies the camera toward/away from its target so mouse users can zoom too.
final class ZoomableSCNView: SCNView {

    /// The initial framing distance, captured on first scroll, used to bound zoom range.
    private var baselineDistance: CGFloat?

    /// Left/right arrow, as -1/+1, for paging between build plates.
    var onHorizontalArrow: ((Int) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: onHorizontalArrow?(-1)
        case 124: onHorizontalArrow?(1)
        default: super.keyDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let controller = defaultCameraController
        guard allowsCameraControl, let pov = controller.pointOfView else {
            super.scrollWheel(with: event)
            return
        }

        // Current distance from the camera to the point it orbits.
        let cam = pov.worldPosition
        let tgt = controller.target
        let dx = cam.x - tgt.x, dy = cam.y - tgt.y, dz = cam.z - tgt.z
        let distance = (dx * dx + dy * dy + dz * dz).squareRoot()
        guard distance > 0 else { super.scrollWheel(with: event); return }

        let baseline = baselineDistance ?? distance
        baselineDistance = baseline

        // Trackpad precise deltas are pixel-scale (large); mouse-wheel deltas are
        // line-scale (small). Normalise so both gestures feel similar.
        var delta = event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas { delta /= 10 }

        // Proportional zoom: move a fraction of the current distance, so the feel is
        // consistent regardless of model size. Wheel up (delta > 0) zooms in.
        let fraction = max(-0.4, min(0.4, -delta * 0.03))
        var newDistance = distance * (1 + fraction)
        newDistance = max(baseline * 0.05, min(baseline * 12, newDistance))

        // Camera space +Z points backward, so a positive step moves the camera away.
        let step = newDistance - distance
        controller.translateInCameraSpaceBy(x: 0, y: 0, z: Float(step))
    }
}
