import UIKit

@MainActor
enum CoreReview {
    private static let defaults = UserDefaults.standard
    private static let versionKey = "review.automaticVersion"
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"

    static var canRequest: Bool {
        !(ProcessInfo.processInfo.arguments.contains(where: ["-demo", "-ui-testing", "-uitest"].contains)) && defaults.string(forKey: versionKey) != version
    }

    static func attempt(_ request: () -> Void) -> Bool {
        guard canRequest, UIApplication.shared.applicationState == .active else { return false }
        defaults.set(version, forKey: versionKey)
        request()
        return true
    }
}
