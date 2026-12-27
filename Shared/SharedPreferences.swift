import Foundation

/// Preferences shared between the host app and its sandboxed Quick Look extension
/// through the app group container. Only the app writes them: Quick Look's sandbox lets
/// the extension read the app group's defaults but refuses its writes.
enum SharedPreferences {
    static let suiteName = "XPBX8CKBGU.com.preview3mf"
    static let autoRotateByDefaultKey = "autoRotateByDefault"
    static let showModelInfoKey = "showModelInfo"
    static let startSideAngleKey = "startSideAngle"
    static let startHeightAngleKey = "startHeightAngle"
    static let tumbleKey = "tumble"

    /// The starting view, matching the camera's original (0.5, 0.5, 1) placement.
    static let defaultStartSideAngle = 26.565
    static let defaultStartHeightAngle = 24.095

    /// Shared app-group defaults store, falling back to `.standard` if the suite
    /// cannot be opened (for example, in unsigned local builds).
    static let defaults: UserDefaults = UserDefaults(suiteName: suiteName) ?? .standard

    static func autoRotateByDefault(in store: UserDefaults = defaults) -> Bool {
        if let value = store.object(forKey: autoRotateByDefaultKey) as? Bool {
            return value
        }
        return true
    }

    static func showModelInfo(in store: UserDefaults = defaults) -> Bool {
        if let value = store.object(forKey: showModelInfoKey) as? Bool {
            return value
        }
        return true
    }

    /// Where the view settings (tumble, starting angles) live. They are set from the
    /// preview's own buttons, and Quick Look lets an extension write only its own container,
    /// so the Quick Look preview keeps them there. The app keeps them in the shared store.
    static let viewStore: UserDefaults =
        Bundle.main.bundleURL.pathExtension == "appex" ? .standard : defaults

    /// Degrees the starting view sits to the side of the model's front, 0 to 45.
    static func startSideAngle(in store: UserDefaults = viewStore) -> Double {
        (store.object(forKey: startSideAngleKey) as? Double) ?? defaultStartSideAngle
    }

    /// Degrees the starting view sits above the model, 0 to 80.
    static func startHeightAngle(in store: UserDefaults = viewStore) -> Double {
        (store.object(forKey: startHeightAngleKey) as? Double) ?? defaultStartHeightAngle
    }

    /// Whether the spinning model also tips front-up at the same speed.
    static func tumble(in store: UserDefaults = viewStore) -> Bool {
        (store.object(forKey: tumbleKey) as? Bool) ?? false
    }
}
