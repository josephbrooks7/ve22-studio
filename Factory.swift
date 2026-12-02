import Foundation

/// Factory memories of the VE-22.
///
/// Names and categories come from the Parameter Guide sound list (U01–U50).
/// The sound list says the preset memories repeat the factory sounds; the
/// supplied pedal photos confirm P01–P04 match U01–U04, so P01–P50 use the
/// same list. Full factory settings are not published and have not been
/// read from the pedal. Each entry records where its settings come from.
enum VE22Factory {
    struct Sound {
        let category: String
        let name: String
        /// Settings shown on the play screen in the supplied pedal photos.
        let photo: [String: String]
        /// Settings implied by the factory name only.
        let fromName: [String: String]
    }

    private static func sound(_ category: String, _ name: String,
                              photo: [String: String] = [:], name hints: [String: String] = [:]) -> Sound {
        Sound(category: category, name: name, photo: photo, fromName: hints)
    }

    private static func harmony(_ type: String) -> [String: String] { ["HARMONY/SW": "ON", "HARMONY/TYPE": type] }
    private static func effect(_ type: String) -> [String: String] { ["EFFECT/SW": "ON", "EFFECT/TYPE": type] }
    private static func echo(_ type: String) -> [String: String] { ["ECHO/SW": "ON", "ECHO/TYPE": type] }

    private static func photo(_ harmonyType: String, echoType: String, extra: [String: String] = [:]) -> [String: String] {
        var result = ["HARMONY/TYPE": harmonyType, "HARMONY/KEY": "C/Am", "EFFECT/TYPE": "CHORUS",
                      "EFFECT/C:DEPTH": "25", "ECHO/TYPE": echoType, "ECHO/LEVEL": "50"]
        result.merge(extra) { _, new in new }
        return result
    }

    static let sounds: [Sound] = [
        sound("HARMONY", "↓4 HARMONY", photo: photo("↓4", echoType: "HALL"), name: harmony("↓4")),
        sound("HARMONY", "↑3, ↓4 HARMONY", photo: photo("↑3 ↓4", echoType: "HALL"), name: harmony("↑3 ↓4")),
        sound("HARMONY", "TRIPLE VOICE", photo: photo("TRIPLE", echoType: "HALL", extra: ["HARMONY/V1 DEPTH": "LIGHT"]), name: harmony("TRIPLE")),
        sound("ECHO", "CATHEDRAL", photo: photo("↓4", echoType: "DL+HALL"), name: ["ECHO/SW": "ON"]),
        sound("ECHO", "HAZY WRAPPED", name: ["ECHO/SW": "ON"]),
        sound("MUSIC", "UK GARAGE"),
        sound("MUSIC", "HYPER POP"),
        sound("EFFECT", "FLANGER", name: effect("FLANGER")),
        sound("EFFECT", "DIST+FLANGER", name: effect("DIST+FL")),
        sound("SFX", "ROBOT", name: effect("PTC CRCT").merging(["EFFECT/PTC MODE": "ROBOT"]) { a, _ in a }),
        sound("SFX", "RING MOD", name: effect("RING MOD")),
        sound("SFX", "HAUNTED"),
        sound("HARMONY", "↑3 HARMONY", name: harmony("↑3")),
        sound("HARMONY", "↓6, ↓4 HARMONY", name: harmony("↓6 ↓4")),
        sound("HARMONY", "↑3, ↑5 HARMONY", name: harmony("↑3 ↑5")),
        sound("HARMONY", "↑3, ↑5 ELECTRIC", name: harmony("↑3 ↑5").merging(effect("PTC CRCT")) { a, _ in a }
            .merging(["EFFECT/PTC MODE": "ELECTRIC"]) { a, _ in a }),
        sound("HARMONY", "DOUBLE VOICE", name: harmony("DOUBLE")),
        sound("HARMONY", "6 VOICE", name: ["HARMONY/SW": "ON"]),
        sound("HARMONY", "↓4 + DOUBLE", name: harmony("↓4+DBL")),
        sound("HARMONY", "↑3 + DOUBLE", name: harmony("↑3+DBL")),
        sound("ECHO", "ROCK", name: ["ECHO/SW": "ON"]),
        sound("ECHO", "POP", name: ["ECHO/SW": "ON"]),
        sound("ECHO", "BALLAD", name: ["ECHO/SW": "ON"]),
        sound("ECHO", "OLDIES", name: ["ECHO/SW": "ON"]),
        sound("ECHO", "ROOM", name: echo("ROOM")),
        sound("ECHO", "HALL", name: echo("HALL")),
        sound("ECHO", "ARENA", name: ["ECHO/SW": "ON"]),
        sound("ECHO", "SNOWY", name: ["ECHO/SW": "ON"]),
        sound("ECHO", "CAVE", name: ["ECHO/SW": "ON"]),
        sound("MUSIC", "HIP HOP"),
        sound("MUSIC", "BEAT BOX"),
        sound("MUSIC", "RAP"),
        sound("MUSIC", "TRAP"),
        sound("MUSIC", "DIGICORE"),
        sound("EFFECT", "LIGHT ENHANCE", name: ["DYNAMICS/SW": "ON"]),
        sound("EFFECT", "BRIGHT ENHANCE", name: ["DYNAMICS/SW": "ON"]),
        sound("EFFECT", "VIBRATO", name: effect("VIBRATO")),
        sound("EFFECT", "CHORUS", name: effect("CHORUS")),
        sound("EFFECT", "PHASER", name: effect("PHASER")),
        sound("EFFECT", "DISTORTION", name: effect("DIST")),
        sound("EFFECT", "PITCH CORRECT", name: effect("PTC CRCT")),
        sound("EFFECT", "CHROMATIC", name: effect("PTC CRCT").merging(["EFFECT/PTC SCALE": "CHROM"]) { a, _ in a }),
        sound("INSTRUMENT", "HARMONICA"),
        sound("INSTRUMENT", "HORN SOLO"),
        sound("INSTRUMENT", "HORN SOLO 2"),
        sound("SFX", "RADIO", name: effect("RADIO")),
        sound("SFX", "LO-FI", name: effect("LO-FI")),
        sound("SFX", "SLICER", name: effect("SLICER")),
        sound("SFX", "HIGH to LOW"),
        sound("SFX", "LOW to HIGH")
    ]

    /// Factory sound for a slot, if the sound list names one.
    static func sound(for slot: String) -> Sound? {
        guard slot.count == 3, let number = Int(slot.dropFirst()), (1...50).contains(number) else { return nil }
        return sounds[number - 1]
    }

    /// How much of a factory memory's content is known.
    static func provenance(for slot: String) -> String {
        guard let sound = sound(for: slot) else { return "Initial settings. Factory content not published." }
        if !sound.photo.isEmpty { return "Name from BOSS sound list; types and levels from the pedal's play screen. Other settings not read from the pedal." }
        if !sound.fromName.isEmpty { return "Name from BOSS sound list; block type implied by the name. Other settings not read from the pedal." }
        return "Name from BOSS sound list. Settings not published and not read from the pedal."
    }

    static func patch(for slot: String) -> VE22Patch {
        var patch = VE22Patch.initial(name: sound(for: slot)?.name ?? "INIT MEMORY")
        guard let sound = sound(for: slot) else { return patch }
        patch.origin = .factory
        for (id, text) in sound.fromName.merging(sound.photo, uniquingKeysWith: { _, photo in photo }) {
            guard let parameter = VE22Catalog.byId[id] else { continue }
            if let choices = parameter.choices, let index = choices.firstIndex(of: text) {
                patch.values[id] = index
            } else if let number = Int(text) {
                patch.values[id] = number
            }
        }
        return patch
    }
}
