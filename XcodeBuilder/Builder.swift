import AppKit
import Observation
import UserNotifications

@MainActor @Observable
final class Projects {
    private(set) var recentProjects: [Project] = []
    private(set) var builders: [String: Builder] = [:]
    var current: Builder? { recentProjects.first.flatMap { builders[$0.id] } }

    private let defaults = UserDefaults.standard
    private let onFailure: (Builder) -> Void

    init(onFailure: @escaping (Builder) -> Void) {
        self.onFailure = onFailure
        var paths = defaults.stringArray(forKey: "recentProjects") ?? []
        if paths.isEmpty, let url = defaults.url(forKey: "project") {
            let previous = Project(url)
            paths = [previous.id]
            defaults.set(defaults.string(forKey: "scheme"), forKey: "scheme:\(previous.id)")
        }
        recentProjects = paths.filter { FileManager.default.fileExists(atPath: $0) }
            .map { Project(URL(filePath: $0, directoryHint: .isDirectory)) }
        if let first = recentProjects.first { open(first.url) }
    }

    func refreshBranches() {
        recentProjects = recentProjects.map { Project($0.url) }
    }

    func open(_ url: URL) {
        let project = Project(url)
        let ordered = [project] + recentProjects.filter { $0.id != project.id }
        // A running task must stay reachable even after ten more projects are opened.
        recentProjects = ordered.prefix(10) + ordered.dropFirst(10).filter {
            builders[$0.id]?.busy == true || builders[$0.id]?.consoleWindow != nil
        }
        defaults.set(recentProjects.prefix(10).map(\.id), forKey: "recentProjects")
        builders = builders.filter { id, _ in recentProjects.contains { $0.id == id } }
        if builders[project.id] == nil {
            builders[project.id] = Builder(project: project, onFailure: onFailure)
        }
        current?.load()
    }

    func stopAll() {
        for builder in builders.values { builder.stop() }
    }
}

@MainActor @Observable
final class Builder {
    enum Phase: String {
        case ready = "空闲", loading = "读取工程中", building = "编译中", installing = "安装中"
        case running = "运行中", built = "构建成功", finished = "运行结束", stopped = "已停止", failed = "失败"
    }

    let project: Project
    private let onFailure: (Builder) -> Void
    @ObservationIgnored var consoleWindow: NSWindow?
    private(set) var devices: [Device] = []
    private var discovery: [String]?
    private var destinations: Data?
    var refreshing: Bool { discovery != nil }
    private var recentDeviceIDs: [String] = []
    var recentDevices: [Device] {
        recentDeviceIDs.compactMap { id in devices.first { $0.id == id } }
    }
    var device: Device? {
        if let last = recentDevices.first, last.available { return last }
        return recentDevices.first(where: \.simulated) ?? devices.first(where: \.booted)
            ?? devices.first { $0.simulated || $0.platform == "macOS" }
    }
    private(set) var schemes: [String] = []
    private var launches: [String: Project.Launch] = [:]
    var appSchemes: [String] { schemes.filter { launches[$0] != nil } }
    private(set) var phase = Phase.ready
    private(set) var buildStarted = Date()
    private(set) var buildPercent: Int?
    private(set) var buildStep = ""
    private(set) var buildFile: String?
    private(set) var buildTasks: String?
    private(set) var failure = ""
    private(set) var runtimeFailure = false
    var scheme = "" {
        didSet {
            guard oldValue != scheme else { return }
            devices = []
            discovery = nil
            destinations = nil
            if !scheme.isEmpty {
                phase = .ready
                failure = ""
                defaults.set(scheme, forKey: "scheme:\(project.id)")
                if !oldValue.isEmpty { Task { await refreshDevices() } }
            }
        }
    }
    var showRuntime = false
    var finding = false
    @ObservationIgnored lazy var buildLog = Console()
    @ObservationIgnored lazy var runtimeLog = Console()
    var console: Console { showRuntime ? runtimeLog : buildLog }
    var busy: Bool { task != nil }
    var canBuild: Bool { !busy && !scheme.isEmpty && device != nil }

    private var task: Task<Void, Never>?
    private var process: Process?
    private let defaults = UserDefaults.standard

    init(project: Project, onFailure: @escaping (Builder) -> Void) {
        self.project = project
        self.onFailure = onFailure
        recentDeviceIDs = defaults.stringArray(forKey: "recentDevices:\(project.id)")
            ?? defaults.stringArray(forKey: "recentDevices")
            ?? defaults.string(forKey: "deviceID").map { [$0] } ?? []
    }

    func refreshDevices(reuseDestinations: Bool = false) async {
        guard !scheme.isEmpty, !refreshing, !busy || phase == .loading else { return }
        let args = buildCommand(project.url) + ["-scheme", scheme]
        discovery = args
        let key = "destinations:\(project.id):\(scheme)"
        let cached = reuseDestinations ? destinations : nil
        async let result = if let cached { cached } else { await queryXcrun(args + ["-showdestinations"]) }
        let connected = await Device.connected()
        guard discovery == args else { return }
        // Restore only devices still present while Xcode rechecks scheme compatibility.
        if cached == nil, devices.isEmpty, let ids = defaults.stringArray(forKey: key) {
            devices = ids.compactMap { id in connected.first { $0.id == id } }
        }
        let data = await result
        guard discovery == args else { return }
        let found = Device.supported(connected, destinations: data)
        destinations = data.isEmpty ? nil : data
        defaults.set(found.map(\.id), forKey: key)
        if !busy || phase == .loading { devices = found }
        discovery = nil
    }

    func select(_ device: Device) {
        if self.device?.id != device.id {
            phase = .ready
            failure = ""
        }
        recentDeviceIDs = [device.id] + recentDeviceIDs.filter { $0 != device.id }.prefix(2)
        defaults.set(recentDeviceIDs, forKey: "recentDevices:\(project.id)")
    }

    func load() {
        guard !busy, schemes.isEmpty else { return }
        let selected = project
        start(.loading) {
            self.launches = selected.launches()
            let last = self.defaults.string(forKey: "scheme:\(selected.id)")
            let args = self.buildCommand(selected.url) + ["-list", "-json"]
            let useShared = last.map { self.launches[$0] != nil } ?? !self.launches.isEmpty
            if useShared {
                self.schemes = self.launches.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            } else {
                let data = try await self.execute(args, capture: true)
                self.schemes = try Self.schemeNames(from: data)
            }
            guard let first = self.schemes.first else { throw Failure("工程没有可用的 Scheme") }
            let apps = self.appSchemes
            let preferred = apps.first { $0.hasSuffix("-iOS") } ?? apps.first { self.launches[$0]?.product == "\($0).app" }
            self.scheme = self.schemes.first { $0 == last } ?? apps.first { $0 == selected.name }
                ?? preferred ?? apps.first ?? self.schemes.first { $0 == selected.name } ?? first
            Task {
                await self.refreshDevices()
                // Let device discovery finish before Xcode loads the same workspace again.
                guard useShared else { return }
                let data = await queryXcrun(args, in: selected.folder)
                guard let names = try? Self.schemeNames(from: data),
                      let first = names.first else { return }
                self.schemes = names
                if !names.contains(self.scheme), !self.busy {
                    self.scheme = self.appSchemes.first ?? first
                }
            }
        }
    }

    private static func schemeNames(from data: Data) throws -> [String] {
        struct Container: Decodable { let schemes: [String] }
        struct List: Decodable { let project: Container?; let workspace: Container? }
        let list = try JSONDecoder().decode(List.self, from: data)
        return list.workspace?.schemes ?? list.project?.schemes ?? []
    }

    private func buildCommand(_ url: URL) -> [String] {
        ["xcodebuild", url.pathExtension == "xcworkspace" ? "-workspace" : "-project", url.path]
    }

    func build(run: Bool) {
        guard canBuild, let device else { return }
        select(device)
        let configuration = launches[scheme]?.configuration ?? "Debug"
        let args = buildCommand(project.url) + ["-scheme", scheme, "-configuration", configuration,
                                               "-destination", device.destination]
        buildStarted = Date()
        buildPercent = nil
        buildStep = "准备构建"
        buildFile = nil
        buildTasks = nil
        start(.building) {
            try await self.compile(args)
            self.notifyBuild("构建成功")
            guard run else {
                self.phase = .built
                return
            }
            self.phase = .installing
            let data = try await self.execute(args + ["-showBuildSettings", "-json"], capture: true)
            try await self.launch(settings: data, on: device)
            self.phase = .finished
        }
    }

    // Xcode broadcasts progress without a project or process ID. Only one build can report percentages.
    private static var reportingProgress = false

    private func compile(_ args: [String]) async throws {
        if Self.reportingProgress {
            try await execute(args + ["-IDEPostProgressNotifications=NO", "build"])
            return
        }
        Self.reportingProgress = true
        defer { Self.reportingProgress = false }
        let center = DistributedNotificationCenter.default()
        let name = Notification.Name("IDEBuildOperationProgressNotification")
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { notification in
            guard let value = notification.userInfo?["percentComplete"] as? Double, (0...100).contains(value) else { return }
            let target = notification.userInfo?["stateDescription"] as? String ?? ""
            let progress = notification.userInfo?["fileProgressString"] as? String
            MainActor.assumeIsolated {
                // This field also carries preparation messages such as "Provisioning 5 / 29".
                if let counts = progress?.wholeMatch(of: #/\s*(\d+)\s*/\s*(\d+)\s*/#) {
                    self.buildTasks = "\(counts.1) / \(counts.2)"
                }
                // Xcode can revise the task count upward as it discovers more work.
                self.buildPercent = max(self.buildPercent ?? 0, Int(value))
                self.buildStep = value == 100 ? "正在收尾" : "编译 \(target.isEmpty ? self.scheme : target)"
            }
        }
        defer { center.removeObserver(observer) }
        try await execute(args + ["-IDEPostProgressNotifications=YES", "build"])
    }

    nonisolated private static func buildStatus(in output: String, scheme: String) -> (file: String?, step: String?) {
        var file: String?
        var step: String?
        for line in output.split(separator: "\n") {
            if line.hasPrefix("SwiftCompile ") || line.hasPrefix("CompileC ") {
                let end = line.hasPrefix("SwiftCompile ") ? " (in target " : " normal "
                guard let boundary = line.range(of: end),
                      let slash = line[..<boundary.lowerBound].lastIndex(of: "/") else { continue }
                file = line[line.index(after: slash)..<boundary.lowerBound].replacingOccurrences(of: "\\ ", with: " ")
            } else if line == "Resolve Package Graph" {
                step = "解析依赖"
            } else if line.hasPrefix("SchemeAction ") {
                let script = line.dropFirst("SchemeAction ".count).components(separatedBy: " /")[0]
                step = script.replacingOccurrences(of: "\\ ", with: " ")
            } else if line.hasPrefix("ComputeTargetDependencyGraph") || line.hasPrefix("ComputePackagePrebuild") {
                step = "分析依赖"
            } else if line == "CreateBuildDescription" {
                step = "准备编译"
            } else if line.hasPrefix("Build description path:") {
                step = "编译 \(scheme)"
            }
        }
        return (file, step)
    }

    private func launch(settings: Data, on device: Device) async throws {
        struct Target: Decodable { let target: String; let buildSettings: [String: String] }
        let apps = try JSONDecoder().decode([Target].self, from: settings).filter {
            $0.buildSettings["PRODUCT_TYPE"] == "com.apple.product-type.application"
        }
        let app = apps.first { $0.buildSettings["FULL_PRODUCT_NAME"] == launches[scheme]?.product }
            ?? apps.first { $0.target == scheme } ?? (apps.count == 1 ? apps.first : nil)
        guard let settings = app?.buildSettings, let dir = settings["TARGET_BUILD_DIR"],
              let name = settings["FULL_PRODUCT_NAME"], let bundle = settings["PRODUCT_BUNDLE_IDENTIFIER"] else {
            throw Failure("无法确定要运行的 App，请选择应用的 Scheme")
        }
        let path = URL(filePath: dir).appending(path: name).path
        if device.platform == "macOS" {
            guard let executable = settings["EXECUTABLE_PATH"] else { throw Failure("找不到应用可执行文件") }
            phase = .running
            showRuntime = true
            try await execute([], executable: URL(filePath: dir).appending(path: executable))
            return
        } else if device.simulated {
            try await execute(["simctl", "bootstatus", device.id, "-b"])
            try await execute(["simctl", "install", device.id, path])
            showSimulator(device.id)
        } else {
            try await execute(["devicectl", "device", "install", "app", "--device", device.id, path])
        }
        phase = .running
        showRuntime = true
        runtimeLog.append("▶ \(bundle)\n")
        if device.simulated {
            try await execute(["simctl", "launch", "--console-pty", "--terminate-running-process", device.id, bundle])
        } else {
            try await execute(["devicectl", "device", "process", "launch", "--device", device.id,
                               "--console", "--terminate-existing", bundle])
        }
    }

    private func showSimulator(_ deviceID: String) {
        let workspace = NSWorkspace.shared
        if let url = URL(string: "devices://device/open?id=\(deviceID)"), workspace.urlForApplication(toOpen: url) != nil {
            workspace.open(url)
        } else if let simulator = workspace.urlForApplication(withBundleIdentifier: "com.apple.iphonesimulator") {
            workspace.open(simulator)
        }
    }

    private func notifyBuild(_ title: String) {
        guard defaults.bool(forKey: "buildNotifications") else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(project.name) · \(title)"
        content.body = scheme + (device.map { " · " + $0.name } ?? "")
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func stop() {
        task?.cancel()
        if let process, process.isRunning { process.terminate() }
    }

    private func start(_ phase: Phase, operation: @escaping () async throws -> Void) {
        self.phase = phase
        failure = ""
        showRuntime = false
        task = Task {
            defer { task = nil }
            buildLog.clear()
            runtimeLog.clear()
            do {
                try await operation()
            } catch is CancellationError {
                self.phase = .stopped
            } catch {
                failure = error.localizedDescription
                runtimeFailure = self.phase == .running
                showRuntime = runtimeFailure
                if phase == .building { notifyBuild("构建失败") }
                self.phase = .failed
                console.append("\n\(failure)\n")
                onFailure(self)
            }
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    @discardableResult
    private func execute(_ arguments: [String], capture: Bool = false, executable: URL = URL(filePath: "/usr/bin/xcrun")) async throws -> Data {
        try Task.checkCancellation()
        let command = Process()
        command.executableURL = executable
        command.arguments = arguments
        command.currentDirectoryURL = project.folder
        if phase == .running {
            let prefix = arguments.isEmpty ? "" : arguments.first == "simctl" ? "SIMCTL_CHILD_" : "DEVICECTL_CHILD_"
            var environment = ProcessInfo.processInfo.environment
            environment[prefix + "NSUnbufferedIO"] = "YES"
            environment[prefix + "OS_ACTIVITY_DT_MODE"] = "1"
            environment[prefix + "OS_ACTIVITY_MODE"] = "debug"
            command.environment = environment
        }
        let output = Pipe()
        let messages = capture ? Pipe() : output
        command.standardOutput = output
        command.standardError = messages
        try command.run()
        process = command
        defer { process = nil }

        // Keep JSON separate from xcodebuild diagnostics and drain both pipes concurrently.
        let result = capture ? Task.detached { output.fileHandleForReading.readDataToEndOfFile() } : nil
        let buildScheme = phase == .building ? scheme : nil
        let log = phase == .running ? runtimeLog : buildLog
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                messages.fileHandleForReading.readLog { text in
                    log.append(text)
                    guard let buildScheme else { return }
                    let (file, step) = Self.buildStatus(in: text, scheme: buildScheme)
                    guard file != nil || step != nil else { return }
                    DispatchQueue.main.sync {
                        if let file { self.buildFile = file }
                        if let step, self.buildPercent == nil { self.buildStep = step }
                    }
                }
                command.waitUntilExit()
                continuation.resume()
            }
        }
        log.flush()
        let data = await result?.value ?? Data()
        try Task.checkCancellation()
        guard command.terminationStatus == 0 else {
            throw Failure("\(phase.rawValue.dropLast())失败（\(command.terminationStatus)）")
        }
        return data
    }
}
