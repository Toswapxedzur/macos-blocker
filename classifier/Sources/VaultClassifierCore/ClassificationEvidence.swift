import Foundation

extension TaggingSettings {
    public func permitsImages(entryType: String?) -> Bool {
        switch entryType {
        case "video", "short", "live": return videoThumbnails
        case "post": return postImages
        case "other": return otherImages
        case "mixed": return postImages && otherImages
        default: return false
        }
    }
}

extension VideoClassificationPipeline.Input {
    // Older clients can omit entryType. A Twitter link preview uses "other"
    // for image consent but its caption still comes from the post.
    var isPost: Bool {
        entryType == "post" || entryID.hasPrefix("youtube:post:")
            || entryID.hasPrefix("twitter:status:") || entryID.hasPrefix("reddit:post:")
    }

    /// Normalize both old and current clients before prompt construction and
    /// cache lookup. Reddit supplies a separate headline. YouTube and X send
    /// a title prefix, with the full caption in text only for long excerpts.
    public func limitedPost(to wordLimit: Int) -> Self {
        guard isPost else { return self }
        // The bridge placeholder is not a user caption or part of the word budget.
        if requiresImage {
            return .init(title: "[Image-only post]", entryID: entryID, creatorID: creatorID,
                         entryType: entryType, imageJPEGs: imageJPEGs, requiresImage: true)
        }
        let limit = TaggingSettings.postWordLimitRange.contains(wordLimit) ? wordLimit : TaggingSettings.defaultPostWordLimit
        let separateTitle = entryID.hasPrefix("reddit:post:")
        let caption = text?.isEmpty == false ? text : (separateTitle ? nil : title)
        let excerpt = caption.map { Self.excerpt($0, limit: limit) } ?? ""
        let headline = separateTitle ? title : Self.prefixUTF16(excerpt, count: 500)
        let body = separateTitle || headline != excerpt ? excerpt : ""
        return .init(title: headline, text: body.isEmpty ? nil : body, entryID: entryID,
                     creatorID: creatorID, entryType: entryType, imageJPEGs: imageJPEGs, requiresImage: requiresImage)
    }

    func prepared(for type: ClassifierTypeAsset, platformID: String) -> Self {
        let item = limitedPost(to: type.tagging.postWordLimit)
        guard !item.imageJPEGs.isEmpty else { return item }
        let enabled = platformID != "youtube" || type.enabledYouTubeEntryTypes.contains(entryType ?? "")
        if enabled && !type.isPaused && type.applicablePlatformIDs.contains(platformID)
            && type.tagging.permitsImages(entryType: entryType) { return item }
        return .init(title: item.title, summary: item.summary, text: item.text, entryID: entryID,
                     creatorID: creatorID, entryType: entryType, requiresImage: requiresImage)
    }

    private static func prefixUTF16(_ value: String, count: Int) -> String {
        var units = value.utf16.prefix(count)
        if let last = units.last, (0xd800...0xdbff).contains(last) { units = units.dropLast() }
        return String(decoding: units, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // ICU word boundaries include dictionary segmentation for scripts without
    // spaces. Like Intl.Segmenter, ignore punctuation-only runs and retain the
    // punctuation preceding the first excluded word.
    private static let segments = try! NSRegularExpression(
        pattern: #"\b.+?\b"#, options: [.useUnicodeWordBoundaries, .dotMatchesLineSeparators])

    private static func excerpt(_ value: String, limit: Int) -> String {
        let bounded = prefixUTF16(value, count: ClassificationPromptAssembler.maximumPostTextLength)
        let text = bounded as NSString
        var words = 0
        var end = text.length
        segments.enumerateMatches(in: bounded, range: NSRange(location: 0, length: text.length)) { match, _, stop in
            guard let range = match?.range,
                  text.rangeOfCharacter(from: .alphanumerics, options: [], range: range).location != NSNotFound else { return }
            words += 1
            if words > limit {
                end = range.location
                stop.pointee = true
            }
        }
        return text.substring(to: end).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
