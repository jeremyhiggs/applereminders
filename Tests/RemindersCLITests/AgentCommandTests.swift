// ABOUTME: Unit tests for launchctl bootout result handling in the agent command.
// ABOUTME: Keeps uninstall idempotent without claiming success while a service remains loaded.

import Foundation
import RemindersServer
import Testing
@testable import reminders

@Suite("agent command")
struct AgentCommandTests {

    @Test func installAcceptsACustomTailscaleServePath() throws {
        let command = try AgentCommand.Install.parse([
            "--tailscale-serve-path", "/custom/reminders-mcp",
        ])

        #expect(command.tailscaleServePath == "/custom/reminders-mcp")
    }

    @Test func installWithoutAPathKeepsTheExistingServeArguments() throws {
        let command = try AgentCommand.Install.parse([])

        #expect(command.tailscaleServePath == nil)
        #expect(AgentCommand.launchAgentServeArguments(path: nil).isEmpty)
    }

    @Test(
        "tailscale serve paths must be non-root mount paths",
        arguments: [
            "reminders",
            "/",
            "/reminders/",
            "/reminders//nested",
            "/reminders?query=yes",
            "/reminders#fragment",
            "/reminders path",
            "/reminders/../other",
            "/./reminders",
        ]
    )
    func invalidTailscaleServePath(path: String) {
        #expect(throws: (any Error).self) {
            _ = try AgentCommand.Install.parse([
                "--tailscale-serve-path", path,
            ])
        }
    }

    @Test func tailscaleServeArgumentsMountTheLoopbackServerAtTheCustomPath() {
        #expect(
            AgentCommand.tailscaleServeArguments(path: "/custom/reminders-mcp") == [
                "serve",
                "--bg",
                "--https=443",
                "--set-path=/custom/reminders-mcp",
                "http://127.0.0.1:7364",
            ]
        )
    }

    @Test func customPathFlowsIntoTheLaunchAgentArguments() {
        #expect(
            AgentCommand.launchAgentServeArguments(path: "/custom/reminders-mcp") == [
                "--bind", "127.0.0.1",
                "--port", "7364",
                "--external-base-path", "/custom/reminders-mcp",
            ]
        )
    }

    @Test func tailscaleServeOffArgumentsRemoveOnlyTheCustomPath() {
        #expect(
            AgentCommand.tailscaleServeOffArguments(path: "/custom/reminders-mcp") == [
                "serve",
                "--https=443",
                "--set-path=/custom/reminders-mcp",
                "off",
            ]
        )
    }

    @Test func customPathCanBeRecoveredFromTheInstalledPlist() throws {
        let plist = LaunchAgent.plist(
            executablePath: "/usr/local/bin/reminders",
            serveArguments: AgentCommand.launchAgentServeArguments(
                path: "/custom/reminders-mcp"
            )
        )

        #expect(
            try AgentCommand.tailscaleServePath(plistContents: plist)
                == "/custom/reminders-mcp"
        )
    }

    @Test func defaultPlistHasNoTailscaleServePathToRemove() throws {
        let plist = LaunchAgent.plist(executablePath: "/usr/local/bin/reminders")

        #expect(try AgentCommand.tailscaleServePath(plistContents: plist) == nil)
    }

    @Test func successfulBootoutIsAccepted() throws {
        try AgentCommand.validateBootout(
            status: 0,
            output: "",
            serviceStillLoaded: true
        )
    }

    @Test func missingServiceIsAccepted() throws {
        try AgentCommand.validateBootout(
            status: 3,
            output: "Could not find service",
            serviceStillLoaded: false
        )
    }

    @Test func failedBootoutWhileLoadedThrows() {
        #expect(throws: (any Error).self) {
            try AgentCommand.validateBootout(
                status: 5,
                output: "Permission denied",
                serviceStillLoaded: true
            )
        }
    }

    @Test(arguments: [true, false], [true, false])
    func upgradeKeepsPreviousReleaseUntilReadSucceeds(readSucceeds: Bool, changeRoute: Bool) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let releases = root.appendingPathComponent("releases")
        let previous = releases
            .appendingPathComponent(String(repeating: "a", count: 64))
            .appendingPathComponent("reminders")
        try files.createDirectory(at: previous.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("previous executable".utf8).write(to: previous)
        let plist = root.appendingPathComponent("agent.plist")
        let token = root.appendingPathComponent("token")
        try Data("test-token".utf8).write(to: token)
        let originalPath = "/custom/reminders-mcp"
        let updatedPath = changeRoute ? "/updated/reminders-mcp" : nil
        let originalServeArguments = [
            "serve", "--bind", "127.0.0.1", "--port", "8736",
            "--external-base-path", originalPath, "--token-file", token.path,
        ]
        let expectedPort = changeRoute ? 7364 : 8736
        let expectedServeArguments = [
            "serve", "--bind", "127.0.0.1", "--port", String(expectedPort),
            "--external-base-path", updatedPath ?? originalPath, "--token-file", token.path,
        ]
        var definition = try #require(
            PropertyListSerialization.propertyList(
                from: Data(LaunchAgent.plist(executablePath: previous.path).utf8), format: nil
            ) as? [String: Any]
        )
        definition["ProgramArguments"] = [previous.path] + originalServeArguments
        let original = try PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
        try original.write(to: plist)

        let executable = root.appendingPathComponent("build/reminders")
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("new executable".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        var running: URL? = previous
        var candidate: URL?

        do {
            try await AgentCommand.install(
                from: executable, releases: releases, plist: plist,
                tailscaleServePath: updatedPath,
                isLoaded: { running != nil },
                stop: {
                    let wasRunning = running != nil
                    running = nil
                    return wasRunning
                },
                start: {
                    let definition = try PropertyListSerialization.propertyList(
                        from: Data(contentsOf: plist), format: nil
                    )
                    let arguments = try #require((definition as? [String: Any])?["ProgramArguments"] as? [String])
                    let program = try #require(arguments.first)
                    let expected = program == previous.path ? originalServeArguments : expectedServeArguments
                    #expect(Array(arguments.dropFirst()) == expected)
                    running = URL(fileURLWithPath: program)
                },
                check: { configuration in
                    let installed = try #require(running)
                    candidate = installed
                    #expect(configuration.host == "127.0.0.1")
                    #expect(configuration.port == expectedPort)
                    #expect(configuration.token == "test-token")
                    #expect(configuration.externalBasePath == updatedPath ?? originalPath)
                    #expect(installed.deletingLastPathComponent().deletingLastPathComponent().path == releases.path)
                    #expect(try Data(contentsOf: installed) == Data("new executable".utf8))
                    #expect(files.isExecutableFile(atPath: installed.path))
                    #expect(files.fileExists(atPath: previous.path))
                    if !readSucceeds { throw TestFailure.accessDenied }
                }
            )
            #expect(readSucceeds)
        } catch TestFailure.accessDenied {
            #expect(!readSucceeds)
        }

        #expect(running == (readSucceeds ? candidate : previous))
        #expect(files.fileExists(atPath: previous.path) == !readSucceeds)
        if !readSucceeds {
            #expect(try Data(contentsOf: plist) == original)
        }
    }

    private enum TestFailure: Error {
        case accessDenied
    }
}
