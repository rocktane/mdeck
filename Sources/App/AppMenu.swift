import Cocoa

/// mdeck runs as an accessory app, so it normally owns no menu bar. It only becomes a regular
/// app — Dock icon and menu bar — while the settings window is open, and an empty menu bar
/// would look broken, so the few items that window needs live here. Their key equivalents
/// (⌘C, ⌘V, ⌘W…) also serve text fields in mdeck's panels.
///
/// Installed the first time a window that needs it opens, not at launch: setting the main menu
/// makes AppKit load Writing Tools to add its Edit items, ~15 ms and ~1 MB that an agent
/// living in the menu bar mostly never needs.
enum AppMenu {
    private static var installed = false

    static func installIfNeeded() {
        guard !installed else { return }
        installed = true
        let appMenu = NSMenu(title: "mdeck")
        appMenu.addItem(withTitle: "About mdeck",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit mdeck",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // Text fields (none yet, but a module will have one) need the standard edit actions.
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close",
                           action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize",
                           action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")

        let main = NSMenu()
        for menu in [appMenu, editMenu, windowMenu] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }
}
