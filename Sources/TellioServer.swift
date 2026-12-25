import SwiftUI
import AppKit
import Combine
import Darwin
import IOKit

// MARK: - Data models

struct ProcInfo: Identifiable {
    let id: Int32
    let name: String
    let cpu: Double
    let memBytes: UInt64
    let memPct: Double
}

struct Snapshot {
    var cpu: Double = 0
    var gpu: Double = 0
    var renderer: Double = 0
    var memUsedGB: Double = 0
    var memTotalGB: Double = 0
    var memUsedPct: Double = 0
    var gpuInUseGB: Double = 0
    var gpuAllocGB: Double = 0
    var diskUsedGB: Double = 0
    var diskTotalGB: Double = 0
    var diskFreeGB: Double = 0
    var diskReadMBps: Double = 0
    var diskWriteMBps: Double = 0
    var load1: Double = 0
    var top: [ProcInfo] = []
    var procCount: Int = 0
}

private func formatMem(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1024.0 / 1024.0
    if mb >= 1024 { return String(format: "%.1f GB", mb / 1024.0) }
    return String(format: "%.0f MB", mb)
}

private let cpuLabel: String = {
    var buf = [CChar](repeating: 0, count: 64)
    var len = buf.count
    var brand = "Mac"
    if sysctlbyname("machdep.cpu.brand_string", &buf, &len, nil, 0) == 0 {
        brand = String(cString: buf).replacingOccurrences(of: "Apple ", with: "")
    }
    return "\(brand) · \(ProcessInfo.processInfo.processorCount) 核"
}()

// MARK: - System metrics collector

final class MetricsCollector {
    private var lastCpuTicks: [UInt32]?
    private var lastProcCPU: [Int32: Double] = [:]
    private var lastDiskIO: (read: UInt64, write: UInt64)?
    private var lastSample = Date()

    let totalMemoryBytes: UInt64 = {
        var size: UInt64 = 0
        var len = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &size, &len, nil, 0)
        return size
    }()

    private func readCpuTicks() -> [UInt32]? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { q in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, q, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
    }

    private func readGPUMetrics() -> (util: Double, renderer: Double, inUse: UInt64, alloc: UInt64) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOGPU"), &iterator) == KERN_SUCCESS else {
            return (0, 0, 0, 0)
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        var result = (0.0, 0.0, UInt64(0), UInt64(0))
        while service != 0 {
            if let um = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
               let dict = um.takeRetainedValue() as? [String: Any] {
                let util = (dict["Device Utilization %"] as? NSNumber)?.doubleValue ?? 0
                let rend = (dict["Renderer Utilization %"] as? NSNumber)?.doubleValue ?? 0
                let inUse = (dict["In use system memory"] as? NSNumber)?.uint64Value ?? 0
                let alloc = (dict["Alloc system memory"] as? NSNumber)?.uint64Value ?? 0
                if util > result.0 || inUse > result.2 {
                    result = (util, rend, inUse, alloc)
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return result
    }

    private func readMemory() -> (usedGB: Double, totalGB: Double, usedPct: Double) {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(c64Count())) { q in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, q, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0, 0) }
        var ps: UInt32 = 16384
        var psLen = MemoryLayout<UInt32>.size
        sysctlbyname("hw.pagesize", &ps, &psLen, nil, 0)
        let pageSize = UInt64(ps)
        let totalPages = totalMemoryBytes / pageSize
        let usedPages = vm.active_count + vm.wire_count + vm.compressor_page_count
        let usedPct = totalPages > 0 ? Double(usedPages) / Double(totalPages) * 100 : 0
        let usedGB = Double(UInt64(usedPages) * pageSize) / 1024.0 / 1024.0 / 1024.0
        let totalGB = Double(totalMemoryBytes) / 1024.0 / 1024.0 / 1024.0
        return (usedGB, totalGB, usedPct)
    }

    private func c64Count() -> Int {
        MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size
    }

    private func readTopProcesses(dt: Double) -> [ProcInfo] {
        let cap = Int(proc_listallpids(nil, 0)) + 64
        var pids = [Int32](repeating: 0, count: cap)
        let n = Int(proc_listallpids(&pids, Int32(cap * MemoryLayout<Int32>.size)))

        let ri = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 8)
        let bsd = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 8)
        defer { ri.deallocate(); bsd.deallocate() }

        let totalMem = Double(totalMemoryBytes)
        var current: [Int32: Double] = [:]
        var names: [Int32: String] = [:]
        var mems: [Int32: UInt64] = [:]

        for i in 0..<n {
            let pid = pids[i]
            let infoPtr = ri.bindMemory(to: rusage_info_t?.self, capacity: 1)
            guard proc_pid_rusage(pid, RUSAGE_INFO_V0, infoPtr) == 0 else { continue }
            let user = ri.load(fromByteOffset: 16, as: UInt64.self)
            let system = ri.load(fromByteOffset: 24, as: UInt64.self)
            current[pid] = Double(user + system) * (125.0 / 3.0) / 1e9

            memset(bsd, 0, 256)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, bsd, 256) > 0 {
                let cPtr = bsd.advanced(by: 48).assumingMemoryBound(to: UInt8.self)
                let lPtr = bsd.advanced(by: 64).assumingMemoryBound(to: UInt8.self)
                let cname = String(decoding: UnsafeBufferPointer(start: cPtr, count: 16).prefix { $0 != 0 }, as: UTF8.self)
                let lname = String(decoding: UnsafeBufferPointer(start: lPtr, count: 32).prefix { $0 != 0 }, as: UTF8.self)
                names[pid] = lname.isEmpty ? cname : lname
            } else {
                names[pid] = ""
            }

            var taskInfo = proc_taskinfo()
            let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
            let got = withUnsafeMutablePointer(to: &taskInfo) { ptr in
                proc_pidinfo(pid, PROC_PIDTASKINFO, 0, ptr, taskSize)
            }
            mems[pid] = got == taskSize ? taskInfo.pti_resident_size : 0
        }

        var rows: [ProcInfo] = []
        for (pid, cpuSec) in current {
            let prev = lastProcCPU[pid] ?? cpuSec
            let pct = max(0, (cpuSec - prev) / dt * 100)
            let bytes = mems[pid] ?? 0
            let memPct = totalMem > 0 ? Double(bytes) / totalMem * 100 : 0
            if pct > 0.05 || memPct > 0.15 {
                rows.append(ProcInfo(id: pid,
                                     name: names[pid].map { $0.isEmpty ? "PID \(pid)" : $0 } ?? "PID \(pid)",
                                     cpu: pct,
                                     memBytes: bytes,
                                     memPct: memPct))
            }
        }
        lastProcCPU = current

        // 同时保留 CPU 与内存各自最高的进程，进程窗口按任一维度排序都有足够数据
        var byPid: [Int32: ProcInfo] = [:]
        for p in rows.sorted(by: { $0.cpu > $1.cpu }).prefix(40) { byPid[p.id] = p }
        for p in rows.sorted(by: { $0.memBytes > $1.memBytes }).prefix(40) { byPid[p.id] = p }
        return Array(byPid.values)
    }

    private func readDiskCapacity() -> (used: Double, total: Double, free: Double) {
        var fs = statfs()
        guard statfs("/", &fs) == 0 else { return (0, 0, 0) }
        let block = Double(fs.f_bsize)
        let total = Double(fs.f_blocks) * block / 1024.0 / 1024.0 / 1024.0
        let free = Double(fs.f_bfree) * block / 1024.0 / 1024.0 / 1024.0
        return (total - free, total, free)
    }

    private func readDiskBytes() -> (read: UInt64, write: UInt64) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else {
            return (0, 0)
        }
        defer { IOObjectRelease(iterator) }
        var totalRead: UInt64 = 0
        var totalWrite: UInt64 = 0
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let um = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0),
               let stats = um.takeRetainedValue() as? [String: Any] {
                totalRead += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
                totalWrite += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return (totalRead, totalWrite)
    }

    func sample() -> Snapshot {
        let now = Date()
        let elapsed = max(0.2, now.timeIntervalSince(lastSample))
        lastSample = now

        var snap = Snapshot()
        if let ticks = readCpuTicks() {
            if let prev = lastCpuTicks {
                let user = Double(ticks[0] &- prev[0])
                let sys = Double(ticks[1] &- prev[1])
                let idle = Double(ticks[2] &- prev[2])
                let nice = Double(ticks[3] &- prev[3])
                let total = user + sys + idle + nice
                snap.cpu = total > 0 ? min(100, max(0, (1 - idle / total) * 100)) : 0
            }
            lastCpuTicks = ticks
        }

        let mem = readMemory()
        snap.memUsedGB = mem.usedGB
        snap.memTotalGB = mem.totalGB
        snap.memUsedPct = mem.usedPct

        let gpu = readGPUMetrics()
        snap.gpu = min(100, max(0, gpu.util))
        snap.renderer = min(100, max(0, gpu.renderer))
        snap.gpuInUseGB = Double(gpu.inUse) / 1024.0 / 1024.0 / 1024.0
        snap.gpuAllocGB = Double(gpu.alloc) / 1024.0 / 1024.0 / 1024.0

        let disk = readDiskCapacity()
        snap.diskUsedGB = disk.used
        snap.diskTotalGB = disk.total
        snap.diskFreeGB = disk.free
        let io = readDiskBytes()
        if let prev = lastDiskIO {
            let r = io.read >= prev.read ? Double(io.read - prev.read) / elapsed : 0
            let w = io.write >= prev.write ? Double(io.write - prev.write) / elapsed : 0
            snap.diskReadMBps = r / 1024.0 / 1024.0
            snap.diskWriteMBps = w / 1024.0 / 1024.0
        }
        lastDiskIO = io

        var loads = [Double](repeating: 0, count: 3)
        _ = getloadavg(&loads, 3)
        snap.load1 = loads[0]
        snap.top = readTopProcesses(dt: elapsed)
        snap.procCount = snap.top.count
        return snap
    }
}

// MARK: - Monitor observable

final class Monitor: ObservableObject {
    @Published var snap = Snapshot()
    @Published var cpuHistory: [Double] = []
    @Published var gpuHistory: [Double] = []
    private let collector = MetricsCollector()
    private var timer: Timer?

    func start() {
        let first = collector.sample()
        DispatchQueue.main.async { self.snap = first }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let s = self.collector.sample()
            DispatchQueue.main.async {
                self.snap = s
                self.cpuHistory = Array((self.cpuHistory + [s.cpu]).suffix(40))
                self.gpuHistory = Array((self.gpuHistory + [s.gpu]).suffix(40))
            }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }
}

// MARK: - Floating panel

final class FloatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.nonactivatingPanel, .borderless],
                   backing: .buffered,
                   defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        contentView?.wantsLayer = true
        contentView?.layer?.cornerRadius = 18
        contentView?.layer?.masksToBounds = true
        contentView?.layer?.borderWidth = 1
        contentView?.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Design system

private let panelWidth: CGFloat = 368
private let bubbleSize: CGFloat = 92

private func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha)
}

private func dynamicColor(_ light: NSColor, _ dark: NSColor) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    })
}

private func isDarkAppearance(_ appearance: NSAppearance) -> Bool {
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
}

// 配色取自 Tellio Review：近黑底 + 紫罗兰主色 + 金黄/珊瑚红点缀，跟随系统深浅色
private enum Palette {
    static let bg = dynamicColor(rgb(0xF3F3F6), rgb(0x0A0A0C))
    static let card = dynamicColor(rgb(0xFFFFFF), rgb(0x16161A))
    static let stroke = dynamicColor(rgb(0x000000, 0.08), rgb(0xFFFFFF, 0.085))
    static let track = dynamicColor(rgb(0x000000, 0.07), rgb(0xFFFFFF, 0.10))
    static let surface = dynamicColor(rgb(0x000000, 0.055), rgb(0xFFFFFF, 0.08))
    static let surfaceHi = dynamicColor(rgb(0x000000, 0.085), rgb(0xFFFFFF, 0.12))
    static let divider = dynamicColor(rgb(0x000000, 0.07), rgb(0xFFFFFF, 0.07))
    static let highlight = dynamicColor(rgb(0x000000, 0.035), rgb(0xFFFFFF, 0.04))
    static let cardTop = dynamicColor(rgb(0xFFFFFF, 0.0), rgb(0xFFFFFF, 0.05))
    static let text = dynamicColor(rgb(0x131317), rgb(0xFFFFFF))
    static let textDim = dynamicColor(rgb(0x6B6C7A), rgb(0x8F909E))

    static let purple = dynamicColor(rgb(0x5B4BD6), rgb(0x8B7BFF))
    static let blue = dynamicColor(rgb(0x2F6BE0), rgb(0x5B8CFF))
    static let yellow = dynamicColor(rgb(0xC98A0B), rgb(0xF2C94C))
    static let coral = dynamicColor(rgb(0xE0455A), rgb(0xF26B7A))
    static let pink = dynamicColor(rgb(0xA855E8), rgb(0xD48CFF))
    static let green = dynamicColor(rgb(0x1D9E5C), rgb(0x34C77B))
    static let red = coral
}

private struct TileCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(14)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Palette.card)
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(LinearGradient(colors: [Palette.cardTop, .clear],
                                             startPoint: .top, endPoint: .bottom))
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Palette.stroke, lineWidth: 1)
                }
            )
    }
}

private struct TileHeader: View {
    let title: String
    let color: Color
    let trailing: String

    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(color)
                .frame(width: 4, height: 12)
            Text(title)
                .font(.system(size: 11, weight: .heavy))
                .tracking(0.6)
                .foregroundStyle(Palette.textDim)
            Spacer(minLength: 4)
            if !trailing.isEmpty {
                Text(trailing)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
        }
    }
}

private struct MetricTile: View {
    let title: String
    let value: String
    let unit: String
    let detail: String
    let percent: Double
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            TileHeader(title: title, color: color, trailing: String(format: "%.0f%%", percent))
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 33, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Palette.text)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Palette.textDim)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.track)
                    Capsule()
                        .fill(LinearGradient(colors: [color.opacity(0.75), color],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, geo.size.width * min(1, max(0, percent / 100))))
                }
            }
            .frame(height: 7)
            Text(detail)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
        }
        .modifier(TileCard())
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AreaLine: View {
    let values: [Double]
    let color: Color
    let filled: Bool
    var lineWidth: CGFloat = 2.2

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let pts: [CGPoint] = values.enumerated().map { i, v in
                let step = values.count > 1 ? w / Double(values.count - 1) : 0
                return CGPoint(x: Double(i) * step, y: h * (1 - min(1, max(0, v / 100))))
            }
            ZStack {
                if filled && pts.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: pts[0].x, y: h))
                        p.addLine(to: pts[0])
                        for pt in pts.dropFirst() { p.addLine(to: pt) }
                        p.addLine(to: CGPoint(x: pts.last!.x, y: h))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [color.opacity(0.32), color.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                }
                Path { p in
                    guard pts.count > 1 else { return }
                    p.move(to: pts[0])
                    for pt in pts.dropFirst() { p.addLine(to: pt) }
                }
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                .foregroundStyle(color)
            }
        }
    }
}

final class DraggingHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

enum PanelMode: String, CaseIterable {
    case full, mini, bubble
}

final class UIState: ObservableObject {
    @Published var mode: PanelMode = .full
    var collapsed: Bool {
        get { mode != .full }
        set { mode = newValue ? .mini : .full }
    }
}

final class DragState {
    var startOrigin: NSPoint?
    var startMouse: NSPoint?
}

struct ContentView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var ui: UIState
    let panel: FloatingPanel
    let drag: DragState
    let onShowProcesses: () -> Void

    private var s: Snapshot { monitor.snap }
    private var loadColor: Color {
        s.cpu > 85 || s.memUsedPct > 90 ? Palette.coral : (s.cpu > 65 || s.memUsedPct > 80 ? Palette.yellow : Palette.green)
    }

    private var compactBar: some View {
        HStack(spacing: 9) {
            Circle().fill(loadColor).frame(width: 8, height: 8)
                .shadow(color: loadColor.opacity(0.8), radius: 4)
            Text(String(format: "%.0f%%", s.cpu))
                .font(.system(size: 13, weight: .heavy, design: .rounded)).monospacedDigit().foregroundStyle(Palette.purple)
            Text("CPU").font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.textDim)
            Text(String(format: "%.0f%%", s.gpu))
                .font(.system(size: 13, weight: .heavy, design: .rounded)).monospacedDigit().foregroundStyle(Palette.blue)
            Text("GPU").font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.textDim)
            Text(String(format: "%.0f%%", s.memUsedPct))
                .font(.system(size: 13, weight: .heavy, design: .rounded)).monospacedDigit().foregroundStyle(Palette.yellow)
            Text("内存").font(.system(size: 10, weight: .bold)).foregroundStyle(Palette.textDim)
            Spacer(minLength: 2)
            Button { ui.mode = .bubble } label: {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Palette.surface))
            }
            .buttonStyle(.plain)
            .help("缩成悬浮球")
            Button { ui.mode = .full } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Palette.surface))
            }
            .buttonStyle(.plain)
            .help("展开")
            Button { panel.orderOut(nil) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Palette.surface))
            }
            .buttonStyle(.plain)
            .help("隐藏到菜单栏")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var bubbleBody: some View {
        ZStack {
            Circle().fill(Palette.bg.opacity(0.92))
            Circle().stroke(Palette.track, lineWidth: 7)
            Circle()
                .trim(from: 0, to: min(1, max(0.03, s.cpu / 100)))
                .stroke(loadColor, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.25), value: s.cpu)

            Circle()
                .stroke(Palette.track, lineWidth: 4)
                .padding(10)
            Circle()
                .trim(from: 0, to: min(1, max(0.03, s.memUsedPct / 100)))
                .stroke(Palette.yellow, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(10)
                .animation(.easeOut(duration: 0.25), value: s.memUsedPct)

            VStack(spacing: 0) {
                Text(String(format: "%.0f%%", s.cpu))
                    .font(.system(size: 25, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Palette.text)
                Text(String(format: "RAM %.0f%%", s.memUsedPct))
                    .font(.system(size: 8.5, weight: .heavy))
                    .tracking(0.4)
                    .foregroundStyle(Palette.textDim)
            }
        }
        .frame(width: bubbleSize, height: bubbleSize)
        .contentShape(Circle())
        .help("双击展开完整面板 · 拖动移动 · 右键更多")
        .onTapGesture(count: 2) { ui.mode = .full }
        .contextMenu {
            Button("展开完整面板") { ui.mode = .full }
            Button("切换迷你条") { ui.mode = .mini }
            Divider()
            Button("查看全部进程") { onShowProcesses() }
            Button("隐藏悬浮球") { panel.orderOut(nil) }
            Divider()
            Button("退出") { NSApp.terminate(nil) }
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { _ in
                let mouse = NSEvent.mouseLocation
                if drag.startOrigin == nil {
                    drag.startOrigin = panel.frame.origin
                    drag.startMouse = mouse
                }
                guard let o = drag.startOrigin, let m = drag.startMouse else { return }
                panel.setFrameOrigin(NSPoint(x: o.x + (mouse.x - m.x), y: o.y + (mouse.y - m.y)))
            }
            .onEnded { _ in
                drag.startOrigin = nil
                drag.startMouse = nil
            }
    }

    var body: some View {
        Group {
            switch ui.mode {
            case .full: fullBody
            case .mini: compactBar
            case .bubble: bubbleBody
            }
        }
        .frame(width: ui.mode == .bubble ? bubbleSize : panelWidth)
        .background(ui.mode == .bubble ? Color.clear : Palette.bg.opacity(0.97))
        .simultaneousGesture(dragGesture)
    }

    private var fullBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    BrandMark()
                    Circle().fill(loadColor)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Palette.bg, lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
                Text("Tellio Server")
                    .font(.system(size: 16, weight: .heavy, design: .rounded))
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
                Text(cpuLabel.uppercased())
                    .font(.system(size: 9.5, weight: .heavy))
                    .tracking(0.4)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(Palette.textDim)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Palette.surface))
                headerButton(icon: "circle.fill", size: 8, help: "缩成悬浮球") { ui.mode = .bubble }
                headerButton(icon: "minus", size: 10, help: "折叠成迷你条") { ui.mode = .mini }
                headerButton(icon: "xmark", size: 9, help: "隐藏到菜单栏") { panel.orderOut(nil) }
            }

            HStack(spacing: 12) {
                MetricTile(title: "CPU 使用率", value: String(format: "%.0f", s.cpu), unit: "%",
                           detail: String(format: "负载 %.1f · %d 核", s.load1, ProcessInfo.processInfo.processorCount),
                           percent: s.cpu, color: Palette.purple)
                MetricTile(title: "GPU 使用率", value: String(format: "%.0f", s.gpu), unit: "%",
                           detail: String(format: "渲染器 %.0f%%", s.renderer),
                           percent: s.gpu, color: Palette.blue)
            }

            HStack(spacing: 12) {
                MetricTile(title: "内存", value: String(format: "%.1f", s.memUsedGB), unit: "/ \(Int(s.memTotalGB)) GB",
                           detail: String(format: "已用 %.0f%% · 可用 %.0f%%", s.memUsedPct, 100 - s.memUsedPct),
                           percent: s.memUsedPct, color: Palette.yellow)
                MetricTile(title: "GPU 显存", value: String(format: "%.2f", s.gpuInUseGB), unit: "GB",
                           detail: String(format: "已分配 %.2f GB · 共享", s.gpuAllocGB),
                           percent: s.memTotalGB > 0 ? s.gpuInUseGB / s.memTotalGB * 100 : 0,
                           color: Palette.pink)
            }

            VStack(alignment: .leading, spacing: 9) {
                TileHeader(title: "存储", color: Palette.coral,
                           trailing: String(format: "读 %.1f · 写 %.1f MB/s", s.diskReadMBps, s.diskWriteMBps))
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.0f", s.diskUsedGB))
                        .font(.system(size: 30, weight: .heavy, design: .rounded)).monospacedDigit()
                    Text(String(format: "/ %.0f GB", s.diskTotalGB))
                        .font(.system(size: 13, weight: .bold, design: .rounded)).foregroundStyle(Palette.textDim)
                    Spacer()
                    Text(String(format: "可用 %.0f GB", s.diskFreeGB))
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(Palette.textDim)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Palette.track)
                        Capsule()
                            .fill(LinearGradient(colors: [Palette.coral.opacity(0.75), Palette.coral],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(6, geo.size.width * min(1, s.diskTotalGB > 0 ? s.diskUsedGB / s.diskTotalGB : 0)))
                    }
                }
                .frame(height: 7)
            }
            .modifier(TileCard())

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    TileHeader(title: "实时走势", color: Palette.purple, trailing: "")
                    legend(color: Palette.purple, text: String(format: "CPU %.0f%%", s.cpu))
                    legend(color: Palette.blue, text: String(format: "GPU %.0f%%", s.gpu))
                }
                ZStack {
                    VStack(spacing: 0) {
                        Spacer(); Rectangle().fill(Palette.divider).frame(height: 1)
                        Spacer(); Rectangle().fill(Palette.divider).frame(height: 1)
                        Spacer()
                    }
                    AreaLine(values: monitor.cpuHistory, color: Palette.purple, filled: true, lineWidth: 2.4)
                    AreaLine(values: monitor.gpuHistory, color: Palette.blue, filled: false, lineWidth: 2.0)
                }
                .frame(height: 60)
            }
            .modifier(TileCard())

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(Palette.purple).frame(width: 4, height: 12)
                    Text("高占用进程").font(.system(size: 11, weight: .heavy)).tracking(0.6).foregroundStyle(Palette.textDim)
                    Spacer()
                    Text("CPU · 内存").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.textDim.opacity(0.85))
                }
                let items = Array(s.top.prefix(6))
                let peak = max(1.0, items.map(\.cpu).max() ?? 1)
                ForEach(items) { p in
                    HStack(spacing: 9) {
                        Text(p.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .frame(width: 130, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Palette.track)
                                Capsule().fill(procColor(p.cpu))
                                    .frame(width: max(3, geo.size.width * (p.cpu / peak)))
                            }
                        }
                        .frame(height: 5)
                        Text(String(format: "%.0f%%", p.cpu))
                            .font(.system(size: 12, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(procColor(p.cpu))
                            .frame(width: 38, alignment: .trailing)
                        Text(formatMem(p.memBytes))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Palette.textDim)
                            .frame(width: 54, alignment: .trailing)
                    }
                    .frame(height: 20)
                    .help("\(p.name)  (PID \(p.id)) · CPU \(String(format: "%.1f", p.cpu))% · \(formatMem(p.memBytes))")
                }
                if items.isEmpty {
                    Text("暂无明显占用").font(.system(size: 11)).foregroundStyle(Palette.textDim)
                }
                Button { onShowProcesses() } label: {
                    HStack(spacing: 5) {
                        Text("查看全部 \(s.top.count) 个进程")
                            .font(.system(size: 12, weight: .heavy))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .heavy))
                    }
                    .foregroundStyle(Palette.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.purple.opacity(0.24)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.purple.opacity(0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .modifier(TileCard())
        }
        .padding(16)
    }

    private func headerButton(icon: String, size: CGFloat, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .heavy))
                .foregroundStyle(Palette.textDim)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Palette.surface))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func legend(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Palette.textDim)
        }
    }

    private func procColor(_ cpu: Double) -> Color {
        cpu > 85 ? Palette.coral : (cpu > 60 ? Palette.yellow : Palette.purple)
    }
}

// MARK: - Brand mark

private struct PulseShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width, h = rect.height
        p.move(to: CGPoint(x: 0, y: h * 0.56))
        p.addLine(to: CGPoint(x: w * 0.22, y: h * 0.56))
        p.addLine(to: CGPoint(x: w * 0.34, y: h * 0.10))
        p.addLine(to: CGPoint(x: w * 0.50, y: h * 0.92))
        p.addLine(to: CGPoint(x: w * 0.64, y: h * 0.36))
        p.addLine(to: CGPoint(x: w * 0.74, y: h * 0.56))
        p.addLine(to: CGPoint(x: w, y: h * 0.56))
        return p
    }
}

private struct BrandMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.64, green: 0.56, blue: 1.0),
                                              Color(red: 0.40, green: 0.33, blue: 0.88)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            PulseShape()
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                .frame(width: 15, height: 10)
        }
        .frame(width: 22, height: 22)
    }
}

// MARK: - Process list window

private enum ProcessSort: String, CaseIterable {
    case cpu = "按 CPU"
    case memory = "按内存"
}

private struct ProcessRow: View {
    let p: ProcInfo
    let sortBy: ProcessSort
    let peakCPU: Double
    let peakMem: UInt64
    let index: Int
    @State private var hovered = false

    private var cpuColor: Color {
        p.cpu > 85 ? Palette.coral : (p.cpu > 60 ? Palette.yellow : Palette.purple)
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text(p.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(String(p.id))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 64, alignment: .trailing)
                Text(String(format: "%.1f%%", p.cpu))
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(cpuColor)
                    .frame(width: 76, alignment: .trailing)
                Text(formatMem(p.memBytes))
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 88, alignment: .trailing)
            }
            GeometryReader { geo in
                let ratio = sortBy == .cpu ? p.cpu / peakCPU : Double(p.memBytes) / Double(peakMem)
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.track)
                    Capsule().fill(sortBy == .cpu ? cpuColor : Palette.yellow)
                        .frame(width: max(3, geo.size.width * min(1, ratio)))
                }
            }
            .frame(height: 5)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(hovered ? Palette.surface : (index % 2 == 1 ? Palette.highlight : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .help("\(p.name)  (PID \(p.id)) · CPU \(String(format: "%.1f", p.cpu))% · \(formatMem(p.memBytes))")
    }
}

private struct ProcessListView: View {
    @ObservedObject var monitor: Monitor
    let onClose: () -> Void
    @State private var sortBy: ProcessSort = .cpu
    @State private var query = ""

    private var items: [ProcInfo] {
        let base = monitor.snap.top
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = q.isEmpty ? base : base.filter {
            $0.name.localizedCaseInsensitiveContains(q) || String($0.id).contains(q)
        }
        return sortBy == .cpu
            ? matched.sorted { $0.cpu > $1.cpu || ($0.cpu == $1.cpu && $0.memBytes > $1.memBytes) }
            : matched.sorted { $0.memBytes > $1.memBytes }
    }

    private var peakCPU: Double { max(1.0, items.map(\.cpu).max() ?? 1) }
    private var peakMem: UInt64 { max(1, items.map(\.memBytes).max() ?? 1) }
    private var totalCPU: Double { items.reduce(0) { $0 + $1.cpu } }

    private func sortTitle(_ mode: ProcessSort) -> String {
        mode.rawValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 2.5).fill(Palette.purple).frame(width: 5, height: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text("高占用进程").font(.system(size: 20, weight: .heavy, design: .rounded))
                    Text("LIVE · 每秒刷新")
                        .font(.system(size: 9.5, weight: .heavy))
                        .tracking(1.2)
                        .foregroundStyle(Palette.textDim)
                }
                Spacer()
                HStack(spacing: 2) {
                    ForEach(ProcessSort.allCases, id: \.self) { mode in
                        Button { sortBy = mode } label: {
                            Text(sortTitle(mode))
                                .font(.system(size: 12.5, weight: .heavy))
                                .foregroundStyle(sortBy == mode ? (mode == .cpu ? Color.white : Color.black) : Palette.text.opacity(0.72))
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(sortBy == mode ? (mode == .cpu ? Palette.purple : Palette.yellow) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.surface))

                Button { onClose() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Palette.surface))
                }
                .buttonStyle(.plain)
                .help("关闭")
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.textDim)
                TextField("搜索进程名或 PID", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(Palette.textDim)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
            .padding(.horizontal, 18)
            .padding(.bottom, 10)

            HStack(spacing: 10) {
                Text("进程名").frame(maxWidth: .infinity, alignment: .leading)
                Text("PID").frame(width: 64, alignment: .trailing)
                Text("CPU").frame(width: 76, alignment: .trailing)
                Text("内存").frame(width: 88, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .heavy))
            .tracking(0.6)
            .foregroundStyle(Palette.textDim)
            .padding(.horizontal, 18)
            .padding(.bottom, 7)

            Rectangle().fill(Palette.divider).frame(height: 1).padding(.horizontal, 18)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, p in
                        ProcessRow(p: p, sortBy: sortBy, peakCPU: peakCPU, peakMem: peakMem, index: idx)
                        Rectangle().fill(Palette.divider.opacity(0.7)).frame(height: 1).padding(.horizontal, 18)
                    }
                    if items.isEmpty {
                        Text("没有匹配的进程").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.textDim)
                            .frame(maxWidth: .infinity).padding(.vertical, 60)
                    }
                }
            }

            Rectangle().fill(Palette.divider).frame(height: 1)
            HStack(spacing: 10) {
                Text(String(format: "共 %d 个进程 · CPU 合计 %.0f%%", items.count, totalCPU))
                    .font(.system(size: 12, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(Palette.textDim)
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform.path.ecg").font(.system(size: 11, weight: .heavy))
                        Text("打开活动监视器").font(.system(size: 12, weight: .heavy))
                    }
                    .foregroundStyle(Palette.purple)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.purple.opacity(0.16)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.purple.opacity(0.5), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(Palette.bg.opacity(0.96))
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: FloatingPanel!
    private var processWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var hosting: DraggingHostingView<ContentView>!
    private let monitor = Monitor()
    private let ui = UIState()
    private let drag = DragState()
    private var modeObserver: AnyCancellable?
    private var dragMonitor: Any?
    private var themeObserver: NSObjectProtocol?

    override init() {
        super.init()
        if CommandLine.arguments.contains("-bubble") { ui.mode = .bubble }
        else if CommandLine.arguments.contains("-collapsed") { ui.mode = .mini }
        if CommandLine.arguments.contains("-light") { NSApp.appearance = NSAppearance(named: .aqua) }
        if CommandLine.arguments.contains("-dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let width: CGFloat = panelWidth
        let height: CGFloat = 800
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: screen.maxX - width - 16, y: screen.minY + 16)
        panel = FloatingPanel(contentRect: NSRect(x: origin.x, y: origin.y, width: width, height: height))

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        panel.contentView = effect
        applyPanelBorder()

        let hosting = DraggingHostingView(rootView: ContentView(
            monitor: monitor, ui: ui, panel: panel, drag: drag,
            onShowProcesses: { [weak self] in self?.showProcessWindow() }
        ))
        self.hosting = hosting
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])
        modeObserver = ui.$mode
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.applyContentSize()
                }
            }
        DispatchQueue.main.async {
            self.applyContentSize()
            self.panel.orderFrontRegardless()
        }

        // 仅处理悬浮球双击；面板拖动交给 SwiftUI 的 simultaneousGesture，
        // 不再用 performDrag 吞掉 mouseDown，否则按钮（如「查看全部进程」）收不到点击。
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            if self.ui.mode == .bubble && event.clickCount == 2 {
                self.ui.mode = .full
                return nil
            }
            return event
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "Tellio Server"
        statusItem.button?.toolTip = "Tellio Server · 点击查看进程与模式"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "显示 / 隐藏悬浮窗", action: #selector(togglePanel), keyEquivalent: "p"))
        menu.addItem(NSMenuItem(title: "缩成悬浮球 / 展开面板", action: #selector(toggleBubble), keyEquivalent: "b"))
        menu.addItem(NSMenuItem(title: "迷你条 / 完整面板", action: #selector(toggleCollapse), keyEquivalent: "m"))
        menu.addItem(NSMenuItem(title: "查看全部进程", action: #selector(showProcessWindow), keyEquivalent: "t"))
        menu.addItem(NSMenuItem(title: "置顶显示", action: #selector(toggleFloat), keyEquivalent: "f"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu

        monitor.start()
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.applyPanelBorder() }
        }
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let s = self.monitor.snap
            self.statusItem.button?.title = String(format: "CPU %.0f%% · GPU %.0f%%", s.cpu, s.gpu)
            self.statusItem.button?.toolTip = String(format: "CPU %.0f%% · GPU %.0f%% · 内存 %.0f%% · 进程 %d",
                                                    s.cpu, s.gpu, s.memUsedPct, s.procCount)
        }
        if CommandLine.arguments.contains("-processes") { showProcessWindow() }
    }

    private func applyPanelBorder() {
        let isDark = isDarkAppearance(panel.effectiveAppearance)
        panel.contentView?.layer?.borderColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.12).cgColor
    }

    private func applyContentSize() {
        guard let hosting, let panel else { return }
        hosting.layoutSubtreeIfNeeded()
        let screen = panel.screen?.visibleFrame ?? (NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
        let fit = hosting.fittingSize
        if fit.height < 30 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.applyContentSize() }
            return
        }
        let isBubble = ui.mode == .bubble
        let width: CGFloat = isBubble ? bubbleSize : panelWidth
        let newHeight = isBubble ? bubbleSize : min(max(fit.height, 48), screen.height - 40)
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        panel.setContentSize(NSSize(width: width, height: newHeight))
        var origin = NSPoint(x: center.x - width / 2, y: center.y - newHeight / 2)
        origin.x = min(max(origin.x, screen.minX), screen.maxX - width)
        origin.y = min(max(origin.y, screen.minY), screen.maxY - newHeight)
        panel.setFrameOrigin(origin)
        panel.contentView?.layer?.cornerRadius = isBubble ? bubbleSize / 2 : (ui.mode == .mini ? 16 : 22)
    }

    @objc private func togglePanel() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    @objc private func toggleBubble() {
        ui.mode = ui.mode == .bubble ? .full : .bubble
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    @objc private func toggleCollapse() {
        ui.mode = ui.mode == .full ? .mini : .full
        if !panel.isVisible { panel.orderFrontRegardless() }
        applyContentSize()
    }

    @objc private func showProcessWindow() {
        if let win = processWindow, win.isVisible {
            win.orderFrontRegardless()
            return
        }
        let width: CGFloat = 660
        let height: CGFloat = 720
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = max(screen.minX + 20, min(panel.frame.minX - width - 16, screen.maxX - width - 20))
        let y = min(max(screen.minY + 20, panel.frame.maxY - height + 40), screen.maxY - height - 20)
        let win = NSWindow(contentRect: NSRect(x: x, y: y, width: width, height: height),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "高占用进程 · Tellio Server"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.backgroundColor = NSColor(name: nil) { appearance in
            isDarkAppearance(appearance) ? rgb(0x0A0A0C) : rgb(0xF3F3F6)
        }
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 560, height: 460)
        win.level = .floating
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        win.contentView = effect
        let host = NSHostingView(rootView: ProcessListView(monitor: monitor, onClose: { [weak self] in
            self?.processWindow?.orderOut(nil)
        }))
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])
        processWindow = win
        win.orderFrontRegardless()
    }

    @objc private func toggleFloat(_ sender: NSMenuItem) {
        let pinned = panel.level == .floating
        panel.level = pinned ? .normal : .floating
        sender.state = pinned ? .off : .on
    }

    @objc private func quit() {
        monitor.stop()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
