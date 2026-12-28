import CoreGraphics
import Foundation

/// Kinds of private details that can be recognised in text.
enum PrivateKind: String, CaseIterable {
    case password, key, card, account, idNumber, email, phone

    var label: String {
        switch self {
        case .password: return "Password"
        case .key: return "Key or token"
        case .card: return "Card number"
        case .account: return "Bank account"
        case .idNumber: return "ID number"
        case .email: return "Email"
        case .phone: return "Phone number"
        }
    }
}

/// Spots private details in a line of text. Numbers that carry a check digit must pass it, so an
/// order number isn't taken for a card. No names or addresses: those can't be told apart from other words.
enum PrivateDetails {
    struct Match {
        let kind: PrivateKind
        let range: Range<String.Index>
    }

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = [.caseInsensitive]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let secretLabel = #"(?:password|passwd|passcode|passphrase|pwd|has[łlt]o|kennwort|passwort|contraseña|mot de passe|secret(?:[ _-]?key)?|api[ _-]?key|access[ _-]?key|private[ _-]?key|(?:access|auth|api|bearer)[ _-]?token|client[ _-]?secret)"#
    private static let labelled = regex(secretLabel + #"["']?\s*(?:[:=]|\bis\b)\s*["']?([^\s"',;]{4,})"#)
    private static let labelOnly = regex("^\\W*(?:[\\w ]{0,14}\\s)?" + secretLabel + #"\W*$"#)
    private static let bearer = regex(#"\bBearer\s+([A-Za-z0-9._~+/=-]{16,})"#)
    private static let knownKey = regex(#"(?<![A-Za-z0-9])(?:sk|pk|rk)[-_](?:live|test|proj|ant|or)?[-_]?[A-Za-z0-9_-]{16,}|(?<![A-Za-z0-9])(?:gh[pousr]_|github_pat_|glpat-|npm_|hf_|xox[abeprs]-|ya29\.|AIza|SG\.)[A-Za-z0-9._-]{12,}|(?<![A-Za-z0-9])(?:AKIA|ASIA)[A-Z0-9]{14,}|\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9._-]{10,}"#, [])
    private static let longToken = regex(#"(?<![A-Za-z0-9/._-])[A-Za-z0-9_+=-]{24,}(?![A-Za-z0-9/._-])"#, [])
    // Text recognition may read @ as © and put a space after a dot.
    private static let email = regex(#"[A-Z0-9][A-Z0-9._%+-]*\s?[@©]\s?[A-Z0-9-]+(?:\.[A-Z0-9-]+)*\.\s?[A-Z]{2,}"#)
    private static let account = regex(#"(?<![A-Z0-9])[A-Z]{2}\d{2}(?:[ -]?[A-Z0-9]{2,4}){3,8}(?![A-Z0-9])"#, [])
    /// Written in fours like an account or card number. Taken as one even when its check digits
    /// are wrong: one misread digit is far more likely than something else looking like this.
    private static let accountInFours = regex(#"(?<![A-Z0-9])[A-Z]{2}\d{2}(?: \d{4}){3,6}(?: \d{1,4})?(?![A-Z0-9])"#, [])
    private static let cardInFours = regex(#"(?<![\d.,-])[3-6]\d{3}([ -])\d{4}\1\d{4}\1\d{4}(?![\d.,-])"#, [])
    private static let digits = regex(#"(?<![\w.,/:-])\+?\(?\d(?:[ ().\u2013-]{0,2}\d){7,27}(?![\w/:]|[.,-]\d)"#, [])

    static func find(in text: String) -> [Match] {
        var found: [Match] = []
        func add(_ kind: PrivateKind, _ range: Range<String.Index>) {
            // The first kind to claim a piece of text keeps it.
            guard !found.contains(where: { $0.range.overlaps(range) }) else { return }
            found.append(Match(kind: kind, range: range))
        }
        func each(_ regex: NSRegularExpression, group: Int = 0, _ body: (Range<String.Index>, String) -> Void) {
            for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range(at: group), in: text) { body(r, String(text[r])) }
            }
        }
        each(knownKey) { r, _ in add(.key, r) }
        each(bearer, group: 1) { r, _ in add(.key, r) }
        each(email) { r, _ in add(.email, r) }
        each(labelled, group: 1) { r, value in
            if !isPlaceholder(value) { add(.password, r) }
        }
        each(account) { r, value in
            if isIBAN(value) { add(.account, r) }
        }
        each(accountInFours) { r, _ in add(.account, r) }
        each(cardInFours) { r, _ in add(.card, r) }
        each(digits) { r, value in
            if let kind = kind(ofNumber: value) { add(kind, r) }
        }
        each(longToken) { r, value in
            if looksRandom(value) { add(.key, r) }
        }
        return found
    }

    /// A field's label standing alone ("Password", "API key:"); its value is then in a box of its own.
    static func isSecretLabel(_ text: String) -> Bool {
        text.count < 40 && labelOnly.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Whether a text next to such a label is a secret and not another word of the page.
    static func looksLikeSecret(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.count >= 6, !t.contains(" "), !isPlaceholder(t) else { return false }
        return t.contains(where: \.isNumber) && t.contains(where: \.isLetter)
    }

    /// Dots shown instead of a password, or a word about it.
    private static func isPlaceholder(_ value: String) -> Bool {
        guard Set(value).count > 2, value.contains(where: { $0.isLetter || $0.isNumber }) else { return true }
        let words: Set<String> = ["required", "optional", "invalid", "incorrect", "string", "null", "none", "true", "false", "undefined", "here",
                                  "hidden", "strong", "weak", "process.env", "changed", "expired", "forgotten", "protected", "click", "enter", "your", "must", "should", "wrong", "correct", "empty", "reset"]
        return words.contains(value.lowercased().trimmingCharacters(in: .punctuationCharacters))
    }

    // MARK: Numbers

    private static func kind(ofNumber text: String) -> PrivateKind? {
        let d = text.compactMap(\.wholeNumberValue)
        let groups = text.split(whereSeparator: { !$0.isNumber }).map(\.count)
        if (13...19).contains(d.count), !text.hasPrefix("+"), (3...6).contains(d[0]), Set(d).count > 1, passesLuhn(d) { return .card }
        // A Polish account number is often written without its country letters.
        if d.count == 26, isIBAN("PL" + d.map(String.init).joined()) { return .account }
        if d.count == 11, groups.count == 1, isPESEL(d) { return .idNumber }
        if groups == [3, 2, 4], text.contains("-"), d[0] != 9, d.prefix(3) != [0, 0, 0] { return .idNumber }
        guard (9...15).contains(d.count) else { return nil }
        if text.hasPrefix("+") { return .phone }
        // Without a + it needs a phone's spacing; dates, times and addresses of computers don't have it.
        guard groups.count >= 3, groups.allSatisfy({ (1...4).contains($0) }), groups.last! >= 2 else { return nil }
        if text.filter({ $0 == "." }).count == 3, groups.count == 4 { return nil }
        if (groups[0] == 4 && groups[1] == 2) || groups.prefix(3) == [2, 2, 4] { return nil }
        return .phone
    }

    static func passesLuhn(_ digits: [Int]) -> Bool {
        var sum = 0
        for (i, d) in digits.reversed().enumerated() {
            let v = i % 2 == 1 ? d * 2 : d
            sum += v > 9 ? v - 9 : v
        }
        return sum % 10 == 0
    }

    static func isIBAN(_ text: String) -> Bool {
        let s = text.uppercased().filter { $0.isLetter || $0.isNumber }
        guard (15...34).contains(s.count) else { return false }
        var rest = 0
        for c in s.dropFirst(4) + s.prefix(4) {
            guard let v = Int(String(c), radix: 36) else { return false }
            rest = (v > 9 ? rest * 100 + v : rest * 10 + v) % 97
        }
        return rest == 1
    }

    /// The Polish national number: a date of birth, a serial number and a check digit.
    static func isPESEL(_ d: [Int]) -> Bool {
        let month = (d[2] * 10 + d[3]) % 20, day = d[4] * 10 + d[5]
        guard (1...12).contains(month), (1...31).contains(day) else { return false }
        let sum = zip([1, 3, 7, 9, 1, 3, 7, 9, 1, 3], d).reduce(0) { $0 + $1.0 * $1.1 }
        return (10 - sum % 10) % 10 == d[10]
    }

    /// Long mixed strings are keys; long words, file names and IDs written with dashes aren't.
    private static func looksRandom(_ s: String) -> Bool {
        let digits = s.filter(\.isNumber).count
        if s.count >= 32, s.allSatisfy(\.isHexDigit), digits > 4, digits < s.count { return true }
        if s.filter({ $0 == "-" || $0 == "_" }).count >= 3 { return false }
        guard digits >= 3, s.contains(where: \.isUppercase), s.contains(where: \.isLowercase) else { return false }
        let counts = Dictionary(grouping: s, by: { $0 }).values.map { Double($0.count) / Double(s.count) }
        return counts.reduce(0) { $0 - $1 * log2($1) } > 3.7
    }
}
