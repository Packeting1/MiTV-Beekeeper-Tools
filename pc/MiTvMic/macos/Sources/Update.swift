import Foundation

enum AppVersion {
    // build.sh 从 Windows 版的 AssemblyInfo.cs 取版本号写入 CFBundleShortVersionString，第四位大于 0 时才有。
    static let current: [Int] = {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return short.split(separator: ".").compactMap { Int($0) }
    }()

    static var text: String { current.map(String.init).joined(separator: ".") }

    static func isNewer(_ a: [Int], than b: [Int]) -> Bool {
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }
}

// 与 Windows 版一致：APK 和 MiTvMic 共用一个仓库，靠 tag 前缀 mitvmic-v 区分，不用 releases/latest。
enum UpdateChecker {
    struct Release {
        let version: [Int]
        let text: String
        let url: URL
    }

    private static let api = "https://api.github.com/repos/Packeting1/MiTV-Beekeeper-Tools/releases?per_page=30"
    private static let tagPrefix = "mitvmic-v"
    // 官方地址在前，连不上再依次试镜像（fastgit.cc 不转发 api.github.com，会自动跳过）。
    private static let mirrors = ["", "https://fastgit.cc/", "https://ghfast.top/", "https://gh-proxy.com/",
                                  "https://ghproxy.net/"]

    // 找到的最高版本；没有 MiTvMic 发布时返回 nil；所有线路都失败时返回错误。
    static func latest() async -> Result<Release?, Error> {
        var lastError: Error = URLError(.cannotConnectToHost)
        for mirror in mirrors {
            guard let url = URL(string: mirror + api) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("MiTV-Beekeeper-Tools", forHTTPHeaderField: "User-Agent")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    throw URLError(.cannotParseResponse)
                }
                return .success(best(in: list))
            } catch {
                lastError = error
            }
        }
        return .failure(lastError)
    }

    private static func best(in list: [[String: Any]]) -> Release? {
        var best: Release?
        for release in list {
            if (release["draft"] as? Bool) == true || (release["prerelease"] as? Bool) == true { continue }
            guard let tag = release["tag_name"] as? String, tag.hasPrefix(tagPrefix) else { continue }
            let text = String(tag.dropFirst(tagPrefix.count))
            let parts = text.split(separator: ".").map { Int($0) }
            guard !parts.isEmpty, !parts.contains(where: { $0 == nil }) else { continue }
            let version = parts.compactMap { $0 }
            if let best = best, !AppVersion.isNewer(version, than: best.version) { continue }
            guard let page = (release["html_url"] as? String).flatMap({ URL(string: $0) }) else { continue }
            best = Release(version: version, text: text, url: page)
        }
        return best
    }
}
