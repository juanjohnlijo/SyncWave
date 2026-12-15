import Foundation
import Darwin

/// What this Mac is, read once at launch. Logged so support questions can be answered,
/// and used to warn about configurations that cost performance (e.g. running under Rosetta).
public struct SystemProfile: Sendable {
    public let machine: String          // e.g. "MacBookPro18,3"
    public let cpu: String              // e.g. "Apple M1 Pro" or an Intel brand string
    public let nativeArch: String       // hardware architecture
    public let processArch: String      // architecture this process runs as
    public let translated: Bool         // x86_64 process on Apple silicon (Rosetta)
    public let cores: Int
    public let memoryGB: Double
    public let osVersion: String

    public static let current = SystemProfile()

    private init() {
        func sysctlString(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buf = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
            return String(cString: buf)
        }
        func sysctlInt(_ name: String) -> Int? {
            var v: Int32 = 0; var size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int(v) : nil
        }
        machine = sysctlString("hw.model") ?? "Mac"
        cpu = sysctlString("machdep.cpu.brand_string") ?? "unknown CPU"
        translated = sysctlInt("sysctl.proc_translated") == 1
        #if arch(arm64)
        processArch = "arm64"
        #else
        processArch = "x86_64"
        #endif
        nativeArch = translated || processArch == "arm64" ? "arm64" : "x86_64"
        cores = ProcessInfo.processInfo.activeProcessorCount
        memoryGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        let v = ProcessInfo.processInfo.operatingSystemVersion
        osVersion = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    public var summary: String {
        String(format: "%@, %@ (%@%@), %d cores, %.0f GB RAM, macOS %@", machine, cpu, processArch,
               translated ? " under Rosetta" : " native", cores, memoryGB, osVersion)
    }

    public func log() {
        let b = Bundle.main.infoDictionary
        let version = "\(b?["CFBundleShortVersionString"] as? String ?? "dev") (\(b?["CFBundleVersion"] as? String ?? "0"))"
        logInfo("system", "SyncWave \(version) on \(summary)")
        if translated { logWarn("system", "Running under Rosetta. SyncWave is a native Apple silicon app; untick “Open using Rosetta” in its Get Info window for lower CPU use.") }
    }
}
