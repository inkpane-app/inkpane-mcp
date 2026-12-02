import Foundation
import InkpaneKit

extension InkpaneTools {
    /// Checks an image file an agent named (`read_screen_ocr` `image_path`, `diff_screenshots`
    /// paths) before this process reads it. These reads don't go through the app, so:
    /// - never from the Inkpane app's own folder: its library captures are offered through
    ///   `screen://assets/{id}`, which applies the app's exclusions;
    /// - with the app running, only for an agent it allows, as for screen reads (this may show
    ///   its prompt). Without the app, as `requirement` says.
    func checkImageFile(_ url: URL, tool: String) async throws {
        if Self.isInside(url, folder: bridge.location.directory) {
            throw ArgumentError("\(url.path) is in the Inkpane app's folder. Use screen://assets/{id} for library captures (see \(ToolCatalog.recentAssetsURI)).")
        }
        do {
            let answer = try await bridge.authorize(AuthorizeParams(tool: tool))
            guard answer.decision.isAllowed else { throw BridgeClientError.remote(answer.refusal) }
        } catch {
            guard let reason = Self.meansNoApp(error) else { throw error }
            guard requirement == .optional else { throw ArgumentError(Self.requiredAppMessage(reason)) }
        }
    }

    /// `url` is `folder` or inside it, after resolving symbolic links (and ignoring case, as
    /// APFS does by default).
    static func isInside(_ url: URL, folder: URL) -> Bool {
        func resolved(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased() }
        let file = resolved(url)
        let folder = resolved(folder)
        return file == folder || file.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
