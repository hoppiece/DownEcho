import Foundation

enum TranslationTarget: String, CaseIterable {
    case automatic, japanese, english
}

// No file paths, audio, network credentials or transcript history cross this boundary.
@objc(DownEchoTranslationService)
protocol TranslationService {
    func translate(_ text: String, target: String, draft: Bool, weights: FileHandle,
                   reply: @escaping (String?, UInt64) -> Void)
    func cancel()
}
