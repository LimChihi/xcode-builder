import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

@main
struct XcodeBuilderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            Panel(projects: delegate.projects, showConsole: delegate.showConsole)
        } label: {
            let projects = delegate.projects
            if let builder = projects.queue.pending.first ?? projects.unreadFailures.first
                ?? projects.queue.running.first ?? projects.current?.builder {
                StatusIcon(builder: builder, runningCount: projects.queue.running.filter { $0.phase == .running }.count,
                           searching: projects.current?.refreshing == true).id(builder.id)
            } else {
                Image(systemName: "hammer")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private func statusButton(in view: NSView) -> NSStatusBarButton? {
    if let button = view as? NSStatusBarButton { return button }
    return view.subviews.lazy.compactMap { statusButton(in: $0) }.first
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    lazy var projects = Projects { [weak self] builder in
        if self?.defaults.bool(forKey: "expandOnFailure") == true { self?.showConsole(builder) }
    }
    private let defaults = UserDefaults.standard

    private func makeConsoleWindow(for builder: Builder) -> NSWindow {
        let console = LogConsole(builder: builder, projects: projects)
        let window = NSWindow(contentViewController: NSHostingController(rootView: console))
        window.title = console.title
        window.representedURL = builder.project.url
        if let close = window.standardWindowButton(.closeButton) {
            close.keyEquivalent = "w"
            close.keyEquivalentModifierMask = .command
        }
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 820, height: 480))
        window.center()
        window.setFrameAutosaveName("LogConsole:\(builder.project.id):\(builder.scheme):\(builder.device?.id ?? "")")
        window.delegate = self
        builder.consoleWindow = window
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let builder = projects.selections.values.lazy.compactMap({ $0.builder(for: window) }).first else { return }
        builder.consoleWindow = nil
    }

    func showConsole(_ builder: Builder) {
        builder.unreadFailure = false
        let consoleWindow = builder.consoleWindow ?? makeConsoleWindow(for: builder)
        let scrollToEnd = !consoleWindow.isVisible && !builder.finding
        NSApp.activate()
        consoleWindow.makeKeyAndOrderFront(nil)
        if !NSApp.isActive { consoleWindow.orderFrontRegardless() }
        builder.console.flush()
        if scrollToEnd { builder.console.scrollToEnd() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self, event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  let view = event.window?.contentView, let button = statusButton(in: view) else { return event }
            let menu = NSMenu()
            let notifications = menu.addItem(withTitle: "构建结果通知", action: #selector(toggleNotifications), keyEquivalent: "")
            notifications.target = self
            notifications.state = defaults.bool(forKey: "buildNotifications") ? .on : .off
            let logs = menu.addItem(withTitle: "失败时自动打开日志", action: #selector(toggleLogs), keyEquivalent: "")
            logs.target = self
            logs.state = defaults.bool(forKey: "expandOnFailure") ? .on : .off
            menu.addItem(.separator())
            menu.addItem(withTitle: "退出 Xcode Builder", action: #selector(quit), keyEquivalent: "q").target = self
            NSMenu.popUpContextMenu(menu, with: event, for: button)
            return nil
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        projects.stopAll()
    }

    @objc private func toggleLogs() {
        defaults.set(!defaults.bool(forKey: "expandOnFailure"), forKey: "expandOnFailure")
    }

    @objc private func toggleNotifications() {
        if defaults.bool(forKey: "buildNotifications") {
            defaults.set(false, forKey: "buildNotifications")
            return
        }
        Task {
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                defaults.set(allowed, forKey: "buildNotifications")
                if !allowed {
                    let alert = NSAlert()
                    alert.messageText = "通知已被关闭"
                    alert.informativeText = "请在系统设置 → 通知中允许 Xcode Builder 发送通知，再开启构建结果通知。"
                    alert.runModal()
                }
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}

private struct StatusIcon: View {
    let builder: Builder
    let runningCount: Int
    let searching: Bool
    @State private var angle = 0.0

    var body: some View {
        let loading = builder.phase == .ready && builder.device == nil && searching
        let phase = loading ? Builder.Phase.loading : builder.phase
        if phase == .building {
            progressIcon
                .accessibilityLabel(buildTitle)
                .task(id: buildTitle) {
                    // MenuBarExtra doesn't forward .help to the status button.
                    let button = NSApp.windows.lazy.compactMap(\.contentView).compactMap { statusButton(in: $0) }.first
                    defer { button?.toolTip = nil }
                    while !Task.isCancelled {
                        let elapsed = Duration.seconds(Int(-builder.buildStarted.timeIntervalSinceNow))
                        let time = elapsed.formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1)))
                        let title = "\(buildTitle) · \(time)"
                        if button?.toolTip != title { button?.toolTip = title }
                        let waiting = builder.buildPercent == nil
                        if waiting { angle += 30 }
                        try? await Task.sleep(for: .milliseconds(waiting ? 100 : 1000))
                    }
                }
        } else {
            let multiple = phase == .running && runningCount > 1
            let title = multiple ? "\(runningCount) 个任务正在运行" : "Xcode Builder · \(phase.rawValue)"
            Image(systemName: phase.symbol)
                .accessibilityLabel(title)
                .help(title)
            if multiple { Text("\(runningCount)") }
        }
    }

    private var buildTitle: String {
        "\(builder.project.name) · \(builder.scheme) · \(builder.buildStep)" + (builder.buildPercent.map { " · \($0)%" } ?? "")
    }

    private var progressIcon: Image {
        let percent = builder.buildPercent
        let renderer = ImageRenderer(content: HStack(spacing: 2) {
            ZStack {
                Circle().stroke(.black.opacity(0.25), lineWidth: 1.5)
                Circle().trim(from: 0, to: percent.map { CGFloat($0) / 100 } ?? 0.25)
                    .stroke(.black, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(percent == nil ? angle - 90 : -90))
                Image(systemName: "hammer.fill").font(.system(size: 8.5))
            }
            .frame(width: 16, height: 16).padding(1)
            if let percent {
                Text("\(percent)%").font(.system(size: 13, weight: .medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.85).frame(width: 34)
            }
        })
        renderer.scale = 2
        guard let image = renderer.nsImage else { return Image(systemName: "hammer") }
        image.isTemplate = true
        image.accessibilityDescription = buildTitle
        return Image(nsImage: image)
    }
}

extension Builder.Phase {
    var symbol: String {
        switch self {
        case .ready, .building: "hammer"
        case .loading: "ellipsis.circle"
        case .queued: "clock"
        case .installing: "arrow.down.to.line"
        case .running: "play.fill"
        case .built: "checkmark.circle.fill"
        case .finished: "flag.checkered"
        case .stopped: "stop.circle"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
}

private struct Panel: View {
    let projects: Projects
    let showConsole: (Builder) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                projectMenu
                Spacer(minLength: 0)
                if let selection = projects.current {
                    actions(selection).fixedSize()
                } else {
                    Button("打开工程…", action: openProject).keyboardShortcut("o")
                }
            }
            .frame(height: projects.current == nil ? 56 : 76)
            if let selection = projects.current {
                ProjectDetails(selection: selection) { showConsole(selection.builder) }
            }
            otherTasks
        }
        .padding(.horizontal, 16)
        .frame(width: 396)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { projects.refreshBranches() }
        .task(id: projects.current?.project.id) { await projects.current?.refreshDevices(reuseDestinations: true) }
    }

    @ViewBuilder
    private var otherTasks: some View {
        let tasks = projects.otherTasks
        if !tasks.isEmpty {
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(tasks) { task in
                        ActivityRow(builder: task, projects: projects) { showConsole(task) }
                    }
                }
            }
            .frame(height: CGFloat(min(tasks.count, 5)) * 44)
            .padding(.vertical, 6)
        }
    }

    private func openProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Project.packages + [.folder]
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "打开"
        panel.message = "选择 .xcodeproj、.xcworkspace 或包含工程的文件夹。"
        NSApp.activate()
        while panel.runModal() == .OK, let url = panel.url {
            do {
                let candidates = try Project.candidates(at: url)
                if candidates.count == 1 {
                    projects.open(candidates[0])
                    return
                }
                panel.directoryURL = url
                panel.message = candidates.isEmpty ? "此文件夹中没有工程，请选择其他位置。" : "这里有多个工程，请选择要打开的文件。"
            } catch {
                panel.message = error.localizedDescription
            }
        }
    }

    private var projectMenu: some View {
        Menu {
            if let project = projects.recentProjects.first {
                Section("最近打开") {
                    ForEach(projects.recentProjects) { item in
                        let detail = [item.branch ?? "", item.qualifier(in: projects.recentProjects)]
                            .filter { !$0.isEmpty }.joined(separator: " · ")
                        let name = detail.isEmpty ? item.name : "\(item.name)  —  \(detail)"
                        let tasks = projects.queue.active.filter { $0.project.id == item.id }
                        let phase = tasks.first?.phase ?? projects.selections[item.id]?.builder.phase ?? .ready
                        let state = tasks.count > 1 ? "\(tasks.count) 个任务" : phase.rawValue
                        let title = phase == .ready ? name : "\(name) · \(state)"
                        Button {
                            projects.open(item.url)
                        } label: {
                            if item.id == project.id { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                    }
                }
                Divider()
                Button("打开其他工程…", action: openProject).keyboardShortcut("o")
                Divider()
            }
            Button("退出 Xcode Builder") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            if let project = projects.recentProjects.first {
                let qualifier = project.qualifier(in: projects.recentProjects)
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: project.id))
                        .resizable().frame(width: 46, height: 46).padding(.leading, -6)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(project.name).font(.system(size: 16, weight: .semibold))
                            if !qualifier.isEmpty {
                                Text("· \(qualifier)").foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
                        }
                        if let branch = project.branch {
                            Label(branch, systemImage: "arrow.triangle.branch").foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout).lineLimit(1).truncationMode(.middle)
                }
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 6) {
                    Label("Xcode Builder", systemImage: "hammer").font(.headline)
                    Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
                }
            }
        }
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(projects.current?.project.id ?? "Xcode Builder")
    }

    private func actions(_ selection: ProjectSelection) -> some View {
        let builder = selection.builder
        let waiting = !projects.queue.pending.isEmpty
        return HStack(spacing: 8) {
            if builder.busy {
                let queued = builder.phase == .queued
                Button { builder.stop() } label: {
                    Label(queued ? "取消" : "停止", systemImage: queued ? "xmark" : "stop.fill")
                        .foregroundStyle(.red).frame(width: 76, height: 32)
                        .background(.red.opacity(0.1), in: Capsule())
                }
                .keyboardShortcut(".").buttonStyle(.plain)
            } else {
                Button("构建", systemImage: "hammer") { selection.build(run: false) }
                    .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
                    .keyboardShortcut("b").disabled(!builder.canBuild)
                    .help(waiting ? "排队构建（⌘B）" : "仅构建（⌘B）")
                Button { selection.build(run: true) } label: {
                    Label("运行", systemImage: "play.fill")
                        .foregroundStyle(.white).frame(width: 76, height: 32)
                        .background(Color.accentColor, in: Capsule())
                }
                .keyboardShortcut("r").buttonStyle(.plain).disabled(!builder.canBuild)
                .help(waiting ? "排队构建并运行（⌘R）" : "构建并运行（⌘R）")
            }
        }
        .controlSize(.large)
    }
}

private extension Project {
    func taskTitle(in projects: [Project]) -> String {
        let showBranch = projects.contains { $0.name == name && $0.branch != branch }
        return [name, showBranch ? branch : nil, qualifier(in: projects)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private struct ActivityRow: View {
    let builder: Builder
    let projects: Projects
    let showConsole: () -> Void
    @State private var hovered = false

    private var subtitle: String {
        let project = builder.project.taskTitle(in: projects.recentProjects)
        return [project, builder.device?.title].compactMap { $0 }.joined(separator: " · ")
    }

    private var status: String {
        if builder.phase == .building, let percent = builder.buildPercent { return "编译 \(percent)%" }
        if let position = builder.queuePosition { return "前方 \(position) 项" }
        return builder.phase.rawValue
    }

    private var color: Color {
        switch builder.phase {
        case .failed: .red
        case .running: .green
        case .queued: .secondary
        default: .accentColor
        }
    }

    var body: some View {
        let queued = builder.phase == .queued
        let failed = builder.phase == .failed
        let action = failed ? "查看失败日志" : queued ? "取消排队" : "停止"
        HStack(spacing: 8) {
            Button { projects.focus(builder) } label: {
                HStack(spacing: 10) {
                    Image(systemName: builder.phase.symbol)
                        .foregroundStyle(color)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(builder.scheme).font(.callout.weight(.medium))
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(status).font(.callout).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
                .frame(height: 44).contentShape(Rectangle())
            }
            .help("切换到 \(builder.scheme) · \(subtitle)")
            .contextMenu { Button("打开控制台", action: showConsole) }
            Button {
                if failed { showConsole() } else { builder.stop() }
            } label: {
                Image(systemName: failed ? "terminal" : queued ? "xmark" : "stop.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(.quaternary.opacity(0.6), in: Circle())
            }
            .accessibilityLabel("\(action) \(builder.scheme)")
            .help("\(action) · \(builder.scheme)")
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(hovered ? 0.6 : 0), in: RoundedRectangle(cornerRadius: 7).inset(by: -4))
        .onHover { hovered = $0 }
    }
}

@MainActor
private struct IDE: Identifiable {
    let bundleIdentifier: String
    let name: String
    let url: URL
    nonisolated var id: String { url.path }
    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }

    private static let known = [(id: "com.apple.dt.Xcode", name: "Xcode"),
                                (id: "com.microsoft.VSCode", name: "Visual Studio Code")]
    static let installed: [IDE] = known.flatMap { item in
        let urls = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: item.id)
        return urls.map { url in
            let name = urls.count > 1 ? url.deletingPathExtension().lastPathComponent : item.name
            return IDE(bundleIdentifier: item.id, name: name, url: url)
        }
    }

    static var lastUsed: IDE? {
        guard let path = UserDefaults.standard.string(forKey: "lastIDE"),
              FileManager.default.fileExists(atPath: path) else { return installed.first }
        let url = URL(filePath: path)
        return installed.first { $0.url.path == url.path } ?? at(url)
    }

    private static func at(_ url: URL) -> IDE {
        let bundleIdentifier = Bundle(url: url)?.bundleIdentifier ?? url.path
        let knownName = known.first { $0.id == bundleIdentifier }?.name
        let name = bundleIdentifier == "com.apple.dt.Xcode" ? url.deletingPathExtension().lastPathComponent
                                                              : knownName ?? url.deletingPathExtension().lastPathComponent
        return IDE(bundleIdentifier: bundleIdentifier, name: name, url: url)
    }

    static func choose() -> IDE? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.directoryURL = URL(filePath: "/Applications")
        panel.prompt = "选择"
        panel.message = "选择默认 IDE。"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return at(url)
    }

    func remember() {
        UserDefaults.standard.set(url.path, forKey: "lastIDE")
    }

    func open(_ project: Project) {
        remember()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([bundleIdentifier == "com.apple.dt.Xcode" ? project.url : project.folder], withApplicationAt: url,
                                configuration: configuration) { _, error in
            guard let error else { return }
            Task { @MainActor in NSAlert(error: error).runModal() }
        }
    }
}

private struct ProjectDetails: View {
    let selection: ProjectSelection
    private var builder: Builder { selection.builder }
    let showConsole: () -> Void
    @State private var ide = IDE.lastUsed

    private var ideChoices: [IDE] {
        let installed = IDE.installed
        guard let ide, !installed.contains(where: { $0.url.path == ide.url.path }) else { return installed }
        return [ide] + installed
    }

    var body: some View {
        Divider()
        HStack(spacing: 8) {
            options
            Spacer(minLength: 0)
            Button(action: showConsole) {
                Image(systemName: "terminal")
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开控制台")
            .help("打开控制台")
            HStack(spacing: 0) {
                Button {
                    ide?.open(builder.project)
                } label: {
                    Group {
                        if let ide {
                            Image(nsImage: ide.icon).resizable().scaledToFit()
                        } else {
                            Image(systemName: "chevron.left.forwardslash.chevron.right").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 16, height: 16)
                    .frame(width: 20, height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(ide == nil)
                .accessibilityLabel(ide.map { "使用 \($0.name) 打开" } ?? "打开 IDE")
                .help(ide.map { "使用 \($0.name) 打开" } ?? "打开 IDE")
                Menu {
                    ForEach(ideChoices) { item in
                        Button {
                            ide = item
                            item.remember()
                        } label: {
                            HStack {
                                Image(nsImage: item.icon).resizable().frame(width: 16, height: 16)
                                Text(item.name)
                                if item.url.path == ide?.url.path { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    Divider()
                    Button("选择其他 IDE…") {
                        guard let selected = IDE.choose() else { return }
                        ide = selected
                        selected.remember()
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 30)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("切换 IDE")
                .help("切换 IDE")
            }
        }
        .frame(height: 44)
        .background {
            Button {
                builder.finding = true
                showConsole()
            } label: { EmptyView() }
            .keyboardShortcut("f").buttonStyle(.plain)
        }
        if builder.phase == .building {
            buildProgress
        } else if let position = builder.queuePosition {
            HStack {
                Label(builder.runAfterBuild ? "等待构建并运行" : "等待构建", systemImage: "clock")
                Spacer()
                Text("前方 \(position) 项")
            }
            .font(.callout).foregroundStyle(.secondary).padding(.bottom, 10)
        } else if builder.phase == .installing {
            Label("正在安装", systemImage: "arrow.down.to.line")
                .font(.callout).foregroundStyle(.secondary).padding(.bottom, 10)
        }
        if builder.phase == .failed {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(builder.failure).lineLimit(2).help(builder.failure)
                Spacer()
                Button("查看失败日志") {
                    builder.showRuntime = builder.runtimeFailure
                    showConsole()
                }
                .buttonStyle(.link)
            }
            .font(.callout).padding(.bottom, 10)
            .onAppear { builder.unreadFailure = false }
            .id(builder.id)
        }
    }

    private var options: some View {
        let device = builder.device
        let searching = builder.phase == .loading || selection.refreshing
        let prompt = selection.devices.contains(where: \.available) ? "选择设备…" : "没有可用设备"
        return HStack(spacing: 9) {
            Menu {
                if !selection.recentSchemes.isEmpty {
                    Section("最近使用") { schemeItems(selection.recentSchemes) }
                }
                if selection.appSchemes.isEmpty {
                    Section("所有 Scheme") { schemeItems(selection.schemes) }
                } else {
                    Section("应用") { schemeItems(selection.appSchemes) }
                    Section("其他") { schemeItems(selection.schemes.filter { !selection.appSchemes.contains($0) }) }
                }
            } label: {
                Label(builder.scheme.isEmpty ? "Scheme" : builder.scheme, systemImage: "cube")
                    .padding(.vertical, 6).contentShape(Rectangle())
            }
            .disabled(selection.schemes.isEmpty)
            .help("Scheme · \(builder.scheme)")
            Image(systemName: "chevron.right").font(.caption2)
            Menu {
                if !selection.recentDevices.isEmpty {
                    Section("最近使用") { deviceItems(selection.recentDevices) }
                }
                Section("所有设备") { deviceItems(selection.devices) }
                if !searching && !selection.devices.contains(where: \.available) {
                    Text("请检查设备连接或模拟器运行时")
                }
                Divider()
                Button("刷新设备列表") { Task { await selection.refreshDevices() } }
                    .disabled(selection.refreshing)
            } label: {
                HStack(spacing: 6) {
                    Label(device?.name ?? (searching ? "查找中…" : prompt), systemImage: device?.symbol ?? "iphone")
                    if let device, device.platform != "macOS" {
                        Text(device.simulated ? "模拟器" : "真机").font(.caption).fixedSize()
                    }
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .help(device?.title ?? "选择设备")
        }
        .lineLimit(1).truncationMode(.middle)
        .font(.callout).foregroundStyle(builder.busy ? .primary : .secondary)
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }

    private func schemeItems(_ schemes: [String]) -> some View {
        ForEach(schemes, id: \.self) { scheme in
            Button {
                selection.select(scheme)
            } label: {
                if scheme == builder.scheme { Label(scheme, systemImage: "checkmark") }
                else { Text(scheme) }
            }
        }
    }

    private func deviceItems(_ devices: [Device]) -> some View {
        ForEach(devices) { device in
            Button {
                selection.select(device)
            } label: {
                if device.id == builder.device?.id { Label(device.title, systemImage: "checkmark") }
                else { Text(device.title) }
            }
            .disabled(!device.available)
        }
    }

    private var buildProgress: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(builder.buildStep).lineLimit(1).truncationMode(.middle).help(builder.buildStep)
                Spacer(minLength: 0)
                if let percent = builder.buildPercent {
                    Text("\(percent)%").fixedSize()
                    Text("·").foregroundStyle(.secondary)
                }
                Text(builder.buildStarted, style: .timer).foregroundStyle(.secondary).fixedSize()
            }
            .font(.callout).monospacedDigit()
            if let percent = builder.buildPercent {
                Capsule().fill(.tint)
                    .scaleEffect(x: CGFloat(percent) / 100, anchor: .leading)
                    .background(.quaternary, in: Capsule())
                    .frame(height: 3)
            } else {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
                    .scaleEffect(y: 0.5).frame(height: 3)
            }
            if builder.buildFile != nil || builder.buildTasks != nil {
                HStack(spacing: 8) {
                    Text(builder.buildFile ?? "构建任务")
                        .lineLimit(1).truncationMode(.middle)
                        .help(builder.buildFile.map { "最近编译 · \($0)" } ?? "构建任务")
                    Spacer(minLength: 0)
                    if let tasks = builder.buildTasks {
                        Text(tasks).monospacedDigit().fixedSize()
                            .help("已完成任务 / 当前已发现任务")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 12)
    }
}

private struct LogConsole: View {
    @Bindable var builder: Builder
    let projects: Projects
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var title: String {
        [builder.project.taskTitle(in: projects.recentProjects), builder.scheme, builder.device?.title]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func startFind() {
        builder.finding = true
        searchFocused = true
    }

    private var searchBar: some View {
        let console = builder.console
        return HStack(spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                TextField("搜索当前日志", text: $query)
                    .textFieldStyle(.plain).foregroundStyle(.primary)
                    .focused($searchFocused)
                    .onSubmit { console.moveMatch(by: NSEvent.modifierFlags.contains(.shift) ? -1 : 1) }
                if !query.isEmpty {
                    Text(console.matchCount == 0 ? "未找到" : "\(console.current + 1) / \(console.matchCount)")
                        .font(.caption).monospacedDigit().fixedSize()
                    Button("清除搜索内容", systemImage: "xmark.circle.fill") {
                        query = ""
                        searchFocused = true
                    }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8).frame(height: 27)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(searchFocused ? 0.65 : 0))
            }
            HStack(spacing: 2) {
                Button("上一处", systemImage: "chevron.up") { console.moveMatch(by: -1) }
                    .keyboardShortcut(.return, modifiers: .shift).help("上一处（⇧↩）")
                Button("下一处", systemImage: "chevron.down") { console.moveMatch(by: 1) }.help("下一处（↩）")
            }
            .labelStyle(.iconOnly).disabled(console.matchCount < 2)
            Button("完成") { builder.finding = false }
                .buttonStyle(.link).keyboardShortcut(.cancelAction)
        }
        .font(.callout)
        .onAppear { searchFocused = true }
    }

    var body: some View {
        let console = builder.console
        return VStack(spacing: 9) {
            HStack(spacing: 14) {
                Picker("日志", selection: $builder.showRuntime) {
                    Text("构建日志").tag(false)
                    Text("运行日志").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 148)
                Spacer()
                Button("搜索", systemImage: "magnifyingglass", action: startFind)
                    .keyboardShortcut("f").help("搜索当前日志（⌘F）")
                Group {
                    Button("复制", systemImage: "doc.on.doc") { console.copy() }.help("复制全部日志")
                    Button("清空", systemImage: "trash") { console.clear() }.help("清空当前日志")
                }.disabled(console.isEmpty)
            }
            .buttonStyle(.borderless).labelStyle(.iconOnly)
            .frame(height: 30)
            if builder.finding { searchBar }
            ConsoleView(console: console)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if console.isEmpty {
                        Label(builder.showRuntime ? "运行后显示 print、NSLog 和 Logger 输出" : "构建后显示编译输出",
                              systemImage: "terminal").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: builder.finding ? query : "") { _, value in console.find(value) }
                .onAppear {
                    console.flush()
                    if builder.finding { console.find(query) }
                    else { console.scrollToEnd() }
                }
                .onDisappear { console.find("") }
                .id(builder.showRuntime)
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16)
        .frame(minWidth: 460, minHeight: 260)
        .navigationTitle(title)
    }
}
