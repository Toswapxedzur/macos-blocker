import Foundation

/// Data-only browser presentation shared by WKWebView and WebView2. No script
/// source is interpolated from collected titles or user input.
enum VaultClassifierPresentation {
    static let maximumWebActionDataFields = 24

    /// Translate only authored storage notices. OS/provider diagnostics and
    /// filenames remain literal; storage errors themselves are unchanged.
    static func localizedStorageIssue(_ issue: String?, translate: (String, String) -> String) -> String? {
        guard let issue else { return nil }
        let keys = [
            "Classifier changes could not be saved. Your changes are still available in this session. Retry saving or discard the unsaved changes.": "classifier.notice.storage.saveFailure",
            "The saved Classifier package is unavailable. Your unsaved changes have been kept; retry saving before discarding them.": "classifier.notice.storage.packageUnavailable",
            "Provider usage cannot be discarded safely with these connection changes. Your unsaved changes have been kept; retry saving first.": "classifier.notice.storage.accountingRequiresSave",
            "The saved release history cannot be restored safely. Your unsaved changes have been kept; retry saving first.": "classifier.notice.storage.releaseHistoryRequiresSave",
            "The saved Classifier data could not be verified. Your unsaved changes have been kept.": "classifier.notice.storage.savedDataUnverified",
        ]
        guard let key = keys[issue] else { return issue }
        return translate(key, issue)
    }

    static func stateUpdateJavaScript(payload: [String: Any], presentationRevision: UInt64? = nil) -> String? {
        var deliveredPayload = payload
        if let presentationRevision { deliveredPayload["presentationRevision"] = presentationRevision }
        guard JSONSerialization.isValidJSONObject(deliveredPayload),
              let data = try? JSONSerialization.data(withJSONObject: deliveredPayload, options: [.sortedKeys]) else { return nil }
        let encoded = data.base64EncodedString()
        return "window.VaultClassifier && window.VaultClassifier.receive(JSON.parse(new TextDecoder().decode(Uint8Array.from(atob('\(encoded)'), value => value.charCodeAt(0)))));"
    }
}
