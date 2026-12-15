import AppKit
import Combine
import Foundation
import TreeSheetsCore

/// Builds and dynamically validates the complete native macOS `NSMenu` bar (`R054`, `R055`, `R056`).
@MainActor
final class AppMenuController: NSObject, NSMenuItemValidation, NSMenuDelegate {
    private unowned let workbench: WorkbenchState
    private var cancellables = Set<AnyCancellable>()

    init(workbench: WorkbenchState) {
        self.workbench = workbench
        super.init()

        // Rebuild menu bar immediately whenever interface language changes (`R055`, `R056`)
        workbench.localization.$resolvedCatalog
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.installMainMenu()
                    self?.workbench.updateWindowTitle()
                }
            }
            .store(in: &cancellables)
    }

    func installMainMenu() {
        let mainMenu = NSMenu(title: "MainMenu")
        mainMenu.addItem(makeAppMenu())
        mainMenu.addItem(makeFileMenu())
        mainMenu.addItem(makeEditMenu())
        mainMenu.addItem(makeInsertMenu())
        mainMenu.addItem(makeFormatMenu())
        mainMenu.addItem(makeGridMenu())
        mainMenu.addItem(makeViewMenu())
        mainMenu.addItem(makeSearchAndFilterMenu())
        mainMenu.addItem(makeProgramAndScriptMenu())
        mainMenu.addItem(makeOptionsMenu())
        mainMenu.addItem(makeWindowMenu())
        mainMenu.addItem(makeHelpMenu())

        NSApp.mainMenu = mainMenu
        if let windowSub = mainMenu.item(at: 10)?.submenu {
            NSApp.windowsMenu = windowSub
        }
        if let helpSub = mainMenu.item(at: 11)?.submenu {
            NSApp.helpMenu = helpSub
        }
    }

    // MARK: - NSMenuDelegate (Refresh Dynamic Submenus Before Opening)

    func menuNeedsUpdate(_ menu: NSMenu) {
        switch menu.title {
        case "DYNAMIC_RECENT":
            populateRecentMenu(menu)
        case "DYNAMIC_TAGS":
            populateTagsMenu(menu)
        case "DYNAMIC_SCRIPTS":
            populateProgramAndScriptMenu(menu)
        case "DYNAMIC_WINDOW":
            populateWindowMenu(menu)
        default:
            break
        }
    }

    // MARK: - NSMenuItemValidation (Live Checkmarks & Enabled States)

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let cmd = menuItem.representedObject as? String else {
            return true
        }

        // Checkmark state
        if Self.checkableCommands.contains(cmd)
            || cmd.hasPrefix("ROUND")
            || cmd.hasPrefix("BORD")
            || cmd.hasPrefix("MARK")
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
            } else {
                menuItem.state = workbench.isCommandChecked(cmd) ? .on : .off
            }
        } else if cmd.hasPrefix("tab:") {
            let tabID = String(cmd.dropFirst(4))
            menuItem.state = (workbench.activeDocument?.id == tabID) ? .on : .off
        }

        // Enabled state
        guard let doc = workbench.activeDocument else {
            return ["NEW", "OPEN", "ABOUT", "HELP", "HELP_OP_REF"].contains(cmd) || cmd.hasPrefix("example:") || cmd.hasPrefix("lang:")
        }

        switch cmd {
        case "UNDO":
            return doc.canUndo
        case "REDO":
            return doc.canRedo
        case "ZOOMOUT":
            return !doc.doc.view.isEmpty
        case "SEARCHNEXT", "SEARCHPREV", "REPLACEONCE", "REPLACEONCEJ", "REPLACEALL":
            return !workbench.settings.viewOptions.search.isEmpty
        case "FILTERCLEAR", "FILTERMATCHNEXT":
            return doc.filtered != nil
        case "CLOSESPLIT":
            return (workbench.tabLayout?.groups.count ?? 1) > 1
        case "HYPERLINK", "EDITNOTE", "OPENLINK", "LINK", "LINKIMG", "GOTOIMAGE":
            return doc.one != nil
        case "IMGRESIZE":
            return doc.one?.image ?? -1 >= 0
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
        let recursive = NSEvent.modifierFlags.contains(.shift) && !sender.keyEquivalentModifierMask.contains(.shift)
        workbench.runCommand(cmd, recursive: recursive)
    }

    // MARK: - Menu Construction Helpers

    private static let checkableCommands: Set<String> = [
        "BOLD", "ITALIC", "UNDERLINE", "STRIKETHROUGH", "TT",
        "ALIGNAUTO", "ALIGNLEFT", "ALIGNCENTER", "ALIGNRIGHT",
        "VALIGNAUTO", "ALIGNTOP", "ALIGNMIDDLE", "ALIGNBOTTOM",
        "STYLEGRID", "STYLEBUBBLE", "STYLELINE", "ORIENTATION", "TOGGLECHECK",
        "SHOWTBAR", "SHOWSBAR", "BOTTOMTABS", "CENTERED", "THINSELC",
        "SHRINKTEXT", "FASTRENDER", "INNERBORDERCOLOR", "INVERTRENDER",
        "SCALED", "CASESENSITIVESEARCH", "RESTRICTVIEW", "MAKEBAKS",
        "AUTOSAVE", "FSWATCH", "SAVEDISMISS", "MINIMIZEONCLOSE",
        "HOVERZOOM", "HOVERSHADOW", "ZOOMSCR", "FLATCOPY",
        "FILTERSHOWROWS", "FILTERSHOWSUBGRIDS", "FILTERUNION",
        "DEFAULTIMAGE_PNG", "DEFAULTIMAGE_JPEG", "AGENTSERVER",
        "FORMAT", "FIND", "REPLACE"
    ]

    private func t(_ key: String) -> String {
        workbench.localization.tr(key)
    }

    private func item(
        _ titleKey: String,
        command: String,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = [.command],
        verbatimTitle: Bool = false
    ) -> NSMenuItem {
        let title = verbatimTitle ? titleKey : t(titleKey)
        let mi = NSMenuItem(title: title, action: #selector(handleMenuCommand(_:)), keyEquivalent: key)
        mi.target = self
        mi.representedObject = command
        if !key.isEmpty {
            mi.keyEquivalentModifierMask = modifiers
        }
        return mi
    }

    private func submenuItem(_ titleKey: String, items: [NSMenuItem], dynamicIdentifier: String? = nil) -> NSMenuItem {
        let parent = NSMenuItem(title: t(titleKey), action: nil, keyEquivalent: "")
        let sub = NSMenu(title: dynamicIdentifier ?? t(titleKey))
        if dynamicIdentifier != nil {
            sub.delegate = self
        }
        for child in items {
            sub.addItem(child)
        }
        parent.submenu = sub
        return parent
    }

    // MARK: - 1. App Menu

    private func makeAppMenu() -> NSMenuItem {
        let root = NSMenuItem(title: "TreeSheets", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "TreeSheets")

        menu.addItem(item("About TreeSheets", command: "ABOUT"))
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

    // MARK: - 2. File Menu (With Open Recent & All 37 Bundled Examples!)

    private func makeFileMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("File"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("File"))

        menu.addItem(item("New", command: "NEW", key: "n"))
        menu.addItem(item("Open…", command: "OPEN", key: "o"))
        menu.addItem(submenuItem("Open Recent", items: [], dynamicIdentifier: "DYNAMIC_RECENT"))
        menu.addItem(makeExamplesSubmenu())
        menu.addItem(.separator())

        menu.addItem(item("Save", command: "SAVE", key: "s"))
        menu.addItem(item("Save As…", command: "SAVEAS", key: "S", modifiers: [.command, .shift]))
        menu.addItem(item("Save All", command: "SAVEALL", key: "s", modifiers: [.command, .option]))
        menu.addItem(item("Set Password…", command: "SETPASSWORD"))
        menu.addItem(.separator())

        menu.addItem(submenuItem("Auto-Export", items: [
            item("No HTML Auto-Export", command: "AUTOEXPORT_HTML_NONE"),
            item("Auto-Export HTML (With Images)", command: "AUTOEXPORT_HTML_WITH_IMAGES"),
            item("Auto-Export HTML (Without Images)", command: "AUTOEXPORT_HTML_WITHOUT_IMAGES"),
            .separator(),
            item("Auto-Export Vector PDF", command: "AUTOEXPORT_PDF")
        ]))

        menu.addItem(submenuItem("Import", items: [
            item("Import XML / OPML…", command: "IMPXML"),
            item("Import XML (Include Attributes)…", command: "IMPXMLA"),
            .separator(),
            item("Import CSV…", command: "IMPTXTC"),
            item("Import TSV…", command: "IMPTXTT"),
            item("Import Indented Text…", command: "IMPTXTI")
        ]))

        menu.addItem(submenuItem("Export", items: [
            item("Export HTML (Sidecar Images)…", command: "EXPHTMLTE"),
            item("Export HTML (Embedded Images)…", command: "EXPHTMLTI"),
            item("Export HTML (Tables Only)…", command: "EXPHTMLT"),
            item("Export HTML (Bulleted List)…", command: "EXPHTMLB"),
            item("Export HTML (Headings Outline)…", command: "EXPHTMLO"),
            .separator(),
            item("Export Vector PDF…", command: "EXPPDF", key: "e", modifiers: [.command, .shift]),
            item("Export 2x Retina PNG…", command: "EXPIMAGE"),
            .separator(),
            item("Export XML…", command: "EXPXML"),
            item("Export CSV…", command: "EXPCSV"),
            item("Export TSV…", command: "EXPTSV"),
            item("Export Indented Text…", command: "EXPTEXT"),
            item("Export Markdown…", command: "EXPMD"),
            item("Export JSON…", command: "EXPJSON")
        ]))

        menu.addItem(.separator())
        menu.addItem(item("Page Setup…", command: "PAGESETUP", key: "P", modifiers: [.command, .shift]))
        menu.addItem(item("Print…", command: "PRINT", key: "p"))
        menu.addItem(.separator())
        menu.addItem(item("Close Tab", command: "CLOSE", key: "w"))

        root.submenu = menu
        return root
    }

    private func populateRecentMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let existing = workbench.settings.recentFiles.filter { FileManager.default.isReadableFile(atPath: $0) }
        if existing.isEmpty {
            let empty = NSMenuItem(title: "—", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for path in existing {
            let name = (path as NSString).lastPathComponent
            let mi = item("\(name) — \((path as NSString).deletingLastPathComponent)", command: "recent:\(path)", verbatimTitle: true)
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        menu.addItem(item("Clear Recent", command: "CLEARRECENT"))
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
        return submenuItem("Open Example", items: combined)
    }

    // MARK: - 3. Edit Menu

    private func makeEditMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Edit"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Edit"))

        menu.addItem(item("Undo", command: "UNDO", key: "z"))
        menu.addItem(item("Redo", command: "REDO", key: "Z", modifiers: [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Cut", command: "CUT", key: "x"))
        menu.addItem(item("Copy", command: "COPY", key: "c"))
        menu.addItem(item("Copy with Images", command: "COPYWI"))
        menu.addItem(item("Copy as Continuous Text", command: "COPYCT"))
        menu.addItem(item("Copy Selection as PNG", command: "COPYBM"))
        menu.addItem(item("Paste", command: "PASTE", key: "v"))
        menu.addItem(item("Paste Style Only", command: "PASTESTYLE", key: "V", modifiers: [.command, .shift]))
        menu.addItem(item("Paste as Table (TSV)", command: "PASTETSV"))
        menu.addItem(.separator())
        menu.addItem(item("Select All", command: "SELECTALL", key: "a"))
        menu.addItem(item("Edit Cell", command: "ENTERCELL"))
        menu.addItem(item("Delete", command: "DELETE"))

        root.submenu = menu
        return root
    }

    // MARK: - 4. Insert Menu

    private func makeInsertMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Insert"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Insert"))

        menu.addItem(item("Add Subgrid", command: "ENTERGRID", key: "g", modifiers: [.command, .option]))
        menu.addItem(item("New Subgrid (Custom Size)…", command: "ENTERGRIDN"))
        menu.addItem(item("Remove Subgrid", command: "DELGRID"))
        menu.addItem(.separator())
        menu.addItem(item("Add Image…", command: "IMAGE"))
        menu.addItem(item("Repeat Last Image", command: "LASTIMAGE"))
        menu.addItem(item("Remove Image", command: "IMAGER"))
        menu.addItem(.separator())
        menu.addItem(item("Edit Hyperlink…", command: "HYPERLINK", key: "k"))
        menu.addItem(item("Open Link", command: "OPENLINK", key: "o", modifiers: [.command, .shift]))
        menu.addItem(item("Jump to Matching Cell", command: "LINK"))
        menu.addItem(item("Jump to Matching Image", command: "GOTOIMAGE"))
        menu.addItem(.separator())
        menu.addItem(item("Edit Note…", command: "EDITNOTE", key: "e"))
        menu.addItem(item("Toggle Checkbox", command: "TOGGLECHECK", key: "t", modifiers: [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Add Cell as Tag", command: "TAGADD"))
        menu.addItem(item("Remove Tag", command: "TAGREMOVE"))
        menu.addItem(submenuItem("Tags", items: [], dynamicIdentifier: "DYNAMIC_TAGS"))

        root.submenu = menu
        return root
    }

    private func populateTagsMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let tags = workbench.activeDocument?.doc.tags.map(\.name) ?? []
        if tags.isEmpty {
            let empty = NSMenuItem(title: "—", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for tag in tags {
            menu.addItem(item(tag, command: "tag:\(tag)", verbatimTitle: true))
        }
    }

    // MARK: - 5. Format Menu

    private func makeFormatMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Format"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Format"))

        menu.addItem(item("Bold", command: "BOLD", key: "b"))
        menu.addItem(item("Italic", command: "ITALIC", key: "i"))
        menu.addItem(item("Underline", command: "UNDERLINE", key: "u"))
        menu.addItem(item("Strikethrough", command: "STRIKETHROUGH"))
        menu.addItem(item("Monospace", command: "TT", key: "t", modifiers: [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("Reset Text Style", command: "RESETSTYLE"))
        menu.addItem(item("Reset Colors", command: "RESETCOLOR"))
        menu.addItem(.separator())

        menu.addItem(submenuItem("Relative size", items: [
            item("Increase Text Size", command: "INCSIZE", key: "+", modifiers: [.command]),
            item("Decrease Text Size", command: "DECSIZE", key: "-", modifiers: [.command]),
            item("Reset Text Size", command: "RESETSIZE", key: "0", modifiers: [.command])
        ]))

        menu.addItem(submenuItem("Column width", items: [
            item("Increase Column Width", command: "INCWIDTH", key: "]", modifiers: [.command, .option]),
            item("Decrease Column Width", command: "DECWIDTH", key: "[", modifiers: [.command, .option]),
            item("Reset Column Width", command: "RESETWIDTH")
        ]))

        menu.addItem(submenuItem("Horizontal alignment", items: [
            item("Align Auto", command: "ALIGNAUTO", key: "D", modifiers: [.command, .shift]),
            item("Align Left", command: "ALIGNLEFT", key: "L", modifiers: [.command, .shift]),
            item("Align Center", command: "ALIGNCENTER", key: "E", modifiers: [.command, .shift]),
            item("Align Right", command: "ALIGNRIGHT", key: "R", modifiers: [.command, .shift])
        ]))

        menu.addItem(submenuItem("Vertical alignment", items: [
            item("Vertical Align Auto", command: "VALIGNAUTO"),
            item("Align Top", command: "ALIGNTOP"),
            item("Align Middle", command: "ALIGNMIDDLE"),
            item("Align Bottom", command: "ALIGNBOTTOM")
        ]))

        menu.addItem(submenuItem("Draw style", items: [
            item("Toggle Child Orientation", command: "ORIENTATION"),
            .separator(),
            item("Grid Draw Style", command: "STYLEGRID"),
            item("Bubble Draw Style", command: "STYLEBUBBLE"),
            item("Line Draw Style", command: "STYLELINE")
        ]))

        let borderItems = (0...9).map { d in
            item("\(d + 1) px", command: "BORD\(d)", verbatimTitle: true)
        }
        menu.addItem(submenuItem("Grid spacing", items: borderItems))

        menu.addItem(.separator())
        menu.addItem(submenuItem("Image Operations", items: [
            item("Resize Image in Current View…", command: "IMGRESIZE"),
            item("Scale Image in Current View (%)…", command: "IMAGESCF"),
            item("Reset Image View Scale", command: "IMGRESET"),
            .separator(),
            item("Resample Image Pixels (Width)…", command: "IMGRESAMPLE"),
            item("Resample Image Pixels (%)…", command: "IMAGESCP"),
            .separator(),
            item("Convert Image to PNG", command: "SAVE_AS_PNG"),
            item("Convert Image to JPEG", command: "SAVE_AS_JPEG"),
            .separator(),
            item("Save Selected Image(s) to Disk…", command: "IMAGESVA"),
            item("Copy Selected Image Bitmap", command: "IMAGECOPY")
        ]))

        root.submenu = menu
        return root
    }

    // MARK: - 6. Grid & Hierarchy Menu

    private func makeGridMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Grid"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Grid"))

        menu.addItem(item("Insert Row Above", command: "INSROW"))
        menu.addItem(item("Insert Row Below", command: "INSROWBELOW"))
        menu.addItem(item("Insert Column Left", command: "INSCOL"))
        menu.addItem(item("Insert Column Right", command: "INSCOLR"))
        menu.addItem(item("Delete Row", command: "DELROW"))
        menu.addItem(item("Delete Column", command: "DELCOL"))
        menu.addItem(.separator())

        menu.addItem(item("Wrap in Parent", command: "WRAP"))
        menu.addItem(item("Collapse Cells", command: "COLLAPSE"))
        menu.addItem(item("Split Cell at Caret", command: "SPLITCELL"))
        menu.addItem(.separator())

        let f8Key = String(UnicodeScalar(NSF8FunctionKey)!)
        menu.addItem(item("Hierarchy Swap (F8)", command: "HSWAP", key: f8Key, modifiers: []))
        menu.addItem(item("Flatten Hierarchy", command: "FLATTEN"))
        menu.addItem(item("Hierarchify", command: "HIERARCHIFY"))
        menu.addItem(item("Transpose Grid", command: "TRANSPOSE"))
        menu.addItem(.separator())

        menu.addItem(item("Sort Ascending", command: "SORTASC"))
        menu.addItem(item("Sort Descending", command: "SORTDESC"))
        menu.addItem(.separator())

        let f10Key = String(UnicodeScalar(NSF10FunctionKey)!)
        menu.addItem(item("Fold / Unfold Subgrid", command: "FOLD", key: f10Key, modifiers: []))
        menu.addItem(item("Fold All Subgrids", command: "FOLDALL"))
        menu.addItem(item("Unfold All Subgrids", command: "UNFOLDALL"))

        root.submenu = menu
        return root
    }

    // MARK: - 7. View Menu

    private func makeViewMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("View"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("View"))

        let pgUp = String(UnicodeScalar(NSPageUpFunctionKey)!)
        let pgDn = String(UnicodeScalar(NSPageDownFunctionKey)!)
        menu.addItem(item("Zoom In", command: "ZOOMIN", key: pgUp, modifiers: [.command]))
        menu.addItem(item("Zoom Out", command: "ZOOMOUT", key: pgDn, modifiers: [.command]))
        menu.addItem(.separator())

        menu.addItem(item("Toggle Find Bar", command: "FIND", key: "f"))
        menu.addItem(item("Toggle Find & Replace", command: "REPLACE", key: "f", modifiers: [.command, .option]))
        menu.addItem(item("Toggle Format Inspector", command: "FORMAT", key: "i", modifiers: [.command, .option]))
        menu.addItem(item("Toggle Toolbar", command: "SHOWTBAR"))
        menu.addItem(item("Toggle Status Bar", command: "SHOWSBAR"))
        menu.addItem(item("Tabs at Bottom", command: "BOTTOMTABS"))
        menu.addItem(.separator())

        menu.addItem(item("Centered Document", command: "CENTERED"))
        menu.addItem(item("Auto-Shrink Nested Text", command: "SHRINKTEXT"))
        menu.addItem(item("Fast Line Rendering", command: "FASTRENDER"))
        menu.addItem(item("Colored Inner Borders", command: "INNERBORDERCOLOR"))
        menu.addItem(item("Thin Insertion Selection", command: "THINSELC"))
        menu.addItem(item("Fit Document to Viewport", command: "SCALED"))
        menu.addItem(item("Invert Dark Appearance", command: "INVERTRENDER"))
        menu.addItem(item("Hover Cell Shadow", command: "HOVERSHADOW"))

        menu.addItem(submenuItem("Base Font Size", items: [
            item("Increase Base Font Size", command: "INCFONTSIZE"),
            item("Decrease Base Font Size", command: "DECFONTSIZE"),
            item("Reset Base Font Size", command: "RESETFONTSIZE")
        ]))

        let roundItems = (0...6).map { r in
            item("Radius \(r)", command: "ROUND\(r)", verbatimTitle: true)
        }
        menu.addItem(submenuItem("Corner Roundness", items: roundItems))

        menu.addItem(.separator())
        menu.addItem(item("Split Pane Right", command: "SPLITHORIZONTAL"))
        menu.addItem(item("Split Pane Down", command: "SPLITVERTICAL"))
        menu.addItem(item("Close Split Pane", command: "CLOSESPLIT"))
        menu.addItem(.separator())
        menu.addItem(item("Toggle Full Screen", command: "FULLSCREEN", key: "f", modifiers: [.command, .control]))

        root.submenu = menu
        return root
    }

    // MARK: - 8. Search & Filter Menu

    private func makeSearchAndFilterMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Filter"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Filter"))

        menu.addItem(item("Find…", command: "FIND", key: "f"))
        menu.addItem(item("Find & Replace…", command: "REPLACE", key: "h", modifiers: [.command, .option]))
        menu.addItem(item("Find Next", command: "SEARCHNEXT", key: "g"))
        menu.addItem(item("Find Previous", command: "SEARCHPREV", key: "G", modifiers: [.command, .shift]))
        menu.addItem(item("Case Sensitive", command: "CASESENSITIVESEARCH"))
        menu.addItem(item("Current View Only", command: "RESTRICTVIEW"))
        menu.addItem(.separator())

        menu.addItem(item("Filter by Search Term", command: "FILTERSEARCH"))
        menu.addItem(item("Filter by Tag…", command: "FILTERTAG"))
        menu.addItem(item("Filter by Date Range…", command: "FILTERDATE"))
        menu.addItem(item("Filter Recent Edits (10%)", command: "FILTEREDITED"))
        menu.addItem(item("Filter Recent Edits (25%)", command: "FILTER25"))
        menu.addItem(item("Filter Recent Edits (50%)", command: "FILTER50"))
        menu.addItem(item("More Recent Edits (+1%)", command: "FILTERM"))
        menu.addItem(item("Fewer Recent Edits (-1%)", command: "FILTERL"))
        menu.addItem(item("Filter Cells with Notes", command: "FILTERNOTE"))
        menu.addItem(item("Filter Same Background", command: "FILTERBYCELLBG"))
        menu.addItem(item("Filter Same Text", command: "FILTERBYTEXT"))
        menu.addItem(item("Filter Same Style", command: "FILTERBYSTYLE"))
        menu.addItem(.separator())

        menu.addItem(item("Next Filtered Cell", command: "FILTERMATCHNEXT"))
        menu.addItem(item("Clear Filter", command: "FILTERCLEAR"))
        menu.addItem(.separator())

        menu.addItem(item("Filter Union Mode", command: "FILTERUNION"))
        menu.addItem(item("Show Matching Subgrids", command: "FILTERSHOWSUBGRIDS"))
        menu.addItem(item("Show Matching Full Rows", command: "FILTERSHOWROWS"))

        root.submenu = menu
        return root
    }

    // MARK: - 9. Program & Lobster Script Menu

    private func makeProgramAndScriptMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Script"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "DYNAMIC_SCRIPTS")
        menu.delegate = self
        populateProgramAndScriptMenu(menu)
        root.submenu = menu
        return root
    }

    private func populateProgramAndScriptMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(item("Execute Program", command: "EXECUTE", key: "r", modifiers: [.command]))
        menu.addItem(item("Clear Program Views", command: "CLRVIEW"))
        menu.addItem(.separator())

        menu.addItem(item("Mark as Data", command: "MARKDATA"))
        menu.addItem(item("Mark as Operation Code", command: "MARKCODE"))
        menu.addItem(item("Mark as Variable Assign", command: "MARKVARD"))
        menu.addItem(item("Mark as Horizontal View", command: "MARKVIEWH"))
        menu.addItem(item("Mark as Variable Read (Horizontal View)", command: "MARKVARU"))
        menu.addItem(item("Mark as Vertical View", command: "MARKVIEWV"))
        menu.addItem(item("Mark as Formula (=)", command: "MARKFORMULA"))
        menu.addItem(item("Freeze Formula to Data", command: "CONVERTDATA"))
        menu.addItem(.separator())

        menu.addItem(item("Run Lobster Code…", command: "RUNSCRIPTCODE", key: "L", modifiers: [.command, .option]))
        menu.addItem(item("Run Lobster Script File…", command: "RUNSCRIPT"))
        menu.addItem(item("Add Script to Menu…", command: "ADDSCRIPT"))
        menu.addItem(item("Remove Script from Menu…", command: "DETSCRIPT"))
        menu.addItem(item("Enable Agent Socket Server", command: "AGENTSERVER"))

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
    }

    // MARK: - 10. Options Menu (With Live Bilingual / Multilingual Switcher `R055`, `R056`)

    private func makeOptionsMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Options"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Options"))

        var langItems: [NSMenuItem] = [
            item("System Default", command: "lang:"),
            .separator(),
            item("English", command: "lang:en"),
            item("Simplified Chinese", command: "lang:zh-Hans"),
            item("Traditional Chinese", command: "lang:zh-Hant")
        ]
        let extraCatalogs = AppResources.availableTranslationCatalogs().filter { !["zh_CN", "zh_TW"].contains($0) }
        if !extraCatalogs.isEmpty {
            langItems.append(.separator())
            for cat in extraCatalogs {
                let display = Locale.current.localizedString(forIdentifier: cat) ?? cat
                langItems.append(item("\(display) (\(cat))", command: "lang:\(cat)", verbatimTitle: true))
            }
        }
        menu.addItem(submenuItem("Language", items: langItems))
        menu.addItem(.separator())

        menu.addItem(item("Create .bak Backup on Save", command: "MAKEBAKS"))
        menu.addItem(item("Auto-Save Recovery Copies", command: "AUTOSAVE"))
        menu.addItem(item("Auto-Reload Modified Files", command: "FSWATCH"))
        menu.addItem(item("Auto-Save on Window Deactivate", command: "SAVEDISMISS"))
        menu.addItem(item("Minimize on Close", command: "MINIMIZEONCLOSE"))
        menu.addItem(.separator())

        menu.addItem(item("Default Image Format: PNG", command: "DEFAULTIMAGE_PNG"))
        menu.addItem(item("Default Image Format: JPEG", command: "DEFAULTIMAGE_JPEG"))
        menu.addItem(item("Ctrl/Cmd Wheel Zooms View", command: "ZOOMSCR"))
        menu.addItem(.separator())

        menu.addItem(item("Default Column Width…", command: "DEFAULTMAXCOLWIDTH"))
        menu.addItem(item("Document Background Color…", command: "DEFBGCOL"))

        root.submenu = menu
        return root
    }

    // MARK: - 11. Window Menu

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
        let minItem = NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let zoomItem = NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        menu.addItem(minItem)
        menu.addItem(zoomItem)
        menu.addItem(.separator())
        menu.addItem(item("Next Tab", command: "NEXTFILE", key: "}", modifiers: [.command, .shift]))
        menu.addItem(item("Previous Tab", command: "PREVFILE", key: "{", modifiers: [.command, .shift]))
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

    // MARK: - 12. Help Menu

    private func makeHelpMenu() -> NSMenuItem {
        let root = NSMenuItem(title: t("Help"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: t("Help"))

        menu.addItem(item("Interactive Tutorial", command: "HELP"))
        menu.addItem(item("Interactive Tutorial (简体中文)", command: "example:tutorial-zh.cts", verbatimTitle: true))
        menu.addItem(item("Interactive Tutorial (繁體中文)", command: "example:tutorial-zh_TW.cts", verbatimTitle: true))
        menu.addItem(item("Interactive Tutorial (English)", command: "example:tutorial.cts", verbatimTitle: true))
        menu.addItem(item("Formula & Program Reference", command: "HELP_OP_REF"))
        menu.addItem(.separator())
        menu.addItem(item("Tutorial Webpage", command: "TUTORIALWEBPAGE"))
        menu.addItem(item("Lobster Script Reference", command: "SCRIPTREFERENCE"))

        root.submenu = menu
        return root
    }
}
