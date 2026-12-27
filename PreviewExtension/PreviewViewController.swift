import Cocoa
import Quartz
import SceneKit

class PreviewViewController: NSViewController, QLPreviewingController {

    private var sceneView: ZoomableSCNView!
    private var infoContainer: NSView!
    private var infoLabel: NSTextField!
    private var infoExpandButton: NSButton!
    private var isInfoExpanded = false
    private var plateControl: NSStackView!
    private var plateLabel: NSTextField!
    private var viewportSpinner: NSView!
    private var plateSpinner: NSProgressIndicator!
    private var viewControl: NSStackView!
    private var spinButton: NSButton!
    private var infoButton: NSButton!
    private var tumbleButton: NSButton!
    private var angleButton: NSButton!
    /// Under the top-left buttons: sliders for where the camera starts.
    private var anglePanel: NSStackView!
    private var sideSlider: NSSlider!
    private var heightSlider: NSSlider!
    private var sideValueLabel: NSTextField!
    private var heightValueLabel: NSTextField!
    private var angleLabels: [NSTextField] = []
    private var angleResetButton: NSButton!
    private var layerControl: NSStackView!
    private var layerSlider: NSSlider!
    private var layerLabel: NSTextField!
    /// Keeps the info label clear of the layer slider, while there is one.
    private var infoClearOfLayers: NSLayoutConstraint!
    /// The layer slider starts in the top corner, or under the plate control when a sliced
    /// package has plates to page through and the two would share that corner.
    private var layersAtTop: NSLayoutConstraint!
    private var layersUnderPlates: NSLayoutConstraint!
    /// The G-code on show, and its drawn toolpath, for the layer slider.
    private var toolpath: GCodeToolpath?
    private var toolpathModel: ToolpathGeometry.Model?
    private var lastGCodePath: GCodeToolpath?
    private var lastGCodeOmissions: [String] = []
    private var result: ParseResult?
    /// A sliced package on show, when that is what the file is.
    private var sliced: ThreeMFParser.SlicedPackage?
    /// Survives paging, which swaps in a freshly built (spinning) scene.
    private var isSpinning = SharedPreferences.autoRotateByDefault()
    private var showModelInfo = SharedPreferences.showModelInfo()
    /// The plate paging is heading for while its model files load; nil once it's shown.
    private var targetPlate: Int?
    private var isLoadingPlate = false
    /// Bumped per file, so a plate load that finishes after another file opened is dropped.
    private var fileGeneration = 0
    /// The way paging last went (+1 or -1): the likelier way to go next, so the plate
    /// that way is the one parsed ahead.
    private var pagingDirection = 1
    private let plateLoadQueue = DispatchQueue(label: "Preview3MF.plate-loading", qos: .userInitiated)

    override var nibName: NSNib.Name? { nil }

    override func loadView() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        sceneView = ZoomableSCNView(frame: view.bounds)
        sceneView.autoresizingMask = [.width, .height]
        sceneView.antialiasingMode = .multisampling4X
        sceneView.allowsCameraControl = true
        sceneView.isPlaying = true   // keep painting during the settle
        view.addSubview(sceneView)

        infoContainer = NSView()
        infoContainer.wantsLayer = true
        infoContainer.layer?.cornerRadius = 16
        infoContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(infoContainer)

        infoLabel = NSTextField(labelWithString: "")
        infoLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.drawsBackground = false
        infoLabel.isBezeled = false
        infoLabel.isEditable = false
        infoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        infoLabel.setContentHuggingPriority(.required, for: .horizontal)
        infoLabel.setContentHuggingPriority(.required, for: .vertical)
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        infoContainer.addSubview(infoLabel)

        infoExpandButton = overlayButton("chevron.up", String(localized: "Show full info"), #selector(toggleInfoExpanded))
        infoExpandButton.setContentHuggingPriority(.required, for: .horizontal)
        infoExpandButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        infoExpandButton.translatesAutoresizingMaskIntoConstraints = false
        infoContainer.addSubview(infoExpandButton)
        applyInfoExpansionState()

        // Top-right, clear of the info label along the bottom edge.
        plateLabel = NSTextField(labelWithString: "")
        plateLabel.font = .systemFont(ofSize: 11, weight: .medium)
        plateLabel.alignment = .center
        plateLabel.lineBreakMode = .byTruncatingTail
        plateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        plateControl = NSStackView(views: [
            overlayButton("chevron.left", String(localized: "Previous plate"), #selector(previousPlate)),
            plateLabel,
            overlayButton("chevron.right", String(localized: "Next plate"), #selector(nextPlate)),
        ])
        styleOverlay(plateControl)
        plateControl.isHidden = true
        view.addSubview(plateControl)

        plateSpinner = NSProgressIndicator()
        plateSpinner.style = .spinning
        plateSpinner.controlSize = .regular
        plateSpinner.isDisplayedWhenStopped = false
        plateSpinner.translatesAutoresizingMaskIntoConstraints = false

        viewportSpinner = NSView()
        viewportSpinner.wantsLayer = true
        viewportSpinner.layer?.cornerRadius = 18
        viewportSpinner.translatesAutoresizingMaskIntoConstraints = false
        viewportSpinner.isHidden = true
        viewportSpinner.addSubview(plateSpinner)
        view.addSubview(viewportSpinner)

        // Top-left, mirroring the plate control.
        spinButton = overlayButton("pause.fill", String(localized: "Pause rotation"), #selector(toggleSpin))
        infoButton = overlayButton("info.circle.fill", String(localized: "Hide model info"), #selector(toggleInfo))
        tumbleButton = overlayButton("rotate.3d", String(localized: "Stop tumbling"), #selector(toggleTumble))
        angleButton = overlayButton("camera", String(localized: "Show view angles"), #selector(toggleAnglePanel))
        viewControl = NSStackView(views: [spinButton, infoButton, tumbleButton, angleButton])
        styleOverlay(viewControl)
        view.addSubview(viewControl)
        applySpinState()
        applyInfoVisibility()
        applyTumbleState()
        buildAnglePanel()
        view.addSubview(anglePanel)
        // Line the sliders up whatever the label lengths are in the current language. Only
        // once both rows share the panel: a constraint across unrelated views throws.
        if let first = angleLabels.first, let last = angleLabels.last {
            first.widthAnchor.constraint(equalTo: last.widthAnchor).isActive = true
        }

        // Right edge, under the top corner, as in the slicers' previews: drag down to see
        // the print as it stood at an earlier layer.
        layerLabel = NSTextField(labelWithString: "")
        layerLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        layerLabel.alignment = .center
        layerLabel.maximumNumberOfLines = 2

        layerSlider = FirstMouseSlider(value: 0, minValue: 0, maxValue: 1,
                                       target: self, action: #selector(layerSliderMoved))
        layerSlider.isVertical = true
        layerSlider.isContinuous = true
        layerSlider.controlSize = .small
        layerSlider.setAccessibilityLabel(String(localized: "Layer"))

        layerControl = NSStackView(views: [layerLabel, layerSlider])
        styleOverlay(layerControl)
        layerControl.orientation = .vertical
        layerControl.alignment = .centerX
        layerControl.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 10, right: 8)
        layerControl.layer?.cornerRadius = 12
        layerControl.isHidden = true
        view.addSubview(layerControl)

        infoClearOfLayers = infoContainer.trailingAnchor.constraint(
            lessThanOrEqualTo: layerControl.leadingAnchor, constant: -8)

        layersAtTop = layerControl.topAnchor.constraint(equalTo: view.topAnchor, constant: 12)
        layersUnderPlates = layerControl.topAnchor.constraint(
            equalTo: plateControl.bottomAnchor, constant: 8)

        let infoCenterY = infoLabel.centerYAnchor.constraint(equalTo: infoContainer.centerYAnchor)
        infoCenterY.priority = .defaultHigh

        NSLayoutConstraint.activate([
            layerControl.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            layersAtTop,
            layerControl.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            layerControl.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            infoContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            infoContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            infoContainer.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
            infoContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            infoLabel.leadingAnchor.constraint(equalTo: infoContainer.leadingAnchor, constant: 12),
            infoLabel.topAnchor.constraint(greaterThanOrEqualTo: infoContainer.topAnchor, constant: 6),
            infoLabel.bottomAnchor.constraint(lessThanOrEqualTo: infoContainer.bottomAnchor, constant: -6),
            infoCenterY,
            infoExpandButton.leadingAnchor.constraint(equalTo: infoLabel.trailingAnchor, constant: 6),
            infoExpandButton.trailingAnchor.constraint(equalTo: infoContainer.trailingAnchor, constant: -10),
            infoExpandButton.topAnchor.constraint(equalTo: infoContainer.topAnchor, constant: 5),
            infoExpandButton.bottomAnchor.constraint(lessThanOrEqualTo: infoContainer.bottomAnchor, constant: -5),
            infoExpandButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
            infoExpandButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
            plateControl.leadingAnchor.constraint(greaterThanOrEqualTo: viewControl.trailingAnchor, constant: 8),
            plateControl.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            plateControl.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            plateControl.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            viewportSpinner.centerXAnchor.constraint(equalTo: sceneView.centerXAnchor),
            viewportSpinner.centerYAnchor.constraint(equalTo: sceneView.centerYAnchor),
            viewportSpinner.widthAnchor.constraint(equalToConstant: 36),
            viewportSpinner.heightAnchor.constraint(equalToConstant: 36),
            plateSpinner.centerXAnchor.constraint(equalTo: viewportSpinner.centerXAnchor),
            plateSpinner.centerYAnchor.constraint(equalTo: viewportSpinner.centerYAnchor),
            viewControl.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            viewControl.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            viewControl.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            anglePanel.leadingAnchor.constraint(equalTo: viewControl.leadingAnchor),
            anglePanel.topAnchor.constraint(equalTo: viewControl.bottomAnchor, constant: 8),
        ])

        sceneView.onHorizontalArrow = { [weak self] delta in self?.stepPlate(delta) }

        self.view = view
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateInfoPreferredMaxWidth()
        if let result {
            let text = plateLabelText(result, index: targetPlate ?? result.plateIndex)
            if plateLabel.stringValue != text {
                plateLabel.stringValue = text
            }
        } else if let sliced {
            let text = plateLabelText(sliced, index: targetPlate)
            if plateLabel.stringValue != text {
                plateLabel.stringValue = text
            }
        }
        // The one-line pill shows only the items that fit whole, so re-fit it when the
        // panel is resized.
        if !isInfoExpanded, abs(availableInfoTextWidth - lastFittedInfoWidth) > 0.5 {
            updateInfoText(foreground: infoLabel.textColor ?? .labelColor)
        }
    }

    private var lastFittedInfoWidth: CGFloat = 0
    private static let infoSeparator = "  ·  "

    /// Width the info text may use inside its pill, beside the expand chevron and clear of
    /// the layer slider when there is one.
    private var availableInfoTextWidth: CGFloat {
        let layerWidth: CGFloat = layerControl.isHidden ? 0 : (max(layerControl.frame.width, 64) + 8)
        return max(60, view.bounds.width - 24 - layerWidth - 12 - 6 - 18 - 10 - 6)
    }

    private func updateInfoPreferredMaxWidth() {
        infoLabel.preferredMaxLayoutWidth = isInfoExpanded ? availableInfoTextWidth : 0
    }

    private func styleOverlay(_ stack: NSStackView) {
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        stack.wantsLayer = true
        stack.layer?.cornerRadius = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
    }

    private func symbolImage(_ symbol: String, accessibilityDescription label: String) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        return NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(config) ?? NSImage()
    }

    private func overlayButton(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
        let button = FirstMouseButton(
            image: symbolImage(symbol, accessibilityDescription: label),
            target: self, action: action)
        button.isBordered = false
        button.bezelStyle = .inline
        button.setAccessibilityLabel(label)
        button.toolTip = label
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 20),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
        ])
        return button
    }

    @objc private func toggleSpin() {
        isSpinning.toggle()
        if let scene = sceneView.scene {
            SceneBuilder.setSpinning(isSpinning, in: scene)
        }
        applySpinState()
    }

    private func applySpinState() {
        let label = isSpinning ? String(localized: "Pause rotation") : String(localized: "Resume rotation")
        spinButton.image = symbolImage(isSpinning ? "pause.fill" : "play.fill",
                                       accessibilityDescription: label)
        spinButton.setAccessibilityLabel(label)
        spinButton.toolTip = label
    }

    /// Tumble is saved in the extension's own defaults, so it holds for every file opened
    /// after, and changes the model on show at once.
    @objc private func toggleTumble() {
        let tumble = !SharedPreferences.tumble()
        SharedPreferences.viewStore.set(tumble, forKey: SharedPreferences.tumbleKey)
        if let scene = sceneView.scene {
            SceneBuilder.setTumble(tumble, in: scene)
        }
        applyTumbleState()
    }

    private func applyTumbleState() {
        let tumble = SharedPreferences.tumble()
        let label = tumble ? String(localized: "Stop tumbling") : String(localized: "Tumble while rotating")
        tumbleButton.image = symbolImage(tumble ? "rotate.3d.fill" : "rotate.3d",
                                         accessibilityDescription: label)
        tumbleButton.setAccessibilityLabel(label)
        tumbleButton.toolTip = label
    }

    private func buildAnglePanel() {
        func row(_ title: String, max: Double, value: Double) -> (NSStackView, NSSlider, NSTextField) {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11, weight: .medium)
            angleLabels.append(label)
            let slider = FirstMouseSlider(value: value, minValue: 0, maxValue: max,
                                          target: self, action: #selector(angleChanged))
            slider.controlSize = .small
            slider.isContinuous = true
            slider.widthAnchor.constraint(equalToConstant: 120).isActive = true
            let readout = NSTextField(labelWithString: "")
            readout.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            readout.alignment = .right
            readout.widthAnchor.constraint(equalToConstant: 30).isActive = true
            let stack = NSStackView(views: [label, slider, readout])
            stack.orientation = .horizontal
            stack.spacing = 6
            return (stack, slider, readout)
        }
        let (sideRow, side, sideReadout) = row(String(localized: "Side"), max: 45,
                                               value: SharedPreferences.startSideAngle())
        let (heightRow, height, heightReadout) = row(String(localized: "Height"), max: 80,
                                                     value: SharedPreferences.startHeightAngle())
        sideSlider = side; sideValueLabel = sideReadout
        heightSlider = height; heightValueLabel = heightReadout
        angleResetButton = FirstMouseButton(title: String(localized: "Reset"), target: self,
                                            action: #selector(resetAngles))
        angleResetButton.controlSize = .small
        angleResetButton.bezelStyle = .inline
        anglePanel = NSStackView(views: [sideRow, heightRow, angleResetButton])
        anglePanel.orientation = .vertical
        anglePanel.alignment = .leading
        anglePanel.spacing = 6
        anglePanel.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        anglePanel.wantsLayer = true
        anglePanel.layer?.cornerRadius = 12
        anglePanel.translatesAutoresizingMaskIntoConstraints = false
        anglePanel.isHidden = true
        updateAngleReadouts()
    }

    @objc private func toggleAnglePanel() {
        anglePanel.isHidden.toggle()
        let label = anglePanel.isHidden
            ? String(localized: "Show view angles")
            : String(localized: "Hide view angles")
        angleButton.image = symbolImage(anglePanel.isHidden ? "camera" : "camera.fill",
                                        accessibilityDescription: label)
        angleButton.setAccessibilityLabel(label)
        angleButton.toolTip = label
    }

    /// Saves the angles for every file opened after, and moves the camera now.
    @objc private func angleChanged() {
        let side = sideSlider.doubleValue.rounded()
        let height = heightSlider.doubleValue.rounded()
        SharedPreferences.viewStore.set(side, forKey: SharedPreferences.startSideAngleKey)
        SharedPreferences.viewStore.set(height, forKey: SharedPreferences.startHeightAngleKey)
        updateAngleReadouts()
        if let camera = sceneView.pointOfView {
            SceneBuilder.setViewAngles(side: side, height: height, camera: camera)
        }
    }

    @objc private func resetAngles() {
        sideSlider.doubleValue = SharedPreferences.defaultStartSideAngle
        heightSlider.doubleValue = SharedPreferences.defaultStartHeightAngle
        angleChanged()
    }

    private func updateAngleReadouts() {
        sideValueLabel.stringValue = "\(Int(sideSlider.doubleValue.rounded()))°"
        heightValueLabel.stringValue = "\(Int(heightSlider.doubleValue.rounded()))°"
    }

    @objc private func toggleInfo() {
        // For this preview only, like pausing the spin. Quick Look's sandbox lets the
        // extension read the shared settings but not write them, so the app owns the
        // setting and the next file opens with whatever it says.
        showModelInfo.toggle()
        applyInfoVisibility()
    }

    private func applyInfoVisibility() {
        infoContainer.isHidden = !showModelInfo
        let label = showModelInfo
            ? String(localized: "Hide model info")
            : String(localized: "Show model info")
        infoButton.image = symbolImage(
            showModelInfo ? "info.circle.fill" : "info.circle",
            accessibilityDescription: label)
        infoButton.setAccessibilityLabel(label)
        infoButton.toolTip = label
    }

    @objc private func toggleInfoExpanded() {
        isInfoExpanded.toggle()
        applyInfoExpansionState()
        let foreground = styleOverlays(for: currentAppearance)
        updateInfoText(foreground: foreground)
        updateInfoPreferredMaxWidth()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.allowsImplicitAnimation = true
            self.view.layoutSubtreeIfNeeded()
        }
    }

    private func applyInfoExpansionState() {
        if isInfoExpanded {
            infoLabel.usesSingleLineMode = false
            infoLabel.cell?.wraps = true
            infoLabel.maximumNumberOfLines = 0
            infoLabel.lineBreakMode = .byWordWrapping
            infoContainer.layer?.cornerRadius = 10
        } else {
            infoLabel.usesSingleLineMode = true
            infoLabel.cell?.wraps = false
            infoLabel.maximumNumberOfLines = 1
            infoLabel.lineBreakMode = .byTruncatingTail
            infoContainer.layer?.cornerRadius = 16
        }
        let label = isInfoExpanded ? String(localized: "Collapse info") : String(localized: "Show full info")
        infoExpandButton.image = NSImage(
            systemSymbolName: isInfoExpanded ? "chevron.down" : "chevron.up",
            accessibilityDescription: label)
        infoExpandButton.setAccessibilityLabel(label)
        infoExpandButton.toolTip = label
    }

    @objc private func layerSliderMoved() {
        showLayer(Int(layerSlider.doubleValue.rounded()))
    }

    private func showLayer(_ index: Int) {
        guard let toolpath, !toolpath.layers.isEmpty else { return }
        let index = min(max(index, 0), toolpath.layers.count - 1)
        toolpathModel?.show(throughLayer: index)
        layerLabel.stringValue = "\(index + 1)/\(toolpath.layers.count)\n"
            + String(format: "%.2f mm", toolpath.layers[index].z)
    }

    /// Shows or hides the layer slider: only a G-code file with more than one layer has one.
    private func setLayerControl(for toolpath: GCodeToolpath?, model: ToolpathGeometry.Model?) {
        self.toolpath = toolpath
        toolpathModel = model
        let layers = toolpath?.layers.count ?? 0
        let shown = model != nil && layers > 1
        layerControl.isHidden = !shown
        infoClearOfLayers.isActive = shown
        guard shown else { return }
        layerSlider.minValue = 0
        layerSlider.maxValue = Double(layers - 1)
        layerSlider.doubleValue = Double(layers - 1)
        showLayer(layers - 1)
    }

    @objc private func previousPlate() { stepPlate(-1) }
    @objc private func nextPlate() { stepPlate(1) }

    /// Page to the next plate that actually holds geometry, wrapping at the ends. Plates the
    /// slicer left empty stay in the numbering but are skipped over.
    private func stepPlate(_ delta: Int) {
        if let sliced {
            stepSlicedPlate(delta, in: sliced)
            return
        }
        guard let result, let current = targetPlate ?? result.plateIndex,
              let next = Self.plate(after: current, step: delta, in: result) else { return }
        pagingDirection = delta
        targetPlate = next
        plateLabel.stringValue = plateLabelText(result, index: next)
        showTargetPlate(from: result)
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
    private func prefetchNextPlate() {
        guard let result, let package = result.package, let current = result.plateIndex,
              let next = Self.plate(after: current, step: pagingDirection, in: result),
              !result.plates[next].isLoaded else { return }
        package.prefetchPlate(next)
    }

    /// Show `targetPlate`, first parsing its model files off the main thread if they aren't
    /// loaded — a big plate takes seconds. Clicks that land mid-load only move the target;
    /// whichever plate it ends on is loaded next and shown.
    private func showTargetPlate(from base: ParseResult) {
        guard !isLoadingPlate, let target = targetPlate else { return }
        if base.plates[target].isLoaded, let updated = base.showingPlate(target) {
            targetPlate = nil
            result = updated
            render(updated, animated: false)
            prefetchNextPlate()
            return
        }

        isLoadingPlate = true
        setViewportLoading(true)
        let generation = fileGeneration
        plateLoadQueue.async { [weak self] in
            let loaded = try? base.loadingPlate(target)
            DispatchQueue.main.async {
                guard let self, generation == self.fileGeneration else { return }
                self.isLoadingPlate = false
                self.setViewportLoading(false)
                if let loaded {
                    self.showTargetPlate(from: loaded)
                } else if let result = self.result {
                    // Stay on the plate already on screen.
                    self.targetPlate = nil
                    self.plateLabel.stringValue = self.plateLabelText(result)
                }
            }
        }
    }

    /// Page a sliced package to its next print, wrapping at the ends.
    private func stepSlicedPlate(_ delta: Int, in sliced: ThreeMFParser.SlicedPackage) {
        let count = sliced.plates.count
        guard count > 1 else { return }
        pagingDirection = delta
        let next = ((targetPlate ?? sliced.index) + delta + count) % count
        targetPlate = next
        plateLabel.stringValue = plateLabelText(sliced, index: next)
        showTargetSlicedPlate()
    }

    /// Parse the print on `targetPlate` off the main thread and show it. As with a project's
    /// plates, clicks that land mid-load only move the target.
    private func showTargetSlicedPlate() {
        guard !isLoadingPlate, let sliced, let target = targetPlate else { return }
        guard target != sliced.index else {
            targetPlate = nil
            plateLabel.stringValue = plateLabelText(sliced)
            return
        }

        isLoadingPlate = true
        setViewportLoading(true)
        let generation = fileGeneration
        let step = pagingDirection
        plateLoadQueue.async { [weak self] in
            // A plate whose print can't be drawn is passed over for the next one that way.
            let found = sliced.toolpath(at: target, stepping: step,
                                        segmentLimit: GCodeParser.previewSegmentLimit)
            DispatchQueue.main.async {
                guard let self, generation == self.fileGeneration else { return }
                self.isLoadingPlate = false
                self.setViewportLoading(false)
                guard let found else {
                    self.targetPlate = nil
                    self.plateLabel.stringValue = self.plateLabelText(sliced)
                    return
                }
                let movedOn = self.targetPlate != target
                if !movedOn { self.targetPlate = nil }
                self.sliced?.index = found.index
                self.render(found.path)
                if movedOn { self.showTargetSlicedPlate() }
            }
        }
    }

    private var currentAppearance: SceneBuilder.Appearance {
        let name = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return name == .darkAqua ? .dark : .light
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        fileGeneration += 1
        targetPlate = nil
        isLoadingPlate = false
        sliced = nil
        isSpinning = SharedPreferences.autoRotateByDefault()
        applySpinState()
        showModelInfo = SharedPreferences.showModelInfo()
        applyInfoVisibility()
        setViewportLoading(false)
        isInfoExpanded = false
        applyInfoExpansionState()
        do {
            if GCodeParser.isGCode(url) {
                let path = try GCodeParser.parse(fileAt: url, segmentLimit: GCodeParser.previewSegmentLimit)
                guard path.segmentCount > 0 else { throw GCodeParser.ParseError.nothingPrinted }
                result = nil
                render(path)
                handler(nil)
                return
            }
            let result: ParseResult
            do {
                result = try ThreeMFParser.parse(fileAt: url)
            } catch {
                guard let (package, path) = try ThreeMFParser.SlicedPackage.open(
                    fileAt: url, segmentLimit: GCodeParser.previewSegmentLimit) else { throw error }
                self.result = nil
                sliced = package
                render(path)
                handler(nil)
                return
            }
            if result.items.isEmpty, let (package, path) = try ThreeMFParser.SlicedPackage.open(
                fileAt: url, segmentLimit: GCodeParser.previewSegmentLimit) {
                self.result = nil
                sliced = package
                render(path)
                handler(nil)
                return
            }
            self.result = result
            pagingDirection = 1
            render(result, animated: true)
            handler(nil)
            prefetchNextPlate()
        } catch {
            handler(error)
        }
    }

    private func setViewportLoading(_ loading: Bool) {
        viewportSpinner.isHidden = !loading
        if loading {
            plateSpinner.startAnimation(nil)
        } else {
            plateSpinner.stopAnimation(nil)
        }
    }

    /// Colours the overlays for the current appearance, and returns the text colour.
    private func styleOverlays(for appearance: SceneBuilder.Appearance) -> NSColor {
        let foreground = appearance == .dark
            ? NSColor(white: 0.8, alpha: 1.0)
            : NSColor(white: 0.2, alpha: 1.0)
        infoLabel.textColor = foreground
        plateLabel.textColor = foreground
        let overlayBackground = appearance == .dark
            ? NSColor(white: 0, alpha: 0.5)
            : NSColor(white: 1, alpha: 0.6)
        infoContainer.layer?.backgroundColor = overlayBackground.cgColor
        plateControl.layer?.backgroundColor = overlayBackground.cgColor
        viewControl.layer?.backgroundColor = overlayBackground.cgColor
        anglePanel.layer?.backgroundColor = overlayBackground.cgColor
        for label in angleLabels { label.textColor = foreground }
        sideValueLabel.textColor = foreground
        heightValueLabel.textColor = foreground
        angleResetButton.contentTintColor = foreground
        tumbleButton.contentTintColor = foreground
        angleButton.contentTintColor = foreground
        viewportSpinner.layer?.backgroundColor = overlayBackground.cgColor
        layerControl.layer?.backgroundColor = overlayBackground.cgColor
        layerLabel.textColor = foreground
        spinButton.contentTintColor = foreground
        infoButton.contentTintColor = foreground
        infoExpandButton.contentTintColor = foreground
        return foreground
    }

    private func updateInfoText(foreground: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: infoLabel.font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: foreground,
        ]
        let groups: [[String]]
        if let result {
            groups = infoGroups(result)
        } else if let path = lastGCodePath {
            groups = infoGroups(path, omissions: lastGCodeOmissions)
        } else {
            return
        }
        let nonEmpty = groups.filter { !$0.isEmpty }

        if isInfoExpanded {
            let body = nonEmpty.map { $0.joined(separator: Self.infoSeparator) }.joined(separator: "\n")
            let text = NSMutableAttributedString(string: body, attributes: attributes)
            if let result {
                appendFilamentBreakdown(result, to: text, attributes: attributes, foreground: foreground)
            }
            infoLabel.attributedStringValue = text
        } else {
            let width = availableInfoTextWidth
            lastFittedInfoWidth = width
            let line = fittedLine(nonEmpty.flatMap { $0 }, width: width, attributes: attributes)
            infoLabel.attributedStringValue = NSAttributedString(string: line, attributes: attributes)
        }
        infoLabel.invalidateIntrinsicContentSize()
    }

    /// As many whole items as fit in `width`, joined by the separator. Never ends on a
    /// separator or cuts an item in half; only a single item too long on its own is left to
    /// the label's tail truncation.
    private func fittedLine(_ items: [String], width: CGFloat,
                            attributes: [NSAttributedString.Key: Any]) -> String {
        var line = ""
        for item in items {
            let candidate = line.isEmpty ? item : line + Self.infoSeparator + item
            if ceil((candidate as NSString).size(withAttributes: attributes).width) <= width {
                line = candidate
            } else {
                break
            }
        }
        return line.isEmpty ? (items.first ?? "") : line
    }

    /// A print: a G-code file, which has no plates to page through, or one plate of a
    /// sliced package.
    private func render(_ path: GCodeToolpath) {
        let appearance = currentAppearance
        let foreground = styleOverlays(for: appearance)
        plateControl.isHidden = (sliced?.plates.count ?? 0) < 2
        layersAtTop.isActive = plateControl.isHidden
        layersUnderPlates.isActive = !plateControl.isHidden
        if let sliced {
            plateLabel.stringValue = plateLabelText(sliced, index: targetPlate)
        }

        let (scene, model) = SceneBuilder.buildToolpathScene(from: path, appearance: appearance)
        lastGCodePath = path
        lastGCodeOmissions = model?.plan.omissions ?? []
        updateInfoText(foreground: foreground)
        setLayerControl(for: path, model: model)
        updateInfoPreferredMaxWidth()
        SceneBuilder.setSpinning(isSpinning, in: scene)
        sceneView.scene = scene
        // Same first-frame settle as a 3MF's first render.
        scene.isPaused = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.sceneView.scene?.isPaused = false
        }
    }

    private func render(_ result: ParseResult, animated: Bool) {
        let appearance = currentAppearance
        // Text first. It costs nothing to set, and paging should feel immediate even
        // though rebuilding the geometry behind it does not.
        let foreground = styleOverlays(for: appearance)
        lastGCodePath = nil
        lastGCodeOmissions = []
        updateInfoText(foreground: foreground)

        setLayerControl(for: nil, model: nil)
        updateInfoPreferredMaxWidth()

        // Only worth showing when there is somewhere to page to.
        let populated = result.plates.filter { $0.hasGeometry }.count
        plateControl.isHidden = populated < 2
        plateLabel.stringValue = plateLabelText(result)

        let rebuild = { [weak self] in
            guard let self else { return }
            let scene = SceneBuilder.buildScene(from: result.items, appearance: appearance,
                                                bedSize: result.printSettings?.bedSize)
            SceneBuilder.setSpinning(self.isSpinning, in: scene)
            self.sceneView.scene = scene
            if animated {
                // Hold the spin still briefly so the first-frame geometry upload doesn't
                // surface as a jump in the rotation.
                scene.isPaused = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.sceneView.scene?.isPaused = false
                }
            }
        }

        if animated {
            // First render of the file: stay synchronous so the preview is complete by the
            // time preparePreviewOfFile's completion handler reports success.
            rebuild()
        } else {
            // Paging: yield once so the new label paints before the rebuild blocks main.
            DispatchQueue.main.async(execute: rebuild)
        }
    }

    private func plateLabelText(_ result: ParseResult, index: Int? = nil) -> String {
        guard let index = index ?? result.plateIndex else { return "" }
        let width = view.bounds.width
        if width > 0 && width < 340 {
            return "\(index + 1)/\(result.plateCount)"
        }
        let counter = String(localized: "Plate \(index + 1)/\(result.plateCount)")
        if let name = result.plates[index].name, !name.isEmpty {
            return "\(counter) · \(name)"
        }
        return counter
    }

    /// A sliced package's plates keep the slicer's numbers, so one it left unsliced shows as
    /// a gap, the way an empty plate does in a project.
    private func plateLabelText(_ sliced: ThreeMFParser.SlicedPackage, index: Int? = nil) -> String {
        let number = sliced.plates[index ?? sliced.index]
        let total = sliced.plates.last ?? number
        let width = view.bounds.width
        if width > 0 && width < 340 {
            return "\(number)/\(total)"
        }
        return String(localized: "Plate \(number)/\(total)")
    }

    /// A line of colour-swatched weights for a multi-filament plate, under the full info.
    private func appendFilamentBreakdown(_ result: ParseResult, to text: NSMutableAttributedString,
                                         attributes: [NSAttributedString.Key: Any], foreground: NSColor) {
        let breakdown = result.sliceEstimate?.filamentBreakdown ?? []
        for (index, filament) in breakdown.enumerated() {
            text.append(NSAttributedString(string: index == 0 ? "\n" : "   ", attributes: attributes))
            let swatch = NSTextAttachment()
            swatch.image = swatchImage(filament.color, outline: foreground)
            swatch.bounds = NSRect(x: 0, y: -1, width: 9, height: 9)
            text.append(NSAttributedString(attachment: swatch))
            text.append(NSAttributedString(string: " " + filament.label, attributes: attributes))
        }
    }

    /// A filled dot in the filament's colour, outlined so white filament still shows against
    /// a light overlay. An unknown colour is drawn hollow.
    private func swatchImage(_ color: SIMD4<Float>?, outline: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 9, height: 9), flipped: false) { rect in
            let dot = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            if let color {
                NSColor(srgbRed: CGFloat(color.x), green: CGFloat(color.y),
                        blue: CGFloat(color.z), alpha: 1).setFill()
                dot.fill()
            }
            outline.withAlphaComponent(0.6).setStroke()
            dot.lineWidth = 1
            dot.stroke()
            return true
        }
    }

    /// Info in order of importance: what printing it takes, then the model's shape, then
    /// who made it. Each group is a line when expanded; collapsed, they run together.
    private func infoGroups(_ result: ParseResult) -> [[String]] {
        let printGroup = (result.sliceEstimate?.summary ?? [])
            + (result.printSettings?.prioritizedSummary ?? [])

        var geometryGroup: [String] = []
        if let dims = result.dimensions {
            geometryGroup.append("\(formatDim(dims.x)) x \(formatDim(dims.y)) x \(formatDim(dims.z)) mm")
        }
        // One plural-aware string, so languages with more than two forms (Russian) get theirs.
        geometryGroup.append(String(localized: "\(result.objectCount) objects"))
        let triangleCount = formatNumber(result.totalTriangles)
        geometryGroup.append(String(localized: "\(triangleCount) triangles"))

        var attributionGroup: [String] = []
        if let title = result.metadata.title {
            attributionGroup.append(title)
        }
        if let designer = result.metadata.designer {
            attributionGroup.append(String(localized: "by \(designer)"))
        }

        return [printGroup, geometryGroup, attributionGroup]
    }

    /// A G-code file's info: the print first, then the toolpath and how it was drawn.
    private func infoGroups(_ path: GCodeToolpath, omissions: [String]) -> [[String]] {
        let printGroup = (path.estimate?.summary ?? [])
            + (path.printSettings?.prioritizedSummary ?? [])

        var toolpathGroup: [String] = []
        toolpathGroup.append(String(localized: "\(path.layers.count) layers"))
        if let (lower, upper) = path.bounds {
            let size = upper - lower
            toolpathGroup.append("\(formatDim(size.x)) x \(formatDim(size.y)) x \(formatDim(upper.z)) mm")
        }
        if let slicer = path.slicer { toolpathGroup.append(slicer) }
        if !omissions.isEmpty {
            let list = omissions.joined(separator: ", ")
            toolpathGroup.append(String(localized: "simplified: \(list)"))
        }

        return [printGroup, toolpathGroup]
    }

    private func formatNumber(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    private func formatDim(_ v: Float) -> String {
        if v >= 100 { return String(format: "%.0f", v) }
        return String(format: "%.1f", v)
    }
}

/// A button that responds to the click that also activates its window.
///
/// `acceptsFirstMouse` is false by default, which is right for a normal app — you do not
/// want a stray click on a background window pressing a button. It is wrong here: the Quick
/// Look panel is frequently not the key window, so the first click on the plate control was
/// being spent activating it instead. Pressing again then read as a double-click, which
/// Quick Look handles by opening the file.
final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The same for the layer slider, so the first drag in an inactive panel moves it.
/// Scrolling over it steps a layer at a time, for finer control than dragging over a
/// print of hundreds of layers.
final class FirstMouseSlider: NSSlider {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Scroll not yet amounting to a whole step.
    private var pendingSteps: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        // A mouse wheel moves in lines, a trackpad in points; a few points a layer keeps
        // a swipe from flying past the one wanted.
        pendingSteps += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 4 : event.scrollingDeltaY
        let steps = pendingSteps.rounded(.towardZero)
        guard steps != 0 else { return }
        pendingSteps -= steps
        let value = min(max(doubleValue + Double(steps), minValue), maxValue)
        guard value != doubleValue else { return }
        doubleValue = value
        sendAction(action, to: target)
    }
}

/// An `SCNView` that adds scroll-wheel zoom on top of SceneKit's built-in camera control.
/// The default controller handles orbit (drag) and trackpad pinch, but ignores the scroll
/// wheel — this dollies the camera toward/away from its target so mouse users can zoom too.
final class ZoomableSCNView: SCNView {

    /// The initial framing distance, captured on first scroll, used to bound zoom range.
    private var baselineDistance: CGFloat?

    /// Left/right arrow, as -1/+1.
    ///
    /// Confirmed dead inside Quick Look and kept anyway, because this class is compiled
    /// into the host app too, where the keys do work. The extension is a remote view
    /// service: its view is hosted in the Quick Look panel's process, so nothing here can
    /// become first responder of that window, and the panel claims the arrows for stepping
    /// through the Finder selection regardless. The on-screen control is what has to work
    /// in both places.
    var onHorizontalArrow: ((Int) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    /// Same reasoning as `FirstMouseButton`: without this the first drag in an inactive
    /// Quick Look panel is spent activating it rather than orbiting the model.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
