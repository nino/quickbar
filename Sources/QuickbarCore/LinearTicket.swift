import Foundation

/// A Linear issue identifier such as "ENG-3509", typed or pasted into the bar.
public struct LinearTicket: Equatable, Sendable {
    /// Upper-cased, e.g. "ENG-3509".
    public let identifier: String
    public let webURL: URL
    /// Opens the issue in the Linear desktop app, which registers `linear://`.
    public let appURL: URL

    /// Team keys are letters and digits starting with a letter; Linear caps
    /// them at a handful of characters. The number has no leading zero.
    public static func detect(_ input: String, workspace: String) -> LinearTicket? {
        let slug = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slug.isEmpty,
              slug.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }

        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.utf8.count <= 20, let dash = s.firstIndex(of: "-") else { return nil }
        let team = s[..<dash]
        let number = s[s.index(after: dash)...]
        guard (1...10).contains(team.count),
              team.first!.isLetter,
              team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              (1...7).contains(number.count),
              number.first != "0",
              number.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }

        let identifier = team.uppercased() + "-" + number
        let path = "\(slug)/issue/\(identifier)"
        guard let web = URL(string: "https://linear.app/" + path),
              let app = URL(string: "linear://" + path)
        else { return nil }
        return LinearTicket(identifier: identifier, webURL: web, appURL: app)
    }
}
