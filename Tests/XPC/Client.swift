import Foundation

// This host uses the same signed XPC service and llama framework as the app.
// By default CI checks only IPC. --models is an explicit local opt-in.
@main
struct Client {
    static func main() {
        let service = Bundle.main.bundleIdentifier! + ".Translation"
        let connection = NSXPCConnection(serviceName: service)
        connection.remoteObjectInterface = NSXPCInterface(with: TranslationService.self)
        connection.resume()
        defer { connection.invalidate() }
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            print("XPC failure:", error.localizedDescription)
            exit(1)
        } as! TranslationService
        let real = CommandLine.arguments.contains("--models")
        if real {
            let saved = UserDefaults(suiteName: "local.downecho.app")?.string(forKey: TranslationModels.key)
            guard saved == TranslationModels.receipt else {
                print("Install the translation models in DownEcho after reviewing PFN’s license.")
                exit(1)
            }
        }
        for draft in [true, false] {
            let size = draft ? "0.8" : "2"
            let file = draft ? TranslationModels.draft : TranslationModels.final
            let url = TranslationModels.store.directory.appendingPathComponent(file.name)
            guard let handle = real ? try? file.verifiedHandle(url) : try? FileHandle(forReadingFrom: Bundle.main.executableURL!) else {
                print("Missing or unverified model")
                exit(1)
            }
            func request(_ input: String, lang: String, context: Data, matches: @escaping (String) -> Bool) {
                let ready = DispatchSemaphore(value: 0)
                proxy.translate(input, target: lang, draft: draft, context: context, weights: handle) { output, bytes in
                    if real {
                        guard let out = output, !out.isEmpty, bytes > 0, matches(out)
                        else { print("FAIL \(size)B \(lang)", output ?? "no output"); exit(1) }
                        print("PASS \(size)B \(lang)", out)
                    } else if output != nil { exit(1) }
                    ready.signal()
                }
                guard ready.wait(timeout: .now() + 90) == .success else { print("XPC timeout"); exit(1) }
            }
            if !real {
                request("test", lang: "invalid", context: Data("[]".utf8)) { _ in false }
                request("test", lang: "japanese", context: Data("{}".utf8)) { _ in false }
                continue
            }
            let empty = Data("[]".utf8)
            request("The next meeting is at ten tomorrow morning.", lang: "japanese", context: empty) { $0.contains("会議") }
            request("明日の会議は午前十時です。", lang: "english", context: empty) { $0.lowercased().contains("meeting") }
            request("The meeting starts tomorrow morning.", lang: "automatic", context: empty) { $0.contains("会議") }
            let history = try! JSONEncoder().encode([
                TranslationPair(source: "We have a workshop tomorrow.", translation: "明日はワークショップがあります。"),
                TranslationPair(source: "東京で開催します。", translation: "It will be held in Tokyo."),
                TranslationPair(source: "How many people registered for the workshop?",
                                translation: "ワークショップには何人申し込みましたか？")
            ])
            request("About thirty.", lang: "automatic", context: history) { $0.contains("人") }
            request("明日の会議は午前十時です。", lang: "automatic", context: history) {
                $0.lowercased().contains("meeting")
            }
        }
        print("PASS translation service round trip")
    }
}
