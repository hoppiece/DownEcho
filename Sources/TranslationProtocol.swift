import Foundation

enum TranslationTarget: String, CaseIterable {
    case automatic, japanese, english
}

// Only whole, bounded examples cross the XPC boundary. No audio, file
// paths, timestamps, speaker names or persistent conversation identifier.
struct TranslationPair: Codable, Equatable {
    static let limit = 3
    let source: String
    let translation: String

    var valid: Bool {
        source.utf8.count + translation.utf8.count <= 3072 &&
        source.contains { !$0.isWhitespace } && translation.contains { !$0.isWhitespace }
    }

    static func decode(_ data: Data) -> [Self]? {
        guard data.count <= 65_536,
              let pairs = try? JSONDecoder().decode([Self].self, from: data),
              pairs.count <= limit, pairs.allSatisfy(\.valid) else { return nil }
        return pairs
    }
}

@objc(DownEchoTranslationService)
protocol TranslationService {
    func translate(_ text: String, target: String, draft: Bool, context: Data, weights: FileHandle,
                   reply: @escaping (String?, UInt64) -> Void)
    func cancel()
}
