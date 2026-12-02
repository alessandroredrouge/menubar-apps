// Next Meeting: shows the next meeting in the menu bar, read from the macOS Calendar app
// (which holds the Google calendars added in System Settings → Internet Accounts).
//
// Menu bar: "Standup in 32m", "Standup · 12m left" while it runs, or only the icon when nothing is left today.
// Menu: today's and tomorrow's meetings with time, people and a Join link, and the invitations not answered yet.

import AppKit
import EventKit

// MARK: - Meetings

enum Meetings {
    /// Video call links found in an event: Google Meet, Zoom, Microsoft Teams, Webex.
    static let linkPattern = try! NSRegularExpression(
        pattern: #"https://(meet\.google\.com/[a-z0-9-]+|[a-z0-9.-]*zoom\.us/(j|my)/[^\s"<>]+|teams\.microsoft\.com/l/meetup-join/[^\s"<>]+|teams\.live\.com/meet/[^\s"<>]+|[a-z0-9.-]*webex\.com/[^\s"<>]+)"#,
        options: .caseInsensitive)

    static func joinLink(_ event: EKEvent) -> URL? {
        for text in [event.url?.absoluteString, event.location, event.notes].compactMap({ $0 }) {
            let range = NSRange(text.startIndex..., in: text)
            if let match = linkPattern.firstMatch(in: text, range: range), let r = Range(match.range, in: text) {
                return URL(string: String(text[r]))
            }
        }
        return nil
    }

    /// My answer to an event: nil when I organise it or it has no other people.
    static func myStatus(_ event: EKEvent) -> EKParticipantStatus? {
        event.attendees?.first { $0.isCurrentUser }?.participantStatus
    }

    static func isDeclined(_ event: EKEvent) -> Bool { myStatus(event) == .declined }
    static func isPending(_ event: EKEvent) -> Bool { myStatus(event) == .pending }

    static func people(_ event: EKEvent) -> Int { event.attendees?.count ?? 0 }
}

enum Format {
    /// "45m", "2h05m".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int((seconds / 60).rounded(.up)))
        return minutes < 60 ? "\(minutes)m" : String(format: "%dh%02dm", minutes / 60, minutes % 60)
    }

    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    static func short(_ title: String, _ length: Int = 14) -> String {
        let clean = title.trimmingCharacters(in: .whitespaces)
        return clean.count <= length ? clean : String(clean.prefix(length - 2)).trimmingCharacters(in: .whitespaces) + ".."
    }
}

// MARK: - Menu bar app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = EKEventStore()
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var joinLink: URL?          // set while the Join button shows
    private var access = false
    private var accessError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "next-meeting"
        statusItem.behavior = []
        menu.delegate = self
        // A click joins the call while the Join button shows; otherwise, and on a right-click, it opens the menu.
        statusItem.button?.target = self
        statusItem.button?.action = #selector(clicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        render()
        if let i = CommandLine.arguments.firstIndex(of: "--preview"), i + 2 < CommandLine.arguments.count {
            preview(state: CommandLine.arguments[i + 1], to: CommandLine.arguments[i + 2])
        }

        store.requestFullAccessToEvents { granted, error in
            Task { @MainActor in
                self.access = granted
                self.accessError = granted ? nil : (error?.localizedDescription ?? "Calendar access was not allowed.")
                self.report()
                self.render()
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(storeChanged),
                                               name: .EKEventStoreChanged, object: store)
        // Every 15 seconds: redraw so the countdown and the bar move.
        let clock = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.render() }
        }
        RunLoop.main.add(clock, forMode: .common)
    }

    @objc private func storeChanged() { render() }

    /// Writes the calendars it sees to the log, so a check can confirm the Google account is there.
    private func report() {
        guard access else { print("Calendar access: not allowed. \(accessError ?? "")"); return }
        let calendars = store.calendars(for: .event)
        print("Calendar access: allowed. \(calendars.count) calendars:")
        let mine = Set(myCalendars().map(\.calendarIdentifier))
        for calendar in calendars {
            print("  \(mine.contains(calendar.calendarIdentifier) ? "used   " : "skipped") \(calendar.source.title): \(calendar.title)")
        }
        print("Next: \(nextEvent().map { "\($0.title ?? "") at \($0.startDate!)" } ?? "none today")")
        print("Pending invitations: \(invitations().count)")
        fflush(stdout)
    }

    // MARK: Events

    /// My calendars: all of them except colleagues' calendars shared with me, which a Google account
    /// lists under their email address (a calendar titled with an email that is not the account's own).
    private func myCalendars() -> [EKCalendar] {
        store.calendars(for: .event).filter { calendar in
            // An account named "Google" holds its own calendar under its email; only skip when the
            // account's name is an email address and the calendar's is a different one.
            !(calendar.title.contains("@") && calendar.source.title.contains("@") && calendar.title != calendar.source.title)
        }
    }

    /// Timed events from the start of today to the end of tomorrow that I have not declined.
    private func upcoming() -> [EKEvent] {
        guard access else { return [] }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        let end = calendar.date(byAdding: .day, value: 2, to: start)!
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: myCalendars())
        return store.events(matching: predicate)
            .filter { !$0.isAllDay && !Meetings.isDeclined($0) && $0.status != .canceled }
            .sorted { $0.startDate < $1.startDate }
    }

    /// The meeting the menu bar shows: the one running now, unless the next one starts within 10 minutes;
    /// otherwise the next one today.
    private func nextEvent() -> EKEvent? {
        let now = Date()
        let endOfToday = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now))!
        let today = upcoming().filter { $0.endDate > now && $0.startDate < endOfToday }
        let running = today.filter { $0.startDate <= now }
        let next = today.first { $0.startDate > now }
        if let next, next.startDate.timeIntervalSince(now) <= 600 || running.isEmpty { return next }
        return running.last
    }

    /// Invitations in the next 14 days that I have not answered.
    private func invitations() -> [EKEvent] {
        guard access else { return [] }
        let predicate = store.predicateForEvents(withStart: Date(), end: Date().addingTimeInterval(14 * 86400), calendars: myCalendars())
        return store.events(matching: predicate).filter(Meetings.isPending).sorted { $0.startDate < $1.startDate }
    }

    // MARK: Drawing

    /// What the menu bar shows.
    enum Display {
        case idle(pending: Int)                                          // nothing left today
        case upcoming(title: String, minutes: String, pending: Int)      // "19m · Team standup"
        case join(title: String, minutes: String, service: String)       // call icon, "Team st.. 4m", Join
        case running(title: String, progress: Double, left: String)      // title over a progress bar
    }

    private func display() -> Display {
        let pending = invitations().count
        guard let event = nextEvent() else { return .idle(pending: pending) }
        let now = Date()
        let title = event.title ?? "Meeting"
        let link = Meetings.joinLink(event)
        // Join: from 5 minutes before a call with a link until 10 minutes after it starts.
        if let link, event.startDate.timeIntervalSince(now) <= 300, now.timeIntervalSince(event.startDate) <= 600 {
            let minutes = event.startDate > now ? Format.duration(event.startDate.timeIntervalSince(now)) : "now"
            return .join(title: title, minutes: minutes, service: service(link))
        }
        if event.startDate > now {
            return .upcoming(title: title, minutes: Format.duration(event.startDate.timeIntervalSince(now)), pending: pending)
        }
        let length = event.endDate.timeIntervalSince(event.startDate)
        let progress = length > 0 ? now.timeIntervalSince(event.startDate) / length : 0
        return .running(title: title, progress: min(1, max(0, progress)),
                        left: Format.duration(event.endDate.timeIntervalSince(now)))
    }

    private func render() {
        guard let button = statusItem.button else { return }
        button.title = ""
        button.imagePosition = .imageOnly
        button.appearsDisabled = false
        guard access else {
            button.image = Self.draw(.idle(pending: 0))
            button.toolTip = "Calendar access is needed: right-click for the menu"
            joinLink = nil
            return
        }
        let shown = display()
        button.image = Self.draw(shown)
        joinLink = nil
        if case .join = shown, let event = nextEvent() { joinLink = Meetings.joinLink(event) }
        switch shown {
        case .idle(let pending): button.toolTip = pending > 0 ? "\(pending) invitations not answered" : "No more meetings today"
        case .upcoming(let title, _, _): button.toolTip = title
        case .join(let title, _, let service): button.toolTip = "Click to join \(title) on \(service). Right-click for the menu."
        case .running(let title, _, let left): button.toolTip = "\(title), \(left) left"
        }
    }

    @objc private func clicked() {
        let event = NSApp.currentEvent
        if let joinLink, event?.type == .leftMouseUp, !(event?.modifierFlags.contains(.option) ?? false) {
            NSWorkspace.shared.open(joinLink)
            return
        }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// Draws one state as a template image: macOS colours it like menu bar text, never faint.
    /// The Join button is a filled rounded box with its word cut out, so it shows in the bar's own colour.
    static func draw(_ display: Display) -> NSImage {
        let height: CGFloat = 22
        let font = NSFont.systemFont(ofSize: 13, weight: .regular)
        let small = NSFont.systemFont(ofSize: 10, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        func symbol(_ name: String) -> NSImage {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!
        }

        var parts: [(width: CGFloat, draw: (CGFloat) -> Void)] = []
        func addIcon(_ name: String) {
            let icon = symbol(name)
            parts.append((icon.size.width, { x in icon.draw(in: NSRect(x: x, y: (height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height)) }))
        }
        func addText(_ text: String, _ attributes: [NSAttributedString.Key: Any] = attrs) {
            let string = NSAttributedString(string: text, attributes: attributes)
            let size = string.size()
            parts.append((ceil(size.width), { x in string.draw(at: NSPoint(x: x, y: (height - size.height) / 2)) }))
        }
        func addPending(_ count: Int) {
            guard count > 0 else { return }
            addText("✉︎\(count)", [.font: small, .foregroundColor: NSColor.black])
        }

        switch display {
        case .idle(let pending):
            addIcon("calendar")
            addPending(pending)
        case .upcoming(let title, let minutes, let pending):
            addIcon("calendar")
            addText("\(minutes) · \(Format.short(title, 13))")
            addPending(pending)
        case .join(let title, let minutes, _):
            addIcon("video")
            addText("\(Format.short(title, 9)) \(minutes)")
            let word = NSAttributedString(string: "Join", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.black])
            let box = NSSize(width: ceil(word.size().width) + 10, height: 16)
            parts.append((box.width, { x in
                let rect = NSRect(x: x, y: (height - box.height) / 2, width: box.width, height: box.height)
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                word.draw(at: NSPoint(x: rect.minX + 5, y: rect.minY + (box.height - word.size().height) / 2))
                NSGraphicsContext.current?.compositingOperation = .sourceOver
            }))
        case .running(let title, let progress, _):
            addIcon("calendar")
            let name = NSAttributedString(string: Format.short(title, 16), attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.black])
            let width = max(ceil(name.size().width), 60)
            parts.append((width, { x in
                name.draw(at: NSPoint(x: x, y: 8))
                let track = NSRect(x: x, y: 4, width: width, height: 3)
                NSColor.black.withAlphaComponent(0.3).setFill()
                NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: 4, width: max(3, width * progress), height: 3), xRadius: 1.5, yRadius: 1.5).fill()
            }))
        }

        let gap: CGFloat = 5
        let total = parts.map(\.width).reduce(0, +) + gap * CGFloat(max(0, parts.count - 1))
        let image = NSImage(size: NSSize(width: ceil(total), height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for part in parts {
                part.draw(x)
                x += part.width + gap
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// `NextMeeting --preview upcoming|join|running|idle <file.png>`: saves one state, enlarged 4 times
    /// on a blue bar, then exits. For checking the drawing without a screenshot.
    private func preview(state: String, to path: String) {
        let display: Display
        switch state {
        case "join": display = .join(title: "Team standup", minutes: "4m", service: "Meet")
        case "running": display = .running(title: "Team standup", progress: 0.4, left: "18m")
        case "idle": display = .idle(pending: 2)
        default: display = .upcoming(title: "Team standup", minutes: "19m", pending: 0)
        }
        let image = Self.draw(display)
        let scale: CGFloat = 4
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((image.size.width + 8) * scale),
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
        white.draw(in: NSRect(x: 4 * scale, y: 0, width: image.size.width * scale, height: image.size.height * scale))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("\(state): \(Int(image.size.width)) x 22 points")
        exit(0)
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard access else {
            let item = NSMenuItem(title: "Allow Calendar access…", action: #selector(openPrivacy), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            addFooter(menu)
            return
        }
        let events = upcoming()
        let calendar = Calendar.current
        let now = Date()
        for (label, offset) in [("Today", 0), ("Tomorrow", 1)] {
            let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
            let list = events.filter { calendar.isDate($0.startDate, inSameDayAs: day) && $0.endDate > now }
            header(menu, list.isEmpty ? "\(label): nothing left" : label)
            list.forEach { menu.addItem(item(for: $0, showDay: false)) }
        }
        let pending = invitations()
        if !pending.isEmpty {
            menu.addItem(.separator())
            header(menu, "Not answered (\(pending.count))")
            pending.forEach { menu.addItem(item(for: $0, showDay: true)) }
        }
        addFooter(menu)
    }

    private func header(_ menu: NSMenu, _ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    /// "09:30  Standup  · 4 · Meet": click to join; the submenu has the details.
    private func item(for event: EKEvent, showDay: Bool) -> NSMenuItem {
        let link = Meetings.joinLink(event)
        let start = showDay ? event.startDate.formatted(.dateTime.weekday(.abbreviated).hour().minute())
                            : Format.time(event.startDate)
        let text = NSMutableAttributedString(string: "\(start)  ", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor])
        text.append(NSAttributedString(string: Format.short(event.title ?? "Meeting", 34),
                                       attributes: [.font: NSFont.menuFont(ofSize: 0)]))
        var extras: [String] = []
        if Meetings.people(event) > 1 { extras.append("\(Meetings.people(event))") }
        if let link { extras.append(service(link)) }
        if !extras.isEmpty {
            text.append(NSAttributedString(string: "  · " + extras.joined(separator: " · "), attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor]))
        }
        let item = NSMenuItem(title: event.title ?? "", action: nil, keyEquivalent: "")
        item.attributedTitle = text
        if event.startDate <= Date() && event.endDate > Date() { item.state = .on }   // running now

        let sub = NSMenu()
        func info(_ title: String) {
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            i.isEnabled = false
            sub.addItem(i)
        }
        info("\(Format.time(event.startDate))–\(Format.time(event.endDate)) · \(event.calendar.title)")
        if let organizer = event.organizer?.name, !(event.organizer?.isCurrentUser ?? false) { info("Organiser: \(organizer)") }
        if let attendees = event.attendees, !attendees.isEmpty {
            let names = attendees.compactMap { $0.isCurrentUser ? nil : ($0.name ?? $0.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")) }
            info("With: " + names.prefix(6).joined(separator: ", ") + (names.count > 6 ? " +\(names.count - 6)" : ""))
        }
        if let location = event.location, !location.isEmpty, link?.absoluteString != location { info(Format.short(location, 60)) }
        if Meetings.isPending(event) { info("You have not answered this invitation") }
        sub.addItem(.separator())
        if let link {
            let join = NSMenuItem(title: "Join \(service(link))", action: #selector(open(_:)), keyEquivalent: "")
            join.target = self
            join.representedObject = link
            sub.addItem(join)
        }
        let show = NSMenuItem(title: "Open in Calendar", action: #selector(open(_:)), keyEquivalent: "")
        show.target = self
        show.representedObject = URL(string: "ical://ekevent/\(event.calendarItemExternalIdentifier ?? "")?method=show&options=more")
        sub.addItem(show)
        let google = NSMenuItem(title: "Open Google Calendar to answer", action: #selector(open(_:)), keyEquivalent: "")
        google.target = self
        google.representedObject = URL(string: "https://calendar.google.com/calendar/r/day/"
            + event.startDate.formatted(.iso8601.year().month().day().dateSeparator(.dash)).replacingOccurrences(of: "-", with: "/"))
        if Meetings.isPending(event) { sub.addItem(google) }
        item.submenu = sub
        return item
    }

    private func service(_ link: URL) -> String {
        let host = link.host ?? ""
        if host.contains("meet.google") { return "Meet" }
        if host.contains("zoom") { return "Zoom" }
        if host.contains("teams") { return "Teams" }
        if host.contains("webex") { return "Webex" }
        return "Call"
    }

    private func addFooter(_ menu: NSMenu) {
        menu.addItem(.separator())
        let calendarApp = NSMenuItem(title: "Open Calendar", action: #selector(openCalendarApp), keyEquivalent: "")
        calendarApp.target = self
        menu.addItem(calendarApp)
        menu.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func open(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func openCalendarApp() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app"))
    }

    @objc private func openPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
    app.run()
}
