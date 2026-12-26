import Foundation

/// Run inside a disposable application bundle. It has no network, Keychain,
/// account configuration or File Provider setup code.
@main
struct LanguageProbe {
    static func main() throws {
        let language = ProcessInfo.processInfo.environment["EXPECTED_LANGUAGE"]!
        precondition(Bundle.main.preferredLocalizations.first == language)
        let directory = Bundle.main.resourceURL!.appendingPathComponent(language + ".lproj")
        for name in ["Localizable", "InfoPlist"] {
            let file = directory.appendingPathComponent(name + ".strings")
            let table = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: file))
            for (key, expected) in table {
                let found = name == "Localizable" ? MochiLanguage.label(key)
                    : Bundle.main.localizedString(forKey: key, value: nil, table: name)
                precondition(found == expected, "Lookup failed in \(language) for \(key)")
            }
        }
        let file = "A {0} {1} %d %@ 🥝.zip"
        let rendered = tr("在访达中定位“\(file)”？")
        precondition(rendered.contains(file))
        precondition(MochiLanguage.journalMessage(MochiLanguage.label(MochiLanguage.refused)) == MochiLanguage.refused)
        precondition(MochiLanguage.journalMessage(MochiLanguage.label(MochiLanguage.inaccessibleKeychain)) == MochiLanguage.inaccessibleKeychain)
        precondition(MochiLanguage.journalMessage(file) == file)
        precondition(MochiLanguage.supported.contains(language))
        if let one = ["en":"1 item", "de":"1 Objekt", "fr":"1 élément", "es":"1 ítem", "pt-BR":"1 item"][language] {
            precondition(tr("\(1) 项") == one)
            precondition(tr("\(2) 项") != one)
        }
        precondition(tr("在访达中定位“\(1)”？").contains("1"))
        print("Verified system language selection and message lookup for \(language)")
    }
}
