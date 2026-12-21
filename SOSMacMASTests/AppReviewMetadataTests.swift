import Foundation
import Testing

/// App Review metadata of the MAS build (the 20/12/2026 rejection of 1.0.0
/// build 237, Guideline 5.2.5 + 5.1.1(ii)):
///
/// - The app and the embedded menu bar helper present the display name
///   "SOS Cleaner" — the name a person sees may not contain "Mac".
/// - The four folder purpose strings (Desktop, Documents, Downloads, Music)
///   exist and carry a reason plus a real example each ("an old .dmg in
///   Downloads", "a duplicate photo in Documents").
///
/// Reads the generated Info.plist of the MAS app (TEST_HOST =
/// SOSMacMAS.app), so what is asserted is what App Store review receives —
/// not project.yml and not the pbxproj.
@Suite("App Review metadata (display name + folder purpose strings)")
struct AppReviewMetadataTests {

    private static let purposeKeys = [
        "NSDesktopFolderUsageDescription",
        "NSDocumentsFolderUsageDescription",
        "NSDownloadsFolderUsageDescription",
        "NSAppleMusicUsageDescription",
    ]

    @Test("app + embedded helper show \"SOS Cleaner\"; the four purpose strings exist with a reason and an example")
    func displayNameAndPurposeStrings() throws {
        let info = try #require(Bundle.main.infoDictionary)

        #expect(info["CFBundleDisplayName"] as? String == "SOS Cleaner")

        for key in Self.purposeKeys {
            let text = try #require(info[key] as? String, "\(key) missing from the MAS Info.plist")
            #expect(text.count >= 40, "\(key) must carry a reason and an example, got: \(text)")
        }

        let downloads = try #require(info["NSDownloadsFolderUsageDescription"] as? String)
        #expect(downloads.contains(".dmg"), "Downloads copy must give a real example (.dmg)")

        let documents = try #require(info["NSDocumentsFolderUsageDescription"] as? String)
        #expect(documents.contains("duplicate"), "Documents copy must give a real example (duplicates)")

        let desktop = try #require(info["NSDesktopFolderUsageDescription"] as? String)
        #expect(desktop.localizedLowercase.contains("desktop"), "Desktop copy must name the folder it describes")

        let music = try #require(info["NSAppleMusicUsageDescription"] as? String)
        #expect(music.localizedLowercase.contains("music"), "Music copy must name the folder it describes")

        // The embedded menu bar helper: System Settings › Login Items shows
        // its display name, so it must follow the same rule as the app.
        let helperURL = Bundle.main.bundleURL
            .appending(path: "Contents/Library/LoginItems/MenuBarHelperMAS.app")
        let helper = try #require(Bundle(url: helperURL), "embedded MenuBarHelperMAS.app not found in the MAS app")
        #expect(helper.infoDictionary?["CFBundleDisplayName"] as? String == "SOS Cleaner")
    }
}
