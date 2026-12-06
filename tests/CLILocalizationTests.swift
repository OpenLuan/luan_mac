import Foundation

@main
struct CLILocalizationTests {
    static func main() {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let bundle = Bundle(url: root) else { fatalError("missing localization bundle") }
        for language in ["en", "zh-Hans"] {
            guard let path = bundle.path(forResource: language, ofType: "lproj"),
                  let localized = Bundle(path: path) else { fatalError("missing language \(language)") }
            let warning = localized.localizedString(forKey: "native.log.capacityWarning", value: nil, table: nil)
            let writeFailure = localized.localizedString(forKey: "native.log.writeFailed", value: nil, table: nil)
            precondition(writeFailure.components(separatedBy: "%@").count == 3)
            precondition(writeFailure.hasPrefix(language == "en" ? "Cannot write log" : "无法写入日志"))
            let archive = localized.localizedString(forKey: "native.log.archiveFailed", value: nil, table: nil)
            let unavailable = localized.localizedString(forKey: "native.common.unavailable", value: nil, table: nil)
            precondition(warning.contains("%.1f") && warning.components(separatedBy: "%@").count == 3)
            precondition(archive.contains("%@"))
            precondition(unavailable == (language == "en" ? "unavailable" : "不可用"))
            precondition(warning.hasPrefix(language == "en" ? "Log storage warning" : "日志存储告警"))
        }
        print("PASS CLI localization: shared en/zh-Hans resources, format placeholders, unavailable label")
    }
}
