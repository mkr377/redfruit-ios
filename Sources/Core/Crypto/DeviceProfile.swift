import Foundation

enum DeviceProfile {
    static let aid = "8662"
    static let aidNum = 8662
    static let appName = "novelread"
    static let packageName = "com.phoenix.read"
    static let displayName = "红果短剧"
    static let channel = "update_64"

    static let brand = "Redmi"
    static let manufacturer = "Redmi"
    static let model = "25053RT47C"
    static let os = "android"
    static let osDisplay = "Android"
    static let osVersion = "16"
    static let osApi = 36
    static let dpi = 520
    static let displayDensity = "xxxhdpi"
    static let resolutionQuery = "1280*2772"
    static let resolutionRegister = "2772x1280"
    static let cpuAbi = "arm64-v8a"
    static let language = "zh"
    static let locale = "zh_CN"
    static let tzName = "Asia/Shanghai"
    static let region = "CN"
    static let buildId = "BP2A.250605.031.A3"

    static let versionCode = "74332"
    static let versionCodeNum = 74332
    static let versionName = "7.4.3.32"

    static let fallbackVersionCode = "71332"
    static let fallbackVersionName = "7.1.3.32"

    static let ua = userAgent(versionCode)
    static let uaPlayer = userAgent(fallbackVersionCode)
    static let uaWebView = "Mozilla/5.0 (Linux; Android \(osVersion); \(model) Build/\(buildId); wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/126.0.6478.186 Mobile Safari/537.36"

    static func userAgent(_ versionCode: String) -> String {
        "\(packageName)/\(versionCode) (Linux; U; Android \(osVersion); \(locale); \(model); Build/\(buildId); Cronet/TTNetVersion:8d40f833 2026-03-03 QuicVersion:21ac1950 2025-11-18)"
    }

    static func commonQuery(
        did: String,
        iid: String,
        cdid: String,
        openudid: String?,
        versionCode: String = versionCode,
        versionName: String = versionName
    ) -> [(String, String)] {
        var params: [(String, String)] = [
            ("ac", "wifi"),
            ("aid", aid),
            ("app_name", appName),
            ("channel", channel),
            ("device_brand", brand)
        ]
        if !did.isEmpty { params.append(("device_id", did)) }
        params.append(contentsOf: [
            ("device_platform", os),
            ("device_type", model),
            ("dpi", String(dpi))
        ])
        if !iid.isEmpty { params.append(("iid", iid)) }
        params.append(contentsOf: [
            ("language", language),
            ("manifest_version_code", versionCode),
            ("os", os),
            ("os_api", String(osApi)),
            ("os_version", osVersion),
            ("resolution", resolutionQuery),
            ("ssmix", "a"),
            ("update_version_code", versionCode),
            ("version_code", versionCode),
            ("version_name", versionName),
            ("cdid", cdid)
        ])
        if let openudid = openudid {
            params.append(("openudid", openudid))
        }
        return params
    }

    static func writeProtoDeviceNames(_ out: inout [UInt8]) {
        let names = [model, brand, model, model, brand, brand, brand]
        for (i, n) in names.enumerated() {
            Sign.text(&out, 30 + i, n)
        }
    }
}
