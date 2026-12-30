import Foundation

/// A file of the pinned TinyASR revision on Hugging Face, gzip-compressed there.
struct TinyASRFile: Sendable, Equatable {
    /// Name on disk; the download is `models/<name>.gz`.
    let name: String
    /// Size and SHA-256 of the compressed file.
    let size: Int64
    let sha256: String

    var url: URL {
        URL(string: "https://huggingface.co/\(TinyASRCatalog.repository)/resolve/\(TinyASRCatalog.revision)/models/\(name).gz")!
    }
}

struct TinyASRLanguage: Sendable, Equatable {
    /// TypeWhisper's code.
    let code: String
    /// The code the model file names.
    let engineCode: String

    init(_ code: String, engine: String? = nil) {
        self.code = code
        engineCode = engine ?? code
    }

    /// The system calls both Kurmanji and the whole language "Kurdish", and Norwegian says no more than that.
    func displayName(locale: Locale = .current) -> String {
        switch code {
        case "ku": String(localized: "Kurdish (Kurmanji)", bundle: TinyASRPlugin.localizationBundle)
        case "ckb": String(localized: "Kurdish (Sorani)", bundle: TinyASRPlugin.localizationBundle)
        case "no": locale.localizedString(forIdentifier: "nb") ?? code
        default: locale.localizedString(forIdentifier: code) ?? code
        }
    }
}

/// One recognizer for a group of languages. It needs to be told which of them is spoken.
struct TinyASRPack: Sendable, Equatable, Identifiable {
    let id: String
    let file: TinyASRFile
    let languages: [TinyASRLanguage]
}

/// What a transcription uses: a pack and the language in the pack's own spelling.
struct TinyASRTarget: Sendable, Equatable {
    let pack: TinyASRPack
    let language: TinyASRLanguage
}

enum TinyASRCatalog {
    static let repository = "TelegramMessenger/TinyASR"
    static let revision = "7a22af6ecb5b28aab96afb92be6b528b079a4d7d"

    /// Every pack needs it: the recognizer hears only what this model takes for speech.
    static let voiceActivity = TinyASRFile(
        name: "silero_vad.onnx",
        size: 1_936_861,
        sha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"
    )
    /// Tells the languages of the installed packs apart.
    static let languageDetector = TinyASRFile(
        name: "tinylid.bin",
        size: 3_877_996,
        sha256: "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876"
    )

    /// In order of preference: the first installed pack with a language transcribes it. The authors
    /// give their English results for `en-ru-uk`.
    static let packs: [TinyASRPack] = [
        TinyASRPack(
            id: "fr-de",
            file: .init(name: "fr-de.tzf", size: 32_274_593, sha256: "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226"),
            languages: [.init("de"), .init("fr")]
        ),
        TinyASRPack(
            id: "en-ru-uk",
            file: .init(name: "en-ru-uk.tzf", size: 33_400_935, sha256: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
            languages: [.init("en"), .init("ru"), .init("uk")]
        ),
        TinyASRPack(
            id: "en-es-it-pt",
            file: .init(name: "en-es-it-pt.tzf", size: 32_201_841, sha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
            languages: [.init("es"), .init("it"), .init("pt"), .init("en")]
        ),
        TinyASRPack(
            id: "nl-sv-no-da-is-af",
            file: .init(name: "nl-sv-no-da-is-af.tzf", size: 38_278_216, sha256: "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234"),
            languages: [.init("nl"), .init("sv"), .init("no", engine: "no-Bokmål"), .init("nn", engine: "no-Nynorsk"), .init("da"), .init("is"), .init("af")]
        ),
        TinyASRPack(
            id: "pl-cs-sk",
            file: .init(name: "pl-cs-sk.tzf", size: 31_813_763, sha256: "66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd"),
            languages: [.init("pl"), .init("cs"), .init("sk")]
        ),
        TinyASRPack(
            id: "tr-az",
            file: .init(name: "tr-az.tzf", size: 31_313_496, sha256: "8c24de3262e4615cb0734a32be7ebf9e48eaddf60d9a9bfd4f95d16bb0691a78"),
            languages: [.init("tr"), .init("az")]
        ),
        TinyASRPack(
            id: "el",
            file: .init(name: "el.tzf", size: 35_845_004, sha256: "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361"),
            languages: [.init("el")]
        ),
        TinyASRPack(
            id: "ro-sq",
            file: .init(name: "ro-sq.tzf", size: 36_809_390, sha256: "3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91"),
            languages: [.init("ro"), .init("sq")]
        ),
        TinyASRPack(
            id: "hu-fi-et",
            file: .init(name: "hu-fi-et.tzf", size: 37_774_766, sha256: "1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353"),
            languages: [.init("hu"), .init("fi"), .init("et")]
        ),
        TinyASRPack(
            id: "bg-sr-hr-bs-sl-mk",
            file: .init(name: "bg-sr-hr-bs-sl-mk.tzf", size: 36_792_910, sha256: "5a0818f88129b4ca15a6e5684901329a056661d9b8b8025d69ac8bb242d9d189"),
            languages: [.init("bg"), .init("sr"), .init("sr-Latn", engine: "sr_latn"), .init("hr"), .init("bs"), .init("sl"), .init("mk")]
        ),
        TinyASRPack(
            id: "lt-lv",
            file: .init(name: "lt-lv.tzf", size: 36_807_639, sha256: "908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991"),
            languages: [.init("lt"), .init("lv")]
        ),
        TinyASRPack(
            id: "be",
            file: .init(name: "be.tzf", size: 36_771_925, sha256: "550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744"),
            languages: [.init("be")]
        ),
        TinyASRPack(
            id: "zh",
            file: .init(name: "zh.tzf", size: 37_248_428, sha256: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59"),
            languages: [.init("zh", engine: "zh-Hans"), .init("zh-Hans"), .init("zh-Hant")]
        ),
        TinyASRPack(
            id: "yue",
            file: .init(name: "yue.tzf", size: 39_728_127, sha256: "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e"),
            languages: [.init("yue")]
        ),
        TinyASRPack(
            id: "ja",
            file: .init(name: "ja.tzf", size: 38_764_152, sha256: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7"),
            languages: [.init("ja")]
        ),
        TinyASRPack(
            id: "ko",
            file: .init(name: "ko.tzf", size: 37_771_646, sha256: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"),
            languages: [.init("ko")]
        ),
        TinyASRPack(
            id: "ar",
            file: .init(name: "ar.tzf", size: 31_288_180, sha256: "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3"),
            languages: [.init("ar")]
        ),
        TinyASRPack(
            id: "he",
            file: .init(name: "he.tzf", size: 37_799_563, sha256: "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365"),
            languages: [.init("he")]
        ),
        TinyASRPack(
            id: "fa",
            file: .init(name: "fa.tzf", size: 35_815_690, sha256: "88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f"),
            languages: [.init("fa")]
        ),
        TinyASRPack(
            id: "hi-mr-ur",
            file: .init(name: "hi-mr-ur.tzf", size: 31_845_582, sha256: "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed"),
            languages: [.init("hi"), .init("mr"), .init("ur")]
        ),
        TinyASRPack(
            id: "bn",
            file: .init(name: "bn.tzf", size: 35_834_382, sha256: "acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791"),
            languages: [.init("bn")]
        ),
        TinyASRPack(
            id: "gu-bn-pa-si-or-as",
            file: .init(name: "gu-bn-pa-si-or-as.tzf", size: 38_290_793, sha256: "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d"),
            languages: [.init("gu"), .init("pa"), .init("si"), .init("or"), .init("as"), .init("bn")]
        ),
        TinyASRPack(
            id: "ta-te-kn-ml",
            file: .init(name: "ta-te-kn-ml.tzf", size: 38_749_394, sha256: "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853"),
            languages: [.init("ta"), .init("te"), .init("kn"), .init("ml")]
        ),
        TinyASRPack(
            id: "id-ms",
            file: .init(name: "id-ms.tzf", size: 31_307_736, sha256: "5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac"),
            languages: [.init("id"), .init("ms")]
        ),
        TinyASRPack(
            id: "vi",
            file: .init(name: "vi.tzf", size: 36_794_068, sha256: "57435cb0ccc03aabd571b15fe550dcb5474f7abc75d4e7f541aaa7d5cf6d25fe"),
            languages: [.init("vi")]
        ),
        TinyASRPack(
            id: "th-lo",
            file: .init(name: "th-lo.tzf", size: 36_804_870, sha256: "0293cfe94a3a344c308365e348570427d6436f7bcc737da961d69eedc4c2b7d8"),
            languages: [.init("th"), .init("lo")]
        ),
        TinyASRPack(
            id: "my",
            file: .init(name: "my.tzf", size: 35_838_550, sha256: "d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce"),
            languages: [.init("my")]
        ),
        TinyASRPack(
            id: "en-km",
            file: .init(name: "en-km.tzf", size: 30_127_841, sha256: "3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590"),
            languages: [.init("km"), .init("en")]
        ),
        TinyASRPack(
            id: "uz",
            file: .init(name: "uz.tzf", size: 34_192_838, sha256: "28593eb4d94907077162a508c3953913e25ee1ae7e1c49888812e86e4a955546"),
            languages: [.init("uz", engine: "uz-Latn"), .init("uz-Latn"), .init("uz-Cyrl")]
        ),
        TinyASRPack(
            id: "kk-ky",
            file: .init(name: "kk-ky.tzf", size: 37_766_858, sha256: "9af0bc3bb49824d7c5e02a9f81118b19d5d8984af75479a8ab18e8e0ccc7bd12"),
            languages: [.init("kk"), .init("ky")]
        ),
        TinyASRPack(
            id: "tg",
            file: .init(name: "tg.tzf", size: 36_742_394, sha256: "362f72d70df36b7c7dfeb78b440165d2c3035468dcb39eed0997aa371ebe2f69"),
            languages: [.init("tg")]
        ),
        TinyASRPack(
            id: "tk",
            file: .init(name: "tk.tzf", size: 36_778_359, sha256: "17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967"),
            languages: [.init("tk")]
        ),
        TinyASRPack(
            id: "tt-ba",
            file: .init(name: "tt-ba.tzf", size: 37_754_681, sha256: "3417ec872ce7cd9fff0935534a01d788d05b66d5c3e1b6c84f2b46d020442052"),
            languages: [.init("tt"), .init("ba")]
        ),
        TinyASRPack(
            id: "mn",
            file: .init(name: "mn.tzf", size: 36_715_471, sha256: "4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295"),
            languages: [.init("mn")]
        ),
        TinyASRPack(
            id: "ka-hy",
            file: .init(name: "ka-hy.tzf", size: 36_813_389, sha256: "28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b"),
            languages: [.init("ka"), .init("hy")]
        ),
        TinyASRPack(
            id: "ku",
            file: .init(name: "ku.tzf", size: 36_787_158, sha256: "142e1985f19571e75761fecd7d40d27d67f6c21090e4245cdebbb28205b08ae8"),
            languages: [.init("ku", engine: "ku-Kurmanji"), .init("ckb", engine: "ku-Sorani")]
        ),
        TinyASRPack(
            id: "am",
            file: .init(name: "am.tzf", size: 36_730_123, sha256: "51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827"),
            languages: [.init("am")]
        ),
    ]

    /// What the user chooses from: every language once, in each of its scripts.
    static let languages: [TinyASRLanguage] = {
        var seen = Set<String>()
        return packs.flatMap { pack in
            // Of `zh` and `zh-Hans`, which are the same to the model, the one that names the script.
            pack.languages.filter { language in
                !pack.languages.contains { $0.engineCode == language.engineCode && $0.code.count > language.code.count }
            }
        }.filter { seen.insert($0.code).inserted }
    }()

    static func pack(_ id: String) -> TinyASRPack? {
        packs.first { $0.id == id }
    }

    /// The TypeWhisper codes that lead to these languages.
    static func languageCodes(of targets: [TinyASRTarget]) -> [String] {
        var seen = Set<String>()
        return targets
            .flatMap { target in target.pack.languages.filter { $0.engineCode == target.language.engineCode } }
            .map(\.code)
            .filter { seen.insert($0).inserted }
    }

    /// The pack and spelling for a TypeWhisper language code such as `de`, `pt-BR` or `zh-Hant-TW`,
    /// or nil when no pack in `packs` has the language.
    static func target(for code: String, in packs: [TinyASRPack]) -> TinyASRTarget? {
        let parts = code.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        guard let first = parts.first?.lowercased() else { return nil }
        let base = ["nb": "no", "iw": "he", "cmn": "zh"][first] ?? first
        let script = parts.dropFirst().first { $0.count == 4 }
            ?? (base == "zh" && parts.dropFirst().contains { ["TW", "HK", "MO"].contains($0.uppercased()) } ? "Hant" : nil)
        for candidate in [script.map { "\(base)-\($0)" }, base].compactMap({ $0 }) {
            for pack in packs {
                if let language = pack.languages.first(where: { $0.code.caseInsensitiveCompare(candidate) == .orderedSame }) {
                    return TinyASRTarget(pack: pack, language: language)
                }
            }
        }
        return nil
    }

    /// One target per language, for telling the languages apart.
    static func detectionTargets(among codes: [String], in packs: [TinyASRPack]) -> [TinyASRTarget] {
        var seen = Set<String>()
        return codes.compactMap { target(for: $0, in: packs) }.filter { seen.insert(baseCode($0.language.code)).inserted }
    }

    static func baseCode(_ code: String) -> String {
        code.split(separator: "-").first.map(String.init) ?? code
    }
}
