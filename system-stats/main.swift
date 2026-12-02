// System Stats: CPU, GPU, memory and disk use in the menu bar, as two small lines:
// "CPU  23%  GPU   8%" over "RAM  62%  SSD  71%". The menu has the details.
//
// CPU: processor time of all cores since the previous reading (every 2 seconds).
// GPU: "Device Utilization %" that the graphics driver publishes (IOAccelerator).
// RAM: memory used as Activity Monitor counts it (app memory + wired + compressed) of the total.
// SSD: space used on the startup disk, counting space macOS can free as free.

import AppKit
import IOKit

// MARK: - Readings

struct CPUTicks {
    var busy: UInt64 = 0
    var total: UInt64 = 0
}

enum Readings {
    static func cpuTicks() -> CPUTicks {
        var count: mach_msg_type_number_t = 0
        var info: processor_info_array_t?
        var cpus: natural_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpus, &info, &count) == KERN_SUCCESS,
              let info else { return CPUTicks() }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(count) * MemoryLayout<integer_t>.stride)) }
        var ticks = CPUTicks()
        for cpu in 0..<Int(cpus) {
            let base = cpu * Int(CPU_STATE_MAX)
            let user = UInt64(info[base + Int(CPU_STATE_USER)]), system = UInt64(info[base + Int(CPU_STATE_SYSTEM)])
            let nice = UInt64(info[base + Int(CPU_STATE_NICE)]), idle = UInt64(info[base + Int(CPU_STATE_IDLE)])
            ticks.busy += user + system + nice
            ticks.total += user + system + nice + idle
        }
        return ticks
    }

    static func gpuPercent() -> Int? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var best: Int?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = properties?.takeRetainedValue() as? [String: Any],
                  let stats = dict["PerformanceStatistics"] as? [String: Any],
                  let value = (stats["Device Utilization %"] as? NSNumber)?.intValue else { continue }
            best = max(best ?? 0, value)
        }
        return best
    }

    struct Memory { let used: Double; let total: Double; let swap: Double }

    static func memory() -> Memory {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard result == KERN_SUCCESS else { return Memory(used: 0, total: total, swap: 0) }
        let page = Double(vm_kernel_page_size)
        let app = Double(stats.internal_page_count) - Double(stats.purgeable_count)
        let used = (app + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page

        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        return Memory(used: used, total: total, swap: Double(swap.xsu_used))
    }

    struct Disk { let used: Double; let total: Double }

    static func disk() -> Disk? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity,
              let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return Disk(used: Double(total) - Double(free), total: Double(total))
    }

    static func gb(_ bytes: Double) -> String { String(format: "%.1f GB", bytes / 1_073_741_824) }
}

// MARK: - Menu bar app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var previous = Readings.cpuTicks()
    private var cpu = 0, gpu: Int?
    private var memory = Readings.memory()
    private var disk = Readings.disk()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "system-stats"
        statusItem.behavior = []
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        update()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        if CommandLine.arguments.contains("--check") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                print("CPU \(self.cpu)%  GPU \(self.gpu.map { "\($0)%" } ?? "unknown")  RAM \(self.percent(self.memory.used, self.memory.total))%  SSD \(self.disk.map { self.percent($0.used, $0.total) } ?? -1)%")
                print("Memory used \(Readings.gb(self.memory.used)) of \(Readings.gb(self.memory.total)), swap \(Readings.gb(self.memory.swap))")
                if let disk = self.disk { print("Disk used \(Readings.gb(disk.used)) of \(Readings.gb(disk.total))") }
                print("Size \(Int(self.statusItem.button?.image?.size.width ?? 0)) x 22 points")
                if let i = CommandLine.arguments.firstIndex(of: "--png"), i + 1 < CommandLine.arguments.count,
                   let image = self.statusItem.button?.image {
                    Self.savePreview(image, to: CommandLine.arguments[i + 1])
                }
                exit(0)
            }
        }
    }

    /// `--check --png <file>`: saves the menu bar drawing enlarged 4 times, white on a blue bar.
    private static func savePreview(_ image: NSImage, to path: String) {
        let scale: CGFloat = 4, pad: CGFloat = 4
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((image.size.width + pad * 2) * scale),
                                   pixelsHigh: Int(image.size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(red: 0.29, green: 0.42, blue: 0.79, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
        let white = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            NSColor.white.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        white.draw(in: NSRect(x: pad * scale, y: 0, width: image.size.width * scale, height: image.size.height * scale))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private func percent(_ part: Double, _ total: Double) -> Int { total > 0 ? Int((part / total * 100).rounded()) : 0 }

    private func update() {
        let now = Readings.cpuTicks()
        let busy = now.busy &- previous.busy, total = now.total &- previous.total
        if total > 0 { cpu = Int((Double(busy) / Double(total) * 100).rounded()) }
        previous = now
        gpu = Readings.gpuPercent()
        memory = Readings.memory()
        disk = Readings.disk()
        render()
    }

    private func render() {
        let cells: [[(String, Int?)]] = [
            [("CPU", cpu), ("GPU", gpu)],
            [("RAM", percent(memory.used, memory.total)), ("SSD", disk.map { percent($0.used, $0.total) })],
        ]
        statusItem.button?.image = Self.draw(cells)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.appearsDisabled = false
    }

    /// Two rows of two cells, "CPU 23%": label left, value right-aligned in a column wide enough
    /// for "99%", so the width stays the same below 100%. Template image: macOS colours it like menu bar text.
    private static func draw(_ rows: [[(String, Int?)]]) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let labelWidth = ceil(NSAttributedString(string: "CPU", attributes: attrs).size().width)
        // Room for "99%"; a value of 100% widens the item by one digit.
        let values = rows.flatMap { $0 }.map { NSAttributedString(string: $0.1.map { "\($0)%" } ?? "–", attributes: attrs) }
        let valueWidth = ceil(max(NSAttributedString(string: "99%", attributes: attrs).size().width,
                                  values.map { $0.size().width }.max() ?? 0))
        let inner: CGFloat = 2, between: CGFloat = 5
        let cellWidth = labelWidth + inner + valueWidth
        let lineHeight = ceil(font.ascender - font.descender) - 1
        let height: CGFloat = 22
        let size = NSSize(width: cellWidth * 2 + between, height: height)
        return NSImage(size: size, flipped: false) { _ in
            var y = (height + lineHeight * CGFloat(rows.count)) / 2 - lineHeight
            for row in rows {
                for (column, cell) in row.enumerated() {
                    let x = CGFloat(column) * (cellWidth + between)
                    NSAttributedString(string: cell.0, attributes: attrs).draw(at: NSPoint(x: x, y: y))
                    let value = NSAttributedString(string: cell.1.map { "\($0)%" } ?? "–", attributes: attrs)
                    value.draw(at: NSPoint(x: x + cellWidth - value.size().width, y: y))
                }
                y -= lineHeight
            }
            return true
        }.withTemplate()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func info(_ text: String) {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        info("CPU: \(cpu)% of \(ProcessInfo.processInfo.activeProcessorCount) cores · load \(String(format: "%.1f %.1f %.1f", load[0], load[1], load[2]))")
        info("GPU: \(gpu.map { "\($0)%" } ?? "not available")")
        info("Memory: \(Readings.gb(memory.used)) used of \(Readings.gb(memory.total)) · swap \(Readings.gb(memory.swap))")
        if let disk { info("Disk: \(Readings.gb(disk.used)) used of \(Readings.gb(disk.total)) · \(Readings.gb(disk.total - disk.used)) free") }
        menu.addItem(.separator())
        let monitor = NSMenuItem(title: "Open Activity Monitor", action: #selector(openActivityMonitor), keyEquivalent: "")
        monitor.target = self
        menu.addItem(monitor)
        menu.addItem(withTitle: "Quit System Stats", action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

extension NSImage {
    func withTemplate() -> NSImage { isTemplate = true; return self }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
