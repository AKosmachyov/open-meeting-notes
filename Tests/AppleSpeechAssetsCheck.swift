import Foundation

@main struct AppleSpeechAssetsCheck {
    static func main() async {
        let assets = AppleSpeechAssets()
        let locales = await assets.supportedLanguageIdentifiers()
        let invalid = await assets.inspect(localeIdentifier: "zz-ZZ")
        precondition(invalid == .unsupportedLanguage || invalid == .unavailable)
        if let first = locales.sorted().first {
            let status = await assets.inspect(localeIdentifier: first)
            switch status {
            case .ready, .assetsMissing, .unsupportedLanguage, .unavailable: break
            }
        }
        print("Apple Speech availability inspection completed (\(locales.count) supported locale identifiers)")
    }
}
