import Foundation

/// The naming rules for tags and aliases (ARCHITECTURE.md, D4).
///
/// - A name is stored in its *normalised* form: Unicode NFC, trimmed, with runs of inner spaces
///   collapsed to one space. It must not be empty, may hold at most `maximumLength` Unicode scalars
///   (counted after NFC), and must not contain control characters, line breaks or invisible
///   formatting characters (zero-width space, byte-order mark, bidirectional controls…). The joiners
///   ZWJ and ZWNJ and emoji tag characters stay allowed: emoji sequences and some scripts need them.
/// - Two names are the same tag name when their *keys* are equal. The key folds case (full Unicode
///   case folding, the same on every locale: "Straße" = "STRASSE", "İ" ≠ "i") and width ("ＡＢＣ" =
///   "ABC", "ｶﾒﾗ" = "カメラ"), and nothing else: accents stay distinct ("Café" ≠ "Cafe") and so do
///   other compatibility forms ("x²" ≠ "x2", "ﬁle" ≠ "file").
///
/// The key is computed in Swift, never by SQLite (whose `NOCASE` only folds ASCII), and is not stored
/// (the schema has no column for it until v3).
public enum TagName {
    /// The longest name accepted, in Unicode scalars after NFC.
    public static let maximumLength = 120

    /// Why a name was refused.
    public enum Problem: Error, Equatable, Sendable {
        case empty
        case tooLong(length: Int)
        /// A character that is invisible or can't be part of a name, as "U+200B".
        case invalidCharacter(String)
    }

    /// The name as it is stored, or the reason it can't be.
    public static func normalize(_ raw: String) throws(Problem) -> String {
        // Spaces, tabs and line breaks at either end are only trimmed (a pasted name often ends with a
        // newline); inside the name, tabs and line breaks are refused.
        let composed = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        for scalar in composed.unicodeScalars where !isAllowed(scalar) {
            throw .invalidCharacter(String(format: "U+%04X", scalar.value))
        }
        // Collapse runs of space separators (U+0020, no-break space, ideographic space…) into one space.
        var collapsed = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in composed.unicodeScalars {
            if scalar.properties.generalCategory == .spaceSeparator {
                pendingSpace = true
                continue
            }
            if pendingSpace, !collapsed.isEmpty { collapsed.append(" ") }
            pendingSpace = false
            collapsed.append(scalar)
        }
        let name = String(collapsed).precomposedStringWithCanonicalMapping
        guard !name.isEmpty else { throw .empty }
        let length = name.unicodeScalars.count
        guard length <= maximumLength else { throw .tooLong(length: length) }
        return name
    }

    /// The identity of a normalised name: two names with the same key are the same name.
    public static func key(_ name: String) -> String {
        fold(name, options: [.caseInsensitive, .widthInsensitive])
    }

    /// A looser key for finding tags as the user types: also ignores accents, so "cafe" suggests
    /// both "Café" and "Cafe". Never used for identity.
    public static func searchKey(_ name: String) -> String {
        fold(name, options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive])
    }

    /// Whether `name` (normalised or not) is a valid name.
    public static func isValid(_ raw: String) -> Bool {
        (try? normalize(raw)) != nil
    }

    // MARK: - Implementation

    /// One fixed locale, so the key never depends on the user's language (a Turkish locale would
    /// otherwise fold "I" to "ı").
    private static let foldingLocale = Locale(identifier: "en_US_POSIX")

    private static func fold(_ name: String, options: String.CompareOptions) -> String {
        let composed = name.precomposedStringWithCanonicalMapping
        // Full case folding maps the Latin and Armenian ligatures (U+FB00–FB06, U+FB13–FB17) to their
        // letters ("ﬁ" → "fi"). The approved rules keep compatibility forms distinct (D4, case 6), so
        // ligatures are copied unfolded and only the text between them is folded.
        var result = ""
        var run = String.UnicodeScalarView()
        func flush() {
            guard !run.isEmpty else { return }
            result += String(run).folding(options: options, locale: foldingLocale)
            run = String.UnicodeScalarView()
        }
        for scalar in composed.unicodeScalars {
            if isLigature(scalar) {
                flush()
                result.unicodeScalars.append(scalar)
            } else {
                run.append(scalar)
            }
        }
        flush()
        return result.precomposedStringWithCanonicalMapping
    }

    private static func isLigature(_ scalar: Unicode.Scalar) -> Bool {
        (0xFB00...0xFB06).contains(scalar.value) || (0xFB13...0xFB17).contains(scalar.value)
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator, .surrogate:
            return false
        case .format:
            // ZWNJ, ZWJ (emoji sequences, Indic and Persian text) and emoji tag characters (subdivision
            // flags) are allowed; every other format character is invisible and refused.
            return value == 0x200C || value == 0x200D || (0xE0020...0xE007F).contains(value)
        default:
            // Noncharacters are never meant to be interchanged.
            if (0xFDD0...0xFDEF).contains(value) || value & 0xFFFE == 0xFFFE { return false }
            return true
        }
    }
}

extension TagName.Problem: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .empty:
            String(localized: "A tag name can’t be empty.")
        case .tooLong(let length):
            String(localized: "A tag name can have at most \(TagName.maximumLength) characters; this one has \(length).")
        case .invalidCharacter(let code):
            String(localized: "A tag name can’t contain invisible or control characters (\(code)).")
        }
    }
}
