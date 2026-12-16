import AppKit
import SwiftUI

// macOS privacy decisions apply to the bundle ID, not a particular installed version.
// Windows capture and scrolling have no equivalent TCC entries.
enum MacPermission: String, Sendable {
    case accessibility = "Accessibility"
    case screenCapture = "ScreenCapture"

    func resetArguments(bundleID: String?) -> [String]? {
        guard let bundleID, !bundleID.isEmpty, !bundleID.hasPrefix("-"),
              bundleID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return ["reset", rawValue, bundleID]
    }

    func reset() async -> Bool {
        guard let arguments = resetArguments(bundleID: Bundle.main.bundleIdentifier) else { return false }
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = arguments
            do {
                try process.run()
                process.waitUntilExit()
                return process.terminationReason == .exit && process.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }

    @MainActor
    func openSettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(rawValue)") else { return false }
        return NSWorkspace.shared.open(url)
    }
}

@MainActor
enum PermissionGuide {
    private static var panel: NSPanel?

    static func show(_ permission: MacPermission) {
        panel?.close()
        let window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow],
                             backing: .buffered, defer: false)
        let english = SettingsManager.shared.language == "en-US"
        window.title = permission == .accessibility
            ? (english ? "Accessibility" : "辅助功能")
            : (english ? "Screen Recording" : "屏幕录制")
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let screen = NSScreen.main?.visibleFrame
        let view = PermissionSteps(permission: permission, english: english, opened: permission.openSettings())
            .preferredColorScheme(SettingsManager.shared.theme == "Dark" ? .dark : .light)
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        if let screen {
            window.setFrameTopLeftPoint(NSPoint(x: screen.minX + 16, y: screen.midY + window.frame.height / 2))
        }
        panel = window
        window.orderFrontRegardless()
    }
}

private struct PermissionSteps: View {
    let permission: MacPermission
    let english: Bool
    @State var opened: Bool
    @State private var step: Step = .initial

    private enum Step { case initial, confirm, resetting, cleared, failed }
    private var appURL: URL { Bundle.main.bundleURL }
    private var temporary: Bool {
        appURL.path.contains("/AppTranslocation/") ||
            (try? appURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    private func t(_ zh: String, _ en: String) -> String { english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if temporary {
                Text(t("请先将 DeskMosaic 移到“应用程序”，从那里打开后再授权。", "Move DeskMosaic to Applications and launch it there before granting access."))
            } else if step == .confirm {
                Text(t("重置这项授权？", "Reset this permission?")).font(.headline)
                Text(t("这会清除 DeskMosaic 新旧版本的这项授权，相关功能可能中断。其他应用和权限不受影响。", "This clears this permission for both old and current versions of DeskMosaic. Active features may stop. Other apps and permissions are unaffected."))
                HStack {
                    Button(t("取消", "Cancel")) { step = .initial }
                    Button(t("确认重置", "Reset access"), role: .destructive) { reset() }
                }
            } else if step == .resetting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(t("正在重置授权…", "Resetting access…"))
                }
            } else {
                if step == .cleared {
                    Label(t("已重置，请重新添加", "Reset complete. Add the app again."), systemImage: "checkmark.circle")
                } else if step == .failed {
                    Text(t("重置失败。请选中旧 DeskMosaic，点「−」移除后再拖入。", "Reset failed. Select the old DeskMosaic entry and click − before dragging."))
                        .foregroundStyle(.orange)
                } else {
                    HStack {
                        Text(t("升级后失效？", "Access stopped working?"))
                        Spacer()
                        Button(t("重置旧授权…", "Reset access…")) { step = .confirm }
                    }
                }
                Divider()
                Text(t("将下方应用拖入权限列表，打开开关。", "Drag the app into the permission list and turn it on.")).font(.headline)
                HStack {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                        .resizable().frame(width: 36, height: 36)
                    Text(appURL.lastPathComponent).fontWeight(.medium)
                    Spacer()
                    Image(systemName: "hand.draw").foregroundStyle(.secondary)
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .help(appURL.path)
                .onDrag { NSItemProvider(object: appURL as NSURL) }
                Text(t("若旧项仍在，先点「−」。无法拖入时点「+」添加，按系统提示重启应用。", "If the old entry remains, remove it with −. Use + if dragging fails. Relaunch if prompted."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !opened {
                Text(t("请手动打开“系统设置 → 隐私与安全性”中的对应权限。", "Open the matching pane under System Settings → Privacy & Security."))
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
            HStack {
                Button(t("在访达中显示", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([appURL])
                }
                Spacer()
                Button(t("打开系统设置", "Open Settings")) { opened = permission.openSettings() }
            }.disabled(step == .resetting)
        }
        .padding(16)
        .frame(width: 322, height: 306)
    }

    private func reset() {
        step = .resetting
        Task { @MainActor in
            let success = await permission.reset()
            step = success ? .cleared : .failed
            if permission == .accessibility { MouseScrollManager.shared.refreshPermissionStatus() }
            opened = permission.openSettings()
        }
    }
}
