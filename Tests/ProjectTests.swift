// xcrun swiftc -swift-version 6 XcodeBuilder/{Builder,Console,Selections}.swift Tests/ProjectTests.swift -o .build/ProjectTests && .build/ProjectTests
import AppKit

@main @MainActor
struct ProjectTests {
    // Two identically named projects with different targets and long-running executables.
    static func fixture(_ name: String) throws -> URL {
        let folder = URL(filePath: ".build/ProjectTestsData/\(name)")
        let project = folder.appending(path: "Sample.xcodeproj")
        let sources = folder.appending(path: name)
        for directory in [project, sources] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let template = try String(contentsOfFile: "XcodeBuilder.xcodeproj/project.pbxproj", encoding: .utf8)
        try template.replacingOccurrences(of: "XcodeBuilder", with: name)
            .write(to: project.appending(path: "project.pbxproj"), atomically: true, encoding: .utf8)
        for file in ["Builder", "Console", "Selections"] {
            try Data().write(to: sources.appending(path: "\(file).swift"))
        }
        let app = """
        import Foundation
        @main struct App {
            static func main() {
                print("\(name)")
                Thread.sleep(forTimeInterval: 180)
            }
        }
        """
        try app.write(to: sources.appending(path: "\(name)App.swift"), atomically: true, encoding: .utf8)
        return project
    }

    static func log(_ console: Console) -> String {
        console.flush()
        return (console.scrollView.documentView as! NSTextView).string
    }

    static func main() async throws {
        _ = NSApplication.shared
        UserDefaults.standard.removeObject(forKey: "recentProjects")
        let projects = Projects { print($0.failure, log($0.console).suffix(1500)) }
        defer { projects.stopAll() }
        projects.open(try fixture("FixtureA"))
        let a = projects.current!
        projects.open(try fixture("FixtureB"))
        let b = projects.current!
        precondition(a !== b && a.busy && b.busy)

        enum Failure: Error { case timeout, taskFailed }
        func wait(until ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(120)
            while !ready() {
                if a.phase == .failed || b.phase == .failed { throw Failure.taskFailed }
                if Date() > deadline { throw Failure.timeout }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        try await wait { a.canBuild && b.canBuild }
        projects.open(a.project.url)
        a.build(run: true)
        projects.open(b.project.url)
        b.build(run: true)
        precondition(a.phase == .building && b.phase == .building)
        try await wait {
            precondition(!a.buildStep.contains(b.scheme) && !b.buildStep.contains(a.scheme))
            return log(a.runtimeLog).contains("FixtureA") && log(b.runtimeLog).contains("FixtureB")
        }
        precondition(!log(a.buildLog).contains("FixtureB") && !log(b.buildLog).contains("FixtureA"))
        projects.open(a.project.url)
        precondition(projects.current === a && a.phase == .running && b.phase == .running)
        a.stop()
        try await wait { a.phase == .stopped }
        a.build(run: false)
        try await wait { a.phase == .built }
        precondition(b.phase == .running && log(b.runtimeLog).contains("FixtureB"))
        a.build(run: false)
        projects.stopAll()
        try await wait { a.phase == .stopped && b.phase == .stopped }
        print("Parallel project checks passed")
    }
}
