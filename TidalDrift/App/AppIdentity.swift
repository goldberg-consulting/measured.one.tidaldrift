import Foundation

/// A side-by-side development build has its own preferences, login records
/// and permissions. Keep the original service names for existing installs.
enum AppIdentity {
    private static let production = "com.goldbergconsulting.tidaldrift"
    static let bundleID = Bundle.main.bundleIdentifier == production + ".preview" ? production + ".preview" : production

    static func keychainService(_ name: String) -> String {
        bundleID == production ? name : name + ".preview"
    }
}
