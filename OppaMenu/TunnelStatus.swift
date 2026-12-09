import Foundation

enum TunnelStatus {
    static func connected(in listing: String) -> Bool {
        listing.split(separator: "\n").contains { row in
            let text = row.trimmingCharacters(in: .whitespaces)
            return text.hasPrefix("* (Connected)") && text.hasSuffix("[VPN:com.oppavpn.desktop]")
        }
    }

    static func connected() -> Bool { currentState() == "Connected" }

    static func currentState() -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        process.arguments = ["--nc", "list"]
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        for row in String(decoding:data,as:UTF8.self).components(separatedBy:.newlines) {
            let text = row.trimmingCharacters(in:.whitespaces)
            guard text.hasPrefix("* ("), text.hasSuffix("[VPN:com.oppavpn.desktop]"), let end=text.firstIndex(of:")") else {continue}
            return String(text[text.index(text.startIndex,offsetBy:3)..<end])
        }
        return nil
    }
}
