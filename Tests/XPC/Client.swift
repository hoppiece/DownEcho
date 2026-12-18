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
            for (input, lang) in [("The next meeting is at ten tomorrow morning.", "japanese"),
                                  ("明日の会議は午前十時です。", "english"),
                                  ("The meeting starts tomorrow morning.", "automatic")] {
                let ready = DispatchSemaphore(value: 0)
                proxy.translate(input, target: real ? lang : "invalid", draft: draft, weights: handle) { output, bytes in
                    if real {
                        guard let out = output, !out.isEmpty, bytes > 0,
                              lang != "english" ? out.contains("会議") : out.lowercased().contains("meeting")
                        else { print("FAIL \(size)B \(lang)", output ?? "no output"); exit(1) }
                        print("PASS \(size)B \(lang)", out)
                    } else if output != nil { exit(1) }
                    ready.signal()
                }
                guard ready.wait(timeout: .now() + 90) == .success else { print("XPC timeout"); exit(1) }
            }
        }
        print("PASS translation service round trip")
    }
}
