// mkdir -p .build && xcrun swiftc -swift-version 6 -O XcodeBuilder/Console.swift Tests/LogTests.swift -o .build/LogTests && .build/LogTests
import AppKit

@main
struct LogTests {
    static func footprint() -> UInt64 {
        var usage = rusage_info_v4()
        withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return usage.ri_phys_footprint
    }

    @MainActor static func main() {
        let pipe = Pipe()
        DispatchQueue.global().async {
            let block = Data(repeating: 10, count: 16_384)
            for _ in 0..<4096 { pipe.fileHandleForWriting.write(block) }
            pipe.fileHandleForWriting.closeFile()
        }
        var bytes = 0
        let start = footprint()
        var peak = start
        autoreleasepool {
            pipe.fileHandleForReading.readLog { text in
                bytes += text.utf8.count
                peak = max(peak, footprint())
            }
        }
        print("Read \(bytes) bytes, footprint growth \((peak - start) / 1024) KiB")
        precondition(bytes == 64 * 1024 * 1024)
        precondition(peak - start < 16 * 1024 * 1024, "Pipe buffers accumulated during the read")

        let longLine = String(repeating: "中", count: 100_000) + "\r\n末尾🙂"
        let input = Pipe()
        DispatchQueue.global().async {
            input.fileHandleForWriting.write(Data(longLine.utf8))
            input.fileHandleForWriting.closeFile()
        }
        var result = ""
        input.fileHandleForReading.readLog { result += $0 }
        precondition(result == longLine, "Split UTF-8 or missing tail")

        _ = NSApplication.shared
        let console = Console()
        let text = console.scrollView.documentView as! NSTextView
        let line = "2026-12-24 [INFO] 更新 🌏 received more data and captured information.\r\n"
        for _ in 0..<12_000 { autoreleasepool { console.append(line) } }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        precondition(text.string.isEmpty, "Hidden console rendered incoming output")
        console.flush()
        precondition((249_990...300_000).contains(text.textStorage!.length))
        precondition(text.string.hasSuffix(line.replacingOccurrences(of: "\r\n", with: "\n")))
        precondition(!text.string.contains("\r"))

        console.append("pending")
        console.clear()
        console.append("ERROR\n" + String(repeating: "x\n", count: 130_000) + "Error\ner")
        console.flush()
        precondition(!text.string.contains("pending"))
        console.find("error")
        console.moveMatch(by: 1)
        precondition(console.matchCount == 2 && console.current == 1)
        console.append("ror\n" + String(repeating: "z\n", count: 25_000))
        console.flush()
        precondition(console.matchCount == 2 && console.current == 0)
        console.moveMatch(by: -1)
        precondition(console.current == 1)
        console.append(String(repeating: "🙂", count: 160_000) + "tail")
        console.flush()
        precondition(console.matchCount == 0 && text.string.hasSuffix("tail"))
        precondition(!text.string.contains("�") && !text.string.contains("Error"))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.alphaValue = 0
        window.contentView = console.scrollView
        window.orderBack(nil)
        console.clear()
        console.append("error\r\n")
        console.append("last line")
        let deadline = Date(timeIntervalSinceNow: 2)
        while console.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        precondition(text.string == "error\nlast line" && console.matchCount == 1)
        print("Console checks passed")
    }
}
