// mkdir -p .build && xcrun swiftc -swift-version 6 XcodeBuilder/{Builder,Console,Selections}.swift Tests/ProjectTests.swift -o .build/ProjectTests && .build/ProjectTests
import AppKit

@main @MainActor
struct ProjectTests {
    // Use real app targets so a build can fail, launch, and stay alive while other builds run.
    static func fixture(_ folderName: String, targets: [String]) throws -> URL {
        let folder = URL(filePath: ".build/ProjectTestsData/\(folderName)")
        let project = folder.appending(path: "Sample.xcodeproj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var objects = ""
        for name in targets {
            let source = """
            import Foundation
            @main struct App {
                static func main() {
                    print("\(name)")
                    Thread.sleep(forTimeInterval: 180)
                }
            }
            """
            try source.write(to: folder.appending(path: "\(name).swift"), atomically: true, encoding: .utf8)
            objects += """
            \(name) = {isa = PBXNativeTarget; name = \(name); productName = \(name);
                productType = "com.apple.product-type.application"; productReference = \(name)App;
                buildConfigurationList = Configs; buildPhases = (\(name)Sources,); };
            \(name)App = {isa = PBXFileReference; explicitFileType = wrapper.application; path = \(name).app; sourceTree = BUILT_PRODUCTS_DIR; };
            \(name)Source = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = \(name).swift; sourceTree = SOURCE_ROOT; };
            \(name)File = {isa = PBXBuildFile; fileRef = \(name)Source; };
            \(name)Sources = {isa = PBXSourcesBuildPhase; files = (\(name)File,); };
            """
        }
        let pbx = """
        // !$*UTF8*$!
        { archiveVersion = 1; objectVersion = 54; rootObject = Root; objects = {
            Root = {isa = PBXProject; mainGroup = Group; buildConfigurationList = Configs;
                compatibilityVersion = "Xcode 14.0"; targets = (\(targets.joined(separator: ",")),); };
            Group = {isa = PBXGroup; sourceTree = "<group>"; children = (\(targets.map { $0 + "Source" }.joined(separator: ",")),); };
            Configs = {isa = XCConfigurationList; buildConfigurations = (Debug,); defaultConfigurationName = Debug; };
            Debug = {isa = XCBuildConfiguration; name = Debug; buildSettings = {
                ALWAYS_SEARCH_USER_PATHS = NO; SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 14.0; CODE_SIGN_IDENTITY = "-";
                GENERATE_INFOPLIST_FILE = YES; INFOPLIST_KEY_LSUIElement = YES;
                PRODUCT_BUNDLE_IDENTIFIER = "local.test.$(TARGET_NAME)"; PRODUCT_NAME = "$(TARGET_NAME)"; SWIFT_VERSION = 6.0;
            }; };
            \(objects)
        }; }
        """
        try pbx.write(to: project.appending(path: "project.pbxproj"), atomically: true, encoding: .utf8)
        return project
    }

    static func log(_ console: Console) -> String {
        console.flush()
        return (console.scrollView.documentView as! NSTextView).string
    }

    static func main() async throws {
        _ = NSApplication.shared
        let suite = "ProjectTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var failures: [Builder] = []
        let projects = Projects(defaults: defaults) {
            failures.append($0)
            if $0.scheme != "Broken" {
                FileHandle.standardError.write(Data("\($0.scheme) \($0.failure) \(log($0.console).suffix(1500))\n".utf8))
            }
        }
        defer { projects.stopAll() }
        let urlA = try fixture("A", targets: ["Alpha", "Beta", "Broken", "Delta"])
        let urlB = try fixture("B", targets: ["Gamma"])
        projects.open(urlA)
        let a = projects.current!
        projects.open(urlB)
        let b = projects.current!
        precondition(a !== b && a.builder.busy && b.builder.busy)

        enum Failure: Error { case timeout, taskFailed }
        func wait(until ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(120)
            while !ready() {
                if failures.contains(where: { $0.scheme != "Broken" }) { throw Failure.taskFailed }
                if Date() > deadline { throw Failure.timeout }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        try await wait { a.builder.canBuild && b.builder.canBuild }
        precondition(a.recentSchemes.isEmpty && b.recentSchemes.isEmpty)
        projects.open(urlA)
        a.select("Alpha")
        precondition(a.recentSchemes == ["Alpha"] && b.recentSchemes.isEmpty)
        try await wait { a.builder.canBuild }
        let alpha = a.builder
        a.build(run: true)
        projects.open(urlB)
        let gamma = b.builder
        b.build(run: true)
        b.build(run: false)
        precondition(b.recentSchemes == ["Gamma"] && a.recentSchemes == ["Alpha"])
        precondition(alpha.phase == .building && gamma.phase == .queued && gamma.runAfterBuild)
        precondition(gamma.queuePosition == 1 && projects.queue.pending.count == 2)
        precondition(projects.otherTasks.map(\.scheme) == ["Alpha"])
        gamma.stop()
        precondition(gamma.phase == .stopped && projects.queue.pending.count == 1)
        b.build(run: true)
        try await wait { log(gamma.runtimeLog).contains("Gamma") }
        precondition(alpha.phase == .running && gamma.phase == .running)
        precondition(log(alpha.runtimeLog).contains("Alpha") && !log(alpha.buildLog).contains("Gamma"))

        projects.focus(alpha)
        precondition(projects.current === a && a.builder === alpha)
        a.select("Beta")
        try await wait { a.builder.canBuild }
        let beta = a.builder
        a.build(run: true)
        projects.focus(alpha)
        precondition(a.recentSchemes == ["Alpha", "Beta"])
        try await wait { log(beta.runtimeLog).contains("Beta") }
        precondition(a.builder === alpha && alpha.phase == .running && gamma.phase == .running)
        precondition(!log(alpha.runtimeLog).contains("Beta") && !log(beta.runtimeLog).contains("Alpha"))
        precondition(projects.queue.running.count == 3 && projects.queue.pending.isEmpty)
        precondition(projects.otherTasks.map(\.scheme) == ["Gamma", "Beta"])
        print("Three apps running across two projects")

        let previousBuild = beta.buildStarted
        beta.stop(rerun: true)
        try await wait { beta.buildStarted > previousBuild && log(beta.runtimeLog).contains("Beta") }
        precondition(beta.phase == .running && a.builder === alpha)
        precondition(projects.queue.running.count == 3 && projects.queue.pending.isEmpty)

        beta.stop()
        try await wait { beta.phase == .stopped }
        precondition(alpha.phase == .running && gamma.phase == .running)
        a.select("Broken")
        try await wait { a.builder.canBuild }
        let broken = a.builder
        try "#error(\"deliberate failure\")".write(to: a.project.folder.appending(path: "Broken.swift"),
                                                 atomically: true, encoding: .utf8)
        a.build(run: false)
        a.select("Beta")
        precondition(a.builder === beta)
        a.build(run: false)
        precondition(broken.phase == .building && beta.phase == .queued)
        try await wait { beta.phase == .built }
        precondition(failures.count == 1 && failures.first === broken && broken.phase == .failed)
        precondition(log(broken.buildLog).localizedCaseInsensitiveContains("deliberate failure"))
        precondition(!log(beta.buildLog).localizedCaseInsensitiveContains("deliberate failure"))
        precondition(alpha.phase == .running && gamma.phase == .running)
        precondition(projects.otherTasks.last === broken)
        projects.focus(broken)
        precondition(a.builder === broken && projects.otherTasks.count == 2)
        broken.unreadFailure = false

        // Cancel the middle request, then stop an executing xcodebuild. The next build
        // must wait for the previous process to exit and keep its original destination.
        gamma.stop()
        try await wait { gamma.phase == .stopped }
        projects.open(urlB)
        b.build(run: false)
        projects.open(urlA)
        a.build(run: true)
        a.select("Beta")
        a.build(run: false)
        precondition(projects.queue.pending.map(\.scheme) == ["Gamma", "Broken", "Beta"])
        precondition(broken.queuePosition == 1 && beta.queuePosition == 2)
        broken.stop()
        precondition(broken.phase == .stopped && beta.queuePosition == 1)
        try await wait { !log(gamma.buildLog).isEmpty }
        gamma.stop()
        precondition(beta.phase == .queued)
        try await wait { beta.phase == .built }
        precondition(gamma.phase == .stopped && alpha.phase == .running && failures.count == 1)

        a.build(run: false)
        a.select("Broken")
        a.build(run: false)
        projects.stopAll()
        try await wait { projects.queue.active.isEmpty }
        precondition([alpha, beta, gamma, broken].allSatisfy { $0.phase == .stopped })
        print("Build queue and independent session checks passed")

        a.select("Delta")
        a.select("Beta")
        a.select("Beta")
        precondition(a.recentSchemes == ["Beta", "Delta", "Broken"])
        precondition(b.recentSchemes == ["Gamma"])
        let restored = Projects(defaults: defaults) { failures.append($0) }
        defer { restored.stopAll() }
        try await wait { restored.current?.builder.canBuild == true }
        precondition(restored.current?.scheme == "Beta" && restored.current?.recentSchemes == a.recentSchemes)
        print("Recent scheme ordering, isolation and persistence checks passed")

        let shared = try fixture("Shared", targets: ["Client"])
        let directory = shared.appending(path: "xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let reference = """
        <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="Client" BuildableName="Client.app"
            BlueprintName="Client" ReferencedContainer="container:Sample.xcodeproj"/>
        """
        for name in ["Client", "BuildOnly"] {
            let runnable = name == "Client" ? "<BuildableProductRunnable>\(reference)</BuildableProductRunnable>" : ""
            let xml = """
            <Scheme version="1.7">
              <BuildAction><BuildActionEntries><BuildActionEntry buildForRunning="YES">
                \(reference)
              </BuildActionEntry></BuildActionEntries></BuildAction>
              <LaunchAction buildConfiguration="Debug">\(runnable)</LaunchAction>
            </Scheme>
            """
            try xml.write(to: directory.appending(path: "\(name).xcscheme"), atomically: true, encoding: .utf8)
        }
        defaults.set("BuildOnly", forKey: "scheme:\(shared.path)")
        defaults.set(["Removed", "Client"], forKey: "recentSchemes:\(shared.path)")
        restored.open(shared)
        let grouped = restored.current!
        try await wait { grouped.builder.canBuild }
        precondition(grouped.appSchemes == ["Client"] && grouped.schemes.contains("BuildOnly"))
        precondition(grouped.recentSchemes == ["Client"])
        grouped.select("Client")
        grouped.select("BuildOnly")
        precondition(grouped.recentSchemes == ["Client"])
        print("Shared app scheme filtering checks passed")
    }
}
