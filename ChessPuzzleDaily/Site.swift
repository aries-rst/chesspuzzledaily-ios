import SwiftUI

/// The site of the studio, the privacy policy and the terms (written in Russian, English and Uzbek).
enum SiteLinks {
    static let site = URL(string: "https://arestilabs.com")!
    static func page(_ name: String, _ lang: Lang) -> URL { URL(string: "https://arestilabs.com/\(name)#" + (lang == .ru || lang == .kk ? "ru" : lang == .uz ? "uz" : "en"))! }
}

struct SiteLink: View {
    @ObservedObject var c: GameController
    var body: some View {
        Link(destination: SiteLinks.site) {
            HStack {
                Image(systemName: "globe").foregroundColor(GOLD)
                VStack(alignment: .leading, spacing: 1) {
                    Text(playText(c.lang, "Другие игры", "More games")).foregroundColor(TEXT).font(.system(size: 15, weight: .semibold))
                    Text(verbatim: "arestilabs.com").foregroundColor(MUTED).font(.system(size: 12))
                }
                Spacer()
                Image(systemName: "arrow.up.right.square").foregroundColor(GOLD).font(.system(size: 13))
            }
            .padding(12).background(CARD).clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Asks the App Store once a day whether a newer version is out; the main screen then shows a line that opens the store page.
final class UpdateCheck: ObservableObject {
    static let shared = UpdateCheck()
    static let page = URL(string: "https://apps.apple.com/app/id6823191045")!
    @Published private(set) var available = false
    private let d = UserDefaults.standard

    private init() { compare(d.string(forKey: "storeVersion")) }

    private func compare(_ v: String?) {
        guard let v = v, let own = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        available = !Shots.active && own.compare(v, options: .numeric) == .orderedAscending
    }

    func check() {
        guard !Shots.active, Date().timeIntervalSince1970 - d.double(forKey: "storeAsked") > 86400 else { return }
        let country = Locale.current.region?.identifier ?? "US"
        guard let url = URL(string: "https://itunes.apple.com/lookup?id=6823191045&country=\(country)") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data = data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let r = (j["results"] as? [[String: Any]])?.first, let v = r["version"] as? String else { return }
            DispatchQueue.main.async {
                self?.d.set(Date().timeIntervalSince1970, forKey: "storeAsked")
                self?.d.set(v, forKey: "storeVersion")
                self?.compare(v)
            }
        }.resume()
    }
}

/// Screens for the store pictures: launch with "-shot home_en". Debug builds only; the App Store build ignores it.
enum Shots {
    #if DEBUG
    private static let parts = (UserDefaults.standard.string(forKey: "shot") ?? "").split(separator: "_").map(String.init)
    static let active = parts.count >= 2
    static var name: String { active ? parts[0] : "" }
    static var lang: String { active ? parts[1] : "" }
    #else
    static let active = false
    #endif
}
