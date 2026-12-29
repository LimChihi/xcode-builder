import AppKit
import Observation
import UserNotifications

@MainActor @Observable
final class Projects {
    private(set) var recentProjects: [Project] = []
    private(set) var selections: [String: ProjectSelection] = [:]
    var current: ProjectSelection? { recentProjects.first.flatMap { selections[$0.id] } }
    let queue: BuildQueue
    var unreadFailures: [Builder] {
        recentProjects.compactMap { selections[$0.id] }.flatMap(\.unreadFailures)
    }
    var otherTasks: [Builder] {
        (queue.active + unreadFailures).filter { $0 !== current?.builder }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, onFailure: @escaping (Builder) -> Void) {
        self.defaults = defaults
        queue = BuildQueue(onFailure: onFailure)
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
        recentProjects = ordered.prefix(10) + ordered.dropFirst(10).filter {
            selections[$0.id]?.hasOpenTasks == true
        }
        defaults.set(recentProjects.prefix(10).map(\.id), forKey: "recentProjects")
        selections = selections.filter { id, _ in recentProjects.contains { $0.id == id } }
        if selections[project.id] == nil {
            selections[project.id] = ProjectSelection(project: project, queue: queue, defaults: defaults)
        }
        current?.load()
    }

    func focus(_ builder: Builder) {
        open(builder.project.url)
        current?.select(builder.scheme)
        if let device = builder.device { current?.select(device) }
    }

    func stopAll() {
        for selection in selections.values { selection.stopAll() }
    }
}

@MainActor @Observable
final class ProjectSelection {
    let project: Project
    private let defaults: UserDefaults
    private let queue: BuildQueue
    private(set) var schemes: [String] = []
    private var launches: [String: Project.Launch] = [:]
    var appSchemes: [String] { schemes.filter { launches[$0] != nil } }
    private var recentSchemeNames: [String]
    var recentSchemes: [String] { recentSchemeNames.filter { canRememberScheme($0) } }
    private(set) var builder: Builder
    var scheme: String { builder.scheme }
    var device: Device? { builder.device }

    private struct Destination: Hashable {
        let scheme: String
        let deviceID: String?
    }
    private var builders: [Destination: Builder] = [:]
    var unreadFailures: [Builder] { builders.values.filter(\.unreadFailure) }
    var hasOpenTasks: Bool { builders.values.contains { $0.busy || $0.unreadFailure || $0.consoleWindow != nil } }

    // Discovery can finish after the user has switched to another scheme.
    private struct Choices {
        var devices: [Device] = []
        var destinations: Data?
        var refreshing = false
        var preferredID: String?
    }
    private var choices: [String: Choices] = [:]
    var refreshing: Bool { choices[scheme]?.refreshing == true }
    var devices: [Device] { choices[scheme]?.devices ?? [] }
    private var recentDeviceIDs: [String]
    var recentDevices: [Device] {
        recentDeviceIDs.compactMap { id in devices.first { $0.id == id } }
    }

    init(project: Project, queue: BuildQueue, defaults: UserDefaults) {
        self.project = project
        self.queue = queue
        self.defaults = defaults
        recentSchemeNames = defaults.stringArray(forKey: "recentSchemes:\(project.id)") ?? []
        recentDeviceIDs = defaults.stringArray(forKey: "recentDevices:\(project.id)")
            ?? defaults.stringArray(forKey: "recentDevices")
            ?? defaults.string(forKey: "deviceID").map { [$0] } ?? []
        builder = Builder(project: project, scheme: "", device: nil, launch: nil, queue: queue)
        builders[Destination(scheme: "", deviceID: nil)] = builder
    }

    func stopAll() {
        for builder in builders.values { builder.stop() }
    }

    func builder(for window: NSWindow) -> Builder? {
        builders.values.first { $0.consoleWindow === window }
    }

    private func use(_ scheme: String, on device: Device?) {
        guard self.scheme != scheme || self.device?.id != device?.id else { return }
        let key = Destination(scheme: scheme, deviceID: device?.id)
        if let existing = builders[key] {
            builder = existing
        } else {
            builder = Builder(project: project, scheme: scheme, device: device, launch: launches[scheme], queue: queue)
            builders[key] = builder
        }
    }

    private func preferredDevice(for scheme: String) -> Device? {
        guard let options = choices[scheme] else { return nil }
        if let id = options.preferredID {
            if let device = options.devices.first(where: { $0.id == id && $0.available }) { return device }
            if let previous = builders[Destination(scheme: scheme, deviceID: id)], previous.busy {
                return previous.device
            }
        }
        let recent = recentDeviceIDs.compactMap { id in options.devices.first { $0.id == id } }
        if let last = recent.first, last.available { return last }
        return recent.first(where: \.simulated) ?? options.devices.first(where: \.booted)
            ?? options.devices.first { $0.simulated || $0.platform == "macOS" }
    }

    func refreshDevices(reuseDestinations: Bool = false) async {
        let scheme = scheme
        guard !scheme.isEmpty, !refreshing else { return }
        choices[scheme, default: Choices()].refreshing = true
        defer { choices[scheme]?.refreshing = false }
        let args = project.buildCommand + ["-scheme", scheme, "-showdestinations"]
        let key = "destinations:\(project.id):\(scheme)"
        let cached = reuseDestinations ? choices[scheme]?.destinations : nil
        async let result = if let cached { cached } else { await queryXcrun(args) }
        let connected = await Device.connected()
        if cached == nil, choices[scheme]?.devices.isEmpty == true, let ids = defaults.stringArray(forKey: key) {
            updateDevices(ids.compactMap { id in connected.first { $0.id == id } }, for: scheme)
        }
        let data = await result
        let found = Device.supported(connected, destinations: data)
        choices[scheme]?.destinations = data.isEmpty ? nil : data
        defaults.set(found.map(\.id), forKey: key)
        updateDevices(found, for: scheme)
    }

    private func updateDevices(_ devices: [Device], for scheme: String) {
        choices[scheme]?.devices = devices
        if self.scheme == scheme, !builder.busy {
            use(scheme, on: preferredDevice(for: scheme))
        }
    }

    private func chooseScheme(_ name: String) {
        defaults.set(name, forKey: "scheme:\(project.id)")
        use(name, on: preferredDevice(for: name))
    }

    private func remember(_ value: String, in history: [String], key: String) -> [String] {
        let recent = [value] + history.filter { $0 != value }.prefix(2)
        defaults.set(recent, forKey: "\(key):\(project.id)")
        return recent
    }

    private func canRememberScheme(_ name: String) -> Bool {
        // Without shared app schemes Xcode supplies one ungrouped list, including auto-created targets.
        schemes.contains(name) && (launches.isEmpty || launches[name] != nil)
    }

    private func rememberScheme(_ name: String) {
        guard canRememberScheme(name) else { return }
        recentSchemeNames = remember(name, in: recentSchemes, key: "recentSchemes")
    }

    func select(_ name: String) {
        rememberScheme(name)
        guard name != scheme else { return }
        chooseScheme(name)
        Task { await refreshDevices(reuseDestinations: true) }
    }

    func select(_ device: Device) {
        choices[scheme, default: Choices()].preferredID = device.id
        recentDeviceIDs = remember(device.id, in: recentDeviceIDs, key: "recentDevices")
        use(scheme, on: device)
    }

    func build(run: Bool) {
        guard builder.canBuild, let device else { return }
        rememberScheme(scheme)
        select(device)
        queue.enqueue(builder, run: run)
    }

    func load() {
        guard schemes.isEmpty, !builder.busy else { return }
        let loader = builder
        loader.buildLog.clear()
        loader.start(.loading) {
            self.launches = self.project.launches()
            let last = self.defaults.string(forKey: "scheme:\(self.project.id)")
            let args = self.project.buildCommand + ["-list", "-json"]
            let useShared = last.map { self.launches[$0] != nil } ?? !self.launches.isEmpty
            if useShared {
                self.schemes = self.launches.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            } else {
                let data = try await loader.execute(args, capture: true)
                self.schemes = try Self.schemeNames(from: data)
            }
            guard let first = self.schemes.first else { throw Failure("工程没有可用的 Scheme") }
            let apps = self.appSchemes
            let preferred = apps.first { $0.hasSuffix("-iOS") } ?? apps.first { self.launches[$0]?.product == "\($0).app" }
            self.chooseScheme(self.schemes.first { $0 == last } ?? apps.first { $0 == self.project.name }
                ?? preferred ?? apps.first ?? self.schemes.first { $0 == self.project.name } ?? first)
            Task {
                await self.refreshDevices()
                // Let device discovery finish before Xcode loads the same workspace again.
                guard useShared else { return }
                let data = await queryXcrun(args, in: self.project.folder)
                guard let names = try? Self.schemeNames(from: data), let first = names.first else { return }
                self.schemes = names
                if !names.contains(self.scheme), !self.builder.busy {
                    self.select(self.appSchemes.first ?? first)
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
}

private extension Project {
    var buildCommand: [String] {
        ["xcodebuild", url.pathExtension == "xcworkspace" ? "-workspace" : "-project", url.path]
    }
}

private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor @Observable
final class BuildQueue {
    // The head owns xcodebuild until its settings are captured or the process exits.
    private(set) var pending: [Builder] = []
    private(set) var running: [Builder] = []
    var active: [Builder] { pending + running }
    let onFailure: (Builder) -> Void

    init(onFailure: @escaping (Builder) -> Void) {
        self.onFailure = onFailure
    }

    fileprivate func enqueue(_ builder: Builder, run: Bool) {
        builder.prepare(run: run)
        pending.append(builder)
        if pending.count == 1 { builder.startBuild() }
    }

    fileprivate func didCompile(_ builder: Builder) {
        precondition(pending.first === builder)
        running.append(builder)
        advance()
    }

    fileprivate func remove(_ builder: Builder) {
        if pending.first === builder {
            advance()
        } else {
            pending.removeAll { $0 === builder }
            running.removeAll { $0 === builder }
        }
    }

    private func advance() {
        pending.removeFirst()
        pending.first?.startBuild()
    }
}

@MainActor @Observable
final class Builder: Identifiable {
    enum Phase: String {
        case ready = "空闲", loading = "读取工程中", queued = "排队中", building = "编译中", installing = "安装中"
        case running = "运行中", built = "构建成功", finished = "运行结束", stopped = "已停止", failed = "失败"
    }

    let project: Project
    let scheme: String
    let device: Device?
    private let launchInfo: Project.Launch?
    private let queue: BuildQueue
    private(set) var runAfterBuild = false
    private var bundleID: String?
    @ObservationIgnored var consoleWindow: NSWindow?
    private(set) var phase = Phase.ready
    private(set) var buildStarted = Date()
    private(set) var buildPercent: Int?
    private(set) var buildStep = ""
    private(set) var buildFile: String?
    private(set) var buildTasks: String?
    private(set) var failure = ""
    private(set) var runtimeFailure = false
    var unreadFailure = false
    var showRuntime = false
    var finding = false
    @ObservationIgnored lazy var buildLog = Console()
    @ObservationIgnored lazy var runtimeLog = Console()
    var console: Console { showRuntime ? runtimeLog : buildLog }
    var busy: Bool { task != nil || phase == .queued }
    var queuePosition: Int? { phase == .queued ? queue.pending.firstIndex { $0 === self } : nil }
    var canBuild: Bool { !busy && !scheme.isEmpty && device != nil }

    private var task: Task<Void, Never>?
    private var process: Process?
    private var rerunAfterStop = false

    fileprivate init(project: Project, scheme: String, device: Device?, launch: Project.Launch?, queue: BuildQueue) {
        self.project = project
        self.scheme = scheme
        self.device = device
        launchInfo = launch
        self.queue = queue
    }

    fileprivate func prepare(run: Bool) {
        runAfterBuild = run
        phase = .queued
        unreadFailure = false
        failure = ""
        showRuntime = false
        buildLog.clear()
        runtimeLog.clear()
    }

    fileprivate func startBuild() {
        let configuration = launchInfo?.configuration ?? "Debug"
        guard let device else { preconditionFailure("A queued build must have a destination") }
        let args = project.buildCommand + ["-scheme", scheme, "-configuration", configuration,
                                           "-destination", device.destination]
        buildStarted = Date()
        buildPercent = nil
        buildStep = "准备构建"
        buildFile = nil
        buildTasks = nil
        start(.building) {
            try await self.compile(args)
            guard self.runAfterBuild else {
                self.notifyBuild("构建成功")
                self.phase = .built
                return
            }
            self.buildStep = "读取构建设置"
            let data = try await self.execute(args + ["-showBuildSettings", "-json"], capture: true)
            self.notifyBuild("构建成功")
            self.phase = .installing
            self.queue.didCompile(self)
            try await self.launch(settings: data, on: device)
            self.phase = .finished
        }
    }

    // Xcode broadcasts progress without a project or process ID. Only the queue head listens.
    private func compile(_ args: [String]) async throws {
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
        let app = apps.first { $0.buildSettings["FULL_PRODUCT_NAME"] == launchInfo?.product }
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
        }
        if let other = queue.running.first(where: { $0.device?.id == device.id && $0.bundleID == bundle }) {
            throw Failure("\(other.project.name) · \(other.scheme) 已在此设备上运行同一 App（\(bundle)），请先停止或切换设备")
        }
        bundleID = bundle
        if device.simulated {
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
        guard UserDefaults.standard.bool(forKey: "buildNotifications") else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(project.name) · \(title)"
        content.body = scheme + (device.map { " · " + $0.name } ?? "")
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func stop(rerun: Bool = false) {
        if phase == .queued {
            phase = .stopped
            queue.remove(self)
            return
        }
        rerunAfterStop = rerun && phase == .running
        task?.cancel()
        if let process, process.isRunning { process.terminate() }
    }

    fileprivate func start(_ phase: Phase, operation: @escaping () async throws -> Void) {
        self.phase = phase
        failure = ""
        showRuntime = false
        task = Task {
            defer {
                task = nil
                bundleID = nil
                if phase == .building { queue.remove(self) }
                if rerunAfterStop {
                    rerunAfterStop = false
                    queue.enqueue(self, run: true)
                }
            }
            do {
                try await operation()
            } catch is CancellationError {
                self.phase = .stopped
            } catch {
                failure = error.localizedDescription
                runtimeFailure = self.phase == .running
                showRuntime = runtimeFailure
                unreadFailure = phase == .building
                if self.phase == .building { notifyBuild("构建失败") }
                self.phase = .failed
                console.append("\n\(failure)\n")
                queue.onFailure(self)
            }
        }
    }

    @discardableResult
    fileprivate func execute(_ arguments: [String], capture: Bool = false, executable: URL = URL(filePath: "/usr/bin/xcrun")) async throws -> Data {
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
        if command.terminationReason == .uncaughtSignal {
            throw Failure("\(phase.rawValue.dropLast())被信号 \(command.terminationStatus) 终止")
        }
        guard command.terminationStatus == 0 else {
            throw Failure("\(phase.rawValue.dropLast())失败（退出码 \(command.terminationStatus)）")
        }
        return data
    }
}
