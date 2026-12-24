import AppKit
import UserNotifications

public enum NoticeAction: Equatable, Sendable { case show(String?), open(String), reveal(String) }

/// Kept free of the system so it can be tested without a delivered notification.
public func route(actionID: String, path: String?) -> NoticeAction? {
    switch (actionID, path) {
    case (UNNotificationDefaultActionIdentifier, _): .show(path)
    case ("OPEN", let p?) where !p.isEmpty: .open(p)
    case ("REVEAL", let p?) where !p.isEmpty: .reveal(p)
    default: nil
    }
}

@MainActor public final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let act: @MainActor @Sendable (NoticeAction) -> Void
    private let report: @MainActor @Sendable (_ allowed: Bool) -> Void
    /// macOS confirmed that the notice reached Notification Center.
    public var delivered: (String) -> Void = { _ in }
    private var center: UNUserNotificationCenter { .current() }

    public init(act: @escaping @MainActor @Sendable (NoticeAction) -> Void, report: @escaping @MainActor @Sendable (_ allowed: Bool) -> Void) {
        self.act = act; self.report = report
        super.init()
        center.delegate = self
        center.setNotificationCategories([UNNotificationCategory(identifier: "SAVED", actions: [
            UNNotificationAction(identifier: "OPEN", title: "열기", options: [.foreground]),
            UNNotificationAction(identifier: "REVEAL", title: "Finder에서 보기", options: [.foreground]),
        ], intentIdentifiers: [])])
    }

    /// Asks once; macOS then remembers the answer and only System Settings can change it.
    public func ask() {
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            await check()
        }
    }

    public func check() async {
        let s = await center.notificationSettings()
        let on = s.authorizationStatus == .authorized && s.alertSetting == .enabled
        report(on)
    }

    public static func openSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let u = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") { NSWorkspace.shared.open(u) }
    }

    /// The path is the identifier: a finished book replaces its earlier partial notice.
    public func post(_ n: SavedNotice) {
        let c = UNMutableNotificationContent()
        c.title = n.title; c.body = n.body; c.sound = .default
        c.categoryIdentifier = "SAVED"; c.userInfo = ["path": n.path]
        // add() succeeds even when notifications are off, so look at the setting as well.
        Task {
            try? await center.add(UNNotificationRequest(identifier: n.path, content: c, trigger: nil)); await check()
            try? await Task.sleep(for: .seconds(1))
            if await center.deliveredNotifications().contains(where: { $0.request.identifier == n.path }) { delivered(n.title) }
        }
    }

    nonisolated public func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        guard let a = route(actionID: r.actionIdentifier, path: r.notification.request.content.userInfo["path"] as? String) else { return }
        await act(a)
    }
    nonisolated public func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
