import Foundation

/// Validated Huawei AppGallery official preview screenshot descriptor.
public struct AppGalleryScreenshot: Codable, Hashable, Identifiable, Sendable {
    public var id: String { url.absoluteString }

    public let url: URL
    public let thumbnailURL: URL?
    public let width: Int?
    public let height: Int?
    public let isLandscape: Bool

    public init(
        url: URL,
        thumbnailURL: URL? = nil,
        width: Int? = nil,
        height: Int? = nil,
        isLandscape: Bool = true
    ) {
        self.url = url
        self.thumbnailURL = thumbnailURL
        self.width = width
        self.height = height
        self.isLandscape = isLandscape
    }
}

/// Asynchronous Huawei AppGallery store metadata for enriching the App Center Inspector.
///
/// Strictly omits installable package fields (`version`, `versionCode`, `size`, `loadBytes`,
/// `minAPIVersion`, `files`, `types`) so commercial store listings never overwrite the
/// authoritative HOTA preload manifest in `preload.json`.
public struct AppGalleryAppDetail: Codable, Hashable, Sendable {
    public let bundleName: String
    public let appID: String?
    public let developer: String?
    public let tagline: String?
    public let introduction: String?
    public let categoryName: String?
    public let ratingScore: Double?
    public let ratingCount: Int?
    public let installCountText: String?
    public let minAge: Int?
    public let tariffText: String?
    public let adaptationText: String?
    public let screenshots: [AppGalleryScreenshot]
    public let privacyPolicyURL: URL?
    public let icpFilingNumber: String?
    public let fetchedAt: Date

    public init(
        bundleName: String,
        appID: String? = nil,
        developer: String? = nil,
        tagline: String? = nil,
        introduction: String? = nil,
        categoryName: String? = nil,
        ratingScore: Double? = nil,
        ratingCount: Int? = nil,
        installCountText: String? = nil,
        minAge: Int? = nil,
        tariffText: String? = nil,
        adaptationText: String? = nil,
        screenshots: [AppGalleryScreenshot] = [],
        privacyPolicyURL: URL? = nil,
        icpFilingNumber: String? = nil,
        fetchedAt: Date = Date()
    ) {
        self.bundleName = bundleName
        self.appID = appID
        self.developer = developer
        self.tagline = tagline
        self.introduction = introduction
        self.categoryName = categoryName
        self.ratingScore = ratingScore
        self.ratingCount = ratingCount
        self.installCountText = installCountText
        self.minAge = minAge
        self.tariffText = tariffText
        self.adaptationText = adaptationText
        self.screenshots = screenshots
        self.privacyPolicyURL = privacyPolicyURL
        self.icpFilingNumber = icpFilingNumber
        self.fetchedAt = fetchedAt
    }

    /// Canonical Huawei AppGallery web detail page URL when `appID` passes strict alphanumeric validation.
    public var appGalleryWebURL: URL? {
        guard let raw = appID?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isValidAppID(raw)
        else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "appgallery.huawei.com"
        components.path = "/app/detail"
        components.queryItems = [URLQueryItem(name: "id", value: raw)]
        return components.url
    }

    /// Strict ASCII alphanumeric validation (`^[A-Za-z0-9]{1,64}$`, e.g. `C5765880207854473781`).
    public static func isValidAppID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty && bytes.count <= 64 else { return false }
        return bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
    }
}

// MARK: - Page-Detail Rich Metadata Parser & Validators

extension AppGalleryIconClient {
    /// Normalizes a locale identifier into Huawei AppGallery's supported `"zh_CN"` / `"en_US"` locale tag
    /// (also safe as an ASCII disk-cache filename component).
    public static func normalizedLocaleIdentifier(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("zh") {
            return "zh_CN"
        }
        return "en_US"
    }

    /// Validates an external HTTPS link (such as a third-party developer privacy policy URL):
    /// strictly `https`, non-empty host, no embedded credentials, and no control characters.
    public static func validateExternalHTTPSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: trimmed),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty
        else {
            return nil
        }
        return url
    }

    /// Parses rich store metadata and priority-selected screenshots from a full `harmony/page-detail`
    /// JSON response (`pageSize: 50`), never copying commercial package version/size fields.
    ///
    /// Throws `.tokenExpired` when `rtnCode == 1002`, and `.detailNotFound` when the response does not
    /// contain any usable metadata for `bundleName`.
    public static func parseAppDetail(
        fromPageDetailJSON data: Data,
        bundleName: String,
        fetchedAt: Date = Date()
    ) throws -> AppGalleryAppDetail {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppGalleryIconError.detailNotFound(bundleName)
        }

        if let code = parseIntValue(root["rtnCode"]) {
            if code == 1002 {
                throw AppGalleryIconError.tokenExpired
            }
            if code != 0 {
                throw AppGalleryIconError.detailNotFound(bundleName)
            }
        }

        guard let pages = root["pages"] as? [[String: Any]] else {
            throw AppGalleryIconError.detailNotFound(bundleName)
        }

        var appID: String?
        var developer: String?
        var tagline: String?
        var introduction: String?
        var categoryName: String?
        var ratingScore: Double?
        var ratingCount: Int?
        var installCountText: String?
        var minAge: Int?
        var tariffText: String?
        var adaptationText: String?
        var privacyPolicyURL: URL?
        var icpFilingNumber: String?
        var screenshots: [AppGalleryScreenshot] = []

        func extractListItems(from card: [String: Any]) -> [[String: Any]] {
            guard let sections = card["data"] as? [[String: Any]] else { return [] }
            var items: [[String: Any]] = []
            for section in sections {
                if let list = section["list"] as? [[String: Any]] {
                    items.append(contentsOf: list)
                }
            }
            return items
        }

        func itemMatchesBundle(_ item: [String: Any]) -> Bool {
            guard let refsApp = item["refs_app"] as? [String: Any],
                  let pkg = trimmedNonEmptyString(refsApp["packageName"]) ?? trimmedNonEmptyString(refsApp["package"])
            else {
                return true
            }
            return pkg == bundleName
        }

        func processRefsApp(_ refsApp: [String: Any]) {
            if let pkg = trimmedNonEmptyString(refsApp["packageName"]) ?? trimmedNonEmptyString(refsApp["package"]),
               pkg != bundleName
            {
                return
            }
            if appID == nil {
                if let candidate = trimmedNonEmptyString(refsApp["appId"]),
                   AppGalleryAppDetail.isValidAppID(candidate)
                {
                    appID = candidate
                } else if let candidate = trimmedNonEmptyString(refsApp["id"]),
                          AppGalleryAppDetail.isValidAppID(candidate)
                {
                    appID = candidate
                }
            }
            if tagline == nil {
                tagline = trimmedNonEmptyString(refsApp["memo"])
            }
            if categoryName == nil {
                categoryName = trimmedNonEmptyString(refsApp["kindName"])
            }
            if installCountText == nil {
                installCountText = trimmedNonEmptyString(refsApp["downCountDesc"])
            }
            if minAge == nil, let parsedAge = parseAgeValue(refsApp["minAge"]), parsedAge > 0 {
                minAge = parsedAge
            }
            if tariffText == nil {
                tariffText = trimmedNonEmptyString(refsApp["tariffDesc"])
            }
        }

        for page in pages {
            guard let pageData = page["data"] as? [String: Any] else { continue }

            // 1. Hidden metadata card (`pages[].data.card`, contains `downCountDesc`).
            if let hiddenCard = pageData["card"] as? [String: Any] {
                for item in extractListItems(from: hiddenCard) {
                    if let refsApp = item["refs_app"] as? [String: Any] {
                        processRefsApp(refsApp)
                    }
                }
            }

            // 2. Main layout cards (`pages[].data.cardlist.layoutData[]`).
            guard let cardlist = pageData["cardlist"] as? [String: Any],
                  let layoutData = cardlist["layoutData"] as? [[String: Any]]
            else {
                continue
            }

            for layout in layoutData {
                let items = extractListItems(from: layout)
                guard !items.isEmpty else { continue }

                for item in items where itemMatchesBundle(item) {
                    if let refsApp = item["refs_app"] as? [String: Any] {
                        processRefsApp(refsApp)
                    }

                    if developer == nil {
                        developer = trimmedNonEmptyString(item["developer"])
                    }

                    if adaptationText == nil {
                        adaptationText = trimmedNonEmptyString(item["appAdaptationDesc"])
                    }

                    if let commentInfo = item["commentInfo"] as? [String: Any] {
                        if ratingScore == nil,
                           let parsedScore = parseDoubleValue(commentInfo["score"]),
                           parsedScore.isFinite, parsedScore > 0.0, parsedScore <= 5.0
                        {
                            ratingScore = parsedScore
                        }
                        if ratingCount == nil,
                           let parsedCount = parseIntValue(commentInfo["totalRatingCount"]),
                           parsedCount > 0
                        {
                            ratingCount = parsedCount
                        }
                    }

                    if screenshots.isEmpty,
                       let materials = item["multipleDeviceMaterials"] as? [[String: Any]]
                    {
                        screenshots = parsePreferredScreenshots(from: materials)
                    }

                    if introduction == nil {
                        introduction = trimmedNonEmptyString(item["appIntro"])
                    }

                    if privacyPolicyURL == nil,
                       let privacyObj = item["appPrivacy"] as? [String: Any],
                       let rawURL = trimmedNonEmptyString(privacyObj["privacyUrl"])
                    {
                        privacyPolicyURL = validateExternalHTTPSURL(rawURL)
                    }

                    if icpFilingNumber == nil {
                        if let recordalObj = item["appRecordalInfo"] as? [String: Any] {
                            icpFilingNumber = trimmedNonEmptyString(recordalObj["appRecordalInfo"])
                        } else if let recordalString = trimmedNonEmptyString(item["appRecordalInfo"]) {
                            icpFilingNumber = recordalString
                        }
                    }
                }
            }
        }

        let hasUsableContent = appID != nil
            || developer != nil
            || tagline != nil
            || introduction != nil
            || categoryName != nil
            || installCountText != nil
            || !screenshots.isEmpty

        guard hasUsableContent else {
            throw AppGalleryIconError.detailNotFound(bundleName)
        }

        return AppGalleryAppDetail(
            bundleName: bundleName,
            appID: appID,
            developer: developer,
            tagline: tagline,
            introduction: introduction,
            categoryName: categoryName,
            ratingScore: ratingScore,
            ratingCount: ratingCount,
            installCountText: installCountText,
            minAge: minAge,
            tariffText: tariffText,
            adaptationText: adaptationText,
            screenshots: screenshots,
            privacyPolicyURL: privacyPolicyURL,
            icpFilingNumber: icpFilingNumber,
            fetchedAt: fetchedAt
        )
    }

    // MARK: - Screenshot Bucket Selection & Scalar Parsing Helpers

    /// Selects the highest-priority screenshot bucket from `multipleDeviceMaterials`:
    /// PC (`"15"`) -> tablet (`"4"`) -> phone (`"0"`) -> first non-empty validated bucket.
    private static func parsePreferredScreenshots(from materials: [[String: Any]]) -> [AppGalleryScreenshot] {
        struct Bucket {
            let deviceTypes: Set<String>
            let screenshots: [AppGalleryScreenshot]
        }

        var buckets: [Bucket] = []
        buckets.reserveCapacity(materials.count)

        for material in materials {
            let deviceTypes = parseDeviceTypes(material["deviceTypes"])
            let isPCBucket = deviceTypes.contains("15")
            guard let rawShots = material["screenShots"] as? [[String: Any]] else { continue }

            var parsedShots: [AppGalleryScreenshot] = []
            var seenURLs: Set<String> = []

            for shot in rawShots {
                guard let rawURL = trimmedNonEmptyString(shot["url"]),
                      let validatedURL = try? validateIconURL(rawURL),
                      seenURLs.insert(validatedURL.absoluteString).inserted
                else {
                    continue
                }

                let validatedThumb: URL?
                if let rawThumb = trimmedNonEmptyString(shot["thumbnailUrl"]) {
                    validatedThumb = try? validateIconURL(rawThumb)
                } else {
                    validatedThumb = nil
                }

                let (width, height) = parseResolution(shot["resolution"])
                let rotated = parseBoolValue(shot["rotated"]) ?? false
                let isLandscape: Bool
                if let width, let height {
                    isLandscape = (width >= height) || rotated
                } else {
                    isLandscape = rotated || isPCBucket
                }

                parsedShots.append(
                    AppGalleryScreenshot(
                        url: validatedURL,
                        thumbnailURL: validatedThumb,
                        width: width,
                        height: height,
                        isLandscape: isLandscape
                    )
                )
            }

            if !parsedShots.isEmpty {
                buckets.append(Bucket(deviceTypes: deviceTypes, screenshots: parsedShots))
            }
        }

        guard !buckets.isEmpty else { return [] }

        for preferredType in ["15", "4", "0"] {
            if let match = buckets.first(where: { $0.deviceTypes.contains(preferredType) }) {
                return match.screenshots
            }
        }
        return buckets[0].screenshots
    }

    private static func parseDeviceTypes(_ raw: Any?) -> Set<String> {
        guard let array = raw as? [Any] else { return [] }
        var result: Set<String> = []
        for elem in array {
            if let str = trimmedNonEmptyString(elem) {
                result.insert(str)
            } else if let num = parseIntValue(elem) {
                result.insert(String(num))
            }
        }
        return result
    }

    private static func parseResolution(_ raw: Any?) -> (width: Int?, height: Int?) {
        guard let text = trimmedNonEmptyString(raw) else { return (nil, nil) }
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "*xX×"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count == 2,
              let width = Int(parts[0]), width > 0,
              let height = Int(parts[1]), height > 0
        else {
            return (nil, nil)
        }
        return (width, height)
    }

    private static func trimmedNonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseDoubleValue(_ raw: Any?) -> Double? {
        if let doubleVal = raw as? Double { return doubleVal }
        if let intVal = raw as? Int { return Double(intVal) }
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.doubleValue
        }
        if let str = trimmedNonEmptyString(raw) {
            return Double(str)
        }
        return nil
    }

    private static func parseAgeValue(_ raw: Any?) -> Int? {
        if let direct = parseIntValue(raw) { return direct }
        guard let str = trimmedNonEmptyString(raw) else { return nil }
        let cleaned = str.trimmingCharacters(in: CharacterSet(charactersIn: "+ "))
        return Int(cleaned)
    }

    private static func parseBoolValue(_ raw: Any?) -> Bool? {
        if let boolVal = raw as? Bool { return boolVal }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue
            }
            return num.intValue != 0
        }
        if let str = trimmedNonEmptyString(raw)?.lowercased() {
            if str == "true" || str == "1" { return true }
            if str == "false" || str == "0" { return false }
        }
        return nil
    }
}
