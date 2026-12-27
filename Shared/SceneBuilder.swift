import SceneKit
import simd

final class SceneBuilder {

    enum Appearance {
        case light
        case dark
    }

    static let turntableNodeName = "turntable"

    /// Stops or restarts the auto-rotation. Pausing the turntable node rather than the whole
    /// scene freezes it at its current angle and leaves everything else (the camera
    /// controller's inertia, the first-frame settle that pauses the scene) independent.
    static func setSpinning(_ spinning: Bool, in scene: SCNScene) {
        scene.rootNode.childNode(withName: turntableNodeName, recursively: false)?.isPaused = !spinning
    }

    static let cameraNodeName = "camera"
    private static let tumbleActionKey = "tumble"

    /// Starts or stops the tumble on a scene already on show. Stopping it eases the model
    /// back upright, so the plain spin carries on from a level view.
    static func setTumble(_ tumble: Bool, in scene: SCNScene) {
        guard let tiltNode = scene.rootNode.childNode(withName: turntableNodeName, recursively: false)
        else { return }
        if tumble {
            if tiltNode.action(forKey: tumbleActionKey) == nil {
                tiltNode.runAction(tumbleAction, forKey: tumbleActionKey)
            }
        } else {
            tiltNode.removeAction(forKey: tumbleActionKey)
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.4
            tiltNode.simdOrientation = simd_quatf(angle: 0, axis: SIMD3(1, 0, 0))
            SCNTransaction.commit()
        }
    }

    /// One full front-up turn about the side (X) axis, at the spin's speed.
    private static var tumbleAction: SCNAction {
        .repeatForever(SCNAction.rotateBy(x: -.pi * 2, y: 0, z: 0, duration: 12))
    }

    /// Moves a camera to the given angles round the origin, keeping its distance. Pass the
    /// view's point of view, since orbiting by hand can swap in a camera of SceneKit's own.
    static func setViewAngles(side: Double, height: Double, camera cameraNode: SCNNode) {
        let radius = Double(simd_length(cameraNode.simdWorldPosition))
        cameraNode.position = cameraPosition(radius: radius, side: side, height: height)
        cameraNode.look(at: SCNVector3Zero)
    }

    /// A camera position `radius` from the origin, `side` degrees round from the front and
    /// `height` degrees up.
    static func cameraPosition(radius: Double, side: Double, height: Double) -> SCNVector3 {
        let s = side * .pi / 180
        let h = height * .pi / 180
        return SCNVector3(
            CGFloat(radius * cos(h) * sin(s)),
            CGFloat(radius * sin(h)),
            CGFloat(radius * cos(h) * cos(s))
        )
    }

    static func buildScene(
        from items: [BuildItem],
        appearance: Appearance = .light,
        showBuildPlate: Bool = true,
        bedSize: SIMD2<Float>? = nil
    ) -> SCNScene {
        // Container holds all build items so we can center and rotate them together
        let containerNode = SCNNode()
        for item in items {
            let geometry = buildGeometry(from: item.mesh)
            let node = SCNNode(geometry: geometry)
            node.simdTransform = zUpToYUp * item.transform
            containerNode.addChildNode(node)
        }
        return stage(containerNode, appearance: appearance, showBuildPlate: showBuildPlate, bedSize: bedSize)
    }

    /// The largest single part's biggest dimension, measured in the container's space.
    static func largestPartExtent(in containerNode: SCNNode, fallback: Float) -> Float {
        var largest: Float = 0
        for node in containerNode.childNodes {
            let (lo, hi) = node.boundingBox
            guard hi.x >= lo.x else { continue }
            var mn = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var mx = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            for cx in [lo.x, hi.x] { for cy in [lo.y, hi.y] { for cz in [lo.z, hi.z] {
                let p = node.simdTransform * SIMD4<Float>(Float(cx), Float(cy), Float(cz), 1)
                mn = simd_min(mn, SIMD3(p.x, p.y, p.z))
                mx = simd_max(mx, SIMD3(p.x, p.y, p.z))
            } } }
            let e = mx - mn
            largest = max(largest, e.x, e.y, e.z)
        }
        return largest > 0 ? min(largest, fallback) : fallback
    }

    /// 3MF and G-code are Z-up; SceneKit is Y-up. Rotating -90° about X lays the build plate
    /// flat in the XZ plane, with the print height running up the screen.
    static let zUpToYUp = simd_float4x4(simd_quatf(angle: -.pi / 2, axis: SIMD3(1, 0, 0)))

    /// Puts a model on the turntable: centred, spinning, over the bed, framed and lit.
    static func stage(
        _ containerNode: SCNNode,
        appearance: Appearance,
        showBuildPlate: Bool,
        bedSize: SIMD2<Float>?
    ) -> SCNScene {
        let scene = SCNScene()

        let isDark = appearance == .dark
        // Light grey rather than white in light mode: white and pale filaments are common,
        // and on a white background they all but disappear.
        scene.background.contents = isDark
            ? NSColor(white: 0.15, alpha: 1.0)
            : NSColor(white: 0.88, alpha: 1.0)

        // Compute bounding box of the whole assembly, then re-center at the origin
        let (bbMin, bbMax) = containerNode.boundingBox
        let center = SCNVector3(
            (bbMin.x + bbMax.x) / 2,
            (bbMin.y + bbMax.y) / 2,
            (bbMin.z + bbMax.z) / 2
        )
        containerNode.position = SCNVector3(-center.x, -center.y, -center.z)

        // Pivot node sits at origin so rotation spins the model around its center
        let pivotNode = SCNNode()
        pivotNode.addChildNode(containerNode)

        // Tilt node carries the optional tumble. It holds the turntable name, so pausing
        // it pauses both the spin and the tumble.
        let tiltNode = SCNNode()
        tiltNode.name = turntableNodeName
        tiltNode.addChildNode(pivotNode)
        scene.rootNode.addChildNode(tiltNode)

        // Continuous rotation around the vertical (Y) axis
        let spin = SCNAction.repeatForever(
            SCNAction.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 12)
        )
        pivotNode.runAction(spin)

        // Optional tumble: continuous pitch around the side (X) axis, same speed
        if SharedPreferences.tumble() {
            tiltNode.runAction(tumbleAction, forKey: tumbleActionKey)
        }

        let extents = SCNVector3(
            bbMax.x - bbMin.x,
            bbMax.y - bbMin.y,
            bbMax.z - bbMin.z
        )
        let maxExtent = max(extents.x, extents.y, extents.z)

        // Build-plate grid — a child of the pivot, so it turns with the model and the
        // whole thing reads as one object on a turntable rather than the model sliding
        // over a fixed floor. Centred on the pivot, so it spins in place.
        // Skipped for thumbnails, where the grid would just be noise at icon size.
        var plateWidth: Float = 0
        var plateDepth: Float = 0
        if showBuildPlate {
            // Prefer the printer's real printable area, which the slicer records in the
            // project: it shows the model at true scale against the bed it was sliced for,
            // so a keychain on a 256 mm plate reads as small. Files without it (plain 3MF,
            // no slicer profile) fall back to a generic grid sized to the model itself.
            if let bedSize, bedSize.x > 0, bedSize.y > 0 {
                plateWidth = bedSize.x
                plateDepth = bedSize.y
            } else {
                let footprintMax = max(Float(extents.x), Float(extents.z))
                plateWidth = max(ceil(footprintMax * 1.5 / 50) * 50, 100)
                plateDepth = plateWidth
            }
            let gridNode = buildBuildPlate(width: plateWidth, depth: plateDepth, appearance: appearance)
            gridNode.position = SCNVector3(0, -extents.y / 2, 0)
            pivotNode.addChildNode(gridNode)
        }

        // Camera (frame the larger of model or plate)
        let camera = SCNCamera()
        camera.automaticallyAdjustsZRange = true
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        // Frame the model, letting the plate pull the camera back only so far. A full bed is
        // often far bigger than the print, and framing the whole thing would shrink the model
        // to a speck; past this cap the bed simply runs off the edges of the view.
        let plateExtent = max(plateWidth, plateDepth) * 0.5
        // Parts spread across the plate add only 40 percent of their spread beyond the
        // largest part, so a layout of a few small parts doesn't push the camera far back.
        let largestPart = largestPartExtent(in: containerNode, fallback: Float(maxExtent))
        let frameExtent = largestPart + 0.4 * max(0, Float(maxExtent) - largestPart)
        let viewExtent = max(frameExtent, min(plateExtent, frameExtent * 1.5))
        let distance = CGFloat(viewExtent) * 1.8
        // Start view from the side and height settings, about 20 percent closer than the
        // original (0.5, 0.5, 1) times the framing distance, so the model fills more of it.
        cameraNode.name = cameraNodeName
        cameraNode.position = cameraPosition(
            radius: Double(distance) * 1.5.squareRoot() * 0.81,
            side: SharedPreferences.startSideAngle(),
            height: SharedPreferences.startHeightAngle()
        )
        cameraNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(cameraNode)

        // Key light
        let keyLight = SCNLight()
        keyLight.type = .directional
        keyLight.intensity = isDark ? 600 : 800
        keyLight.color = NSColor.white
        let keyNode = SCNNode()
        keyNode.light = keyLight
        keyNode.position = SCNVector3(distance, distance * 1.5, distance)
        keyNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(keyNode)

        // Fill light
        let fillLight = SCNLight()
        fillLight.type = .directional
        fillLight.intensity = isDark ? 300 : 400
        fillLight.color = NSColor.white
        let fillNode = SCNNode()
        fillNode.light = fillLight
        fillNode.position = SCNVector3(-distance, distance * 0.5, -distance * 0.5)
        fillNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(fillNode)

        // Ambient light
        let ambientLight = SCNLight()
        ambientLight.type = .ambient
        ambientLight.intensity = isDark ? 200 : 300
        ambientLight.color = NSColor(white: isDark ? 0.6 : 0.8, alpha: 1.0)
        let ambientNode = SCNNode()
        ambientNode.light = ambientLight
        scene.rootNode.addChildNode(ambientNode)

        return scene
    }

    // MARK: - Build plate

    private static func buildBuildPlate(width: Float, depth: Float, appearance: Appearance) -> SCNNode {
        let isDark = appearance == .dark
        let halfWidth = width / 2
        let halfDepth = depth / 2
        let minorStep: Float = 10
        let majorEvery = 5  // every 5 minor steps = 50mm

        var minorVerts: [SCNVector3] = []
        var majorVerts: [SCNVector3] = []

        // Grid lines step out from the centre, so they stay aligned across the two axes even
        // when the bed is not square and its half-extent is not a whole number of steps.
        func addLines(halfExtent: Float, halfSpan: Float, alongZ: Bool) {
            for i in -Int(halfExtent / minorStep)...Int(halfExtent / minorStep) {
                let coord = Float(i) * minorStep
                let ends = alongZ
                    ? [SCNVector3(coord, 0, -halfSpan), SCNVector3(coord, 0, halfSpan)]
                    : [SCNVector3(-halfSpan, 0, coord), SCNVector3(halfSpan, 0, coord)]
                if i % majorEvery == 0 {
                    majorVerts.append(contentsOf: ends)
                } else {
                    minorVerts.append(contentsOf: ends)
                }
            }
        }
        addLines(halfExtent: halfWidth, halfSpan: halfDepth, alongZ: true)
        addLines(halfExtent: halfDepth, halfSpan: halfWidth, alongZ: false)

        // The bed's real outline. Grid lines land on multiples of 10 mm from the centre and
        // so stop short of an edge like 256 mm; without this the plate would look undersized.
        let corners = [
            SCNVector3(-halfWidth, 0, -halfDepth), SCNVector3( halfWidth, 0, -halfDepth),
            SCNVector3( halfWidth, 0,  halfDepth), SCNVector3(-halfWidth, 0,  halfDepth),
        ]
        for (i, corner) in corners.enumerated() {
            majorVerts.append(corner)
            majorVerts.append(corners[(i + 1) % corners.count])
        }

        let minorColor = isDark
            ? NSColor(white: 0.30, alpha: 1.0)
            : NSColor(white: 0.76, alpha: 1.0)
        let majorColor = isDark
            ? NSColor(white: 0.50, alpha: 1.0)
            : NSColor(white: 0.56, alpha: 1.0)

        let node = SCNNode()
        node.addChildNode(makeLineNode(vertices: minorVerts, color: minorColor))
        node.addChildNode(makeLineNode(vertices: majorVerts, color: majorColor))
        return node
    }

    private static func makeLineNode(vertices: [SCNVector3], color: NSColor) -> SCNNode {
        let source = SCNGeometrySource(vertices: vertices)
        let indices: [UInt32] = (0..<UInt32(vertices.count)).map { $0 }
        let element = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geometry = SCNGeometry(sources: [source], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = color
        material.lightingModel = .constant
        material.isDoubleSided = true
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    // MARK: - Geometry

    /// Flat-shaded geometry: each triangle gets its own three vertices, so its face normal
    /// isn't averaged with its neighbours'.
    ///
    /// Written straight into the buffers SceneKit keeps, as 32-bit floats, with no arrays in
    /// between. A 3.8M-triangle plate went through `SCNVector3` arrays (three 8-byte
    /// components each), then copies of them, peaking over 700 MB.
    static func buildGeometry(from mesh: MeshData) -> SCNGeometry {
        let vertices = mesh.vertices
        let triangles = mesh.triangles
        let triangleColors = mesh.triangleColors
        let paints = triangleColors == nil ? mesh.paintedColors : nil
        let paintPalette = mesh.paintColors.map(linearComponents)

        let positions = UnsafeMutablePointer<Float>.allocate(capacity: triangles.count * 9)
        let normals = UnsafeMutablePointer<Float>.allocate(capacity: triangles.count * 9)
        let colors = triangleColors != nil || paints != nil
            ? UnsafeMutablePointer<Float>.allocate(capacity: triangles.count * 12) : nil

        // Painted meshes run to millions of triangles in a handful of colours, so the
        // conversion to linear is redone only when the colour changes.
        var lastColor = SIMD4<Float>(repeating: .nan), lastLinear = lastColor
        func linear(_ color: SIMD4<Float>) -> SIMD4<Float> {
            if color != lastColor {
                lastColor = color
                lastLinear = linearComponents(color)
            }
            return lastLinear
        }

        var kept = 0
        for (i, tri) in triangles.enumerated() {
            let i0 = Int(tri.0), i1 = Int(tri.1), i2 = Int(tri.2)
            // Skip triangles that reference vertices outside the mesh — a malformed
            // .3mf would otherwise crash with an out-of-bounds access.
            guard i0 < vertices.count, i1 < vertices.count, i2 < vertices.count else { continue }
            let v0 = vertices[i0], v1 = vertices[i1], v2 = vertices[i2]

            // Compute face normal (CCW winding)
            let normal = simd_normalize(simd_cross(v1 - v0, v2 - v0))

            // Written at the running count, not i, so skipped triangles leave no gaps.
            let p = positions + kept * 9, n = normals + kept * 9
            write3(p, v0); write3(p + 3, v1); write3(p + 6, v2)
            write3(n, normal); write3(n + 3, normal); write3(n + 6, normal)
            if let colors {
                let c = colors + kept * 12
                if let (c0, c1, c2) = triangleColors?[i] {
                    write4(c, linear(c0)); write4(c + 4, linear(c1)); write4(c + 8, linear(c2))
                } else if let paints {
                    let slot = Int(paints[i])
                    let color = paintPalette[slot < paintPalette.count ? slot : 0]
                    write4(c, color); write4(c + 4, color); write4(c + 8, color)
                }
            }
            kept += 1
        }

        let vertexCount = kept * 3
        func source(_ buffer: UnsafeMutablePointer<Float>, _ semantic: SCNGeometrySource.Semantic,
                    components: Int) -> SCNGeometrySource {
            // Handed over without a copy; SceneKit frees it with the geometry.
            let data = Data(bytesNoCopy: buffer, count: vertexCount * components * 4,
                            deallocator: .custom { pointer, _ in pointer.deallocate() })
            return SCNGeometrySource(
                data: data, semantic: semantic, vectorCount: vertexCount,
                usesFloatComponents: true, componentsPerVector: components,
                bytesPerComponent: 4, dataOffset: 0, dataStride: components * 4
            )
        }
        var sources = [source(positions, .vertex, components: 3), source(normals, .normal, components: 3)]
        if let colors {
            sources.append(source(colors, .color, components: 4))
        }

        // Every triangle has vertices of its own, so the indices just count up. 16 bits
        // are enough for most meshes and halve the index buffer.
        let bytesPerIndex = vertexCount <= Int(UInt16.max) + 1 ? 2 : 4
        var indexData = Data(count: vertexCount * bytesPerIndex)
        indexData.withUnsafeMutableBytes { raw in
            if bytesPerIndex == 2 {
                let indices = raw.bindMemory(to: UInt16.self)
                for i in 0..<vertexCount { indices[i] = UInt16(i) }
            } else {
                let indices = raw.bindMemory(to: UInt32.self)
                for i in 0..<vertexCount { indices[i] = UInt32(i) }
            }
        }
        let element = SCNGeometryElement(
            data: indexData, primitiveType: .triangles, primitiveCount: kept, bytesPerIndex: bytesPerIndex
        )

        let geometry = SCNGeometry(sources: sources, elements: [element])

        let material = SCNMaterial()
        if colors != nil {
            material.diffuse.contents = NSColor.white
        } else if let color = mesh.uniformColor {
            material.diffuse.contents = materialColor(color)
        } else {
            material.diffuse.contents = NSColor(white: 0.75, alpha: 1.0)
        }
        material.specular.contents = NSColor.white
        material.shininess = 25
        material.lightingModel = .phong
        material.isDoubleSided = true
        geometry.materials = [material]

        return geometry
    }

    @inline(__always)
    private static func write3(_ p: UnsafeMutablePointer<Float>, _ v: SIMD3<Float>) {
        p[0] = v.x; p[1] = v.y; p[2] = v.z
    }

    @inline(__always)
    private static func write4(_ p: UnsafeMutablePointer<Float>, _ v: SIMD4<Float>) {
        p[0] = v.x; p[1] = v.y; p[2] = v.z; p[3] = v.w
    }

    /// Colours in a 3MF are sRGB. SceneKit converts a material's `NSColor` to its linear
    /// working space itself, but takes vertex colours as already linear, so those are
    /// converted here; left alone they render washed out.
    static func linearComponents(_ color: SIMD4<Float>) -> SIMD4<Float> {
        func channel(_ c: Float) -> Float {
            c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
        }
        return SIMD4(channel(color.x), channel(color.y), channel(color.z), color.w)
    }

    /// A whole-mesh colour as a material colour; renders as the same values do as
    /// vertex colours.
    static func materialColor(_ color: SIMD4<Float>) -> NSColor {
        NSColor(srgbRed: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: CGFloat(color.w))
    }
}
