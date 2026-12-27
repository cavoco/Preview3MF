import XCTest
@testable import Preview3MF

final class SharedPreferencesTests: XCTestCase {
    func testAutoRotateDefaultsToTrueAndRespectsStoredOverride() {
        let suite = "Preview3MFTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }

        XCTAssertTrue(SharedPreferences.autoRotateByDefault(in: store))

        store.set(false, forKey: SharedPreferences.autoRotateByDefaultKey)
        XCTAssertFalse(SharedPreferences.autoRotateByDefault(in: store))

        store.set(true, forKey: SharedPreferences.autoRotateByDefaultKey)
        XCTAssertTrue(SharedPreferences.autoRotateByDefault(in: store))
    }

    func testShowModelInfoDefaultsToTrueAndRespectsStoredOverride() {
        let suite = "Preview3MFTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }

        XCTAssertTrue(SharedPreferences.showModelInfo(in: store))

        store.set(false, forKey: SharedPreferences.showModelInfoKey)
        XCTAssertFalse(SharedPreferences.showModelInfo(in: store))

        store.set(true, forKey: SharedPreferences.showModelInfoKey)
        XCTAssertTrue(SharedPreferences.showModelInfo(in: store))
    }

    func testViewSettingsDefaultsAndRespectStoredOverrides() {
        let suite = "Preview3MFTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }

        XCTAssertFalse(SharedPreferences.tumble(in: store), "Tumble is opt-in")
        XCTAssertEqual(SharedPreferences.startSideAngle(in: store), SharedPreferences.defaultStartSideAngle)
        XCTAssertEqual(SharedPreferences.startHeightAngle(in: store), SharedPreferences.defaultStartHeightAngle)

        store.set(true, forKey: SharedPreferences.tumbleKey)
        store.set(10.0, forKey: SharedPreferences.startSideAngleKey)
        store.set(40.0, forKey: SharedPreferences.startHeightAngleKey)
        XCTAssertTrue(SharedPreferences.tumble(in: store))
        XCTAssertEqual(SharedPreferences.startSideAngle(in: store), 10)
        XCTAssertEqual(SharedPreferences.startHeightAngle(in: store), 40)
    }

    func testDefaultAnglesMatchTheOriginalCameraPlacement() {
        let position = SceneBuilder.cameraPosition(
            radius: 1.5.squareRoot(),
            side: SharedPreferences.defaultStartSideAngle,
            height: SharedPreferences.defaultStartHeightAngle)
        XCTAssertEqual(Double(position.x), 0.5, accuracy: 1e-3)
        XCTAssertEqual(Double(position.y), 0.5, accuracy: 1e-3)
        XCTAssertEqual(Double(position.z), 1.0, accuracy: 1e-3)
    }
}
