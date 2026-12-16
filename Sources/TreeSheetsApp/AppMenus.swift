import AppKit
import Combine
import Foundation
import TreeSheetsCore
import TreeSheetsMetal

/// Builds and dynamically validates the complete native macOS `NSMenu` bar aligned 1:1 with upstream TreeSheets (`menus.ts` & `tsframe.h`).
/// Top-level hierarchy: `TreeSheets`, `File`, `Edit`, `Search`, `View`, `Options`, `Script`, `Program`, `Window`, `Help`.
@MainActor
final class AppMenuController: NSObject, NSMenuItemValidation, NSMenuDelegate {
    private unowned let workbench: WorkbenchState
    private(set) var managesMainMenuBar: Bool
    private var cancellables = Set<AnyCancellable>()

    /// Default shortcuts catalog matching `tsframe.h` / `menus.ts` (`CTRL` = `⌘` on macOS).
    static let defaultShortcuts: [String: String] = [
        "NEW": "CTRL+N",
        "OPEN": "CTRL+O",
        "CLOSE": "CTRL+W",
        "SAVE": "CTRL+S",
        "SAVEALL": "CTRL+ALT+S",
        "PAGESETUP": "CTRL+SHIFT+P",
        "PRINTPREVIEW": "CTRL+ALT+P",
        "PRINT": "CTRL+P",
        "UNDO": "CTRL+Z",
        "REDO": "CTRL+SHIFT+Z",
        "CUT": "CTRL+X",
        "COPY": "CTRL+C",
        "PASTE": "CTRL+V",
        "COPYWI": "CTRL+ALT+C",
        "PASTESTYLE": "CTRL+SHIFT+V",
        "PASTETSV": "CTRL+ALT+V",
        "COLLAPSE": "CTRL+L",
        "EDITNOTE": "CTRL+E",
        "ENTERGRID": "CTRL+G",
        "ENTERGRIDN": "CTRL+SHIFT+ENTER",
        "WRAP": "F9",
        "FOLD": "CTRL+F10",
        "FOLDALL": "CTRL+SHIFT+F10",
        "UNFOLDALL": "CTRL+ALT+F10",
        "SELECTALL": "CTRL+A",
        "NEXT": "TAB",
        "PREV": "SHIFT+TAB",
        "LEFT": "LEFT",
        "RIGHT": "RIGHT",
        "UP": "UP",
        "DOWN": "DOWN",
        "MLEFT": "CTRL+LEFT",
        "MRIGHT": "CTRL+RIGHT",
        "MUP": "CTRL+UP",
        "MDOWN": "CTRL+DOWN",
        "SLEFT": "SHIFT+LEFT",
        "SRIGHT": "SHIFT+RIGHT",
        "SUP": "SHIFT+UP",
        "SDOWN": "SHIFT+DOWN",
        "SROWS": "CTRL+SHIFT+B",
        "SCLEFT": "CTRL+SHIFT+LEFT",
        "SCRIGHT": "CTRL+SHIFT+RIGHT",
        "SCOLS": "CTRL+SHIFT+A",
        "SCUP": "CTRL+SHIFT+UP",
        "SCDOWN": "CTRL+SHIFT+DOWN",
        "CANCELEDIT": "ESC",
        "ENTERCELL": "ENTER",
        "ENTERCELL_JUMPTOSTART": "ALT+ENTER",
        "PROGRESSCELL": "CTRL+ENTER",
        "DELETE": "DEL",
        "BACKSPACE": "BACK",
        "DELETE_WORD": "CTRL+DEL",
        "BACKSPACE_WORD": "CTRL+BACK",
        "DELGRID": "SHIFT+DEL",
        "HOME": "HOME",
        "END": "END",
        "CHOME": "CTRL+HOME",
        "CEND": "CTRL+END",
        "SHOME": "SHIFT+HOME",
        "SEND": "SHIFT+END",
        "AUP": "ALT+UP",
        "ADOWN": "ALT+DOWN",
        "ALEFT": "ALT+LEFT",
        "ARIGHT": "ALT+RIGHT",
        "LINK": "F6",
        "LINKREV": "SHIFT+F6",
        "LINKIMG": "F7",
        "LINKIMGREV": "SHIFT+F7",
        "TRANSPOSE": "CTRL+SHIFT+T",
        "HSWAP": "F8",
        "V_GS": "CTRL+1",
        "V_BS": "CTRL+2",
        "V_LS": "CTRL+3",
        "H_GS": "CTRL+4",
        "H_BS": "CTRL+5",
        "H_LS": "CTRL+6",
        "GS": "CTRL+7",
        "BS": "CTRL+8",
        "LS": "CTRL+9",
        "TEXTGRID": "CTRL+0",
        "LASTIMAGE": "SHIFT+ALT+I",
        "BROWSE": "F5",
        "BROWSEF": "F4",
        "HYPERLINK": "CTRL+K",
        "ENTERCELL_JUMPTOEND": "F2",
        "SPLITCELL": "ALT+SHIFT+ENTER",
        "INCSIZE": "SHIFT+PGUP",
        "DECSIZE": "SHIFT+PGDN",
        "INCSIZENH": "CTRL+SHIFT+PGUP",
        "DECSIZENH": "CTRL+SHIFT+PGDN",
        "RESETSIZE": "CTRL+SHIFT+S",
        "MINISIZE": "CTRL+SHIFT+M",
        "INCWIDTH": "ALT+PGUP",
        "DECWIDTH": "ALT+PGDN",
        "INCWIDTHNH": "CTRL+ALT+PGUP",
        "DECWIDTHNH": "CTRL+ALT+PGDN",
        "RESETWIDTH": "CTRL+R",
        "BOLD": "CTRL+B",
        "ITALIC": "CTRL+I",
        "TT": "CTRL+ALT+T",
        "UNDERLINE": "CTRL+U",
        "STRIKETHROUGH": "CTRL+T",
        "TOGGLECHECK": "CTRL+SHIFT+X",
        "ALIGNAUTO": "CTRL+SHIFT+D",
        "ALIGNLEFT": "CTRL+SHIFT+L",
        "ALIGNCENTER": "CTRL+SHIFT+E",
        "ALIGNRIGHT": "CTRL+SHIFT+R",
        "ALIGNTOP": "CTRL+SHIFT+Y",
        "ALIGNMIDDLE": "CTRL+SHIFT+H",
        "ALIGNBOTTOM": "CTRL+SHIFT+N",
        "RESETSTYLE": "CTRL+SHIFT+K",
        "RESETCOLOR": "CTRL+SHIFT+C",
        "LASTCELLCOLOR": "SHIFT+ALT+C",
        "LASTTEXTCOLOR": "SHIFT+ALT+T",
        "LASTBORDCOLOR": "SHIFT+ALT+B",
        "OPENCELLCOLOR": "SHIFT+ALT+F9",
        "OPENTEXTCOLOR": "SHIFT+ALT+F10",
        "OPENBORDCOLOR": "SHIFT+ALT+F11",
        "OPENIMGDROPDOWN": "SHIFT+ALT+F12",
        "BORD0": "CTRL+SHIFT+9",
        "BORD1": "CTRL+SHIFT+1",
        "BORD2": "CTRL+SHIFT+2",
        "BORD3": "CTRL+SHIFT+3",
        "BORD4": "CTRL+SHIFT+4",
        "BORD5": "CTRL+SHIFT+5",
        "FIND": "CTRL+F",
        "SEARCHNEXT": "F3",
        "SEARCHPREV": "SHIFT+F3",
        "REPLACE": "CTRL+ALT+F",
        "REPLACEONCE": "CTRL+SHIFT+J",
        "REPLACEONCEJ": "CTRL+J",
        "ZOOMIN": "CTRL+PGUP",
        "ZOOMOUT": "CTRL+PGDN",
        "PREVSIBLING": "CTRL+ALT+[",
        "NEXTSIBLING": "CTRL+ALT+]",
        "QUICKJUMP": "CTRL+SHIFT+O",
        "COMMANDPALETTE": "CTRL+ALT+SHIFT+P",
        "VIEWBACK": "CTRL+[",
        "VIEWFORWARD": "CTRL+]",
        "INCFONTSIZE": "CTRL+.",
        "DECFONTSIZE": "CTRL+,",
        "RESETFONTSIZE": "CTRL+-",
        "NEXTFILE": "CTRL+SHIFT+]",
        "PREVFILE": "CTRL+SHIFT+[",
        "FORMAT": "CTRL+ALT+I",
        "FULLSCREEN": "CTRL+F11",
        "SCALED": "CTRL+F12",
        "FILTEROFF": "CTRL+SHIFT+F",
        "FILTERMATCHNEXT": "CTRL+F3",
        "ADDSCRIPT": "CTRL+ALT+L",
        "DETSCRIPT": "CTRL+SHIFT+ALT+L",
        "EXECUTE": "CTRL+ALT+F5",
        "MARKDATA": "CTRL+ALT+D",
        "MARKCODE": "CTRL+ALT+O",
        "MARKVARD": "CTRL+ALT+A",
        "MARKVARU": "CTRL+ALT+R",
        "MARKVIEWH": "CTRL+ALT+.",
        "MARKVIEWV": "CTRL+ALT+,",
        "HELP": "F1",
        "HELP_OP_REF": "CTRL+ALT+F1"
    ]

    /// MacBook-ergonomic zero-`Fn`, all-2-key daily shortcut overrides (`KeymapPreset.macbookModern`):
    /// Eliminates all 43 `PgUp/PgDn/Home/End/F1-F12/Del` bindings with zero collisions across all 160 commands,
    /// keeping every core daily action strictly 2 keys (`⌘=/⌘-`, `⌘D`, `⌘\`, `⌘/`, `⌥=/⌥-`, `⌥→/⌥←`, `⌘K`, `⌘P`, `⌘G`, `⌘⌫`).
    static let macbookModernOverrides: [String: String] = [
        // 1. Hierarchy Zoom & Global View (all-2-key core!)
        "ZOOMIN": "CTRL+=",
        "ZOOMOUT": "CTRL+-",
        "INCFONTSIZE": "CTRL+ALT+=",
        "DECFONTSIZE": "CTRL+ALT+-",
        "RESETFONTSIZE": "CTRL+ALT+0",
        "FOLD": "CTRL+/",
        "FOLDALL": "CTRL+SHIFT+/",
        "UNFOLDALL": "CTRL+ALT+/",
        "FULLSCREEN": "CTRL+ALT+M",
        "SCALED": "CTRL+ALT+9",

        // 2. Subgrid Structure & Links (all-2-key core!)
        "ENTERGRID": "CTRL+D",
        "WRAP": "CTRL+J",
        "REPLACEONCEJ": "CTRL+\\",
        "HSWAP": "CTRL+ALT+X",
        "BROWSE": "CTRL+ALT+B",
        "BROWSEF": "CTRL+ALT+E",
        "LINK": "CTRL+ALT+K",
        "LINKREV": "CTRL+SHIFT+ALT+K",
        "LINKIMG": "CTRL+ALT+J",
        "LINKIMGREV": "CTRL+SHIFT+ALT+J",

        // 3. Cell Text Size & Column Width (all-2-key core!)
        "INCSIZE": "ALT+=",
        "DECSIZE": "ALT+-",
        "INCSIZENH": "ALT+SHIFT++",
        "DECSIZENH": "ALT+SHIFT+-",
        "INCWIDTH": "ALT+RIGHT",
        "DECWIDTH": "ALT+LEFT",
        "ALEFT": "ALT+SHIFT+LEFT",
        "ARIGHT": "ALT+SHIFT+RIGHT",
        "INCWIDTHNH": "CTRL+ALT+RIGHT",
        "DECWIDTHNH": "CTRL+ALT+LEFT",

        // 4. Quick Color / Icon Pickers
        "OPENCELLCOLOR": "CTRL+ALT+1",
        "OPENTEXTCOLOR": "CTRL+ALT+2",
        "OPENBORDCOLOR": "CTRL+ALT+3",
        "OPENIMGDROPDOWN": "CTRL+ALT+4",

        // 5. Search, Command Palette & Quick Jump (all-2-key macOS muscle memory!)
        "SEARCHNEXT": "CTRL+G",
        "SEARCHPREV": "CTRL+SHIFT+G",
        "FILTERMATCHNEXT": "CTRL+ALT+G",
        "COMMANDPALETTE": "CTRL+K",
        "HYPERLINK": "CTRL+SHIFT+U",
        "QUICKJUMP": "CTRL+P",
        "PRINT": "CTRL+ALT+P",
        "PRINTPREVIEW": "CTRL+SHIFT+P",
        "PAGESETUP": "CTRL+ALT+SHIFT+P",

        // 6. Editing, Delete, Start/End Navigation, Execute & Help
        "ENTERCELL_JUMPTOEND": "SHIFT+ENTER",
        "DELETE": "CTRL+BACK",
        "BACKSPACE_WORD": "ALT+BACK",
        "DELETE_WORD": "CTRL+ALT+BACK",
        "DELGRID": "SHIFT+BACK",
        "HOME": "CTRL+SHIFT+,",
        "END": "CTRL+SHIFT+.",
        "CHOME": "CTRL+ALT+UP",
        "CEND": "CTRL+ALT+DOWN",
        "SHOME": "ALT+SHIFT+UP",
        "SEND": "ALT+SHIFT+DOWN",
        "EXECUTE": "CTRL+ALT+ENTER",
        "HELP": "CTRL+ALT+H",
        "HELP_OP_REF": "CTRL+SHIFT+ALT+H"
    ]

    static func defaultShortcuts(for preset: KeymapPreset) -> [String: String] {
        switch preset {
        case .classic:
            return defaultShortcuts
        case .macbookModern:
            var merged = defaultShortcuts
            for (cmd, binding) in macbookModernOverrides {
                merged[cmd] = binding
            }
            return merged
        }
    }

    /// Canonical catalog of customizable & Command Palette base TreeSheets commands `(id, englishTitle)`.
    static let customizableBaseCommandPairs: [(id: String, englishTitle: String)] = [
        ("NEW", "New"),
        ("OPEN", "Open…"),
        ("CLOSE", "Close Tab"),
        ("SAVE", "Save"),
        ("SAVEAS", "Save As…"),
        ("SAVEALL", "Save All"),
        ("PAGESETUP", "Page Setup…"),
        ("PRINTPREVIEW", "Print Preview…"),
        ("PRINT", "Print…"),
        ("UNDO", "Undo"),
        ("REDO", "Redo"),
        ("CUT", "Cut"),
        ("COPY", "Copy"),
        ("PASTE", "Paste"),
        ("PASTESTYLE", "Paste Style Only"),
        ("COPYSVG", "Copy Selection as SVG"),
        ("EXPSVG", "Export as SVG…"),
        ("EXPPDF", "Export Vector PDF…"),
        ("EXPHTMLTE", "Export HTML (Sidecar Images)…"),
        ("EXPIMAGE", "Export 2x Retina PNG…"),
        ("EXPMD", "Export Markdown…"),
        ("EXPCSV", "Export CSV…"),
        ("EXPJSON", "Export JSON…"),
        ("SETLANG", "Change language..."),
        ("FIND", "Find…"),
        ("REPLACE", "Find & Replace…"),
        ("SEARCHNEXT", "Find Next"),
        ("SEARCHPREV", "Find Previous"),
        ("FILTEROFF", "Clear Filter"),
        ("FILTERRANGE", "Filter by Date Range…"),
        ("ZOOMIN", "Zoom In"),
        ("ZOOMOUT", "Zoom Out"),
        ("PREVSIBLING", "Previous Sibling Subgrid"),
        ("NEXTSIBLING", "Next Sibling Subgrid"),
        ("QUICKJUMP", "Quick Jump to Subgrid…"),
        ("COMMANDPALETTE", "Command Palette…"),
        ("VIEWBACK", "Back in View History"),
        ("VIEWFORWARD", "Forward in View History"),
        ("INCFONTSIZE", "Increase Base Font Size"),
        ("DECFONTSIZE", "Decrease Base Font Size"),
        ("RESETFONTSIZE", "Reset Base Font Size"),
        ("FORMAT", "Toggle Format Inspector"),
        ("FULLSCREEN", "Toggle Full Screen"),
        ("SCALED", "Fit Document to Viewport"),
        ("SHOWDEPTHHUD", "Show Spatial Depth HUD"),
        ("SHOWMINIMAP", "Show Spatial Minimap"),
        ("ENTERGRID", "Add Subgrid"),
        ("ENTERGRIDN", "New Subgrid (Custom Size)…"),
        ("WRAP", "Wrap in Parent"),
        ("FOLD", "Fold / Unfold Subgrid"),
        ("FOLDALL", "Fold All Subgrids"),
        ("UNFOLDALL", "Unfold All Subgrids"),
        ("COLLAPSE", "Collapse Cells"),
        ("TRANSPOSE", "Transpose Grid"),
        ("SORT", "Sort Ascending"),
        ("SORTD", "Sort Descending"),
        ("HSWAP", "Hierarchy Swap (F8)"),
        ("HIFY", "Hierarchify"),
        ("FLATTEN", "Flatten Hierarchy"),
        ("BOLD", "Bold"),
        ("ITALIC", "Italic"),
        ("UNDERLINE", "Underline"),
        ("STRIKETHROUGH", "Strikethrough"),
        ("TT", "Monospace"),
        ("HYPERLINK", "Edit Hyperlink…"),
        ("EDITNOTE", "Edit Note…"),
        ("TOGGLECHECK", "Toggle Checkbox"),
        ("INCSIZE", "Increase Text Size"),
        ("DECSIZE", "Decrease Text Size"),
        ("INCWIDTH", "Increase Column Width"),
        ("DECWIDTH", "Decrease Column Width"),
        ("EXECUTE", "Execute Program"),
        ("MARKDATA", "Mark as Data"),
        ("MARKCODE", "Mark as Operation Code"),
        ("MARKVARD", "Mark as Variable Assign"),
        ("MARKVARU", "Mark as Variable Read (Horizontal View)"),
        ("MARKVIEWH", "Mark as Horizontal View"),
        ("MARKVIEWV", "Mark as Vertical View"),
        ("MARKFORMULA", "Mark as Formula (=)"),
        ("RUNSCRIPTCODE", "Run Lobster Code…"),
        ("SPLITHORIZONTAL", "Split Pane Right"),
        ("SPLITVERTICAL", "Split Pane Down"),
        ("CLONESPLITHORIZONTAL", "Duplicate View in Split Right"),
        ("CLOSESPLIT", "Close Split Pane"),
        ("NEXTFILE", "Next Tab"),
        ("PREVFILE", "Previous Tab"),
        ("MANAGEPLUGINS", "Manage Plugins…"),
        ("RELOADPLUGINS", "Reload Plugins"),
        ("KEYMAP_MACBOOK", "Keymap Preset: MacBook Modern (Zero-Fn)"),
        ("KEYMAP_CLASSIC", "Keymap Preset: Classic TreeSheets"),
        ("HELP_MACBOOK_TUTORIAL", "MacBook Modern Tutorial"),
        ("HELP_SHORTCUT_CHEATSHEET", "Shortcut Cheat Sheet"),
        ("CUSTKEY", "Customize Shortcuts…"),
        ("ABOUT", "About TreeSheets")
    ]

    static func customizableCommands(
        localization: AppLocalization,
        scriptPlugins: [ScriptPlugin] = [],
        transitionPlugins: [any HierarchyTransitionPlugin] = HierarchyTransitionRegistry.shared.allPlugins,
        themePlugins: [ThemePlugin] = ThemePlugin.builtInThemes
    ) -> [(id: String, title: String)] {
        var result = customizableBaseCommandPairs.map { ($0.id, localization.tr($0.englishTitle)) }
        let pluginFormat = localization.tr("Plugin: %s")
        for plugin in scriptPlugins {
            let title = pluginFormat.replacingOccurrences(of: "%s", with: plugin.displayName)
            result.append(("pluginscript:\(plugin.id)", title))
        }
        let transitionFormat = localization.tr("Transition: %s")
        for plugin in transitionPlugins {
            let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
            let name = isBuiltIn ? localization.tr(plugin.displayName) : plugin.displayName
            let title = transitionFormat.replacingOccurrences(of: "%s", with: name)
            result.append(("transition:\(plugin.id)", title))
        }
        let themeFormat = localization.tr("Theme: %s")
        for theme in themePlugins {
            let name = theme.isBuiltIn ? localization.tr(theme.displayName) : theme.displayName
            let title = themeFormat.replacingOccurrences(of: "%s", with: name)
            result.append(("theme:\(theme.id)", title))
        }
        return result
    }

    init(workbench: WorkbenchState, managesMainMenuBar: Bool = true) {
        self.workbench = workbench
        self.managesMainMenuBar = managesMainMenuBar
        super.init()

        if managesMainMenuBar {
            bindMainMenuLifecycle()
        }
    }

    func enableMainMenuManagement() {
        guard !managesMainMenuBar else { return }
        managesMainMenuBar = true
        bindMainMenuLifecycle()
    }

    private func bindMainMenuLifecycle() {
        workbench.rebuildMenus = { [weak self] in
            self?.installMainMenu()
        }

        // Rebuild menu bar immediately whenever interface language changes (`R055`, `R056`)
        workbench.localization.$resolvedCatalog
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.managesMainMenuBar else { return }
                    self.installMainMenu()
                    self.workbench.updateWindowTitle()
                }
            }
            .store(in: &cancellables)
    }

    func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu(title: "MainMenu")
        mainMenu.addItem(makeAppMenu())
        mainMenu.addItem(makeFileMenu())
        mainMenu.addItem(makeEditMenu())
        mainMenu.addItem(makeSearchMenu())
        mainMenu.addItem(makeViewMenu())
        mainMenu.addItem(makeOptionsMenu())
        mainMenu.addItem(makeScriptMenu())
        mainMenu.addItem(makeProgramMenu())
        mainMenu.addItem(makeWindowMenu())
        mainMenu.addItem(makeHelpMenu())
        return mainMenu
    }

    func installMainMenu() {
        let mainMenu = buildMainMenu()
        NSApp.mainMenu = mainMenu
        if let windowSub = mainMenu.item(at: 8)?.submenu {
            NSApp.windowsMenu = windowSub
        }
        if let helpSub = mainMenu.item(at: 9)?.submenu {
            NSApp.helpMenu = helpSub
        }
    }

    /// Builds the localized canvas right-click context menu (`tagPopup == false` -> full `Edit` menu,
    /// `tagPopup == true` -> Quick Tag Popup Menu) matching `wb.canvasMenu(tags)` in `workbench.ts:836-849`
    /// and `TSCanvas::OnContextMenuClick` in `upstream/src/tscanvas.h:380-388`.
    func buildCanvasContextMenu(tagPopup: Bool) -> NSMenu {
        let menu: NSMenu
        if tagPopup {
            let quickMenu = NSMenu(title: t("Tags"))
            let tags = workbench.activeDocument?.doc.tags.map(\.name) ?? []
            for tag in tags {
                quickMenu.addItem(item(tag, command: "tag:\(tag)", verbatimTitle: true))
            }
            if !tags.isEmpty {
                quickMenu.addItem(.separator())
            }
            quickMenu.addItem(item("Add Cell Text as Tag", command: "TAGADD"))
            quickMenu.addItem(item("Remove Cell Text from Tags", command: "TAGREMOVE"))
            menu = quickMenu
        } else {
            menu = makeEditMenu().submenu ?? NSMenu(title: t("Edit"))
        }
        prepareMenuForDisplay(menu)
        return menu
    }

    private func prepareMenuForDisplay(_ menu: NSMenu) {
        menuNeedsUpdate(menu)
        for mi in menu.items where !mi.isSeparatorItem {
            if let sub = mi.submenu {
                prepareMenuForDisplay(sub)
            } else {
                mi.isEnabled = validateMenuItem(mi)
            }
        }
    }

    /// Serializes a menu's item tree for automated E2E inspection.
    private static func serializeMenuItems(_ menu: NSMenu, controller: AppMenuController, workbench: WorkbenchState) -> [[String: Any]] {
        controller.menuNeedsUpdate(menu)
        return menu.items.map { mi in
            if mi.isSeparatorItem {
                return ["id": "-", "separator": true]
            }
            let cmd = (mi.representedObject as? String) ?? ""
            let enabled = controller.validateMenuItem(mi)
            mi.isEnabled = enabled
            var dict: [String: Any] = [
                "id": cmd,
                "title": mi.title,
                "enabled": enabled,
                "checked": mi.state == .on,
                "mixed": mi.state == .mixed
            ]
            if !cmd.isEmpty {
                let shortcut = workbench.effectiveShortcut(for: cmd)
                if !shortcut.isEmpty {
                    dict["shortcut"] = shortcut
                    dict["shortcutDisplay"] = ShortcutManager.displayString(for: shortcut)
                }
            }
            if !mi.keyEquivalent.isEmpty {
                dict["keyEquivalent"] = mi.keyEquivalent
            }
            if let sub = mi.submenu {
                dict["items"] = serializeMenuItems(sub, controller: controller, workbench: workbench)
            }
            return dict
        }
    }

    /// Serializes the full top-level menu hierarchy for E2E parity inspection (`AgentSocketServer` `getMenus`).
    static func inspectMenuHierarchy(for workbench: WorkbenchState) -> [[String: Any]] {
        let controller = workbench.ensureMenuController(managesMainMenuBar: false)
        let root = controller.buildMainMenu()

        return root.items.map { top in
            var entry: [String: Any] = ["title": top.title]
            if let sub = top.submenu {
                entry["items"] = serializeMenuItems(sub, controller: controller, workbench: workbench)
            }
            return entry
        }
    }

    /// Serializes the canvas context menu (`tagPopup: false` or `true`) built by `AppMenuController`.
    static func inspectCanvasContextMenu(for workbench: WorkbenchState, tagPopup: Bool) -> [[String: Any]] {
        let controller = workbench.ensureMenuController(managesMainMenuBar: false)
        let menu = controller.buildCanvasContextMenu(tagPopup: tagPopup)
        return serializeMenuItems(menu, controller: controller, workbench: workbench)
    }

    // MARK: - NSMenuDelegate (Refresh Dynamic Submenus Before Opening)

    func menuNeedsUpdate(_ menu: NSMenu) {
        switch menu.title {
        case "DYNAMIC_RECENT":
            populateRecentMenu(menu)
        case "DYNAMIC_TEMPLATES":
            populateTemplatesMenu(menu)
        case "DYNAMIC_TAGS":
            populateTagsMenu(menu)
        case "DYNAMIC_SCRIPTS":
            populateScriptMenu(menu)
        case "DYNAMIC_TRANSITIONS":
            populateTransitionsMenu(menu)
        case "DYNAMIC_WINDOW":
            populateWindowMenu(menu)
        default:
            break
        }
    }

    // MARK: - NSMenuItemValidation (Live Checkmarks & Enabled States)

    private static func isBorderSpacingCommand(_ cmd: String) -> Bool {
        cmd.count == 5 && cmd.hasPrefix("BORD") && Int(cmd.dropFirst(4)) != nil
    }

    private static let layoutRenderCommands: Set<String> = [
        "STYLEGRID", "STYLEBUBBLE", "STYLELINE", "GS", "BS", "LS",
        "V_GS", "V_BS", "V_LS", "H_GS", "H_BS", "H_LS",
        "ORIENTATION", "TEXTGRID"
    ]

    private static let globalOptionToggleCommands: Set<String> = [
        "SHOWTBAR", "SHOWSBAR", "SHOWDEPTHHUD", "SHOWMINIMAP", "BOTTOMTABS", "CENTERED", "THINSELC",
        "SHRINKTEXT", "FASTRENDER", "INNERBORDERCOLOR", "INVERTRENDER",
        "FULLSCREEN", "SCALED", "CASESENSITIVESEARCH", "RESTRICTVIEW", "MAKEBAKS",
        "AUTOSAVE", "FSWATCH", "SAVEDISMISS", "MINCLOSE", "MINIMIZEONCLOSE",
        "STARTMINIMIZED", "GLOBALKEY", "TOTRAY", "SINGLETRAY",
        "HOVERZOOM", "HOVERSHADOW", "ZOOMSCR", "FLATCOPY",
        "FILTERSHOWROWS", "FILTERSHOWSUBGRIDS", "FILTERUNION",
        "DEFAULTIMAGE_PNG", "DEFAULTIMAGE_JPEG", "DEFAULTJPEG", "AGENTSERVER",
        "KEYMAP_CLASSIC", "KEYMAP_MACBOOK",
        "ROUND0", "ROUND1", "ROUND2", "ROUND3", "ROUND4", "ROUND5", "ROUND6"
    ]

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let cmd = menuItem.representedObject as? String else {
            return true
        }

        if Self.checkableCommands.contains(cmd)
            || cmd.hasPrefix("ROUND")
            || cmd.hasPrefix("transition:")
            || cmd.hasPrefix("theme:")
            || Self.isBorderSpacingCommand(cmd)
            || TreeSheetsEditCommands.cellTypeCommands.contains(cmd)
            || cmd.hasPrefix("AUTOEXPORT_")
            || cmd.hasPrefix("lang:") {
            if cmd == "BOLD" {
                menuItem.state = triState(workbench.activeDocument?.styleState(for: .bold) ?? .off)
            } else if cmd == "ITALIC" {
                menuItem.state = triState(workbench.activeDocument?.styleState(for: .italic) ?? .off)
            } else if cmd == "UNDERLINE" {
                menuItem.state = triState(workbench.activeDocument?.styleState(for: .underline) ?? .off)
            } else if cmd == "STRIKETHROUGH" {
                menuItem.state = triState(workbench.activeDocument?.styleState(for: .strikethrough) ?? .off)
            } else if cmd == "TT" {
                menuItem.state = triState(workbench.activeDocument?.styleState(for: .fixed) ?? .off)
            } else if cmd == "TOGGLECHECK" {
                menuItem.state = triState(workbench.activeDocument?.checkboxState() ?? .off)
            } else if cmd == "HYPERLINK" {
                menuItem.state = (workbench.activeDocument?.selectionHasLink == true) ? .on : .off
            } else if cmd == "EDITNOTE" {
                menuItem.state = (workbench.activeDocument?.selectionHasNote == true) ? .on : .off
            } else if let hIndex = TreeSheetsEditCommands.horizontalAlignCommands.firstIndex(of: cmd) {
                menuItem.state = triState(workbench.activeDocument?.horizontalAlignmentMenuState(for: UInt8(hIndex)) ?? .off)
            } else if let vIndex = TreeSheetsEditCommands.verticalAlignCommands.firstIndex(of: cmd) {
                menuItem.state = triState(workbench.activeDocument?.verticalAlignmentMenuState(for: UInt8(vIndex)) ?? .off)
            } else if let markIndex = TreeSheetsEditCommands.cellTypeCommands.firstIndex(of: cmd) {
                menuItem.state = triState(workbench.activeDocument?.cellTypeState(for: UInt8(markIndex)) ?? .off)
            } else if Self.layoutRenderCommands.contains(cmd) {
                menuItem.state = triState(workbench.activeDocument?.layoutRenderState(for: cmd) ?? .off)
            } else {
                menuItem.state = workbench.isCommandChecked(cmd) ? .on : .off
            }
        } else if cmd.hasPrefix("tag:") {
            let tagName = String(cmd.dropFirst(4))
            if let doc = workbench.activeDocument {
                let targets = doc.multiSelectedCellPaths(recursive: false).map(\.path)
                if targets.isEmpty {
                    menuItem.state = .off
                } else {
                    let evaluated = doc.evaluatedFormulas(variables: workbench.variables(for: doc))
                    let matches = targets.filter { p in
                        (evaluated[p] ?? (doc.doc.cell(at: p)?.text ?? "")) == tagName
                    }.count
                    menuItem.state = (matches == targets.count) ? .on : (matches > 0 ? .mixed : .off)
                }
            } else {
                menuItem.state = .off
            }
        } else if cmd.hasPrefix("tab:") {
            let tabID = String(cmd.dropFirst(4))
            menuItem.state = (workbench.activeDocument?.id == tabID) ? .on : .off
        }

        return Self.isCommandEnabled(cmd, workbench: workbench, respectNativeTextField: true)
    }

    /// Evaluates live enablement for `cmd` matching native macOS `NSMenuItemValidation` rules.
    /// Shared by `validateMenuItem(_:)` and the Spotlight `>` Command & Plugin Palette.
    static func isCommandEnabled(
        _ cmd: String,
        workbench: WorkbenchState,
        respectNativeTextField: Bool = true
    ) -> Bool {
        if cmd == "DETTEMPLATE" {
            return !workbench.settings.templates.isEmpty
        }
        if cmd == "DETSCRIPT" {
            return !workbench.settings.userScripts.isEmpty
        }
        if cmd == "CLEARRECENT" {
            return !workbench.settings.recentFiles.isEmpty
        }

        guard let doc = workbench.activeDocument else {
            return ["NEW", "OPEN", "OPENTEMPLATE", "ADDTEMPLATE", "ABOUT", "CHECKUPDATES",
                    "HELP", "TUTORIAL", "HELP_OP_REF", "OPREF", "OPERATIONREFERENCE", "HELP_EXAMPLES",
                    "HELP_MACBOOK_TUTORIAL", "HELP_SHORTCUT_CHEATSHEET",
                    "TUTORIALWEBPAGE", "SCRIPTREFERENCE", "CUSTKEY", "SETLANG", "SELECT_FONT",
                    "SET_FIXED_FONT", "COLORS", "DEFAULTMAXCOLWIDTH", "RESETPERSPECTIVE",
                    "ADDSCRIPT", "MANAGEPLUGINS", "INSTALLPLUGIN", "RELOADPLUGINS", "OPENPLUGINSFOLDER",
                    "INSTALLSTARTERPLUGINS", "RESETTHEMECOLORS", "COMMANDPALETTE"].contains(cmd)
                || Self.globalOptionToggleCommands.contains(cmd)
                || cmd.hasPrefix("example:")
                || cmd.hasPrefix("template:")
                || cmd.hasPrefix("recent:")
                || cmd.hasPrefix("transition:")
                || cmd.hasPrefix("theme:")
                || cmd.hasPrefix("lang:")
        }

        let nativeTextView = respectNativeTextField
            ? ((NSApp.keyWindow ?? workbench.mainWindow)?.firstResponder as? NSTextView)
            : nil
        let inNativeTextField = (nativeTextView != nil)
        let hasSel = (doc.doc.selection != nil)
        let hasCells = (doc.doc.selection.map { $0.w > 0 && $0.h > 0 } ?? false) || !doc.extraSelections.isEmpty

        if cmd.hasPrefix("tag:") {
            return hasCells
        }
        if cmd.hasPrefix("pluginscript:") {
            let pluginID = String(cmd.dropFirst("pluginscript:".count))
            return workbench.loadedScriptPlugins.contains(where: { $0.id == pluginID })
                && workbench.isScriptPluginEnabled(pluginID)
        }
        if cmd.hasPrefix("transition:") {
            let pluginID = String(cmd.dropFirst("transition:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return HierarchyTransitionRegistry.shared.contains(id: pluginID)
        }
        if cmd.hasPrefix("theme:") {
            let themeID = String(cmd.dropFirst("theme:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return workbench.allThemePlugins.contains(where: { $0.id == themeID })
        }
        if Self.isBorderSpacingCommand(cmd) {
            return hasSel
        }
        if TreeSheetsEditCommands.cellTypeCommands.contains(cmd) || cmd == "CONVERTDATA" {
            return hasCells
        }
        if Self.layoutRenderCommands.contains(cmd) {
            return hasCells
        }

        switch cmd {
        case "UNDO":
            if let tv = nativeTextView {
                return tv.undoManager?.canUndo ?? false
            }
            return doc.canUndo
        case "REDO":
            if let tv = nativeTextView {
                return tv.undoManager?.canRedo ?? false
            }
            return doc.canRedo
        case "CUT", "COPY":
            return inNativeTextField || hasCells
        case "PASTE":
            return inNativeTextField || hasSel
        case "SELECTALL":
            return inNativeTextField || hasSel
        case "COPYWI", "COPYBM", "COPYSVG", "COPYCT", "PASTESTYLE",
             "TAGADD", "TAGREMOVE",
             "BOLD", "ITALIC", "UNDERLINE", "STRIKETHROUGH", "TT", "TOGGLECHECK",
             "ALIGNAUTO", "ALIGNLEFT", "ALIGNCENTER", "ALIGNRIGHT",
             "VALIGNAUTO", "ALIGNTOP", "ALIGNMIDDLE", "ALIGNBOTTOM",
             "RESETSTYLE", "RESETCOLOR", "LASTCELLCOLOR", "LASTTEXTCOLOR", "LASTBORDCOLOR",
             "INCSIZE", "DECSIZE", "INCSIZENH", "DECSIZENH", "RESETSIZE", "MINISIZE",
             "INCWIDTH", "DECWIDTH", "INCWIDTHNH", "DECWIDTHNH", "RESETWIDTH",
             "WRAP", "TRANSPOSE", "BROWSE", "BROWSEF", "OPENLINK":
            return hasCells
        case "DELGRID":
            // `upstream/src/document.h:3611-3615`: enabled only when at least one selected cell owns a subgrid.
            return hasCells && doc.multiSelectedCellPaths(recursive: false).contains {
                doc.doc.cell(at: $0.path)?.grid != nil
            }
        case "FOLD", "FOLDALL", "UNFOLDALL":
            return hasCells && doc.multiSelectedCellPaths(recursive: cmd != "FOLD").contains {
                doc.doc.cell(at: $0.path)?.grid != nil
            }
        case "HIFY", "FLATTEN":
            // `upstream/src/document.h:3806-3843`: requires selected cell with a grid, or full-grid selection.
            let isFullGrid = doc.doc.selection.map { sel in
                doc.grid.map { !sel.isThin && sel.w == $0.cols && sel.h == $0.rows } ?? false
            } ?? false
            return hasCells && (doc.one?.grid != nil || isFullGrid)
        case "PASTETEXT", "PASTETSV", "DELETE", "BACKSPACE",
             "INSROW", "INSROWBELOW", "INSCOL", "INSCOLR", "DELROW", "DELCOL",
             "ENTERGRID", "ENTERGRIDN":
            return hasSel
        case "LASTIMAGE":
            return hasCells && (workbench.lastPicture != nil || doc.lastInsertedPicture != nil)
        case "COLLAPSE":
            return doc.doc.selection.map { !$0.isThin && $0.w * $0.h >= 2 } ?? false
        case "SORT", "SORTD":
            return doc.doc.selection.map { !$0.isThin && $0.h > 1 } ?? false
        case "ZOOMOUT":
            return !doc.doc.view.isEmpty
        case "PREVSIBLING", "NEXTSIBLING":
            return !doc.doc.view.isEmpty && workbench.siblingSubgridIndices(in: doc).count >= 2
        case "QUICKJUMP", "COMMANDPALETTE":
            return true
        case "VIEWBACK":
            return doc.canNavigateViewBack
        case "VIEWFORWARD":
            return doc.canNavigateViewForward
        case "SEARCHNEXT", "SEARCHPREV", "REPLACEONCE", "REPLACEONCEJ", "REPLACEALL", "FILTERS":
            return !workbench.settings.viewOptions.search.isEmpty
        case "FILTERBYCELLBG", "FILTERBYSTYLE", "FILTERBYTEXT":
            return doc.one != nil
        case "FILTEROFF", "FILTERCLEAR", "FILTERMATCHNEXT":
            return doc.filtered != nil
        case "CLOSESPLIT":
            return (workbench.tabLayout?.groups.count ?? 1) > 1
        case "SPLITCELL":
            return doc.one != nil && doc.editing != nil
        case "LINK", "LINKREV":
            return doc.one != nil && !(doc.one?.text.isEmpty ?? true)
        case "LINKIMG", "LINKIMGREV", "GOTOIMAGE":
            return (doc.one?.image ?? -1) >= 0
        case "EDITNOTE", "IMAGE":
            // `upstream/src/document.h:3386, 3453`: enabled for single selected cell OR thin selection.
            return doc.one != nil || (doc.doc.selection?.isThin == true)
        case "HYPERLINK", "HSWAP", "COLCELL":
            return doc.one != nil
        case "IMGRESIZE":
            return (doc.one?.image ?? -1) >= 0
        case "IMAGESVA", "IMAGECOPY", "IMAGESCP", "IMAGESCW", "IMAGESCF", "IMAGESCN", "SAVE_AS_JPEG", "SAVE_AS_PNG", "IMAGER":
            return doc.multiSelectedCellPaths(recursive: true).contains {
                (doc.doc.cell(at: $0.path)?.image ?? -1) >= 0
            }
        default:
            return true
        }
    }

    private func triState(_ state: FormattingState) -> NSControl.StateValue {
        switch state {
        case .on: return .on
        case .off: return .off
        case .mixed: return .mixed
        }
    }

    @objc private func handleMenuCommand(_ sender: NSMenuItem) {
        guard let cmd = sender.representedObject as? String else { return }

        // Match `main.tsx:38-51`: when a FindBar, FormulaBar, or Dialog `NSTextView` field editor holds focus,
        // route standard editing shortcuts (`CUT`, `COPY`, `PASTE`, `SELECTALL`, `UNDO`, `REDO`) to that text field!
        if let responder = (NSApp.keyWindow ?? workbench.mainWindow)?.firstResponder as? NSTextView {
            switch cmd {
            case "CUT":
                responder.cut(sender)
                return
            case "COPY":
                responder.copy(sender)
                return
            case "PASTE":
                responder.paste(sender)
                return
            case "SELECTALL":
                responder.selectAll(sender)
                return
            case "UNDO":
                responder.undoManager?.undo()
                return
            case "REDO":
                responder.undoManager?.redo()
                return
            default:
                break
            }
        }

        let recursive = NSEvent.modifierFlags.contains(.shift) && !sender.keyEquivalentModifierMask.contains(.shift)
        workbench.runCommand(cmd, recursive: recursive)
    }

    // MARK: - Menu Construction Helpers

    private static let checkableCommands: Set<String> = [
        "BOLD", "ITALIC", "UNDERLINE", "STRIKETHROUGH", "TT",
        "ALIGNAUTO", "ALIGNLEFT", "ALIGNCENTER", "ALIGNRIGHT",
        "VALIGNAUTO", "ALIGNTOP", "ALIGNMIDDLE", "ALIGNBOTTOM",
        "STYLEGRID", "STYLEBUBBLE", "STYLELINE", "GS", "BS", "LS",
        "V_GS", "V_BS", "V_LS", "H_GS", "H_BS", "H_LS",
        "ORIENTATION", "TEXTGRID", "TOGGLECHECK", "HYPERLINK", "EDITNOTE",
        "SHOWTBAR", "SHOWSBAR", "SHOWDEPTHHUD", "SHOWMINIMAP", "BOTTOMTABS", "CENTERED", "THINSELC",
        "SHRINKTEXT", "FASTRENDER", "INNERBORDERCOLOR", "INVERTRENDER",
        "FULLSCREEN", "SCALED", "CASESENSITIVESEARCH", "RESTRICTVIEW", "MAKEBAKS",
        "AUTOSAVE", "FSWATCH", "SAVEDISMISS", "MINCLOSE", "MINIMIZEONCLOSE",
        "STARTMINIMIZED", "GLOBALKEY",
        "HOVERZOOM", "HOVERSHADOW", "ZOOMSCR", "FLATCOPY",
        "FILTERSHOWROWS", "FILTERSHOWSUBGRIDS", "FILTERUNION",
        "DEFAULTIMAGE_PNG", "DEFAULTIMAGE_JPEG", "DEFAULTJPEG", "AGENTSERVER",
        "KEYMAP_CLASSIC", "KEYMAP_MACBOOK",
        "FORMAT", "FIND", "SEARCH", "REPLACE", "TOTRAY", "SINGLETRAY",
        "ROUND0", "ROUND1", "ROUND2", "ROUND3", "ROUND4", "ROUND5", "ROUND6"
    ]

    private func t(_ key: String) -> String {
        workbench.localization.menuTitle(key)
    }

    private func item(
        _ titleKey: String,
        command: String,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = [.command],
        verbatimTitle: Bool = false
    ) -> NSMenuItem {
        let title = verbatimTitle ? titleKey : t(titleKey)
        var resolvedKey = key
        var resolvedMods = modifiers

        // Apply custom or default shortcut (`R058`, `R100`)
        let effective = workbench.effectiveShortcut(for: command)
        if !effective.isEmpty {
            if ShortcutManager.shouldBindOnMainMenuItem(for: effective),
               let mapped = ShortcutManager.menuKeyEquivalent(for: effective) {
                resolvedKey = mapped.key
                resolvedMods = mapped.modifiers
            } else {
                resolvedKey = ""
                resolvedMods = []
            }
        } else if Self.defaultShortcuts(for: workbench.settings.keymapPreset)[command] != nil {
            // Shortcut was explicitly cleared or reassigned to a different command (`R100`)
            resolvedKey = ""
            resolvedMods = []
        }

        let mi = NSMenuItem(title: title, action: #selector(handleMenuCommand(_:)), keyEquivalent: resolvedKey)
        mi.target = self
        mi.representedObject = command
        if !resolvedKey.isEmpty {
            mi.keyEquivalentModifierMask = resolvedMods
        }
        return mi
    }

    private func submenuItem(_ titleKey: String, items: [NSMenuItem], dynamicIdentifier: String? = nil) -> NSMenuItem {
        let parent = NSMenuItem(title: t(titleKey), action: nil, keyEquivalent: "")
        let sub = NSMenu(title: dynamicIdentifier ?? t(titleKey))
        if dynamicIdentifier != nil {
            sub.delegate = self
            menuNeedsUpdate(sub)
        } else {
            for child in items {
                sub.addItem(child)
            }
        }
        parent.submenu = sub
        return parent
    }

    // MARK: - 1. macOS `TreeSheets` App Menu

    private func makeAppMenu() -> NSMenuItem {
        let root = NSMenuItem(title: "TreeSheets", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "TreeSheets")

        menu.addItem(item("About TreeSheets", command: "ABOUT"))
        menu.addItem(.separator())
        menu.addItem(item("Customize Shortcuts…", command: "CUSTKEY"))
        menu.addItem(submenuItem("Keymap Preset", items: [
            item("MacBook Modern (Zero-Fn)", command: "KEYMAP_MACBOOK"),
            item("Classic TreeSheets", command: "KEYMAP_CLASSIC")
        ]))
        menu.addItem(.separator())

        let servicesItem = NSMenuItem(title: t("Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: t("Services"))
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        menu.addItem(servicesItem)

        menu.addItem(.separator())
        let hideItem = NSMenuItem(title: t("Hide TreeSheets"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        menu.addItem(hideItem)

        let hideOthers = NSMenuItem(title: t("Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(hideOthers)

        let showAll = NSMenuItem(title: t("Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        menu.addItem(showAll)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: t("Quit TreeSheets"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        root.submenu = menu
        return root
    }

    // MARK: - 2. `File` Menu (`tsframe.h` lines 159–240)

    private func makeFileMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("File"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("File"))

        menu.addItem(item("New", command: "NEW"))
        menu.addItem(submenuItem("Templates", items: [], dynamicIdentifier: "DYNAMIC_TEMPLATES"))
        menu.addItem(makeExamplesSubmenu())
        menu.addItem(item("Open…", command: "OPEN"))
        menu.addItem(item("Close Tab", command: "CLOSE"))
        menu.addItem(submenuItem("Open Recent", items: [], dynamicIdentifier: "DYNAMIC_RECENT"))
        menu.addItem(.separator())

        menu.addItem(item("Save", command: "SAVE"))
        menu.addItem(item("Save As…", command: "SAVEAS"))
        menu.addItem(item("Save All", command: "SAVEALL"))
        menu.addItem(item("Set Password…", command: "SETPASSWORD"))
        menu.addItem(submenuItem("Auto-Export", items: [
            item("No HTML Auto-Export", command: "AUTOEXPORT_HTML_NONE"),
            item("Auto-Export HTML (With Images)", command: "AUTOEXPORT_HTML_WITH_IMAGES"),
            item("Auto-Export HTML (Without Images)", command: "AUTOEXPORT_HTML_WITHOUT_IMAGES"),
            .separator(),
            item("Auto-Export Vector PDF", command: "AUTOEXPORT_PDF")
        ]))
        menu.addItem(.separator())

        menu.addItem(item("Page Setup…", command: "PAGESETUP"))
        menu.addItem(item("Set Print Scale…", command: "PRINTSCALE"))
        menu.addItem(item("Print Preview…", command: "PRINTPREVIEW"))
        menu.addItem(item("Print…", command: "PRINT"))
        menu.addItem(.separator())

        menu.addItem(submenuItem("Export", items: [
            item("Export HTML (Tables Only)…", command: "EXPHTMLT"),
            item("Export HTML (Sidecar Images)…", command: "EXPHTMLTE"),
            item("Export HTML (Embedded Images)…", command: "EXPHTMLTI"),
            item("Export HTML (Bulleted List)…", command: "EXPHTMLB"),
            item("Export HTML (Headings Outline)…", command: "EXPHTMLO"),
            .separator(),
            item("Export Vector PDF…", command: "EXPPDF"),
            item("Export as SVG…", command: "EXPSVG"),
            item("Export 2x Retina PNG…", command: "EXPIMAGE"),
            .separator(),
            item("Export XML…", command: "EXPXML"),
            item("Export CSV…", command: "EXPCSV"),
            item("Export TSV…", command: "EXPTSV"),
            item("Export Indented Text…", command: "EXPTEXT"),
            item("Export Markdown…", command: "EXPMD"),
            item("Export JSON…", command: "EXPJSON")
        ]))

        menu.addItem(submenuItem("Import", items: [
            item("Import XML / OPML…", command: "IMPXML"),
            item("Import XML (Include Attributes)…", command: "IMPXMLA"),
            .separator(),
            item("Import Indented Text…", command: "IMPTXTI"),
            item("Import CSV…", command: "IMPTXTC"),
            item("Import Semicolon CSV…", command: "IMPTXTS"),
            item("Import TSV…", command: "IMPTXTT")
        ]))

        root.submenu = menu
        return root
    }

    private func populateTemplatesMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("Open File as Template…", command: "OPENTEMPLATE"))
        menu.addItem(item("Add Files as Templates…", command: "ADDTEMPLATE"))
        menu.addItem(item("Save Current Document as Template…", command: "ADDCURTEMPLATE"))
        menu.addItem(item("Remove Template…", command: "DETTEMPLATE"))

        let templates = workbench.settings.templates
        if !templates.isEmpty {
            menu.addItem(.separator())
            for path in templates {
                let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                let mi = item(name.isEmpty ? path : name, command: "template:\(path)", verbatimTitle: true)
                mi.toolTip = path
                menu.addItem(mi)
            }
        }
    }

    private func populateRecentMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let existing = workbench.pruneRecentFiles()
        for path in existing {
            let name = (path as NSString).lastPathComponent
            let mi = item("\(name) — \((path as NSString).deletingLastPathComponent)", command: "recent:\(path)", verbatimTitle: true)
            menu.addItem(mi)
        }
        if !existing.isEmpty {
            menu.addItem(.separator())
        }
        let clearItem = item("Clear Menu", command: "CLEARRECENT")
        clearItem.isEnabled = !existing.isEmpty
        menu.addItem(clearItem)
    }

    private func makeExamplesSubmenu() -> NSMenuItem {
        let allExamples = AppResources.allExampleNames()
        var topItems: [NSMenuItem] = []
        var contribItems: [NSMenuItem] = []
        var xmlItems: [NSMenuItem] = []

        for rel in allExamples {
            if rel.hasPrefix("contrib/") {
                let label = String(rel.dropFirst("contrib/".count))
                contribItems.append(item(label, command: "example:\(rel)", verbatimTitle: true))
            } else if rel.hasPrefix("imported_from_xml_examples/") {
                let label = String(rel.dropFirst("imported_from_xml_examples/".count))
                xmlItems.append(item(label, command: "example:\(rel)", verbatimTitle: true))
            } else {
                topItems.append(item(rel, command: "example:\(rel)", verbatimTitle: true))
            }
        }

        var combined = topItems
        if !contribItems.isEmpty {
            combined.append(.separator())
            let sub = NSMenuItem(title: "contrib (\(contribItems.count))", action: nil, keyEquivalent: "")
            let subMenu = NSMenu(title: "contrib")
            contribItems.forEach { subMenu.addItem($0) }
            sub.submenu = subMenu
            combined.append(sub)
        }
        if !xmlItems.isEmpty {
            let sub = NSMenuItem(title: "imported_from_xml_examples (\(xmlItems.count))", action: nil, keyEquivalent: "")
            let subMenu = NSMenu(title: "imported_from_xml_examples")
            xmlItems.forEach { subMenu.addItem($0) }
            sub.submenu = subMenu
            combined.append(sub)
        }
        return submenuItem("Examples", items: combined)
    }

    // MARK: - 3. `Edit` Menu (`tsframe.h` lines 242–619)

    private func makeEditMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Edit"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Edit"))

        menu.addItem(item("Cut", command: "CUT"))
        menu.addItem(item("Copy", command: "COPY"))
        menu.addItem(item("Paste", command: "PASTE"))
        menu.addItem(submenuItem("Copy Special", items: [
            item("Copy with Images", command: "COPYWI"),
            item("Copy Selection as PNG", command: "COPYBM"),
            item("Copy Selection as SVG", command: "COPYSVG"),
            item("Copy as Continuous Text", command: "COPYCT")
        ]))
        menu.addItem(submenuItem("Paste Special", items: [
            item("Paste Style Only", command: "PASTESTYLE"),
            item("Paste as Plain Text", command: "PASTETEXT"),
            item("Paste as Table (TSV)", command: "PASTETSV")
        ]))
        menu.addItem(.separator())

        menu.addItem(item("Collapse Cells", command: "COLLAPSE"))
        menu.addItem(.separator())
        menu.addItem(item("Edit Note…", command: "EDITNOTE"))
        menu.addItem(item("Undo", command: "UNDO"))
        menu.addItem(item("Redo", command: "REDO"))
        menu.addItem(.separator())

        menu.addItem(item("Delete", command: "DELETE"))
        menu.addItem(item("Delete Before", command: "BACKSPACE"))
        menu.addItem(item("Insert Row Above", command: "INSROW"))
        menu.addItem(item("Insert Row Below", command: "INSROWBELOW"))
        menu.addItem(item("Insert Column Left", command: "INSCOL"))
        menu.addItem(item("Insert Column Right", command: "INSCOLR"))
        menu.addItem(item("Delete Row", command: "DELROW"))
        menu.addItem(item("Delete Column", command: "DELCOL"))
        menu.addItem(.separator())

        menu.addItem(item("Add Subgrid", command: "ENTERGRID"))
        menu.addItem(item("New Subgrid (Custom Size)…", command: "ENTERGRIDN"))
        menu.addItem(item("Remove Subgrid", command: "DELGRID"))
        menu.addItem(item("Wrap in Parent", command: "WRAP"))
        menu.addItem(.separator())

        menu.addItem(item("Fold / Unfold Subgrid", command: "FOLD"))
        menu.addItem(item("Fold All Subgrids", command: "FOLDALL"))
        menu.addItem(item("Unfold All Subgrids", command: "UNFOLDALL"))
        menu.addItem(.separator())

        menu.addItem(submenuItem("Selection", items: [
            item("Move to Next Cell", command: "NEXT"),
            item("Move to Previous Cell", command: "PREV"),
            .separator(),
            item("Select All", command: "SELECTALL"),
            .separator(),
            item("Move Selection Left", command: "LEFT"),
            item("Move Selection Right", command: "RIGHT"),
            item("Move Selection Up", command: "UP"),
            item("Move Selection Down", command: "DOWN"),
            .separator(),
            item("Move Cells Left", command: "MLEFT"),
            item("Move Cells Right", command: "MRIGHT"),
            item("Move Cells Up", command: "MUP"),
            item("Move Cells Down", command: "MDOWN"),
            .separator(),
            item("Extend Selection Left", command: "SLEFT"),
            item("Extend Selection Right", command: "SRIGHT"),
            item("Extend Selection Up", command: "SUP"),
            item("Extend Selection Down", command: "SDOWN"),
            .separator(),
            item("Extend Selection Full Rows", command: "SROWS"),
            item("Extend Selection Rows Left", command: "SCLEFT"),
            item("Extend Selection Rows Right", command: "SCRIGHT"),
            .separator(),
            item("Extend Selection Full Columns", command: "SCOLS"),
            item("Extend Selection Columns Up", command: "SCUP"),
            item("Extend Selection Columns Down", command: "SCDOWN"),
            .separator(),
            item("Select Parent", command: "CANCELEDIT"),
            item("Select First Child", command: "ENTERGRID"),
            .separator(),
            item("Jump to Matching Cell", command: "LINK"),
            item("Jump to Matching Cell (Reverse)", command: "LINKREV"),
            item("Jump to Matching Image", command: "LINKIMG"),
            item("Jump to Matching Image (Reverse)", command: "LINKIMGREV")
        ]))

        menu.addItem(submenuItem("Grid Reorganization", items: [
            item("Transpose Grid", command: "TRANSPOSE"),
            item("Sort Ascending", command: "SORT"),
            item("Sort Descending", command: "SORTD"),
            item("Hierarchy Swap (F8)", command: "HSWAP"),
            item("Hierarchify", command: "HIFY"),
            item("Flatten Hierarchy", command: "FLATTEN")
        ]))

        menu.addItem(submenuItem("Layout & Render Style", items: [
            item("Vertical + Grid Style", command: "V_GS"),
            item("Vertical + Bubble Style", command: "V_BS"),
            item("Vertical + Line Style", command: "V_LS"),
            .separator(),
            item("Horizontal + Grid Style", command: "H_GS"),
            item("Horizontal + Bubble Style", command: "H_BS"),
            item("Horizontal + Line Style", command: "H_LS"),
            .separator(),
            item("Grid Draw Style", command: "GS"),
            item("Bubble Draw Style", command: "BS"),
            item("Line Draw Style", command: "LS"),
            .separator(),
            item("Toggle Child Orientation", command: "TEXTGRID")
        ]))

        menu.addItem(submenuItem("Image Operations", items: [
            item("Add Image…", command: "IMAGE"),
            item("Save Selected Image(s) to Disk…", command: "IMAGESVA"),
            item("Copy Selected Image Bitmap", command: "IMAGECOPY"),
            .separator(),
            item("Resize Image in Current View…", command: "IMGRESIZE"),
            item("Resample Image Pixels (%)…", command: "IMAGESCP"),
            item("Resample Image Pixels (Width)…", command: "IMAGESCW"),
            item("Scale Image in Current View (%)…", command: "IMAGESCF"),
            item("Reset Image View Scale", command: "IMAGESCN"),
            .separator(),
            item("Convert Image to JPEG", command: "SAVE_AS_JPEG"),
            item("Convert Image to PNG", command: "SAVE_AS_PNG"),
            .separator(),
            item("Repeat Last Image", command: "LASTIMAGE"),
            item("Remove Image", command: "IMAGER")
        ]))

        menu.addItem(submenuItem("Browsing", items: [
            item("Open Link", command: "BROWSE"),
            item("Open File", command: "BROWSEF"),
            item("Edit Hyperlink…", command: "HYPERLINK")
        ]))

        menu.addItem(submenuItem("Text Editing", items: [
            item("Cursor Left", command: "LEFT"),
            item("Cursor Right", command: "RIGHT"),
            item("Word Left", command: "MLEFT"),
            item("Word Right", command: "MRIGHT"),
            .separator(),
            item("Edit Cell", command: "ENTERCELL"),
            item("Edit Cell (Jump to End)", command: "ENTERCELL_JUMPTOEND"),
            item("Progress to First Cell in New Row", command: "ENTERCELL_JUMPTOSTART"),
            item("Progress to Next Cell on Right", command: "PROGRESSCELL"),
            item("Split Cell at Caret", command: "SPLITCELL")
        ]))

        menu.addItem(submenuItem("Text Sizing", items: [
            item("Increase Text Size", command: "INCSIZE"),
            item("Decrease Text Size", command: "DECSIZE"),
            item("Increase Text Size (No Subgrids)", command: "INCSIZENH"),
            item("Decrease Text Size (No Subgrids)", command: "DECSIZENH"),
            item("Reset Text Size", command: "RESETSIZE"),
            item("Shrink Sub-grids", command: "MINISIZE"),
            .separator(),
            item("Increase Column Width", command: "INCWIDTH"),
            item("Decrease Column Width", command: "DECWIDTH"),
            item("Increase Column Width (No Subgrids)", command: "INCWIDTHNH"),
            item("Decrease Column Width (No Subgrids)", command: "DECWIDTHNH"),
            item("Reset Column Width", command: "RESETWIDTH")
        ]))

        menu.addItem(submenuItem("Text Style", items: [
            item("Bold", command: "BOLD"),
            item("Italic", command: "ITALIC"),
            item("Monospace", command: "TT"),
            item("Underline", command: "UNDERLINE"),
            item("Strikethrough", command: "STRIKETHROUGH"),
            item("Toggle Checkbox", command: "TOGGLECHECK"),
            .separator(),
            submenuItem("Alignment", items: [
                item("Align Auto", command: "ALIGNAUTO"),
                item("Align Left", command: "ALIGNLEFT"),
                item("Align Center", command: "ALIGNCENTER"),
                item("Align Right", command: "ALIGNRIGHT"),
                .separator(),
                item("Vertical Align Auto", command: "VALIGNAUTO"),
                item("Align Top", command: "ALIGNTOP"),
                item("Align Middle", command: "ALIGNMIDDLE"),
                item("Align Bottom", command: "ALIGNBOTTOM")
            ]),
            .separator(),
            item("Reset Text Style", command: "RESETSTYLE"),
            item("Reset Colors", command: "RESETCOLOR"),
            .separator(),
            item("Apply Last Cell Color", command: "LASTCELLCOLOR"),
            item("Apply Last Text Color", command: "LASTTEXTCOLOR"),
            item("Apply Last Border Color", command: "LASTBORDCOLOR"),
            item("Open Cell Colors", command: "OPENCELLCOLOR"),
            item("Open Text Colors", command: "OPENTEXTCOLOR"),
            item("Open Border Colors", command: "OPENBORDCOLOR"),
            item("Open Image Dropdown", command: "OPENIMGDROPDOWN")
        ]))

        let borderItems = (0...5).map { d in
            item("Border \(d)", command: "BORD\(d)")
        }
        menu.addItem(submenuItem("Grid spacing", items: borderItems))

        menu.addItem(submenuItem("Tags", items: [], dynamicIdentifier: "DYNAMIC_TAGS"))

        root.submenu = menu
        return root
    }

    private func populateTagsMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("Add Cell Text as Tag", command: "TAGADD"))
        menu.addItem(item("Remove Cell Text from Tags", command: "TAGREMOVE"))
        let tags = workbench.activeDocument?.doc.tags.map(\.name) ?? []
        if !tags.isEmpty {
            menu.addItem(.separator())
            for tag in tags {
                menu.addItem(item(tag, command: "tag:\(tag)", verbatimTitle: true))
            }
        }
    }

    // MARK: - 4. `Search` Menu (`tsframe.h` lines 623–643)

    private func makeSearchMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Search"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Search"))

        menu.addItem(item("Find…", command: "FIND"))
        menu.addItem(item("Case Sensitive", command: "CASESENSITIVESEARCH"))
        menu.addItem(item("Current View Only", command: "RESTRICTVIEW"))
        menu.addItem(.separator())
        menu.addItem(item("Find Next", command: "SEARCHNEXT"))
        menu.addItem(item("Find Previous", command: "SEARCHPREV"))
        menu.addItem(.separator())
        menu.addItem(item("Find & Replace…", command: "REPLACE"))
        menu.addItem(item("Replace in Current Selection", command: "REPLACEONCE"))
        menu.addItem(item("Replace in Current Selection & Jump Next", command: "REPLACEONCEJ"))
        menu.addItem(item("Replace all", command: "REPLACEALL"))

        root.submenu = menu
        return root
    }

    // MARK: - 5. `View` Menu (`tsframe.h` lines 644–724)

    private func makeViewMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("View"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("View"))

        menu.addItem(item("Zoom In", command: "ZOOMIN"))
        menu.addItem(item("Zoom Out", command: "ZOOMOUT"))
        menu.addItem(item("Previous Sibling Subgrid", command: "PREVSIBLING"))
        menu.addItem(item("Next Sibling Subgrid", command: "NEXTSIBLING"))
        menu.addItem(item("Quick Jump to Subgrid…", command: "QUICKJUMP"))
        menu.addItem(item("Back in View History", command: "VIEWBACK"))
        menu.addItem(item("Forward in View History", command: "VIEWFORWARD"))
        menu.addItem(item("Command Palette…", command: "COMMANDPALETTE"))
        menu.addItem(submenuItem("Hierarchy Transition", items: [], dynamicIdentifier: "DYNAMIC_TRANSITIONS"))
        menu.addItem(.separator())

        menu.addItem(item("Increase Base Font Size", command: "INCFONTSIZE"))
        menu.addItem(item("Decrease Base Font Size", command: "DECFONTSIZE"))
        menu.addItem(item("Reset Base Font Size", command: "RESETFONTSIZE"))
        menu.addItem(.separator())

        menu.addItem(item("Next Tab", command: "NEXTFILE"))
        menu.addItem(item("Previous Tab", command: "PREVFILE"))
        menu.addItem(item("Split Pane Right", command: "SPLITHORIZONTAL"))
        menu.addItem(item("Split Pane Down", command: "SPLITVERTICAL"))
        menu.addItem(item("Duplicate View in Split Right", command: "CLONESPLITHORIZONTAL"))
        menu.addItem(item("Close Split Pane", command: "CLOSESPLIT"))
        menu.addItem(.separator())

        menu.addItem(item("Toggle Format Inspector", command: "FORMAT"))
        menu.addItem(item("Toggle Full Screen", command: "FULLSCREEN"))
        menu.addItem(item("Fit Document to Viewport", command: "SCALED"))
        menu.addItem(.separator())

        menu.addItem(submenuItem("Scroll Sheet", items: [
            item("Scroll Up", command: "AUP"),
            item("Scroll Down", command: "ADOWN"),
            item("Scroll Left", command: "ALEFT"),
            item("Scroll Right", command: "ARIGHT")
        ]))

        menu.addItem(submenuItem("Filter", items: [
            item("Clear Filter", command: "FILTEROFF"),
            item("Filter by Search Term", command: "FILTERS"),
            .separator(),
            item("Filter by Date Range…", command: "FILTERRANGE"),
            item("Filter Recent Edits (5%)", command: "FILTER5"),
            item("Filter Recent Edits (10%)", command: "FILTER10"),
            item("Filter Recent Edits (20%)", command: "FILTER20"),
            item("Filter Recent Edits (50%)", command: "FILTER50"),
            item("More Recent Edits (+1%)", command: "FILTERM"),
            item("Fewer Recent Edits (-1%)", command: "FILTERL"),
            .separator(),
            item("Filter Same Background", command: "FILTERBYCELLBG"),
            item("Filter Same Style", command: "FILTERBYSTYLE"),
            item("Filter Same Text", command: "FILTERBYTEXT"),
            item("Filter Cells with Notes", command: "FILTERNOTE"),
            item("Filter by Tag…", command: "FILTERBYTAGS"),
            .separator(),
            item("Next Filtered Cell", command: "FILTERMATCHNEXT"),
            .separator(),
            item("Show Matching Full Rows", command: "FILTERSHOWROWS"),
            item("Show Matching Subgrids", command: "FILTERSHOWSUBGRIDS"),
            item("Filter Union Mode", command: "FILTERUNION")
        ]))

        root.submenu = menu
        return root
    }

    private func populateTransitionsMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        for plugin in HierarchyTransitionRegistry.shared.allPlugins {
            let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
            let cmdID = "transition:\(plugin.id)"
            let effective = workbench.effectiveShortcut(for: cmdID)
            let mi = item(plugin.displayName, command: cmdID, verbatimTitle: !isBuiltIn)
            let desc = isBuiltIn ? workbench.localization.tr(plugin.descriptionText) : plugin.descriptionText
            if !effective.isEmpty && !ShortcutManager.shouldBindOnMainMenuItem(for: effective) {
                let badge = ShortcutManager.displayString(for: effective)
                mi.toolTip = desc.isEmpty ? badge : "\(desc) (\(badge))"
            } else {
                mi.toolTip = desc
            }
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        menu.addItem(item("Show Spatial Depth HUD", command: "SHOWDEPTHHUD"))
        menu.addItem(item("Show Spatial Minimap", command: "SHOWMINIMAP"))
        menu.addItem(.separator())
        menu.addItem(item("Manage Plugins…", command: "MANAGEPLUGINS"))
        menu.addItem(item("Install Plugin…", command: "INSTALLPLUGIN"))
        menu.addItem(item("Reload Plugins", command: "RELOADPLUGINS"))
        menu.addItem(item("Open Plugins Folder…", command: "OPENPLUGINSFOLDER"))
    }

    // MARK: - 6. `Options` Menu (`tsframe.h` lines 740–844)

    private func makeOptionsMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Options"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Options"))

        menu.addItem(item("Font…", command: "SELECT_FONT"))
        menu.addItem(item("Typewriter Font…", command: "SET_FIXED_FONT"))
        menu.addItem(item("Customize Shortcuts…", command: "CUSTKEY"))
        menu.addItem(submenuItem("Keymap Preset", items: [
            item("MacBook Modern (Zero-Fn)", command: "KEYMAP_MACBOOK"),
            item("Classic TreeSheets", command: "KEYMAP_CLASSIC")
        ]))

        var langItems: [NSMenuItem] = [
            item("Change language...", command: "SETLANG"),
            .separator(),
            item("System Default", command: "lang:"),
            .separator(),
            item("English", command: "lang:en"),
            item("Simplified Chinese", command: "lang:zh_CN"),
            item("Traditional Chinese", command: "lang:zh_TW")
        ]
        let extraCatalogs = AppResources.availableTranslationCatalogs().filter { !["zh_CN", "zh_TW"].contains($0) }
        if !extraCatalogs.isEmpty {
            langItems.append(.separator())
            for cat in extraCatalogs {
                let display = workbench.localization.displayName(forLanguageCode: cat)
                langItems.append(item(display, command: "lang:\(cat)", verbatimTitle: true))
            }
        }
        menu.addItem(submenuItem("Language", items: langItems))
        menu.addItem(item("Default Column Width…", command: "DEFAULTMAXCOLWIDTH"))
        menu.addItem(.separator())

        menu.addItem(item("Colors…", command: "COLORS"))
        menu.addItem(item("Set Custom Color from Cell Background", command: "COLCELL"))
        menu.addItem(item("Document Background Color…", command: "DEFBGCOL"))
        menu.addItem(.separator())

        menu.addItem(item("Reset Toolbar", command: "RESETPERSPECTIVE"))
        menu.addItem(item("Toggle Toolbar", command: "SHOWTBAR"))
        menu.addItem(item("Toggle Status Bar", command: "SHOWSBAR"))
        menu.addItem(item("Tabs at Bottom", command: "BOTTOMTABS"))
        menu.addItem(item("Minimize to Tray", command: "TOTRAY"))
        menu.addItem(item("Single-Click Restore from Tray", command: "SINGLETRAY"))
        menu.addItem(item("Minimize on Close", command: "MINCLOSE"))
        menu.addItem(item("Start Minimized", command: "STARTMINIMIZED"))
        menu.addItem(item("Global Shortcut (Ctrl+Alt+Shift+Space)", command: "GLOBALKEY"))
        menu.addItem(.separator())

        menu.addItem(item("Ctrl/Cmd Wheel Zooms View", command: "ZOOMSCR"))
        menu.addItem(item("Thin Insertion Selection", command: "THINSELC"))
        menu.addItem(item("Hover Zoom", command: "HOVERZOOM"))
        menu.addItem(item("Hover Cell Shadow", command: "HOVERSHADOW"))
        menu.addItem(.separator())

        menu.addItem(item("Create .bak Backup on Save", command: "MAKEBAKS"))
        menu.addItem(item("Auto-Save Recovery Copies", command: "AUTOSAVE"))
        menu.addItem(item("Save on Minimize and Exit", command: "SAVEDISMISS"))
        menu.addItem(item("Auto-Reload Modified Files", command: "FSWATCH"))
        menu.addItem(submenuItem("Default Image Format", items: [
            item("Default Image Format: PNG", command: "DEFAULTIMAGE_PNG"),
            item("Default Image Format: JPEG", command: "DEFAULTIMAGE_JPEG")
        ]))
        menu.addItem(item("Copy Without Tiny Cells and Sub-grids", command: "FLATCOPY"))
        menu.addItem(.separator())

        menu.addItem(item("Centered Document", command: "CENTERED"))
        menu.addItem(item("Auto-Shrink Nested Text", command: "SHRINKTEXT"))
        menu.addItem(item("Fast Line Rendering", command: "FASTRENDER"))
        menu.addItem(item("Colored Inner Borders", command: "INNERBORDERCOLOR"))
        menu.addItem(item("Invert Dark Appearance", command: "INVERTRENDER"))
        let roundItems: [NSMenuItem] = (0...6).map { r in
            item("Radius \(r)", command: "ROUND\(r)")
        }
        menu.addItem(submenuItem("Corner Roundness", items: roundItems))

        root.submenu = menu
        return root
    }

    // MARK: - 7. `Script` Menu (`tsframe.h` lines 2531–2554)

    private func makeScriptMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Script"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "DYNAMIC_SCRIPTS")
        menu.delegate = self
        populateScriptMenu(menu)
        root.submenu = menu
        return root
    }

    private func populateScriptMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("Run Lobster Script File…", command: "RUNSCRIPT"))
        menu.addItem(item("Run Lobster Code…", command: "RUNSCRIPTCODE"))
        menu.addItem(item("Add Script to Menu…", command: "ADDSCRIPT"))
        menu.addItem(item("Remove Script from Menu…", command: "DETSCRIPT"))
        menu.addItem(item("Enable Agent Socket Server", command: "AGENTSERVER"))
        menu.addItem(.separator())
        menu.addItem(item("Manage Plugins…", command: "MANAGEPLUGINS"))
        menu.addItem(item("Install Plugin…", command: "INSTALLPLUGIN"))

        let bundled = AppResources.allBundledScriptNames()
        let userScripts = workbench.settings.userScripts
        if !bundled.isEmpty || !userScripts.isEmpty {
            menu.addItem(.separator())
            for name in bundled {
                let label = (name as NSString).deletingPathExtension
                menu.addItem(item(label, command: "script:\(name)", verbatimTitle: true))
            }
            for path in userScripts {
                let label = (path as NSString).lastPathComponent
                menu.addItem(item(label, command: "userscript:\(path)", verbatimTitle: true))
            }
        }

        let pluginScripts = workbench.enabledScriptPlugins
        if !pluginScripts.isEmpty {
            menu.addItem(.separator())
            for plugin in pluginScripts {
                let cmdID = "pluginscript:\(plugin.id)"
                let effective = workbench.effectiveShortcut(for: cmdID)
                let mi = item(plugin.displayName, command: cmdID, verbatimTitle: true)
                if !effective.isEmpty && !ShortcutManager.shouldBindOnMainMenuItem(for: effective) {
                    let badge = ShortcutManager.displayString(for: effective)
                    mi.toolTip = plugin.descriptionText.isEmpty ? badge : "\(plugin.descriptionText) (\(badge))"
                } else {
                    mi.toolTip = plugin.descriptionText
                }
                menu.addItem(mi)
            }
        }
    }

    // MARK: - 8. `Program` Menu (`tsframe.h` lines 845–858)

    private func makeProgramMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Program"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Program"))

        menu.addItem(item("Execute Program", command: "EXECUTE"))
        menu.addItem(submenuItem("Mark as", items: [
            item("Mark as Data", command: "MARKDATA"),
            item("Mark as Operation Code", command: "MARKCODE"),
            item("Mark as Variable Assign", command: "MARKVARD"),
            item("Mark as Variable Read (Horizontal View)", command: "MARKVARU"),
            item("Mark as Horizontal View", command: "MARKVIEWH"),
            item("Mark as Vertical View", command: "MARKVIEWV"),
            item("Mark as Formula (=)", command: "MARKFORMULA")
        ]))
        menu.addItem(item("Freeze Formula to Data", command: "CONVERTDATA"))
        menu.addItem(item("Clear Program Views", command: "CLRVIEW"))

        root.submenu = menu
        return root
    }

    // MARK: - 9. `Window` Menu

    private func makeWindowMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Window"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "DYNAMIC_WINDOW")
        menu.delegate = self
        populateWindowMenu(menu)
        root.submenu = menu
        return root
    }

    private func populateWindowMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let minItem = NSMenuItem(title: t("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let zoomItem = NSMenuItem(title: t("Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        menu.addItem(minItem)
        menu.addItem(zoomItem)
        menu.addItem(.separator())
        menu.addItem(item("Next Tab", command: "NEXTFILE"))
        menu.addItem(item("Previous Tab", command: "PREVFILE"))
        menu.addItem(item("Split Pane Right", command: "SPLITHORIZONTAL"))
        menu.addItem(item("Split Pane Down", command: "SPLITVERTICAL"))
        menu.addItem(item("Close Split Pane", command: "CLOSESPLIT"))

        if !workbench.documents.isEmpty {
            menu.addItem(.separator())
            for doc in workbench.documents {
                let label = (doc.name.isEmpty ? t("Untitled") : doc.name) + doc.modifiedMark
                menu.addItem(item(label, command: "tab:\(doc.id)", verbatimTitle: true))
            }
        }
    }

    // MARK: - 10. `Help` Menu (`tsframe.h` lines 859–877)

    private func makeHelpMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Help"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Help"))

        menu.addItem(item("About TreeSheets", command: "ABOUT"))
        menu.addItem(item("Check for Updates…", command: "CHECKUPDATES"))
        menu.addItem(.separator())
        menu.addItem(item("Interactive Tutorial", command: "HELP"))
        menu.addItem(item("MacBook Modern Tutorial", command: "HELP_MACBOOK_TUTORIAL"))
        menu.addItem(item("Shortcut Cheat Sheet", command: "HELP_SHORTCUT_CHEATSHEET"))
        menu.addItem(item("Formula & Program Reference", command: "HELP_OP_REF"))
        menu.addItem(item("Open example...", command: "HELP_EXAMPLES"))
        menu.addItem(.separator())
        menu.addItem(item("Tutorial Webpage", command: "TUTORIALWEBPAGE"))
        menu.addItem(item("Lobster Script Reference", command: "SCRIPTREFERENCE"))

        root.submenu = menu
        return root
    }
}
