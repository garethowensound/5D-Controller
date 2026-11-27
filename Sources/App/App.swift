import AppKit
import SwiftUI

/// GOS 5D Controller: a menu-bar app (no Dock icon) that powers d&b amplifiers up when audio is sent to the
/// chosen output device and to standby when it has been quiet for a while.
@main
struct GOS5DControllerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        MenuBarExtra {
            ControllerMenu(controller: delegate.controller)
        } label: {
            MenuBarIcon(controller: delegate.controller)
        }
        .menuBarExtraStyle(.menu)
    }
}

struct MenuBarIcon: View {
    @ObservedObject var controller: Controller
    var body: some View { Image(nsImage: MenuBarMark.image(controller.menuBarState)) }
}

/// The menu bar icon: three squares and a circle (circle bottom left), drawn as a template image so it
/// follows the menu bar's light/dark colour. Filled when an amplifier is on, outlined when all are in standby,
/// outlined and faint when something needs attention.
enum MenuBarMark {
    enum State { case on, standby, problem }

    private static var cache: [State: NSImage] = [:]

    static func image(_ state: State) -> NSImage {
        if let i = cache[state] { return i }
        let size: CGFloat = 16, gap: CGFloat = 1.5
        let cell = (size - gap) / 2
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            let line: CGFloat = 1.3
            let inset = state == .on ? 0 : line / 2
            let cells = [CGRect(x: 0, y: 0, width: cell, height: cell),                       // top left
                         CGRect(x: cell + gap, y: 0, width: cell, height: cell),              // top right
                         CGRect(x: 0, y: cell + gap, width: cell, height: cell),              // bottom left: circle
                         CGRect(x: cell + gap, y: cell + gap, width: cell, height: cell)]     // bottom right
            let alpha: CGFloat = state == .problem ? 0.5 : 1
            NSColor.black.withAlphaComponent(alpha).set()
            for (i, r) in cells.enumerated() {
                let rect = r.insetBy(dx: inset, dy: inset)
                let path = i == 2 ? NSBezierPath(ovalIn: rect) : NSBezierPath(rect: rect)
                if state == .on {
                    path.fill()
                } else {
                    path.lineWidth = line
                    path.stroke()
                }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "GOS 5D Controller"
        cache[state] = image
        return image
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = Controller()

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.launch()
    }

    /// Opened again from Finder while running: show Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindow.show(controller)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutDown()
    }
}

struct ControllerMenu: View {
    @ObservedObject var controller: Controller

    var body: some View {
        Text(controller.statusLine)
        if let s = controller.secondsToStandby, controller.anyOn {
            Text("Standby in \(Self.clock(s))")
        }
        if let problem = controller.monitorProblem { Text("⚠︎ \(problem)") }
        Divider()
        ForEach(controller.links) { link in
            AmpMenuItem(controller: controller, link: link)
        }
        Divider()
        Button("All Amplifiers On") { controller.powerAll(true) }
        Button("All Amplifiers to Standby") { controller.powerAll(false) }
        Toggle("Switch Automatically", isOn: $controller.automatic)
        Divider()
        Button("Settings…") { SettingsWindow.show(controller) }
            .keyboardShortcut(",")
        Divider()
        Button("Quit GOS 5D Controller") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    static func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// One amplifier in the menu: its state, and a click switches it.
struct AmpMenuItem: View {
    @ObservedObject var controller: Controller
    @ObservedObject var link: AmpLink

    var body: some View {
        switch link.state {
        case .connected:
            Button("\(link.config.name): \(link.isOn == true ? "On" : "Standby") — \(link.isOn == true ? "Switch to Standby" : "Switch On")") {
                controller.power(link, link.isOn != true)
            }
        case .connecting:
            Text("\(link.config.name): connecting…")
        case .idle:
            Text("\(link.config.name): no IP address")
        case .offline:
            Text("\(link.config.name): not connected")
        }
    }
}
