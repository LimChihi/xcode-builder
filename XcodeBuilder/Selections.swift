import Foundation
import UniformTypeIdentifiers

struct Project: Identifiable {
    static let types = ["xcodeproj", "xcworkspace"]
    static let packages = types.compactMap { UTType(filenameExtension: $0, conformingTo: .package) }

    let url: URL
    let branch: String?
    var id: String { url.path }
    var folder: URL { url.deletingLastPathComponent() }
    var name: String { url.deletingPathExtension().lastPathComponent }

    init(_ url: URL) {
        self.url = url.standardizedFileURL.resolvingSymlinksInPath()
        branch = Self.gitBranch(in: self.url.deletingLastPathComponent())
    }

    static func candidates(at url: URL) throws -> [URL] {
        if types.contains(url.pathExtension) { return [url] }
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                           options: .skipsHiddenFiles)
            .filter { types.contains($0.pathExtension) }
    }

    struct Launch {
        let product: String
        let configuration: String
    }

    func launches() -> [String: Launch] {
        var containers = [url]
        if url.pathExtension == "xcworkspace",
           let workspace = try? XMLDocument(contentsOf: url.appending(path: "contents.xcworkspacedata")) {
            for node in (try? workspace.nodes(forXPath: "//FileRef/@location")) ?? [] {
                guard let path = node.stringValue?.split(separator: ":", maxSplits: 1).last,
                      path.hasSuffix(".xcodeproj") else { continue }
                containers.append(URL(filePath: String(path), relativeTo: folder))
            }
        }
        var result: [String: Launch] = [:]
        for container in containers {
            let directory = container.appending(path: "xcshareddata/xcschemes")
            let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files ?? [] where file.pathExtension == "xcscheme" {
                guard let xml = try? XMLDocument(contentsOf: file),
                      let action = try? xml.nodes(forXPath: "/Scheme/LaunchAction").first as? XMLElement,
                      let product = try? action.nodes(forXPath: "BuildableProductRunnable/BuildableReference/@BuildableName").first?.stringValue,
                      product.hasSuffix(".app") else { continue }
                let configuration = action.attribute(forName: "buildConfiguration")?.stringValue ?? "Debug"
                result[file.deletingPathExtension().lastPathComponent] = Launch(product: product, configuration: configuration)
            }
        }
        return result
    }

    // Only identical names and branches need a path to tell them apart.
    func qualifier(in projects: [Project]) -> String {
        let others = projects.filter { $0.id != id && $0.name == name && $0.branch == branch }
        var parts = [String]()
        if others.contains(where: { $0.folder == folder }) { parts.append(url.pathExtension) }
        let folders = others.map(\.folder).filter { $0 != folder }
        if !folders.isEmpty {
            let components = folder.pathComponents
            var count = 1
            while count < components.count && folders.contains(where: { $0.pathComponents.suffix(count) == components.suffix(count) }) {
                count += 1
            }
            parts.append(components.suffix(count).joined(separator: "/"))
        }
        return parts.joined(separator: " · ")
    }

    private static func gitBranch(in folder: URL) -> String? {
        var root = folder
        while root.path != "/" {
            var git = root.appending(path: ".git")
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: git.path, isDirectory: &directory) {
                // Linked worktrees use a gitdir pointer instead of a .git directory.
                if !directory.boolValue {
                    guard let pointer = try? String(contentsOf: git, encoding: .utf8),
                          pointer.hasPrefix("gitdir: ") else { return nil }
                    let path = pointer.dropFirst(8).trimmingCharacters(in: .newlines)
                    git = URL(filePath: path, relativeTo: root)
                }
                guard let head = try? String(contentsOf: git.appending(path: "HEAD"), encoding: .utf8) else { return nil }
                let ref = "ref: refs/heads/"
                return head.hasPrefix(ref) ? String(head.dropFirst(ref.count)).trimmingCharacters(in: .newlines)
                                           : String(head.prefix(8))
            }
            root.deleteLastPathComponent()
        }
        return nil
    }
}

func queryXcrun(_ arguments: [String], in folder: URL? = nil) async -> Data {
    let command = Process()
    command.executableURL = URL(filePath: "/usr/bin/xcrun")
    command.arguments = arguments
    command.currentDirectoryURL = folder
    let pipe = Pipe()
    command.standardOutput = pipe
    guard (try? command.run()) != nil else { return Data() }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    command.waitUntilExit()
    return command.terminationStatus == 0 ? data : Data()
}

struct Device: Identifiable {
    let id: String
    let name: String
    let version: String
    let simulated: Bool
    let available: Bool
    let booted: Bool
    let platform: String

    var symbol: String {
        if platform == "macOS" { return "desktopcomputer" }
        if platform == "watchOS" { return "applewatch" }
        return name.contains("iPad") ? "ipad" : "iphone"
    }

    var title: String {
        if platform == "macOS" { return name }
        let os = version.isEmpty ? "" : " · \(platform) \(version)"
        return name + os + (simulated ? " · 模拟器" : " · 真机") + (available ? "" : "（离线）")
    }

    var destination: String { "platform=\(platform)\(simulated ? " Simulator" : ""),id=\(id)" }

    static func connected() async -> [Device] {
        async let simulators = queryXcrun(["simctl", "list", "devices", "available", "-j"])
        async let phones = queryXcrun(["devicectl", "list", "devices", "--quiet", "--json-output", "-"])
        return await parse(simulators: simulators, physical: phones)
    }

    static func parse(simulators: Data, physical: Data) -> [Device] {
        typealias Object = [String: Any]
        let sims = try? JSONSerialization.jsonObject(with: simulators) as? Object
        var devices = [Device]()
        for (runtime, items) in sims?["devices"] as? [String: [Object]] ?? [:] {
            let os = runtime.split(separator: ".").last?.split(separator: "-") ?? []
            guard let platform = os.first, platform == "iOS" || platform == "watchOS" else { continue }
            let version = os.dropFirst().prefix(while: { Int($0) != nil }).joined(separator: ".")
            for item in items {
                guard let id = item["udid"] as? String, let name = item["name"] as? String else { continue }
                devices.append(Device(id: id, name: name, version: version, simulated: true,
                                      available: true, booted: item["state"] as? String == "Booted", platform: String(platform)))
            }
        }
        let list = try? JSONSerialization.jsonObject(with: physical) as? Object
        let result = list?["result"] as? Object
        for item in result?["devices"] as? [Object] ?? [] {
            // Xcode 27 groups device properties and also reports some simulators.
            let properties = item["properties"] as? Object
            let hardware = (properties?["hardware"] ?? item["hardwareProperties"]) as? Object
            let state = (properties?["state"] ?? item["deviceProperties"]) as? Object
            let software = (properties?["software"] ?? item["deviceProperties"]) as? Object
            let connection = (properties?["connection"] ?? item["connectionProperties"]) as? Object
            guard let platform = hardware?["platform"] as? String, platform == "iOS" || platform == "watchOS",
                  hardware?["reality"] as? String != "simulated",
                  let id = hardware?["udid"] as? String, let name = state?["name"] as? String else { continue }
            let status = (connection?["state"] ?? connection?["tunnelState"]) as? String
            let offline = status == "unavailable"
            let version = software?["osVersionNumber"]
            let os = (version as? Object)?["stringValue"] as? String ?? version as? String ?? ""
            devices.append(Device(id: id, name: name, version: os,
                                  simulated: false, available: !offline, booted: false, platform: platform))
        }
        return devices
    }

    static func supported(_ connected: [Device], destinations: Data) -> [Device] {
        // Xcode sometimes returns only a generic destination while CoreSimulator is connecting.
        let rows = String(decoding: destinations, as: UTF8.self).split(separator: "\n").filter {
            $0.contains("platform:") && !$0.contains("variant:")
        }
        let eligible = rows.filter { !$0.contains("error:") }
        func supports(_ platform: String, id: String) -> Bool {
            let options = eligible.filter { $0.contains("platform:\(platform),") }
            if options.contains(where: { $0.contains("id:\(id),") }) { return true }
            return options.contains { $0.contains("placeholder") }
                && !rows.contains { $0.contains("id:\(id),") && $0.contains("error:") }
        }
        var devices = connected.filter { supports($0.simulated ? "\($0.platform) Simulator" : $0.platform, id: $0.id) }
        if let mac = eligible.first(where: { $0.contains("platform:macOS,") && $0.contains("id:") }),
           let start = mac.range(of: "id:")?.upperBound {
            let id = mac[start...].prefix { $0 != "," }.trimmingCharacters(in: .whitespaces)
            devices.append(Device(id: id, name: "我的 Mac", version: "", simulated: false, available: true,
                                  booted: false, platform: "macOS"))
        }
        return devices.sorted {
            if $0.available != $1.available { return $0.available }
            if $0.version != $1.version { return $0.version.compare($1.version, options: .numeric) == .orderedDescending }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
