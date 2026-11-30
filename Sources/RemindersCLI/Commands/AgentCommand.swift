// ABOUTME: The `reminders agent` subcommand group: install, uninstall, status.
// ABOUTME: Writes the LaunchAgent plist and drives launchctl for always-on serving.

import ArgumentParser
import CryptoKit
import Foundation
import MachO
import RemindersServer

struct AgentCommand: ParsableCommand {
    static let localBindHost = "127.0.0.1"
    static let tailscaleHTTPSPort = 443

    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Manage the launchd agent that keeps the network server running.",
        subcommands: [Install.self, Uninstall.self, Status.self]
    )

    /// Runs launchctl with the given arguments, returning status and combined output.
    @discardableResult
    static func launchctl(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try runProcess("/bin/launchctl", arguments)
    }

    private static func runProcess(_ path: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Runs the Tailscale CLI inherited from the installer's shell environment.
    @discardableResult
    static func tailscale(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try runProcess("/usr/bin/env", ["tailscale"] + arguments)
    }

    static func tailscaleServeArguments(path: String) -> [String] {
        [
            "serve",
            "--bg",
            "--https=\(tailscaleHTTPSPort)",
            "--set-path=\(path)",
            "http://\(localBindHost):\(ServeCommand.defaultPort)",
        ]
    }

    static func tailscaleServeOffArguments(path: String) -> [String] {
        [
            "serve",
            "--https=\(tailscaleHTTPSPort)",
            "--set-path=\(path)",
            "off",
        ]
    }

    static func launchAgentServeArguments(path: String?) -> [String] {
        guard let path else { return [] }
        return [
            "--bind", localBindHost,
            "--port", String(ServeCommand.defaultPort),
            "--external-base-path", path,
        ]
    }

    static func tailscaleServePath(plistContents: String) throws -> String? {
        let plist = try PropertyListSerialization.propertyList(
            from: Data(plistContents.utf8),
            format: nil
        )
        guard
            let dictionary = plist as? [String: Any],
            let arguments = dictionary["ProgramArguments"] as? [String],
            let optionIndex = arguments.firstIndex(of: "--external-base-path"),
            arguments.indices.contains(optionIndex + 1)
        else {
            return nil
        }
        return arguments[optionIndex + 1]
    }

    static func installedTailscaleServePath() throws -> String? {
        guard FileManager.default.fileExists(atPath: LaunchAgent.plistPath) else {
            return nil
        }
        let contents = try String(contentsOfFile: LaunchAgent.plistPath, encoding: .utf8)
        return try tailscaleServePath(plistContents: contents)
    }

    /// The launchd service target for the current user's GUI domain.
    static var serviceTarget: String {
        "gui/\(getuid())/\(LaunchAgent.label)"
    }

    /// Accepts a failed bootout only when launchd confirms the service is gone.
    static func validateBootout(
        status: Int32,
        output: String,
        serviceStillLoaded: Bool
    ) throws {
        guard status == 0 || !serviceStillLoaded else {
            throw ValidationError("launchctl bootout failed (\(status)): \(output)")
        }
    }

    /// Unloads the service when present while keeping the operation idempotent.
    @discardableResult
    static func unloadIfLoaded() throws -> Bool {
        let result = try launchctl(["bootout", serviceTarget])
        let probe = try launchctl(["print", serviceTarget])
        try validateBootout(
            status: result.status,
            output: result.output,
            serviceStillLoaded: probe.status == 0
        )
        guard result.status == 0 else { return false }

        // bootout can return while launchd is still removing the job.
        var stillLoaded = probe.status == 0
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while stillLoaded, clock.now < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            stillLoaded = try launchctl(["print", serviceTarget]).status == 0
        }
        guard !stillLoaded else {
            throw ValidationError("The previous LaunchAgent is still loaded after bootout.")
        }
        return true
    }

    private static func bootstrap() throws {
        let (status, output) = try launchctl(["bootstrap", "gui/\(getuid())", LaunchAgent.plistPath])
        guard status == 0 else {
            throw ValidationError("launchctl bootstrap failed (\(status)): \(output)")
        }
    }

    private static func progress(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }

    private static func listenerHost(port: Int) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        repeat {
            let service = try launchctl(["print", serviceTarget])
            let pid = service.output.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix("pid = ") }
                .flatMap { Int($0.dropFirst("pid = ".count)) }
            if service.status == 0, let pid {
                // Confirm which process owns the listener before sending the bearer token.
                let listener = try runProcess("/usr/sbin/lsof", [
                    "-nP", "-a", "-p", String(pid),
                    "-iTCP:\(port)", "-sTCP:LISTEN", "-Fnt"
                ])
                if listener.status == 0 {
                    var loopback = "127.0.0.1"
                    let suffix = ":\(port)"
                    for field in listener.output.split(whereSeparator: \.isNewline) {
                        if field == "tIPv6" { loopback = "[::1]" }
                        if field == "tIPv4" { loopback = "127.0.0.1" }
                        if field.hasPrefix("n"), field.hasSuffix(suffix) {
                            let host = String(field.dropFirst().dropLast(suffix.count))
                            return host == "*" ? loopback : host
                        }
                    }
                }
            }
            try await clock.sleep(for: .milliseconds(250))
        } while clock.now < deadline
        throw ValidationError("The LaunchAgent did not start listening at its configured address.")
    }

    static func install(
        from executable: URL,
        releases: URL,
        plist: URL,
        tailscaleServePath: String?,
        isLoaded: () throws -> Bool,
        stop: () throws -> Bool,
        start: () throws -> Void,
        check: (ServerConfiguration) async throws -> Void
    ) async throws {
        let files = FileManager.default
        try files.createDirectory(at: releases, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let lock = open(releases.path, O_RDONLY | O_DIRECTORY)
        guard lock >= 0 else { throw ValidationError("Could not open the LaunchAgent install lock.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw ValidationError("Another LaunchAgent installation is in progress.")
        }

        let binary = try Data(contentsOf: executable)
        let digest = SHA256.hash(data: binary).map { String(format: "%02x", $0) }.joined()
        let release = releases.appendingPathComponent(digest, isDirectory: true)
        let installed = release.appendingPathComponent("reminders")
        progress("Preparing the LaunchAgent release.")
        try files.createDirectory(at: release, withIntermediateDirectories: true)
        if !files.fileExists(atPath: installed.path) {
            try binary.write(to: installed, options: .atomic)
        }
        if !files.isExecutableFile(atPath: installed.path) {
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installed.path)
        }
        // Older macOS versions may load this Swift back-deployment library from Xcode.
        // Keep the loaded copy alongside the executable so it survives toolchain updates.
        let compatibilityLibrary = "libswiftCompatibilitySpan.dylib"
        let installedLibrary = release.appendingPathComponent(compatibilityLibrary)
        if !files.fileExists(atPath: installedLibrary.path),
           let loadedPath = (0..<_dyld_image_count()).lazy
               .compactMap({ _dyld_get_image_name($0) })
               .map({ String(cString: $0) })
               .first(where: { $0.hasSuffix("/" + compatibilityLibrary) && files.fileExists(atPath: $0) }) {
            try files.copyItem(
                at: URL(fileURLWithPath: loadedPath).resolvingSymlinksInPath(),
                to: installedLibrary
            )
        }
        let previous = files.fileExists(atPath: plist.path) ? try Data(contentsOf: plist) : nil
        if previous == nil, try isLoaded() {
            throw ValidationError(
                "Cannot safely reinstall \(LaunchAgent.label): the service is loaded but its plist is missing."
            )
        }
        let template = previous ?? Data(LaunchAgent.plist(executablePath: installed.path).utf8)
        guard var settings = try PropertyListSerialization.propertyList(from: template, format: nil) as? [String: Any],
              settings["Label"] as? String == LaunchAgent.label,
              var arguments = settings["ProgramArguments"] as? [String],
              arguments.dropFirst().first == "serve" else {
            throw ValidationError("Expected the LaunchAgent plist to run 'reminders serve'.")
        }
        var serve = try ServeCommand.parse(Array(arguments.dropFirst(2)))
        guard !serve.generateToken else {
            throw ValidationError("The LaunchAgent cannot use --generate-token.")
        }
        if let tailscaleServePath {
            let tokenFileArguments = serve.tokenFile == TokenFile.defaultPath ? [] : ["--token-file", serve.tokenFile]
            let serveArguments = launchAgentServeArguments(path: tailscaleServePath) + tokenFileArguments
            serve = try ServeCommand.parse(serveArguments)
            arguments = [installed.path, "serve"] + serveArguments
        }
        if !serve.tokenFile.hasPrefix("/") {
            let workingDirectory = settings["WorkingDirectory"] as? String ?? "/"
            serve.tokenFile = URL(fileURLWithPath: workingDirectory, isDirectory: true)
                .appendingPathComponent(serve.tokenFile).path
        }
        let configuration = try serve.serverConfiguration()
        arguments[0] = installed.path
        settings["ProgramArguments"] = arguments
        settings.removeValue(forKey: "Program")
        let definition = try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0)

        progress("Starting the LaunchAgent.")
        let wasRunning = try stop()
        do {
            try definition.write(to: plist, options: .atomic)
            try start()
            try await check(configuration)
        } catch {
            do {
                _ = try stop()
                if let previous {
                    try previous.write(to: plist, options: .atomic)
                    if wasRunning { try start() }
                } else if files.fileExists(atPath: plist.path) {
                    try files.removeItem(at: plist)
                }
            } catch let rollbackError {
                throw ValidationError("\(error.localizedDescription) The previous release was kept, "
                    + "but restoring its LaunchAgent failed: \(rollbackError.localizedDescription)")
            }
            throw error
        }

        // Only prune managed release directories, never paths from a legacy plist.
        do {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
            for old in try files.contentsOfDirectory(at: releases, includingPropertiesForKeys: keys)
                where old.lastPathComponent != digest
                    && old.lastPathComponent.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil {
                let values = try old.resourceValues(forKeys: Set(keys))
                if values.isDirectory == true, values.isSymbolicLink == false,
                   files.fileExists(atPath: old.appendingPathComponent("reminders").path) {
                    try files.removeItem(at: old)
                }
            }
        } catch {
            print("The LaunchAgent was verified. Could not prune all previous releases.")
        }
        print("Installed and verified \(LaunchAgent.label).")
        print("Release: \(release.path)")
        print("Logs: \(LaunchAgent.logDirectory)")
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install and start the LaunchAgent (runs at login, restarts on crashes)."
        )

        @Option(
            name: .long,
            help: "Expose the server through Tailscale Serve at this path (for example, /reminders)."
        )
        var tailscaleServePath: String?

        func validate() throws {
            if let tailscaleServePath {
                try validateExternalBasePath(tailscaleServePath)
            }
        }

        func run() async throws {
            let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let releases = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/reminders-mcp/releases")
            try FileManager.default.createDirectory(
                atPath: (LaunchAgent.plistPath as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                atPath: LaunchAgent.logDirectory,
                withIntermediateDirectories: true
            )
            try await AgentCommand.install(
                from: URL(fileURLWithPath: executable),
                releases: releases,
                plist: URL(fileURLWithPath: LaunchAgent.plistPath),
                tailscaleServePath: tailscaleServePath,
                isLoaded: { try AgentCommand.launchctl(["print", AgentCommand.serviceTarget]).status == 0 },
                stop: AgentCommand.unloadIfLoaded,
                start: AgentCommand.bootstrap
            ) { configuration in
                let host = try await AgentCommand.listenerHost(port: configuration.port)
                AgentCommand.progress("Checking Reminders access. Approve access only if macOS prompts.")
                try await checkRemindersAccess(ServerConfiguration(
                    host: host, port: configuration.port, token: configuration.token
                ))
                if let tailscaleServePath {
                    AgentCommand.progress("Configuring the Tailscale Serve route.")
                    let (status, output) = try AgentCommand.tailscale(
                        AgentCommand.tailscaleServeArguments(path: tailscaleServePath)
                    )
                    guard status == 0 else {
                        throw ValidationError("tailscale serve failed (\(status)): \(output)")
                    }
                    print(
                        "Tailscale Serve: \(tailscaleServePath) proxies to "
                            + "http://\(AgentCommand.localBindHost):\(ServeCommand.defaultPort)"
                    )
                }
            }
        }
    }

    struct Uninstall: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Stop the LaunchAgent and remove its plist."
        )

        func run() throws {
            if let tailscaleServePath = try AgentCommand.installedTailscaleServePath() {
                try validateExternalBasePath(tailscaleServePath)
                let result = try AgentCommand.tailscale(
                    AgentCommand.tailscaleServeOffArguments(path: tailscaleServePath)
                )
                guard result.status == 0 else {
                    throw ValidationError(
                        "tailscale serve route removal failed "
                            + "(\(result.status)): \(result.output)"
                    )
                }
                print("Removed Tailscale Serve route at \(tailscaleServePath).")
            }
            try AgentCommand.unloadIfLoaded()
            if FileManager.default.fileExists(atPath: LaunchAgent.plistPath) {
                try FileManager.default.removeItem(atPath: LaunchAgent.plistPath)
                print("Removed \(LaunchAgent.plistPath)")
            } else {
                print("No plist at \(LaunchAgent.plistPath); nothing to remove.")
            }
            print("Unloaded \(LaunchAgent.label) (if it was running).")
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the LaunchAgent's launchd state, including the last exit status."
        )

        func run() throws {
            let (status, output) = try AgentCommand.launchctl(
                ["print", AgentCommand.serviceTarget]
            )
            if status == 0 {
                print(output)
            } else {
                print("\(LaunchAgent.label) is not loaded. Run 'reminders agent install' to set it up.")
            }
        }
    }
}
