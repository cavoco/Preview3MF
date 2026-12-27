import XCTest
import SceneKit
import Metal
import simd
@testable import Preview3MF

final class SceneBuilderTests: XCTestCase {

    // MARK: - Helpers

    private func makeTriangleItems() -> [BuildItem] {
        [BuildItem(
            mesh: MeshData(
                vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                triangles: [(0, 1, 2)]
            ),
            transform: matrix_identity_float4x4
        )]
    }

    private func makeCubeItems() -> [BuildItem] {
        [BuildItem(
            mesh: MeshData(
                vertices: [
                    SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0),
                    SIMD3(0, 0, 1), SIMD3(1, 0, 1), SIMD3(1, 1, 1), SIMD3(0, 1, 1),
                ],
                triangles: [
                    (0, 1, 2), (0, 2, 3),
                    (4, 6, 5), (4, 7, 6),
                    (0, 4, 5), (0, 5, 1),
                    (3, 2, 6), (3, 6, 7),
                    (0, 3, 7), (0, 7, 4),
                    (1, 5, 6), (1, 6, 2),
                ]
            ),
            transform: matrix_identity_float4x4
        )]
    }

    private func findContainerNode(in scene: SCNScene) throws -> SCNNode {
        let tiltNode = try XCTUnwrap(
            scene.rootNode.childNode(withName: SceneBuilder.turntableNodeName, recursively: false),
            "Should have a turntable node"
        )
        let pivotNode = try XCTUnwrap(tiltNode.childNodes.first, "Turntable should hold the pivot node")
        let containerNode = try XCTUnwrap(
            pivotNode.childNodes.first { !$0.childNodes.isEmpty || $0.geometry != nil },
            "Pivot should contain a container node"
        )
        return containerNode
    }

    private func findModelNode(in scene: SCNScene) throws -> SCNNode {
        let container = try findContainerNode(in: scene)
        if container.geometry != nil {
            return container
        }
        return try XCTUnwrap(
            container.childNodes.first { $0.geometry != nil },
            "Container should contain a model node with geometry"
        )
    }

    /// Extract normal vectors from a geometry's normal source as [SIMD3<Float>].
    private func extractNormals(from geometry: SCNGeometry) throws -> [SIMD3<Float>] {
        let source = try XCTUnwrap(
            geometry.sources.first { $0.semantic == .normal },
            "Geometry should have a normal source"
        )
        let stride = source.dataStride
        let offset = source.dataOffset
        let count = source.vectorCount
        let data = source.data

        return data.withUnsafeBytes { buffer in
            (0..<count).map { i in
                let base = stride * i + offset
                let x = buffer.loadUnaligned(fromByteOffset: base, as: Float.self)
                let y = buffer.loadUnaligned(fromByteOffset: base + 4, as: Float.self)
                let z = buffer.loadUnaligned(fromByteOffset: base + 8, as: Float.self)
                return SIMD3(x, y, z)
            }
        }
    }

    // MARK: - Tests

    func testSceneNodeHierarchy() throws {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())
        let modelNode = try findModelNode(in: scene)
        XCTAssertNotNil(modelNode.geometry, "Model node should have geometry")
    }

    func testCameraExists() {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())
        let cameraNodes = scene.rootNode.childNodes.filter { $0.camera != nil }
        XCTAssertEqual(cameraNodes.count, 1, "Scene should have exactly one camera")
    }

    func testSetTumbleStartsAndStopsThePitch() throws {
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        let tilt = try XCTUnwrap(
            scene.rootNode.childNode(withName: SceneBuilder.turntableNodeName, recursively: false))
        SceneBuilder.setTumble(true, in: scene)
        XCTAssertTrue(tilt.hasActions, "Tumble on runs the pitch")
        SceneBuilder.setTumble(false, in: scene)
        XCTAssertFalse(tilt.hasActions, "Tumble off stops the pitch")
        XCTAssertEqual(tilt.childNodes.first?.hasActions, true, "The spin keeps going")
    }

    func testSetViewAnglesKeepsTheDistance() throws {
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        let camera = try XCTUnwrap(
            scene.rootNode.childNode(withName: SceneBuilder.cameraNodeName, recursively: false))
        let before = simd_length(camera.simdWorldPosition)
        SceneBuilder.setViewAngles(side: 0, height: 60, camera: camera)
        XCTAssertEqual(simd_length(camera.simdWorldPosition), before, accuracy: 1e-3)
        XCTAssertEqual(camera.simdWorldPosition.x, 0, accuracy: 1e-3, "Side 0 is straight in front")
        XCTAssertEqual(camera.simdWorldPosition.y, before * sin(Float.pi / 3), accuracy: 1e-3)
    }

    func testSpreadOutPartsAddOnlyPartOfTheirSpreadToTheFraming() throws {
        // One 1 mm cube, then the same cube with a second one 10 mm along.
        let cube = makeCubeItems()[0]
        var far = cube
        far.transform = simd_float4x4(columns: (
            SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(10, 0, 0, 1)))
        let single = SceneBuilder.buildScene(from: [cube], showBuildPlate: false)
        let spread = SceneBuilder.buildScene(from: [cube, far], showBuildPlate: false)
        func cameraDistance(_ scene: SCNScene) throws -> Float {
            let camera = try XCTUnwrap(
                scene.rootNode.childNode(withName: SceneBuilder.cameraNodeName, recursively: false))
            return simd_length(camera.simdWorldPosition)
        }
        let ratio = try cameraDistance(spread) / cameraDistance(single)
        // The layout is 11 mm wide. Counting all of it would put the camera 11 times as far.
        // The largest part (1) plus 40 percent of the other 10 mm frames 5.
        XCTAssertEqual(ratio, 5, accuracy: 0.01)
    }

    func testSetSpinningPausesOnlyTheTurntable() throws {
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        let turntable = try XCTUnwrap(
            scene.rootNode.childNode(withName: SceneBuilder.turntableNodeName, recursively: false))
        XCTAssertTrue(turntable.hasActions)
        XCTAssertFalse(turntable.isPaused, "Should spin by default")

        SceneBuilder.setSpinning(false, in: scene)
        XCTAssertTrue(turntable.isPaused)
        XCTAssertFalse(scene.isPaused, "Pausing the spin must not pause the whole scene")

        SceneBuilder.setSpinning(true, in: scene)
        XCTAssertFalse(turntable.isPaused)
    }

    func testLightingSetup() {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())
        let lightNodes = scene.rootNode.childNodes.filter { $0.light != nil }
        XCTAssertEqual(lightNodes.count, 3, "Scene should have 3 lights")

        let lightTypes = lightNodes.compactMap { $0.light?.type }
        let directionalCount = lightTypes.filter { $0 == .directional }.count
        let ambientCount = lightTypes.filter { $0 == .ambient }.count
        XCTAssertEqual(directionalCount, 2, "Should have 2 directional lights")
        XCTAssertEqual(ambientCount, 1, "Should have 1 ambient light")
    }

    func testGeometryVertexCount() throws {
        let items = makeCubeItems()
        let scene = SceneBuilder.buildScene(from: items)

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let vertexSource = try XCTUnwrap(geometry.sources.first { $0.semantic == .vertex })

        // Flat shading: each triangle gets its own 3 vertices
        XCTAssertEqual(vertexSource.vectorCount, items[0].mesh.triangles.count * 3)
    }

    func testGeometryHasNormals() throws {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let normalSource = try XCTUnwrap(
            geometry.sources.first { $0.semantic == .normal },
            "Geometry should include normals"
        )
        let vertexSource = try XCTUnwrap(geometry.sources.first { $0.semantic == .vertex })
        XCTAssertEqual(normalSource.vectorCount, vertexSource.vectorCount,
                       "Should have one normal per vertex")
    }

    func testNormalValues() throws {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let normals = try extractNormals(from: geometry)

        XCTAssertEqual(normals.count, 3)
        for normal in normals {
            XCTAssertEqual(normal.x, 0, accuracy: 1e-5)
            XCTAssertEqual(normal.y, 0, accuracy: 1e-5)
            XCTAssertEqual(normal.z, 1, accuracy: 1e-5)
        }
    }

    func testNormalValuesMultipleTriangles() throws {
        let items = [BuildItem(
            mesh: MeshData(
                vertices: [
                    SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0),
                    SIMD3(0, 0, 0), SIMD3(0, 0, 1), SIMD3(1, 0, 0),
                ],
                triangles: [(0, 1, 2), (3, 4, 5)]
            ),
            transform: matrix_identity_float4x4
        )]
        let scene = SceneBuilder.buildScene(from: items)

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let normals = try extractNormals(from: geometry)

        XCTAssertEqual(normals.count, 6)

        for i in 0..<3 {
            XCTAssertEqual(normals[i].x, 0, accuracy: 1e-5)
            XCTAssertEqual(normals[i].y, 0, accuracy: 1e-5)
            XCTAssertEqual(normals[i].z, 1, accuracy: 1e-5)
        }

        for i in 3..<6 {
            XCTAssertEqual(normals[i].x, 0, accuracy: 1e-5)
            XCTAssertEqual(normals[i].y, 1, accuracy: 1e-5)
            XCTAssertEqual(normals[i].z, 0, accuracy: 1e-5)
        }
    }

    func testDegenerateTriangle() throws {
        let items = [BuildItem(
            mesh: MeshData(
                vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(2, 0, 0)],
                triangles: [(0, 1, 2)]
            ),
            transform: matrix_identity_float4x4
        )]
        let scene = SceneBuilder.buildScene(from: items)

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)

        let vertexSource = try XCTUnwrap(geometry.sources.first { $0.semantic == .vertex })
        let normalSource = try XCTUnwrap(geometry.sources.first { $0.semantic == .normal })
        XCTAssertEqual(vertexSource.vectorCount, 3)
        XCTAssertEqual(normalSource.vectorCount, 3)
    }

    func testSingleTriangleVertexCount() throws {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())
        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let vertexSource = try XCTUnwrap(geometry.sources.first { $0.semantic == .vertex })
        XCTAssertEqual(vertexSource.vectorCount, 3)
    }

    func testModelCentering() throws {
        let items = [BuildItem(
            mesh: MeshData(
                vertices: [SIMD3(2, 4, 6), SIMD3(4, 8, 12), SIMD3(6, 4, 6)],
                triangles: [(0, 1, 2)]
            ),
            transform: matrix_identity_float4x4
        )]
        let scene = SceneBuilder.buildScene(from: items)

        let container = try findContainerNode(in: scene)

        // Model-space bbox center is (4, 6, 9). The assembly is rotated -90° about X
        // (Z-up → Y-up), mapping (x, y, z) → (x, z, -y), so the center becomes
        // (4, 9, -6) and the container is positioned at its negation.
        let pos = container.position
        XCTAssertEqual(pos.x, -4, accuracy: 0.01)
        XCTAssertEqual(pos.y, -9, accuracy: 0.01)
        XCTAssertEqual(pos.z, 6, accuracy: 0.01)
    }

    func testMaterialProperties() throws {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let material = try XCTUnwrap(geometry.materials.first)

        XCTAssertEqual(material.lightingModel, .phong)
        XCTAssertTrue(material.isDoubleSided)

        let diffuseColor = try XCTUnwrap(material.diffuse.contents as? NSColor,
                                         "Diffuse contents should be an NSColor")
        XCTAssertEqual(diffuseColor.whiteComponent, 0.75, accuracy: 0.01)

        let specularColor = try XCTUnwrap(material.specular.contents as? NSColor,
                                          "Specular contents should be an NSColor")
        XCTAssertEqual(specularColor.whiteComponent, 1.0, accuracy: 0.01)
    }

    // MARK: - Color Tests

    private func makeColoredTriangleItems() -> [BuildItem] {
        let red = SIMD4<Float>(1, 0, 0, 1)
        return [BuildItem(
            mesh: MeshData(
                vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                triangles: [(0, 1, 2)],
                triangleColors: [(red, red, red)]
            ),
            transform: matrix_identity_float4x4
        )]
    }

    func testColoredGeometryHasColorSource() throws {
        let scene = SceneBuilder.buildScene(from: makeColoredTriangleItems())
        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)

        let colorSource = geometry.sources.first { $0.semantic == .color }
        XCTAssertNotNil(colorSource, "Geometry should have a color source when triangleColors is present")
        XCTAssertEqual(colorSource?.vectorCount, 3)
        XCTAssertEqual(colorSource?.componentsPerVector, 4)
    }

    func testUniformColourIsAMaterialNotPerVertexColours() throws {
        // A slicer-coloured mesh holds one colour; it goes on the material rather than
        // costing 16 bytes a vertex.
        let green = SIMD4<Float>(0, 1, 0, 1)
        var mesh = MeshData(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(1, 1, 0)],
            triangles: [(0, 1, 2), (1, 3, 2)],
            triangleColors: nil
        )
        mesh.uniformColor = green
        let geometry = SceneBuilder.buildGeometry(from: mesh)

        XCTAssertNil(geometry.sources.first { $0.semantic == .color })
        let diffuse = try XCTUnwrap(geometry.firstMaterial?.diffuse.contents as? NSColor)
        XCTAssertEqual(diffuse, SceneBuilder.materialColor(green))
    }

    func testUniformColourRendersLikePerVertexColours() throws {
        // A single-colour mesh is drawn with a material and a painted one with vertex
        // colours; the same colour has to come out the same shade either way.
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let renderer = SCNRenderer(device: device, options: nil)
        func centrePixel(_ mesh: MeshData) throws -> [Int] {
            renderer.scene = SceneBuilder.buildScene(
                from: [BuildItem(mesh: mesh, transform: matrix_identity_float4x4)], showBuildPlate: false
            )
            let image = renderer.snapshot(atTime: 0, with: CGSize(width: 64, height: 64), antialiasingMode: .none)
            let rep = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            let c = try XCTUnwrap(rep.colorAt(x: 32, y: 32)?.usingColorSpace(.sRGB))
            return [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
        }
        let quad = MeshData(
            vertices: [SIMD3(-50, -50, 0), SIMD3(50, -50, 0), SIMD3(50, 50, 0), SIMD3(-50, 50, 0)],
            triangles: [(0, 1, 2), (0, 2, 3)]
        )
        for colour in [SIMD4<Float>(0.757, 0.180, 0.122, 1), SIMD4(0.75, 0.75, 0.75, 1), SIMD4(0.05, 0.1, 0.4, 1)] {
            var uniform = quad
            uniform.uniformColor = colour
            var perVertex = quad
            perVertex.triangleColors = Array(repeating: (colour, colour, colour), count: 2)
            XCTAssertEqual(try centrePixel(uniform), try centrePixel(perVertex), "colour \(colour)")
        }
    }

    func testVertexColoursAreStoredLinear() throws {
        // 3MF colours are sRGB; SceneKit takes vertex colours as linear, so the buffer
        // must hold the converted values or filament colours render washed out.
        let red = SIMD4<Float>(0.757, 0.180, 0.122, 0.5)
        let mesh = MeshData(
            vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            triangles: [(0, 1, 2)],
            triangleColors: [(red, red, red)]
        )
        let source = try XCTUnwrap(SceneBuilder.buildGeometry(from: mesh).sources.first { $0.semantic == .color })
        let stored = source.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(4)) }
        XCTAssertEqual(stored[0], 0.5333, accuracy: 0.001)
        XCTAssertEqual(stored[1], 0.0273, accuracy: 0.001)
        XCTAssertEqual(stored[2], 0.0137, accuracy: 0.001)
        XCTAssertEqual(stored[3], 0.5, "alpha is not gamma-encoded")
    }

    func testUncoloredGeometryHasNoColorSource() throws {
        let scene = SceneBuilder.buildScene(from: makeTriangleItems())
        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)

        let colorSource = geometry.sources.first { $0.semantic == .color }
        XCTAssertNil(colorSource, "Geometry should not have a color source when triangleColors is nil")
    }

    func testColoredMaterialDiffuseIsWhite() throws {
        let scene = SceneBuilder.buildScene(from: makeColoredTriangleItems())
        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let material = try XCTUnwrap(geometry.materials.first)

        let diffuseColor = try XCTUnwrap(material.diffuse.contents as? NSColor,
                                         "Diffuse contents should be an NSColor")
        XCTAssertEqual(diffuseColor.whiteComponent, 1.0, accuracy: 0.01,
                       "Diffuse should be white when vertex colors are used")
    }

    // MARK: - Multi-Item Layout Tests

    func testMultipleItemsCreateSeparateNodes() throws {
        let items = [
            BuildItem(
                mesh: MeshData(
                    vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                    triangles: [(0, 1, 2)]
                ),
                transform: matrix_identity_float4x4
            ),
            BuildItem(
                mesh: MeshData(
                    vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                    triangles: [(0, 1, 2)]
                ),
                transform: matrix_identity_float4x4
            ),
        ]
        let scene = SceneBuilder.buildScene(from: items)
        let container = try findContainerNode(in: scene)
        let geometryNodes = container.childNodes.filter { $0.geometry != nil }
        XCTAssertEqual(geometryNodes.count, 2, "Should have 2 geometry nodes for 2 build items")
    }

    func testItemTransformApplied() throws {
        // Create a translation transform: move 10 units on X
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4(10, 0, 0, 1)

        let items = [
            BuildItem(
                mesh: MeshData(
                    vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                    triangles: [(0, 1, 2)]
                ),
                transform: transform
            ),
        ]
        let scene = SceneBuilder.buildScene(from: items)
        let container = try findContainerNode(in: scene)
        let modelNode = try XCTUnwrap(container.childNodes.first { $0.geometry != nil })

        // The node's simdTransform should match the build item transform
        XCTAssertEqual(modelNode.simdTransform.columns.3.x, 10, accuracy: 1e-5)
    }

    // MARK: - Build Plate Tests

    /// The plate is the only node built from line geometry. It hangs off the spinning
    /// pivot rather than the root, so search the whole tree for it.
    private func findBuildPlateNode(in scene: SCNScene) -> SCNNode? {
        func search(_ node: SCNNode) -> SCNNode? {
            if node.camera == nil, node.light == nil,
               node.childNodes.contains(where: { $0.geometry?.elements.first?.primitiveType == .line }) {
                return node
            }
            for child in node.childNodes {
                if let found = search(child) { return found }
            }
            return nil
        }
        return search(scene.rootNode)
    }

    func testBuildPlateExistsByDefault() {
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        XCTAssertNotNil(findBuildPlateNode(in: scene),
                        "Scene should include a build-plate grid by default")
    }

    func testBuildPlateOmittedWhenDisabled() {
        let scene = SceneBuilder.buildScene(from: makeCubeItems(), showBuildPlate: false)
        XCTAssertNil(findBuildPlateNode(in: scene),
                     "Build plate should be omitted when showBuildPlate is false")
    }

    func testBuildPlateHasMinorAndMajorLineNodes() throws {
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        let plate = try XCTUnwrap(findBuildPlateNode(in: scene))
        let lineNodes = plate.childNodes.filter {
            $0.geometry?.elements.first?.primitiveType == .line
        }
        XCTAssertEqual(lineNodes.count, 2, "Plate should have separate minor and major line nodes")
    }

    func testBuildPlateTurnsWithModel() throws {
        // The plate hangs off the spinning pivot, so model and grid turn together like a
        // turntable. It inherits the spin rather than running a second action of its own,
        // which would be free to drift out of phase.
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        let plate = try XCTUnwrap(findBuildPlateNode(in: scene))
        XCTAssertFalse(plate.hasActions, "Plate should inherit the pivot's spin, not run its own")
        let pivot = try XCTUnwrap(plate.parent, "Plate should have a parent pivot")
        XCTAssertTrue(pivot.hasActions, "Plate's parent pivot should carry the rotation action")
    }

    /// Widest span of the plate's line geometry along each axis.
    private func plateSpan(of plate: SCNNode) -> (width: Float, depth: Float) {
        var width: Float = 0
        var depth: Float = 0
        for child in plate.childNodes {
            let (lo, hi) = child.boundingBox
            width = max(width, Float(hi.x - lo.x))
            depth = max(depth, Float(hi.z - lo.z))
        }
        return (width, depth)
    }

    func testBuildPlateMatchesPrinterBedSize() throws {
        // The slicer told us the bed is 256 x 256, so the plate is that — not a grid sized
        // to the 1 mm cube sitting on it.
        let scene = SceneBuilder.buildScene(from: makeCubeItems(), bedSize: SIMD2<Float>(256, 256))
        let plate = try XCTUnwrap(findBuildPlateNode(in: scene))
        let span = plateSpan(of: plate)
        XCTAssertEqual(span.width, 256, accuracy: 0.01)
        XCTAssertEqual(span.depth, 256, accuracy: 0.01)
    }

    func testBuildPlateIsRectangularForNonSquareBed() throws {
        // A Prusa MK4's 250 x 210 bed must not be squared off.
        let scene = SceneBuilder.buildScene(from: makeCubeItems(), bedSize: SIMD2<Float>(250, 210))
        let plate = try XCTUnwrap(findBuildPlateNode(in: scene))
        let span = plateSpan(of: plate)
        XCTAssertEqual(span.width, 250, accuracy: 0.01)
        XCTAssertEqual(span.depth, 210, accuracy: 0.01)
    }

    func testBuildPlateFallsBackToModelSizedGridWithoutBedSize() throws {
        // Plain 3MF with no slicer profile: keep the old behaviour rather than guessing a bed.
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        let plate = try XCTUnwrap(findBuildPlateNode(in: scene))
        let span = plateSpan(of: plate)
        XCTAssertEqual(span.width, 100, accuracy: 0.01)
        XCTAssertEqual(span.depth, 100, accuracy: 0.01)
    }

    func testBuildPlateIgnoresDegenerateBedSize() throws {
        let scene = SceneBuilder.buildScene(from: makeCubeItems(), bedSize: SIMD2<Float>(0, 256))
        let plate = try XCTUnwrap(findBuildPlateNode(in: scene))
        XCTAssertEqual(plateSpan(of: plate).width, 100, accuracy: 0.01,
                       "A zero-width bed should fall back, not collapse the plate")
    }

    func testSmallModelOnLargeBedStaysFramed() throws {
        // Framing the whole 256 mm bed would leave the 1 mm cube an invisible speck, so the
        // camera stays on the model and lets the bed run off the edges of the view.
        let onBed = SceneBuilder.buildScene(from: makeCubeItems(), bedSize: SIMD2<Float>(256, 256))
        let bare = SceneBuilder.buildScene(from: makeCubeItems(), showBuildPlate: false)
        let onBedCamera = try XCTUnwrap(onBed.rootNode.childNodes.first { $0.camera != nil })
        let bareCamera = try XCTUnwrap(bare.rootNode.childNodes.first { $0.camera != nil })
        XCTAssertLessThanOrEqual(onBedCamera.position.z, bareCamera.position.z * 1.5 + 0.01,
                                 "The bed may pull the camera back a little, but not to bed scale")
    }

    func testBuildPlateSitsAtModelBase() throws {
        // The unit cube spans y in [0, 1]; centered at the origin its base is at y = -0.5.
        let scene = SceneBuilder.buildScene(from: makeCubeItems())
        let plate = try XCTUnwrap(findBuildPlateNode(in: scene))
        XCTAssertEqual(plate.position.y, -0.5, accuracy: 0.01)
    }

    // MARK: - Robustness Tests

    func testOutOfRangeTriangleIndicesAreSkipped() throws {
        // The second triangle references vertex 99, which does not exist —
        // it must be dropped rather than crash the geometry builder.
        let items = [BuildItem(
            mesh: MeshData(
                vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                triangles: [(0, 1, 2), (0, 1, 99)]
            ),
            transform: matrix_identity_float4x4
        )]
        let scene = SceneBuilder.buildScene(from: items)

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let vertexSource = try XCTUnwrap(geometry.sources.first { $0.semantic == .vertex })
        // Only the one valid triangle survives → 3 vertices.
        XCTAssertEqual(vertexSource.vectorCount, 3)
    }

    func testOutOfRangeTriangleKeepsColorsAligned() throws {
        // First triangle is invalid; the surviving (second) triangle's color must
        // still line up — indices key off the running vertex count, not the loop index.
        let red = SIMD4<Float>(1, 0, 0, 1)
        let blue = SIMD4<Float>(0, 0, 1, 1)
        let items = [BuildItem(
            mesh: MeshData(
                vertices: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
                triangles: [(0, 1, 99), (0, 1, 2)],
                triangleColors: [(red, red, red), (blue, blue, blue)]
            ),
            transform: matrix_identity_float4x4
        )]
        let scene = SceneBuilder.buildScene(from: items)

        let modelNode = try findModelNode(in: scene)
        let geometry = try XCTUnwrap(modelNode.geometry)
        let colorSource = try XCTUnwrap(geometry.sources.first { $0.semantic == .color })
        XCTAssertEqual(colorSource.vectorCount, 3, "Only the valid triangle's colors should remain")
    }
}
