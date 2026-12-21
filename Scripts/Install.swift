import AppKit
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 4 else { fail("Run make install.") }
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let staged = URL(fileURLWithPath: CommandLine.arguments[2])
let original = CommandLine.arguments[3]
func running() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: "local.downecho.app").filter {
        $0.bundleURL?.resolvingSymlinksInPath().path == destination.path && !$0.isTerminated
    }
}
func checkDestination() {
    var info = stat()
    if lstat(destination.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFDIR, "\(info.st_dev):\(info.st_ino)" == original else {
            fail("Destination changed during build. No replacement made.")
        }
    } else if errno != ENOENT || original != "absent" {
        fail("Destination unavailable. No replacement made.")
    }
}

checkDestination()
let opened = running()
if !opened.isEmpty {
    print("Requesting a normal quit. Review any save or recording prompts in DownEcho.")
    for app in opened {
        app.activate()
        guard app.terminate() else { fail("Quit cancelled. The installed app was not changed.") }
    }
    let deadline = Date().addingTimeInterval(90)
    while !running().isEmpty {
        guard Date() < deadline else { fail("DownEcho is still open. The installed app was not changed.") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }
}
checkDestination()
guard running().isEmpty else { fail("DownEcho reopened. Installation cancelled.") }
// The stage is on the same volume. One rename leaves a complete app at
// the target even if the installer is interrupted during replacement.
let mode = original == "absent" ? RENAME_EXCL : RENAME_SWAP
guard renamex_np(staged.path, destination.path, UInt32(mode)) == 0 else {
    let code = errno
    if code == EPERM || code == EACCES {
        FileHandle.standardError.write(Data("macOS denied replacement of \(destination.path).\n".utf8))
        exit(EX_NOPERM)
    }
    fail("Could not install DownEcho: " + String(cString: strerror(code)))
}
print("Installed \(destination.path)")
if !opened.isEmpty {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    task.arguments = [destination.path]
    try task.run()
    task.waitUntilExit()
    if task.terminationStatus != 0 { fail("Installed. Reopen DownEcho manually.") }
}
