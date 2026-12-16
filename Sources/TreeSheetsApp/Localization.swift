import Foundation
import Combine
import TreeSheetsCore

/// Bilingual (`zh-Hans`, `zh-Hant`, `en`) and GNU gettext `.mo`-backed UI localization manager (`R054`, `R055`, `R056`).
@MainActor
final class AppLocalization: ObservableObject {
    static let shared = AppLocalization()

    /// User preference (`""` = System Default, `"en"`, `"zh-Hans"`, `"zh-Hant"`, or upstream catalog like `"ja_JP"`).
    @Published private(set) var preference: String = ""
    /// Active resolved catalog code (`"en"`, `"zh_CN"`, `"zh_TW"`, `"ja_JP"`, ...).
    @Published private(set) var resolvedCatalog: String = "en"

    private var moMessages: [String: String] = [:]
    private var moCleanMessages: [String: String] = [:]
    /// Monotonic request counter preventing slower earlier async language switches from clobbering newer ones (`R055`).
    private var languageRequestVersion: UInt64 = 0

    /// Known ISO / upstream TreeSheets language codes (`locale.ts` & `translations/*/ts.mo`).
    nonisolated static let knownUpstreamLanguageCodes: Set<String> = [
        "ar", "cs", "de", "el", "en", "es", "sp", "fr", "fr_FR", "hu", "it",
        "ja", "ja_JP", "ko", "nl", "pl", "pt", "pt_BR", "pt_PT", "ru", "ru_RU",
        "sk", "sv", "tr", "vi", "zh", "zh_CN", "zh_TW"
    ]

    var isChinese: Bool {
        resolvedCatalog.hasPrefix("zh")
    }

    var isTraditionalChinese: Bool {
        resolvedCatalog == "zh_TW"
    }

    init() {
        setLanguage("")
    }

    /// Resolves a preference or system language tag to a canonical catalog identifier (`R054`).
    nonisolated static func resolveCatalogCode(
        preference: String,
        preferredLanguages: [String] = Locale.preferredLanguages,
        strictExplicit: Bool = false
    ) -> String? {
        let raw = preference.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateTag = raw.isEmpty ? (preferredLanguages.first ?? "en") : raw
        let normalized = candidateTag.replacingOccurrences(of: "-", with: "_")
        let lower = normalized.lowercased()

        if lower == "en" || lower.hasPrefix("en_") {
            return "en"
        }

        // Distinguish Traditional Chinese (`zh-Hant`, `zh_TW`, `zh_HK`, `zh_MO`) vs Simplified Chinese (`zh-Hans`, `zh_CN`, `zh_SG`, `zh`) (`R054`).
        if lower == "zh" || lower.hasPrefix("zh_") {
            if lower.contains("hant") || lower.contains("_tw") || lower.contains("_hk") || lower.contains("_mo") {
                return "zh_TW"
            }
            return "zh_CN"
        }

        let available = AppResources.availableTranslationCatalogs()
        if available.contains(normalized) {
            return normalized
        }
        if let ciMatch = available.first(where: { $0.lowercased() == lower }) {
            return ciMatch
        }
        let base = normalized.split(separator: "_").first.map(String.init) ?? "en"
        let lowerBase = base.lowercased()
        if let match = available.first(where: {
            let candLower = $0.lowercased()
            return candLower == lowerBase || candLower.hasPrefix(lowerBase + "_")
        }) {
            return match
        }
        if knownUpstreamLanguageCodes.contains(normalized) || knownUpstreamLanguageCodes.contains(lowerBase) {
            return "en"
        }
        return (strictExplicit && !raw.isEmpty) ? nil : "en"
    }

    /// Non-optional catalog code helper matching `languageCode(pref)` in `locale.ts` (`R054`).
    nonisolated static func resolveCatalogCode(preference: String, preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        resolveCatalogCode(preference: preference, preferredLanguages: preferredLanguages, strictExplicit: false) ?? "en"
    }

    /// Loads and applies `nextPreference`, throwing if an explicit catalog is missing or unreadable while preserving the prior working locale (`R056`).
    func trySetLanguage(
        _ nextPreference: String,
        moLoader: ((String) throws -> Data)? = nil
    ) throws {
        languageRequestVersion &+= 1
        let trimmed = nextPreference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let catalog = Self.resolveCatalogCode(preference: trimmed, strictExplicit: !trimmed.isEmpty) else {
            throw NSError(
                domain: "TreeSheetsLocalization",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Cannot load language \(trimmed)"]
            )
        }

        if catalog == "en" {
            self.preference = nextPreference
            self.resolvedCatalog = "en"
            self.moMessages = [:]
            self.moCleanMessages = [:]
            return
        }

        var loaded: [String: String]? = nil
        if let moLoader {
            let data = try moLoader(catalog)
            guard let parsed = Self.parseMOFile(data) else {
                throw NSError(
                    domain: "TreeSheetsLocalization",
                    code: 422,
                    userInfo: [NSLocalizedDescriptionKey: "Cannot load language \(catalog)"]
                )
            }
            loaded = parsed
        } else if let moURL = AppResources.translationMOFileURL(for: catalog),
                  let data = try? Data(contentsOf: moURL),
                  let parsed = Self.parseMOFile(data) {
            loaded = parsed
        } else if catalog == "zh_CN" || catalog == "zh_TW" {
            // Built-in complete Simplified & Traditional Chinese dictionaries are always available.
            loaded = [:]
        }

        guard let validCatalogMessages = loaded else {
            throw NSError(
                domain: "TreeSheetsLocalization",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Cannot load language \(catalog)"]
            )
        }

        self.preference = nextPreference
        self.resolvedCatalog = catalog
        self.moMessages = validCatalogMessages
        self.moCleanMessages = Self.buildCleanLookup(from: validCatalogMessages)
    }

    /// Asynchronous language loader with monotonic request fencing (`R055`, `R056`):
    /// If a newer `setLanguage` / `setLanguageAsync` call starts before `moLoader` resolves, the stale completion is ignored.
    func setLanguageAsync(
        _ nextPreference: String,
        moLoader: ((String) async throws -> Data)? = nil
    ) async throws {
        languageRequestVersion &+= 1
        let myVersion = languageRequestVersion
        let trimmed = nextPreference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let catalog = Self.resolveCatalogCode(preference: trimmed, strictExplicit: !trimmed.isEmpty) else {
            throw NSError(
                domain: "TreeSheetsLocalization",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Cannot load language \(trimmed)"]
            )
        }

        if catalog == "en" {
            guard myVersion == languageRequestVersion else { return }
            self.preference = nextPreference
            self.resolvedCatalog = "en"
            self.moMessages = [:]
            self.moCleanMessages = [:]
            return
        }

        var loaded: [String: String]? = nil
        if let moLoader {
            let data = try await moLoader(catalog)
            guard let parsed = Self.parseMOFile(data) else {
                throw NSError(
                    domain: "TreeSheetsLocalization",
                    code: 422,
                    userInfo: [NSLocalizedDescriptionKey: "Cannot load language \(catalog)"]
                )
            }
            loaded = parsed
        } else if let moURL = AppResources.translationMOFileURL(for: catalog),
                  let data = try? Data(contentsOf: moURL),
                  let parsed = Self.parseMOFile(data) {
            loaded = parsed
        } else if catalog == "zh_CN" || catalog == "zh_TW" {
            loaded = [:]
        }

        guard let validCatalogMessages = loaded else {
            throw NSError(
                domain: "TreeSheetsLocalization",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Cannot load language \(catalog)"]
            )
        }

        // R055: Discard stale completion if another language change began while we were loading.
        guard myVersion == languageRequestVersion else { return }
        self.preference = nextPreference
        self.resolvedCatalog = catalog
        self.moMessages = validCatalogMessages
        self.moCleanMessages = Self.buildCleanLookup(from: validCatalogMessages)
    }

    func setLanguage(_ nextPreference: String) {
        _ = try? trySetLanguage(nextPreference)
    }

    /// Translates `key` into the active language (`R054`, `R055`, `R056`).
    func tr(_ key: String) -> String {
        if resolvedCatalog == "en" {
            return key
        }
        if resolvedCatalog == "zh_TW", let hit = Self.traditionalChineseDictionary[key] {
            return hit
        }
        if resolvedCatalog == "zh_CN", let hit = Self.simplifiedChineseDictionary[key] {
            return hit
        }
        if let moHit = moMessages[key], !moHit.isEmpty {
            return moHit
        }
        let normalizedKey = Self.normalizeLookupKey(key)
        if let cleanHit = moCleanMessages[normalizedKey], !cleanHit.isEmpty {
            return cleanHit
        }
        if isChinese {
            if let hit = Self.simplifiedChineseDictionary[key] {
                return hit
            }
        }
        return key
    }

    /// Translates `key` and strips `&` menu mnemonics (`&File` -> `File`, `&&` -> `&`).
    func label(_ key: String) -> String {
        Self.stripMnemonics(tr(key))
    }

    /// Translates `key` for native macOS menu items, stripping both `&X` and CJK `(&X)` Windows accelerators.
    func menuTitle(_ key: String) -> String {
        Self.stripCJKParenMnemonic(Self.stripMnemonics(tr(key)))
    }

    /// Returns all selectable language entries `(code, displayLabel)` for `SETLANG` dialog & `Options -> Language` menu,
    /// dynamically discovering every bundled `translations/*/ts.mo` catalog in `AppResources`.
    func supportedLanguageOptions() -> [(code: String, label: String)] {
        var options: [(code: String, label: String)] = [
            ("", tr("System Default")),
            ("en", displayName(forLanguageCode: "en"))
        ]
        for catalog in AppResources.availableTranslationCatalogs() {
            options.append((catalog, displayName(forLanguageCode: catalog)))
        }
        return options
    }

    func displayName(forLanguageCode code: String) -> String {
        if code.isEmpty {
            return tr("System Default")
        }
        switch code {
        case "en": return "English"
        case "zh_CN", "zh-Hans": return "简体中文 (zh_CN)"
        case "zh_TW", "zh-Hant": return "繁體中文 (zh_TW)"
        default:
            let bcp47 = code.replacingOccurrences(of: "_", with: "-")
            let nativeLocale = Locale(identifier: bcp47)
            let nativeName = nativeLocale.localizedString(forIdentifier: bcp47)
            let englishName = Locale(identifier: "en").localizedString(forIdentifier: bcp47)
            if let nativeName, !nativeName.isEmpty, let englishName, !englishName.isEmpty, nativeName.lowercased() != englishName.lowercased() {
                return "\(nativeName) — \(englishName) (\(code))"
            }
            if let name = nativeName ?? englishName, !name.isEmpty {
                return "\(name) (\(code))"
            }
            return code
        }
    }

    /// Formats the main macOS window title (`<DocName><modifiedMark> — TreeSheets` or `TreeSheets · 原生版 — <DocName><modifiedMark>`).
    func windowTitle(documentName: String, modifiedMark: String) -> String {
        let cleanName = documentName.isEmpty ? tr("Untitled") : documentName
        if isChinese {
            return "TreeSheets · 原生版 — \(cleanName)\(modifiedMark)"
        }
        return "\(cleanName)\(modifiedMark) — TreeSheets"
    }

    /// Chooses the localized interactive tutorial or operation-reference `.cts` filename (`locale.ts` lines 116–124).
    func tutorialExampleName(forPreference explicitPreference: String? = nil, reference: Bool = false) -> String {
        let examples = Set(AppResources.allExampleNames())
        let base = reference ? "operation-reference" : "tutorial"
        let rawPref = (explicitPreference ?? preference).trimmingCharacters(in: .whitespacesAndNewlines)
        let normPref = rawPref.replacingOccurrences(of: "-", with: "_")
        let prefBase = normPref.split(separator: "_").first.map(String.init)?.lowercased() ?? ""
        let effectiveLang: String
        if resolvedCatalog != "en" || rawPref.isEmpty {
            effectiveLang = resolvedCatalog
        } else if prefBase == "es" || prefBase == "sp" {
            effectiveLang = "sp"
        } else {
            effectiveLang = normPref
        }

        let suffixMap: [String: String] = [
            "zh_CN": "zh",
            "ja_JP": "ja",
            "fr_FR": "fr",
            "ru_RU": "ru",
            "es": "sp",
            "es_ES": "sp",
            "sp": "sp"
        ]
        let mappedSuffix = suffixMap[effectiveLang] ?? effectiveLang
        let baseLang = effectiveLang.split(separator: "_").first.map(String.init) ?? effectiveLang

        var candidates: [String] = []
        if effectiveLang == "zh_TW" {
            candidates.append("\(base)-zh_TW.cts")
            candidates.append("\(base)-zh.cts")
        } else {
            candidates.append("\(base)-\(mappedSuffix).cts")
            if baseLang != mappedSuffix {
                if baseLang == "es" {
                    candidates.append("\(base)-sp.cts")
                } else {
                    candidates.append("\(base)-\(baseLang).cts")
                }
            }
        }
        candidates.append("\(base).cts")

        for candidate in candidates where examples.contains(candidate) {
            return candidate
        }
        return "\(base).cts"
    }

    nonisolated private static func normalizeLookupKey(_ key: String) -> String {
        stripMnemonics(key).replacingOccurrences(of: "…", with: "...")
    }

    nonisolated private static func stripCJKParenMnemonic(_ input: String) -> String {
        guard input.contains("&") || input.contains("(") || input.contains("（") else { return input }
        return input.replacingOccurrences(
            of: "\\s*[\\(（]&?[A-Za-z0-9][\\)）]",
            with: "",
            options: .regularExpression
        )
    }

    nonisolated private static func buildCleanLookup(from rawCatalog: [String: String]) -> [String: String] {
        var table: [String: String] = [:]
        table.reserveCapacity(rawCatalog.count * 2)
        for (orig, trans) in rawCatalog {
            let cleanOrig = normalizeLookupKey(orig)
            let cleanTrans = stripCJKParenMnemonic(stripMnemonics(trans))
            if !cleanOrig.isEmpty && !cleanTrans.isEmpty && table[cleanOrig] == nil {
                table[cleanOrig] = cleanTrans
            }
            if cleanOrig.hasSuffix("...") {
                let stem = String(cleanOrig.dropLast(3))
                if !stem.isEmpty && table[stem] == nil {
                    table[stem] = cleanTrans.replacingOccurrences(of: "...", with: "")
                }
            }
        }
        if let vec = table["Vector graphics..."], table["Export as SVG..."] == nil {
            table["Export as SVG..."] = vec
        }
        if let copySVG = table["Copy as SVG"], table["Copy Selection as SVG"] == nil {
            table["Copy Selection as SVG"] = copySVG
        }
        let upstreamMenuAliases: [(appKey: String, upstreamKeys: [String])] = [
            ("Add Cell as Tag", ["Add Cell Text as Tag"]),
            ("Remove Tag", ["Remove Cell Text from Tags"]),
            ("Tags", ["Tag"]),
            ("Image Operations", ["Images"]),
            ("Grid spacing", ["Set Grid Border Width"]),
            ("Copy Selection as PNG", ["Copy as Bitmap"]),
            ("Copy as Continuous Text", ["Copy As Continuous Text"]),
            ("Paste as Plain Text", ["Paste as Text"]),
            ("Paste as Table (TSV)", ["Paste as Tab-Separated Grid"]),
            ("Edit Note...", ["Edit Note"]),
            ("Delete", ["Delete After"]),
            ("Add Subgrid", ["Insert New Grid"]),
            ("New Subgrid (Custom Size)...", ["Insert New NxN Grid"]),
            ("Remove Subgrid", ["Delete Grid"]),
            ("Wrap in Parent", ["Wrap in new parent"]),
            ("Fold / Unfold Subgrid", ["Toggle Fold (CTRL+double-click)"]),
            ("Fold All Subgrids", ["Fold All (CTRL+SHIFT+double-click)"]),
            ("Unfold All Subgrids", ["Unfold All (CTRL+SHIFT+double-click)"]),
            ("Move to Next Cell", ["Move to next cell", "Move to next cell (TAB)"]),
            ("Move to Previous Cell", ["Move to previous cell", "Move to previous cell (SHIFT+TAB)"]),
            ("Select All", ["Select all in current grid/cell"]),
            ("Jump to Matching Cell", ["Go To Matching Cell (Text)"]),
            ("Jump to Matching Cell (Reverse)", ["Go To Matching Cell (Text, Reverse)"]),
            ("Jump to Matching Image", ["Go To Matching Cell (Image)"]),
            ("Jump to Matching Image (Reverse)", ["Go To Matching Cell (Image, Reverse)"]),
            ("Transpose Grid", ["Transpose"]),
            ("Hierarchy Swap (F8)", ["Hierarchy Swap"]),
            ("Flatten Hierarchy", ["Flatten"]),
            ("Vertical + Grid Style", ["Vertical Layout with Grid Style Rendering"]),
            ("Vertical + Bubble Style", ["Vertical Layout with Bubble Style Rendering"]),
            ("Vertical + Line Style", ["Vertical Layout with Line Style Rendering"]),
            ("Horizontal + Grid Style", ["Horizontal Layout with Grid Style Rendering"]),
            ("Horizontal + Bubble Style", ["Horizontal Layout with Bubble Style Rendering"]),
            ("Horizontal + Line Style", ["Horizontal Layout with Line Style Rendering"]),
            ("Grid Draw Style", ["Grid Style Rendering"]),
            ("Bubble Draw Style", ["Bubble Style Rendering"]),
            ("Line Draw Style", ["Line Style Rendering"]),
            ("Toggle Child Orientation", ["Toggle Vertical Layout"]),
            ("Add Image...", ["Add..."]),
            ("Save Selected Image(s) to Disk...", ["Save as..."]),
            ("Copy Selected Image Bitmap", ["Copy to clipboard"]),
            ("Resample Image Pixels (%)...", ["Scale (re-sample pixels, by %)"]),
            ("Resample Image Pixels (Width)...", ["Scale (re-sample pixels, by width)"]),
            ("Scale Image in Current View (%)...", ["Scale (display only)"]),
            ("Reset Image View Scale", ["Reset Scale (display only)"]),
            ("Convert Image to JPEG", ["Embed as JPEG"]),
            ("Convert Image to PNG", ["Embed as PNG"]),
            ("Repeat Last Image", ["Insert last image"]),
            ("Remove Image", ["Remove"]),
            ("Open Link", ["Open link in browser"]),
            ("Open File", ["Open file"]),
            ("Edit Hyperlink...", ["Link..."]),
            ("Edit Cell", ["Enter/exit text edit mode"]),
            ("Edit Cell (Jump to End)", ["...and jump to the end of the text"]),
            ("Progress to First Cell in New Row", ["...and progress to the first cell in the new row"]),
            ("Progress to Next Cell on Right", ["...and progress to the next cell on the right"]),
            ("Split Cell at Caret", ["Split cell at the cursor"]),
            ("Increase Text Size", ["Increase text size (SHIFT+mousewheel)"]),
            ("Decrease Text Size", ["Decrease text size (SHIFT+mousewheel)"]),
            ("Increase Text Size (No Subgrids)", ["Increase text size (no sub grids, CTRL+SHIFT+mousewheel)"]),
            ("Decrease Text Size (No Subgrids)", ["Decrease text size (no sub grids, CTRL+SHIFT+mousewheel)"]),
            ("Reset Text Size", ["Reset text sizes"]),
            ("Shrink Sub-grids", ["Shrink text of all sub-grids"]),
            ("Increase Column Width", ["Increase column width (ALT+mousewheel)"]),
            ("Decrease Column Width", ["Decrease column width (ALT+mousewheel)"]),
            ("Increase Column Width (No Subgrids)", ["Increase column width (no sub grids, CTRL+ALT+mousewheel)"]),
            ("Decrease Column Width (No Subgrids)", ["Decrease column width (no sub grids, CTRL+ALT+mousewheel)"]),
            ("Reset Column Width", ["Reset column widths"]),
            ("Bold", ["Toggle cell BOLD"]),
            ("Italic", ["Toggle cell ITALIC"]),
            ("Monospace", ["Toggle cell typewriter"]),
            ("Underline", ["Toggle cell underlined"]),
            ("Strikethrough", ["Toggle cell strikethrough"]),
            ("Toggle Checkbox", ["Toggle todo checkbox"]),
            ("Alignment", ["Text alignment"]),
            ("Align Auto", ["Align automatically"]),
            ("Align Left", ["Align left"]),
            ("Align Center", ["Align center"]),
            ("Align Right", ["Align right"]),
            ("Vertical Align Auto", ["Align vertically automatically"]),
            ("Align Top", ["Align top"]),
            ("Align Middle", ["Align middle"]),
            ("Align Bottom", ["Align bottom"]),
            ("Reset Text Style", ["Reset text styles"]),
            ("Invert Dark Appearance", ["Invert in dark mode"]),
            ("Toggle Full Screen", ["Toggle Fullscreen View"]),
            ("Mark as Data", ["Data"]),
            ("Mark as Operation Code", ["Operation"]),
            ("Mark as Variable Assign", ["Variable Assign"]),
            ("Mark as Variable Read (Horizontal View)", ["Variable Read"]),
            ("Mark as Horizontal View", ["Horizontal View"]),
            ("Mark as Vertical View", ["Vertical View"]),
            ("Mark as Formula (=)", ["Formula"])
        ]
        for (appKey, upstreamKeys) in upstreamMenuAliases where table[appKey] == nil {
            for upKey in upstreamKeys {
                if let val = table[upKey], !val.isEmpty {
                    table[appKey] = val
                    break
                }
            }
        }
        return table
    }

    nonisolated static func stripMnemonics(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "&" {
                if i + 1 < scalars.count {
                    if scalars[i + 1] == "&" {
                        out.append("&")
                        i += 2
                        continue
                    } else if scalars[i + 1] != " " {
                        out.unicodeScalars.append(scalars[i + 1])
                        i += 2
                        continue
                    }
                }
            }
            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    // MARK: - GNU Gettext `.mo` Binary Reader

    nonisolated static func parseMOFile(_ data: Data) -> [String: String]? {
        TreeSheetsMOParser.parse(data)
    }

    // MARK: - Simplified Chinese (`zh_CN` / `zh-Hans`) Built-in Catalog

    private static let simplifiedChineseDictionary: [String: String] = [
        // Brand & Window
        "TreeSheets": "TreeSheets",
        "Untitled": "无标题",
        "<unnamed>": "<未命名>",
        "The Free Form Hierarchical Information Organizer": "自由形态层级信息整理工具",

        // Top-level Menus
        "File": "文件",
        "&File": "文件",
        "Edit": "编辑",
        "&Edit": "编辑",
        "Insert": "插入",
        "&Insert": "插入",
        "Format": "格式",
        "&Format": "格式",
        "Grid": "表格与层级",
        "View": "视图",
        "&View": "视图",
        "Search": "查找",
        "&Search": "查找",
        "Filter": "筛选",
        "&Filter": "筛选",
        "Program": "程序",
        "&Program": "程序",
        "Script": "脚本",
        "S&cript": "脚本",
        "Options": "选项",
        "&Options": "选项",
        "Window": "窗口",
        "&Window": "窗口",
        "Help": "帮助",
        "&Help": "帮助",

        // App Menu
        "About TreeSheets": "关于 TreeSheets",
        "Services": "服务",
        "Hide TreeSheets": "隐藏 TreeSheets",
        "Hide Others": "隐藏其他",
        "Show All": "全部显示",
        "Quit TreeSheets": "退出 TreeSheets",

        // File Menu & Operations
        "New": "新建…",
        "New Sheet": "新建工作表",
        "Open…": "打开…",
        "Open": "打开",
        "Open Recent": "打开最近使用",
        "Clear Recent": "清除最近记录",
        "Clear Menu": "清除菜单",
        "Recent files cleared.": "已清除最近打开的文件记录。",
        "Open Example": "打开内置示例",
        "Open example...": "打开示例…",
        "Save": "保存",
        "Save As…": "存储为…",
        "Save as...": "存储为…",
        "Save All": "全部保存",
        "Set Password…": "设置密码保护…",
        "Auto-Export": "保存时自动导出",
        "No HTML Auto-Export": "不自动导出 HTML",
        "Auto-Export HTML (With Images)": "自动导出 HTML（含图片）",
        "Auto-Export HTML (Without Images)": "自动导出 HTML（不含图片）",
        "Auto-Export Vector PDF": "自动导出矢量 PDF",
        "Import": "导入",
        "Import XML / OPML…": "导入 XML / OPML…",
        "Import XML (Include Attributes)…": "导入 XML（包含属性）…",
        "Import CSV…": "导入 CSV…",
        "Import TSV…": "导入 TSV…",
        "Import Indented Text…": "导入缩进大纲文本…",
        "Export": "导出",
        "Export HTML (Sidecar Images)…": "导出 HTML（附带图片文件）…",
        "Export HTML (Embedded Images)…": "导出 HTML（内嵌 Base64 图片）…",
        "Export HTML (Tables Only)…": "导出 HTML（仅表格）…",
        "Export HTML (Bulleted List)…": "导出 HTML（项目符号列表）…",
        "Export HTML (Headings Outline)…": "导出 HTML（标题大纲）…",
        "Export Vector PDF…": "导出矢量 PDF…",
        "Export as SVG…": "导出矢量 SVG…",
        "Export 2x Retina PNG…": "导出 2x 视网膜 PNG 图片…",
        "Export XML…": "导出 XML…",
        "Export CSV…": "导出 CSV…",
        "Export TSV…": "导出 TSV…",
        "Export Indented Text…": "导出缩进文本…",
        "Export Markdown…": "导出 Markdown…",
        "Export JSON…": "导出 JSON…",
        "Page Setup…": "页面设置…",
        "Page setup": "页面设置",
        "Print…": "打印…",
        "Print": "打印",
        "Close Tab": "关闭标签页",
        "Close": "关闭",
        "&Close": "关闭",
        "Close Window": "关闭窗口",

        // Edit & Clipboard
        "Undo": "撤销",
        "Redo": "重做",
        "Cut": "剪切",
        "Copy": "拷贝",
        "Copy Special": "特殊拷贝",
        "Copy with Images": "拷贝（内嵌图片）",
        "Copy as Continuous Text": "拷贝为连续文本",
        "Copy Selection as PNG": "拷贝画布为 PNG 位图",
        "Copy Selection as SVG": "拷贝选中区域为 SVG",
        "SVG copied to clipboard": "已将 SVG 拷贝到剪贴板",
        "Paste": "粘贴",
        "Paste Special": "选择性粘贴",
        "Paste Style Only": "仅粘贴样式",
        "Paste as Plain Text": "粘贴为纯文本",
        "Paste as Table (TSV)": "按表格粘贴（TSV）",
        "Select All": "全选当前表格",
        "Edit Cell": "编辑单元格",
        "Edit Cell (Jump to End)": "编辑单元格（光标移至末尾）",
        "Progress to First Cell in New Row": "推进至下一行首单元格",
        "Progress to Next Cell on Right": "推进至右侧相邻单元格",
        "Delete": "删除单元格内容",
        "Delete Before": "向前删除",

        // Insert & Grid / Hierarchy
        "Add Subgrid": "新建子表",
        "New Subgrid (Custom Size)…": "新建指定尺寸子表…",
        "New subgrid": "新建子表",
        "Remove Subgrid": "移除子表",
        "Add Image…": "插入图片…",
        "Repeat Last Image": "重复插入上次图片",
        "Remove Image": "移除图片",
        "Browsing": "浏览与链接",
        "Edit Hyperlink…": "编辑链接…",
        "Open Link": "打开链接",
        "Open File": "打开文件",
        "Jump to Matching Cell": "跳转到同名单元格",
        "Jump to Matching Cell (Reverse)": "跳转到上一个同名单元格",
        "Jump to Matching Image": "跳转到同图单元格",
        "Jump to Matching Image (Reverse)": "跳转到上一个同图单元格",
        "Edit Note…": "编辑备注…",
        "Toggle Checkbox": "切换复选框",
        "Add Cell as Tag": "将当前文字设为标签",
        "Add Cell Text as Tag": "将单元格文字设为标签",
        "Remove Tag": "移除标签",
        "Remove Cell Text from Tags": "从标签中移除单元格文字",
        "Selection": "选择与移动",
        "Move to Next Cell": "移至下一单元格",
        "Move to Previous Cell": "移至上一单元格",
        "Move Selection Left": "选区左移",
        "Move Selection Right": "选区右移",
        "Move Selection Up": "选区上移",
        "Move Selection Down": "选区下移",
        "Move Cells Left": "单元格左移",
        "Move Cells Right": "单元格右移",
        "Move Cells Up": "单元格上移",
        "Move Cells Down": "单元格下移",
        "Extend Selection Left": "向左扩展选区",
        "Extend Selection Right": "向右扩展选区",
        "Extend Selection Up": "向上扩展选区",
        "Extend Selection Down": "向下扩展选区",
        "Extend Selection Full Rows": "扩展选区至整行",
        "Extend Selection Rows Left": "向左扩展至行首",
        "Extend Selection Rows Right": "向右扩展至行尾",
        "Extend Selection Full Columns": "扩展选区至整列",
        "Extend Selection Columns Up": "向上扩展至列首",
        "Extend Selection Columns Down": "向下扩展至列尾",
        "Select Parent": "选择父单元格",
        "Select First Child": "选择首个子单元格",
        "Grid Reorganization": "表格重组",
        "Layout & Render Style": "布局与渲染样式",
        "Vertical + Grid Style": "纵向布局 + 网格样式",
        "Vertical + Bubble Style": "纵向布局 + 气泡样式",
        "Vertical + Line Style": "纵向布局 + 连线样式",
        "Horizontal + Grid Style": "横向布局 + 网格样式",
        "Horizontal + Bubble Style": "横向布局 + 气泡样式",
        "Horizontal + Line Style": "横向布局 + 连线样式",
        "Text Editing": "文本编辑",
        "Cursor Left": "光标左移",
        "Cursor Right": "光标右移",
        "Word Left": "左移一词",
        "Word Right": "右移一词",
        "Text Sizing": "字号与列宽",
        "Increase Text Size (No Subgrids)": "增大字号（不含子表）",
        "Decrease Text Size (No Subgrids)": "减小字号（不含子表）",
        "Shrink Sub-grids": "缩小全部子表文字",
        "Increase Column Width (No Subgrids)": "增加列宽（不含子表）",
        "Decrease Column Width (No Subgrids)": "减小列宽（不含子表）",
        "Text Style": "文本样式",
        "Apply Last Cell Color": "应用上次单元格颜色",
        "Apply Last Text Color": "应用上次文字颜色",
        "Apply Last Border Color": "应用上次边框颜色",
        "Open Cell Colors": "打开单元格颜色面板",
        "Open Text Colors": "打开文字颜色面板",
        "Open Border Colors": "打开边框颜色面板",
        "Open Image Dropdown": "打开符号图标面板",
        "Border 0": "边框 0",
        "Border 1": "边框 1",
        "Border 2": "边框 2",
        "Border 3": "边框 3",
        "Border 4": "边框 4",
        "Border 5": "边框 5",
        "Insert Row Above": "在上方插入行",
        "Insert Row Below": "在下方插入行",
        "Insert Column Left": "在左侧插入列",
        "Insert Column Right": "在右侧插入列",
        "Delete Row": "删除当前行",
        "Delete Column": "删除当前列",
        "Wrap in Parent": "外包父单元格",
        "Collapse Cells": "合并选中单元格",
        "Split Cell at Caret": "在光标处拆分单元格",
        "Hierarchy Swap (F8)": "层级互换（F8）",
        "Flatten Hierarchy": "展平层级",
        "Hierarchify": "转为层级结构",
        "Transpose Grid": "转置行列",
        "Sort Ascending": "升序排列",
        "Sort Descending": "降序排列",
        "Fold / Unfold Subgrid": "折叠 / 展开子表",
        "Fold All Subgrids": "折叠全部子表",
        "Unfold All Subgrids": "展开全部子表",

        // Format & Appearance
        "Bold": "粗体",
        "Italic": "斜体",
        "Underline": "下划线",
        "Strikethrough": "删除线",
        "Monospace": "等宽字体",
        "Reset Text Style": "重置文字样式",
        "Reset Colors": "重置颜色",
        "Increase Text Size": "增大字号",
        "Decrease Text Size": "减小字号",
        "Reset Text Size": "重置相对字号",
        "Increase Column Width": "增加列宽",
        "Decrease Column Width": "减小列宽",
        "Reset Column Width": "重置列宽",
        "Align Auto": "自动水平对齐",
        "Align Left": "左对齐",
        "Align Center": "居中对齐",
        "Align Right": "右对齐",
        "Vertical Align Auto": "自动垂直对齐",
        "Align Top": "顶部对齐",
        "Align Middle": "垂直居中",
        "Align Bottom": "底部对齐",
        "Toggle Child Orientation": "切换子表排列方向",
        "Vertical Orientation": "纵向排列",
        "Horizontal Orientation": "横向排列",
        "Grid Draw Style": "网格样式",
        "Bubble Draw Style": "气泡样式",
        "Line Draw Style": "连线大纲样式",
        "Image Operations": "图片处理",
        "Resize Image in Current View…": "调整本层显示大小…",
        "Scale Image in Current View (%)…": "按百分比缩放本层显示…",
        "Reset Image View Scale": "重置本层图片缩放",
        "Resample Image Pixels (Width)…": "重采样图片像素（按宽度）…",
        "Resample Image Pixels (%)…": "重采样图片像素（按比例）…",
        "Convert Image to PNG": "转换图片为 PNG",
        "Convert Image to JPEG": "转换图片为 JPEG",
        "Save Selected Image(s) to Disk…": "导出选中原图到磁盘…",
        "Copy Selected Image Bitmap": "拷贝选中图片到剪贴板",

        // View & Split Panes
        "Zoom In": "进入下一层级",
        "Zoom Out": "返回上一层级",
        "Previous Sibling Subgrid": "上一个同级子表",
        "Next Sibling Subgrid": "下一个同级子表",
        "Increase Base Font Size": "放大全局基准字号",
        "Decrease Base Font Size": "缩小全局基准字号",
        "Reset Base Font Size": "重置全局基准字号",
        "Toggle Find Bar": "显示 / 隐藏查找栏",
        "Toggle Find & Replace": "查找与替换",
        "Toggle Format Inspector": "显示 / 隐藏格式检查器",
        "Toggle Toolbar": "显示 / 隐藏工具栏",
        "Toggle Status Bar": "显示 / 隐藏状态栏",
        "Tabs at Bottom": "标签栏置于底部",
        "Centered Document": "文档居中显示",
        "Auto-Shrink Nested Text": "自动缩小深层文字",
        "Fast Line Rendering": "快速线条渲染",
        "Colored Inner Borders": "彩色内边框",
        "Thin Insertion Selection": "启用细线插入选择",
        "Fit Document to Viewport": "缩放至窗口宽度",
        "Invert Dark Appearance": "反色显示",
        "Hover Cell Shadow": "悬停阴影效果",
        "Split Pane Right": "向右分栏",
        "Split Pane Down": "向下分栏",
        "Close Split Pane": "合并关闭当前分栏",
        "Next Tab": "下一个标签页",
        "Previous Tab": "上一个标签页",
        "Toggle Full Screen": "进入 / 退出全屏",

        // Search & Filter
        "Find…": "查找…",
        "Find & Replace…": "查找与替换…",
        "Find Next": "查找下一个",
        "Find Previous": "查找上一个",
        "Case Sensitive": "区分大小写",
        "Current View Only": "仅在当前层级内查找",
        "Filter by Search Term": "仅显示匹配查找词的单元格",
        "Filter by Tag…": "按标签筛选…",
        "Filter by Date Range…": "按编辑日期范围筛选…",
        "Filter Recent Edits (10%)": "显示最近 10% 编辑",
        "Filter Recent Edits (25%)": "显示最近 25% 编辑",
        "Filter Recent Edits (50%)": "显示最近 50% 编辑",
        "More Recent Edits (+1%)": "扩大最近编辑范围 (+1%)",
        "Fewer Recent Edits (-1%)": "缩小最近编辑范围 (-1%)",
        "Filter Cells with Notes": "仅显示含备注的单元格",
        "Filter Same Background": "仅显示相同背景色",
        "Filter Same Text": "仅显示相同文本",
        "Filter Same Style": "仅显示相同文字样式",
        "Next Filtered Cell": "跳转到下一个筛选结果",
        "Clear Filter": "清除筛选",
        "Filter Union Mode": "叠加筛选结果（并集）",
        "Show Matching Subgrids": "筛选时包含下级子表",
        "Show Matching Full Rows": "筛选时显示整行",

        // Program & Lobster Scripts
        "Execute Program": "运行表格程序",
        "Clear Program Views": "清空程序输出视图",
        "Mark as Data": "标记为普通数据",
        "Mark as Operation Code": "标记为程序指令",
        "Mark as Variable Assign": "标记为变量赋值",
        "Mark as Variable Read (Horizontal View)": "标记为变量读取（横向视图）",
        "Mark as Horizontal View": "标记为横向视图",
        "Mark as Vertical View": "标记为纵向视图",
        "Mark as Formula (=)": "标记为计算公式 (=)",
        "Freeze Formula to Data": "将公式结果固化为纯文本",
        "Run Lobster Code…": "运行 Lobster 脚本代码…",
        "Run Lobster Script File…": "运行外部 Lobster 脚本文件…",
        "Add Script to Menu…": "添加脚本到菜单…",
        "Remove Script from Menu…": "从菜单移除脚本…",
        "Enable Agent Socket Server": "启用 Agent 自动化套接字服务",

        // Options & Language
        "Language": "界面语言",
        "Change language...": "切换界面语言…",
        "Corner Roundness": "圆角半径",
        "Radius 0": "圆角 0",
        "Radius 1": "圆角 1",
        "Radius 2": "圆角 2",
        "Radius 3": "圆角 3",
        "Radius 4": "圆角 4",
        "Radius 5": "圆角 5",
        "Radius 6": "圆角 6",
        "Apply Tag…": "设置标签…",
        "What size grid would you like to start with?": "您希望以多大尺寸的网格开始？",
        "What subgrid size would you like to start with?": "您希望创建多大尺寸的子表？",
        "Rows:": "行数：",
        "Columns:": "列数：",
        "System Default": "跟随系统默认",
        "English": "English（英文）",
        "Simplified Chinese": "简体中文",
        "Traditional Chinese": "繁體中文",
        "Create .bak Backup on Save": "保存时生成 .bak 备份",
        "Auto-Save Recovery Copies": "自动保存崩溃恢复副本",
        "Auto-Reload Modified Files": "自动重新加载外部修改的文件",
        "Auto-Save on Window Deactivate": "切换窗口时自动保存",
        "Default Image Format: PNG": "默认图片格式：PNG",
        "Default Image Format: JPEG": "默认图片格式：JPEG",
        "Ctrl/Cmd Wheel Zooms View": "滚轮直接缩放视图",
        "Default Column Width…": "设置默认列宽…",
        "Document Background Color…": "设置文档背景色…",

        // Help
        "Interactive Tutorial": "交互式入门教程",
        "Formula & Program Reference": "公式与程序操作参考",
        "Tutorial Webpage": "打开网页版教程",
        "Lobster Script Reference": "Lobster 脚本 API 参考",
        "Tutorial web page could not be found.": "找不到教程网页。",
        "Script reference could not be found.": "找不到脚本参考文档。",
        "Can paste or drop only exactly one file.": "一次只能粘贴或拖放一个文件。",
        "It seems that you are about to paste or drop a TreeSheets file. What would you like to do?": "您似乎正要粘贴或拖放一个 TreeSheets 文件。您希望如何处理？",
        "Open TreeSheets file": "打开 TreeSheets 文件",
        "Paste file path": "粘贴文件路径",

        // Toolbar, Breadcrumbs, FindBar, Inspector, StatusBar
        "Overview": "总览",
        "View path": "当前层级路径",
        "Cell (%c, %r)": "单元格（%c，%r）",
        "Document tools": "文档工具",
        "Subgrid": "子表",
        "Image": "图片",
        "More actions": "更多操作",
        "Find in document": "在文档中查找…",
        "Previous match": "上一个匹配项",
        "Next match": "下一个匹配项",
        "Close search": "关闭查找栏",
        "Replace": "替换",
        "Replace with": "替换为…",
        "Replace next": "替换下一个",
        "Replace all": "全部替换",
        "Close inspector": "关闭格式边栏",
        "Select a cell to format it.": "选取一个或多个单元格以设置格式。",
        "Text style": "文字样式",
        "Relative size": "相对字号",
        "Alignment": "对齐与布局",
        "Horizontal alignment": "水平对齐",
        "Vertical alignment": "垂直对齐",
        "Child layout": "子表方向",
        "Draw style": "绘制风格",
        "Grid spacing": "边框间距",
        "Column width": "当前列宽",
        "Cell appearance": "单元格外观",
        "Cell fill": "填充",
        "Text color": "文字颜色",
        "Grid border": "表格边框",
        "Symbol": "图标",
        "Custom color": "自定颜色",
        "Size in this view": "本层显示尺寸",
        "Original pixels": "原图尺寸",
        "Resize in this view…": "调整本层显示大小…",
        "Reset": "重置",
        "Remove": "移除",
        "Scale %": "缩放比例",
        "Reset scale": "重置缩放",
        "Resample…": "重采样…",
        "Width (px)": "宽度（像素）",
        "Formula bar": "公式与内容栏",
        "Link": "链接",
        "Note": "备注",
        "Tags": "文档标签",
        "Add tag": "设为标签",
        "Filter active": "筛选已启用",
        "Ready": "就绪",
        "Saved": "已保存",
        "Loaded": "已打开",
        "Exported": "已导出",
        "Export failed": "导出失败",
        "No matching cell found.": "未找到匹配的单元格。",
        "No matching cell found!": "未找到匹配的单元格！",
        "No text in this cell.": "此单元格中没有文本。",
        "No matches for search.": "未找到搜索匹配项。",
        "No search.": "未输入搜索内容。",
        "This operation requires a selection.": "此操作需要先选中单元格。",
        "No cells selected.": "未选中单元格。",
        "Text has been replaced.": "文本已替换。",
        "Now viewing TreeSheet to fit to the screen exactly, press F12 to return to normal.": "当前正在以自适应屏幕缩放查看 TreeSheet，按 F12 恢复正常缩放。",
        "1:1 scale restored.": "已恢复 1:1 缩放。",
        "Can't sort: make a 1xN selection to indicate what column to sort on, and what rows to affect": "无法排序：请选中 1xN 区域以指定排序列及受影响的行。",
        "Open documents": "已打开的文档",
        "Resize panes": "拖动调整分栏比例",

        // Dialogs & Alerts
        "OK": "好",
        "Apply": "应用",
        "Cancel": "取消",
        "Run": "运行",
        "Yes": "是",
        "No": "否",
        "Password": "密码",
        "Confirm password": "确认密码",
        "Enter the password for %s": "请输入“%s”的访问密码：",
        "An empty password removes password protection.": "留空密码将移除当前文档的密码保护。",
        "Passwords do not match.": "两次输入的密码不一致。",
        "Save changes to \"%s\" before closing?": "关闭前是否保存对“%s”的更改？",
        "Your changes will be lost if you don't save them.": "如果不保存，您所做的修改将会丢失。",
        "Don't Save": "不保存",
        "External File Modification": "文件已在外部被修改",
        "File modification conflict!": "文件修改冲突！",
        "%s\nhas been modified on disk by another program / computer:\nWould you like to discard your changes and re-load from disk?": "%s\n已被另一个程序/计算机在磁盘上修改：\n您想放弃您的更改并从磁盘重新加载吗？",
        "\"%s\" was modified on disk while you have unsaved local edits.": "“%s”在磁盘上已被其他程序修改，而当前窗口仍有未保存的本地编辑。",
        "Reload Disk Version": "重新加载磁盘版本",
        "Keep Local Edits": "保留本地修改",
        "Autosave load": "自动保存恢复",
        "A temporary autosave file exists, would you like to load it instead?": "存在临时自动保存的恢复文件，是否改为加载该恢复副本？",
        "Recovery File Found": "发现自动恢复副本",
        "A newer auto-save recovery copy exists for \"%s\". Load the recovery copy?": "检测到“%s”存在自动保存的恢复副本，是否加载该恢复副本？",
        "Load Recovery Copy": "加载恢复副本",
        "Open Disk File": "打开原磁盘文件",
        "File has been re-loaded because of modifications of another program / computer": "由于其他程序/计算机的修改，文件已重新加载",
        "Target URL or Cell Title": "目标网址、文件路径或单元格标题",
        "Empty to remove the link": "留空以移除链接",
        "Link to": "链接到",
        "Web page or file": "网页或文件",
        "Nearest cell with this text": "具有此文本的最近单元格",
        "Link Type": "链接类型",
        "External URL or File": "外部网址或本地文件",
        "Internal Cell Title": "文档内单元格标题",
        "Remove Link": "移除链接",
        "From (YYYY-MM-DD)": "起始日期 (YYYY-MM-DD)",
        "To (YYYY-MM-DD)": "结束日期 (YYYY-MM-DD)",
        "Rows": "行数",
        "Columns": "列数",
        "Paper size": "纸张大小",
        "Orientation": "方向",
        "Portrait": "纵向",
        "Landscape": "横向",
        "Margins (mm)": "页边距（毫米）",
        "Print scale width (px, 0 = auto fit)": "打印页面像素宽度（0 表示自动适应）",
        "Set Print Scale": "设置打印缩放",
        "How many pixels wide should a page be? (0 for auto fit)": "页面应为多少像素宽？(0 表示自动适应)",
        "scale:": "缩放：",
        "Image Resize": "调整图像大小",
        "Please enter the new image width:": "请输入新的图像宽度：",
        "Please enter the percentage you want the image scaled by:": "请输入您希望图像缩放的百分比：",
        "Width": "宽度",
        "Enter a valid whole number.": "请输入有效的整数。",
        "The margins must leave space on the page.": "页边距必须小于纸张宽高的一半。",
        "Print Preview": "打印预览",
        "Print Preview…": "打印预览…",
        "Export PDF…": "导出 PDF…",
        "Set Print Scale…": "设置打印缩放…",
        "Scale (px)": "缩放宽度 (px)",
        "Auto": "自动适应",
        "Templates": "模板",
        "Examples": "示例",
        "Open File as Template…": "作为模板打开文件…",
        "Add Files as Templates…": "添加文件为模板…",
        "Save Current Document as Template…": "将当前文档存为模板…",
        "Remove Template…": "移除模板…",
        "Template name": "模板名称",
        "Customize Shortcuts…": "自定义快捷键…",
        "Command": "命令",
        "Record Key": "录制按键",
        "Press keys…": "请按下快捷键…",
        "Clear": "清除",
        "Reset All": "全部重置",
        "Minimize on Close": "关闭按钮改为最小化",
        "Start Minimized": "启动时最小化",
        "Save on Minimize and Exit": "最小化与退出时自动保存",
        "Global Shortcut (Ctrl+Alt+Shift+Space)": "全局呼出快捷键 (Ctrl+Alt+Shift+Space)",
        "Could not register the shortcut %s.": "无法注册全局快捷键 %s。",
        "Edited %s %s": "编辑于 %s %s",
        "Width %s": "列宽 %s",
        "Size %s": "字号 %s",
        "%d characters": "%d 个字符",
        "%d cells": "%d 个单元格",
        "Duplicate View in Split Right": "在右侧分栏复制当前视图",
        "Font…": "正文字体…",
        "Typewriter Font…": "等宽字体…",
        "Colors…": "自定义调色板…",
        "Check for Updates…": "检查更新…",
        "No subgrid created.": "未创建子网格。",
        "No image found to convert": "未找到可转换的图像",
        "Images in selected cells have been converted to JPEG format.": "所选单元格中的图像已转换为 JPEG 格式。",
        "Images in selected cells have been converted to PNG format.": "所选单元格中的图像已转换为 PNG 格式。",
        "Save cancelled.": "已取消保存。",
        "Image(s) have been saved to disk.": "图像已保存到磁盘。",
        "Bitmap copied to clipboard": "位图已复制到剪贴板",
        "There are no images in the selection.": "选区中没有图像。",
        "This operation works on a single selected cell only.": "此操作仅适用于单个选中的单元格。",
        "The document will be encrypted when saved.": "保存时将加密该文档。",
        "The document will be saved unencrypted.": "该文档将以未加密形式保存。",
        "Password unchanged.": "密码未更改。",
        "Colors": "颜色",
        "Defaults": "恢复默认",
        "Cursor": "光标",
        "Hover shadow": "悬停阴影",
        "Search results": "搜索结果",
        "Links": "链接",
        "Operations": "运算操作",
        "Variable assignments": "变量赋值",
        "Variable reads": "变量读取",
        "Views": "视图",
        "Custom dropdown color": "自定义下拉颜色",
        "Nothing more to undo.": "没有可撤销的操作。",
        "Nothing more to redo.": "没有可重做的操作。",
        "Run Lobster code": "运行 Lobster 代码",
        "Open from Menu…": "从菜单打开…",
        "Open from Menu": "从菜单打开",
        "Save and Add to Menu": "保存并添加到菜单",
        "Please select the Lobster script to open:": "请选择要打开的 Lobster 脚本：",
        "Please select the script to open:": "请选择要打开的脚本：",
        "Choose Lobster file to write": "选择要写入的 Lobster 文件",
        "Cannot open file.": "无法打开文件。",
        "Error writing to file!": "写入文件出错！",
        "Error writing to file.": "写入文件出错。",
        "Error exporting to SVG file!": "导出 SVG 文件出错！",
        "Error exporting to PDF file!": "导出 PDF 文件出错！",
        "File exported successfully.": "文件导出成功。",
        "Choose image file to save:": "选择要保存的图像文件：",
        "Export cancelled.": "已取消导出。",
        "Open file cancelled.": "已取消打开文件。",
        "New file cancelled.": "已取消新建文件。",
        "Please save the document first.": "请先保存文档。",
        "Agent socket: %s": "Agent 套接字：%s",
        "Agent socket closed": "Agent 套接字已关闭",
        "Keybinding cancelled.": "已取消快捷键设置。",
        "Invert in dark mode": "深色模式下反色",
        "Press F11 to exit fullscreen mode.": "按 F11 退出全屏模式。",
        "Hierarchy Transition": "层级切换动画",
        "Smooth Camera Zoom": "镜头丝滑推拉",
        "Continuous physical camera zoom across the sheet with zero seams, blur, or extra overlay.": "整张表格如同同一张纸面，镜头顺滑推近/拉远，无割裂、无模糊、无额外蓝块闪烁。",
        "Keymap Preset": "键位方案",
        "MacBook Modern (Zero-Fn)": "MacBook 现代版（零 Fn 键）",
        "Original C++ TreeSheets shortcuts (PgUp/PgDn, F1–F12, Insert/Del).": "原版 C++ TreeSheets 键位（含 PgUp/PgDn、F1–F12、Insert/Del）。",
        "All-2-key MacBook shortcuts: ⌘=/⌘- zoom, ⌘D subgrid, ⌘\\ wrap, ⌘/ fold, ⌥=/⌥- size, ⌥→/← width, ⌘K palette, ⌘P jump.": "全 2 键极简 MacBook 键位：⌘=/⌘- 推拉层级、⌘D 建子表、⌘\\ 包父格、⌘/ 折叠、⌥=/⌥- 字号、⌥→/← 列宽、⌘K 命令、⌘P 速跳。",
        "Keymap Preset: MacBook Modern (Zero-Fn)": "键位方案：MacBook 现代版（零 Fn 键）",
        "Keymap Preset: Classic TreeSheets": "键位方案：经典原版 TreeSheets",
        "Keymap Preset: %s": "键位方案：%s",
        "MacBook Modern Tutorial": "MacBook 现代快捷键教程",
        "Shortcut Cheat Sheet": "快捷键速查表",
        "Opened MacBook Modern interactive tutorial.": "已打开 MacBook 现代快捷键互动教程。",
        "Opened Shortcut Cheat Sheet.": "已打开快捷键速查表。",
        "Updated Shortcut Cheat Sheet.": "已更新快捷键速查表。",
        "Live reference reflecting your active keymap preset and custom shortcuts. Switch presets in Options > Keymap Preset.": "实时同步当前键位方案与自定义按键，随时可在「选项 > 键位方案」中切换。",
        "Shortcut": "快捷键",
        "Hierarchy & Navigation": "层级推拉与导航",
        "Subgrids & Structure": "子网格与结构",
        "Text Size, Width & Formatting": "字号、列宽与格式",
        "Search, Editing & Help": "搜索、编辑与帮助",
        "Delete Subgrid": "删除整张子网格",
        "Next Filter Match": "下一个过滤匹配",
        "Edit at End of Cell": "跳至格尾编辑",
        "Spatial Gather & Disperse": "空间推散与合围",
        "Hero Zoom Morph": "空间焦点缩放",
        "Spatial Depth": "景深穿梭",
        "Radial Spotlight Iris": "光圈聚焦穿透",
        "Gentle Crossfade": "柔和淡入淡出",
        "Instant (Classic)": "无动画（原版即时）",
        "Reload Plugins": "重新加载插件",
        "Plugins reloaded.": "已重新加载插件。",
        "Plugins reloaded (%d error(s)).": "已重新加载插件（%d 个错误）。",
        "Install Plugin…": "安装插件…",
        "Plugin installed: %s": "已安装插件：%s",
        "Plugin updated: %s": "已更新插件：%s",
        "Plugin install failed: %s": "插件安装失败：%s",
        "Plugin uninstalled: %s": "已卸载插件：%s",
        "Export Plugin": "导出插件",
        "Plugin exported: %s": "已导出插件：%s",
        "Plugin export failed: %s": "插件导出失败：%s",
        "Show Spatial Depth HUD": "显示空间层级指示器",
        "Show Spatial Minimap": "显示空间上下文小地图",
        "Return to parent level": "返回上一层级",
        "Choose a hierarchy level to jump to": "选择要跳转的层级",
        "Switch to the previous sibling subgrid": "切换到上一个同级子表",
        "Switch to the next sibling subgrid": "切换到下一个同级子表",
        "Quick Jump to Subgrid…": "快速跳转至子网格…",
        "Back in View History": "返回视图历史",
        "Forward in View History": "前进视图历史",
        "View History": "视图历史",
        "Return to the previous view in navigation history": "返回导航历史中的上一个视图",
        "Advance to the next view in navigation history": "前进到导航历史中的下一个视图",
        "Unavailable": "不可用",
        "Shader Error": "着色器错误",
        "Please select file(s) to import:": "请选择要导入的文件：",
        "File load error.": "文件加载错误。",
        "New Plugin…": "新建插件…",
        "Create New Plugin": "新建插件",
        "Create a new transition, script, or theme plugin": "新建层级动画、脚本或配色主题插件",
        "Plugin Kind": "插件类型",
        "Transition (.metal)": "动画 (.metal)",
        "Script (.lobster)": "脚本 (.lobster)",
        "Theme (Colors)": "主题 (配色)",
        "Choose whether to scaffold a transition shader, Lobster script, or color theme": "选择要创建的动画着色器、Lobster 脚本或配色主题模板",
        "Display Name": "显示名称",
        "e.g. My Pulse Glow": "例如：我的脉冲光晕",
        "Enter a human-readable name for the new plugin": "输入新插件的显示名称",
        "Plugin ID": "插件 ID",
        "e.g. my-pulse-glow": "例如：my-pulse-glow",
        "Unique identifier using letters, digits, hyphens, or underscores": "由字母、数字、连字符或下划线组成的唯一标识符",
        "Description (optional)": "简介（可选）",
        "Short summary shown in Plugins Manager": "在插件管理器中显示的简短说明",
        "Optional short description for this plugin": "此插件的可选简短说明",
        "Create": "创建",
        "Plugin created: %s": "已创建插件：%s",
        "Plugin display name must not be empty.": "插件显示名称不能为空。",
        "Plugin ID must not be empty.": "插件 ID 不能为空。",
        "Jump to subgrid or section…": "跳转到子网格或章节…",
        "No matching subgrids.": "没有匹配的子网格。",
        "No matching tagged cells.": "没有匹配的标签单元格。",
        "Current": "当前",
        "Recent": "最近",
        "Tag": "标签",
        "Folded": "已折叠",
        "Jump": "跳转",
        "Filter subgrids by title or breadcrumb path": "按标题或层级路径筛选子网格",
        "Filter subgrids by title, breadcrumb path, or #tag": "按标题、层级路径或 #标签 筛选",
        "Type #tag to filter tagged cells": "输入 #标签 可跳转到标签单元格",
        "Command Palette…": "命令面板…",
        "Run command or plugin…": "运行命令或插件…",
        "No matching commands or plugins.": "没有匹配的命令或插件。",
        "Type #tag for tags or >cmd for commands": "输入 #标签 筛选标签，或输入 >命令 运行功能",
        "Filter subgrids, #tags, or >commands": "按标题、#标签 或 >命令 筛选",
        "Transition": "过渡动画",
        "Theme": "主题",
        "Run this command": "运行此命令",
        "Disabled": "不可用",
        "Jump to this subgrid": "跳转到该子网格",
        "Jump to this tagged cell": "跳转到该标签单元格",
        "only works in cell text mode": "仅在单元格文本编辑模式下有效",
        "Copy Diagnostics": "复制诊断信息",
        "Copy all plugin diagnostics to the clipboard": "将所有插件诊断信息复制到剪贴板",
        "Plugin diagnostics copied to clipboard.": "已将插件诊断信息复制到剪贴板。",
        "No plugin diagnostics to copy.": "没有可复制的插件诊断信息。",
        "All": "全部",
        "Transitions": "过渡动画",
        "Scripts": "脚本",
        "Themes": "主题",
        "Errors": "错误",
        "Backup Plugins…": "备份插件…",
        "Backup all installed user plugins to a ZIP archive": "将所有已安装的用户插件备份为 ZIP 压缩包",
        "Backed up %d user plugin(s).": "已备份 %d 个用户插件。",
        "No user plugins to back up.": "没有可备份的用户插件。",
        "Restore Backup…": "恢复备份…",
        "Restore user plugins from a backup ZIP archive": "从备份 ZIP 压缩包恢复用户插件",
        "Restored %d plugin(s) from backup.": "已从备份恢复 %d 个插件。",
        "Install a plugin bundle (.tsplugin.zip, .tsplugin.json, folder) or backup ZIP": "安装插件包（.tsplugin.zip、.tsplugin.json、文件夹）或备份 ZIP",
        "Filter plugins by category": "按类别筛选插件",
        "No plugins in this category.": "此类别下暂无插件。",
        "Current subgrid": "当前子表",
        "Cell": "单元格",
        "Off": "关闭",
        "Jump to this sibling subgrid": "跳转到该同级子表",
        "Zoom out and select this cell": "返回父层级并选中该单元格",
        "Filter transitions, scripts, and themes by name or ID": "按名称或 ID 筛选动画、脚本与主题插件",
        "Preview %s": "预览 %s",
        "Activate %s": "启用 %s",
        "Apply %s": "应用 %s",
        "Run %s": "运行 %s",
        "Export %s": "导出 %s",
        "Reveal %s in Finder": "在访达中显示 %s",
        "Uninstall %s": "卸载 %s",
        "Enable %s": "启用 %s",
        "Plugin: %s": "插件：%s",
        "Transition: %s": "层级动画：%s",
        "Theme: %s": "配色主题：%s",
        "Filter plugins…": "筛选插件…",
        "%d transitions · %d scripts · %d themes": "%d 个动画 · %d 个脚本 · %d 个主题",
        "No plugins match \"%s\".": "没有与“%s”匹配的插件。",
        "Invalid or corrupted plugin archive.": "无效或已损坏的插件压缩包。",
        "Plugin archive is empty.": "插件压缩包为空。",
        "Path traversal rejected in plugin archive.": "插件压缩包包含非法路径穿越，已拒绝导入。",
        "Symbolic link rejected in plugin archive.": "插件压缩包包含不安全的符号链接，已拒绝导入。",
        "Plugin archive exceeds safety limits.": "插件压缩包超出安全限制。",
        "Failed to create plugin archive.": "创建插件压缩包失败。",
        "Preview": "预览",
        "Uninstall": "卸载",
        "Reveal in Finder": "在访达中显示",
        "Open Plugins Folder…": "打开插件文件夹…",
        "Manage Plugins…": "管理插件…",
        "Plugins": "插件",
        "Hierarchy Transition Plugins": "层级切换动画插件",
        "Command / Script Plugins": "命令 / 脚本插件",
        "Color Palette Themes": "配色方案主题",
        "Transition Speed": "切换速度",
        "Fast": "快速",
        "Smooth": "平滑",
        "Cinematic": "电影级",
        "Classic TreeSheets": "经典 TreeSheets",
        "Warm Paper": "暖纸阅读",
        "Nordic Slate": "北欧深蓝",
        "Original TreeSheets system color palette matching classic defaults.": "还原经典 TreeSheets 默认系统配色方案。",
        "Gentle warm paper and ink accents crafted for comfortable long writing sessions.": "柔和暖纸与墨色点缀，适合长时间舒适阅读与写作。",
        "Crisp Nordic blue and cool slate accents with high readability.": "清爽北欧深蓝与冷灰石板配色，层次清晰易读。",
        "Reset to Classic": "重置为经典配色",
        "Install Starter Samples": "安装入门示例插件",
        "Starter sample plugins installed.": "已安装入门示例插件。",
        "Theme applied: %s": "已应用主题：%s",
        "Theme plugin not found: %s": "未找到主题插件：%s",
        "Theme reset to Classic TreeSheets.": "已重置为经典 TreeSheets 配色。",
        "Diagnostics": "诊断信息",
        "Built-in": "内置",
        "User": "用户",
        "Custom Metal": "自定义 Metal",
        "Active": "当前使用",
        "Activate": "启用",
        "Instant": "即时",
        "by": "作者：",
        "No script plugins installed. Click \"Open Plugins Folder…\" to add a .tsplugin.json + .lobster plugin.": "尚未安装脚本插件。点击“打开插件文件夹…”以添加 .tsplugin.json 与 .lobster 插件。",
        "Loaded %d plugin(s).": "已加载 %d 个插件。",
        "Loaded %d plugin(s) (%d error(s)).": "已加载 %d 个插件（%d 个错误）。",
        "No user plugins found.": "未找到用户插件。",
        "Script plugin not found: %s": "未找到脚本插件：%s",
        "Script plugin '%s' is disabled.": "脚本插件“%s”已禁用。",
        "Script file not found: %s": "未找到脚本文件：%s",
        "No document open.": "未打开文档。",
        "Enter rows and columns between 1 and 256.": "请输入 1 到 256 之间的行数和列数。",
        "Surrounding cells smoothly disperse outward on zoom in and gather inward around your cell on zoom out.": "放大进入时周围单元格平滑向四周推散，缩小返回时从四周合围归位。",
        "Smoothly morphs between the focused cell and its sub-level so you always feel your spatial location.": "在焦点单元格与其子层级之间平滑形变缩放，清晰呈现空间位置关系。",
        "Pronounced Z-axis parallax dive with soft backdrop dimming and luminous focus tracing.": "明显的 Z 轴景深穿梭效果，伴随柔和背景压暗与焦点光环追踪。",
        "Silky circular aperture spotlight expanding from or closing onto the hero cell at 120Hz.": "以 120Hz 丝滑圆形光圈聚光灯从焦点单元格展开或收拢穿透。",
        "Subtle opacity crossfade with minimal motion.": "柔和的透明度淡入淡出，减少动态位移。",
        "Immediate hierarchy switch with no animation, matching classic C++ TreeSheets.": "无动画即时切换层级，与经典 C++ TreeSheets 保持一致。",
        "Loaded %d transition plugin(s).": "已加载 %d 个层级切换插件。",
        "Loaded %d transition plugin(s) (%d error(s)).": "已加载 %d 个层级切换插件（%d 个错误）。",
        "No user transition plugins found.": "未找到用户层级切换插件。",
        "Plugins folder: %s": "插件文件夹：%s",
        "Level %d": "第 %d 层",
        "Back": "返回上一层",
        "Back to Overview": "返回总览",
        "No text selected.": "未选择文本。",
        "This operation doesn't work on thin selections.": "此操作不适用于细长选择区。",
        "The passwords differ.": "两次输入的密码不一致。",
        "There are no tags in this document.": "此文档中没有标签。",
        "Show cells with any of these tags:": "显示带有以下任一标签的单元格：",
        "Filter by tags": "按标签筛选",
        "nothing to resize": "没有可调整大小的内容",
        "Column width increased.": "列宽已增大。",
        "Column width decreased.": "列宽已减小。",
        "Text size increased.": "文本大小已增大。",
        "Text size decreased.": "文本大小已减小。",
        "Zoomed in.": "已放大。",
        "Zoomed out.": "已缩小。",
        "Saved %s successfully (in %lld milliseconds).": "已成功保存 %s（用时 %lld 毫秒）。",
        "Loaded %s (%d cells, %d characters) in %lld milliseconds.": "已加载 %s（%d 个单元格，%d 个字符），耗时 %lld 毫秒。",
        "Edit File": "编辑文件",
        "Edit %s": "编辑 %s",
        "Editing plugin file: %s": "正在编辑插件文件：%s",
        "Duplicate & Customize…": "复制并自定义…",
        "Duplicate & Customize %s": "复制并自定义 %s",
        "Duplicated plugin: %s": "已复制插件：%s",
        "Please select example file(s) to load:": "请选择要加载的示例文件：",
        "Browse…": "浏览…",
        "This operation requires a cell that contains a grid.": "此操作要求单元格包含一个网格。",
        "More than one cell must be selected.": "必须选择多个单元格。",
        "There is no content to collapse.": "没有可折叠的内容。",
        "Selected grid is not a table: cells must not already have sub-grids.": "所选网格不是表格：单元格不能已有子网格。",
        "Select a table with at least two columns.": "请选择至少包含两列的表格。",
        "Cannot move this cell up in the hierarchy.": "无法在层级中上移此单元格。",
        "Can only swap a cell that has text.": "只能互换包含文本的单元格。",
        "Can only move this cell into a Nx1 or 1xN grid.": "只能将此单元格移动到 Nx1 或 1xN 网格中。",
        "Can only move this cell from a Nx1 or 1xN grid.": "只能从 Nx1 或 1xN 网格中移动此单元格。",
        "No image in this cell.": "此单元格中没有图像。",
        "Uses": "使用",
        "Some icons are based on vscode-icons by Microsoft (CC BY 4.0):": "部分图标基于 Microsoft 的 vscode-icons（CC BY 4.0）：",
        "Customize Colors": "自定义颜色",
        "Customize Colors for %s": "自定义 %s 的颜色",
        "Edit all 9 colors of this user theme inline": "在此内联编辑该用户主题的全部 9 种颜色",
        "Save & Apply": "保存并应用",
        "Restore saved colors for this theme": "恢复该主题已保存的颜色",
        "Save updated colors to this theme manifest and apply live": "将更新后的颜色保存到该主题清单并立即应用",
        "Updated theme colors for %s.": "已更新主题“%s”的颜色。",
        "Built-in themes cannot be edited directly. Duplicate the theme first.": "内置主题无法直接编辑，请先复制后再自定义。",
        "Assign Shortcut…": "分配快捷键…",
        "Assign Shortcut for %s": "为 %s 分配快捷键",
        "Open Customize Shortcuts pre-selected to this plugin": "打开自定义快捷键并预选此插件",
        "Customize Transition": "自定义过渡效果",
        "Customize Transition for %s": "自定义 %s 的过渡参数",
        "Edit display name, duration, base preset, and Reduce Motion inline": "在此内联编辑显示名称、持续时间、基础预设和减弱动态效果",
        "Duration": "持续时间",
        "Base Preset": "基础预设",
        "Respect Reduce Motion": "遵循减弱动态效果",
        "Restore saved settings for this transition": "恢复该过渡效果已保存的参数",
        "Save updated settings to this transition manifest": "将更新后的参数保存到该过渡效果清单",
        "Updated transition settings for %s.": "已更新过渡效果“%s”的参数。",
        "Built-in transitions cannot be edited directly. Duplicate the transition first.": "内置过渡效果无法直接编辑，请先复制后再自定义。",
        "Customize Script": "自定义脚本",
        "Customize Script for %s": "自定义 %s 的脚本信息",
        "Edit display name, description, author, and version inline": "在此内联编辑显示名称、描述、作者和版本",
        "Description": "描述",
        "Author": "作者",
        "Version": "版本",
        "Restore saved metadata for this script": "恢复该脚本已保存的元数据",
        "Save updated metadata to this script manifest": "将更新后的元数据保存到该脚本清单",
        "Updated script metadata for %s.": "已更新脚本“%s”的元数据。",
        "Edit Metal Shader": "编辑 Metal 着色器",
        "Metal Shader Source": "Metal 着色器源码",
        "Edit the Metal Shading Language fragment shader for this transition": "编辑此过渡效果的 Metal 着色语言片段着色器",
        "Shader OK": "着色器正常",
        "Save & Compile": "保存并编译",
        "Save Metal shader source and compile live on GPU": "保存 Metal 着色器源码并在 GPU 上实时编译",
        "Saved and compiled shader for %s.": "已保存并编译“%s”的着色器。",
        "Saved shader for %s (compile error detected).": "已保存“%s”的着色器（检测到编译错误）。",
        "Edit Lobster Script": "编辑 Lobster 脚本",
        "Lobster Script Source": "Lobster 脚本源码",
        "Edit the Lobster source code for this script plugin": "编辑此脚本插件的 Lobster 源码",
        "Save Script": "保存脚本",
        "Save updated Lobster script source to disk": "将更新后的 Lobster 脚本源码保存到磁盘",
        "Save & Run": "保存并运行",
        "Save updated Lobster script source and run it on the active sheet": "保存更新后的 Lobster 脚本源码并立即在当前工作表上运行",
        "Saved script source for %s.": "已保存脚本“%s”的源码。",
        "Duplicate": "复制",
        "Duplicate Plugin": "复制插件",
        "Duplicate %s": "复制 %s",
        "Create an editable copy of this plugin": "创建此插件的可编辑副本",
        "Duplicated plugin as %s.": "已将插件复制为 %s。"
    ]

    // MARK: - Traditional Chinese (`zh_TW` / `zh-Hant`) Built-in Catalog

    private static let traditionalChineseDictionary: [String: String] = [
        "TreeSheets": "TreeSheets",
        "Untitled": "未命名",
        "<unnamed>": "<未命名>",
        "The Free Form Hierarchical Information Organizer": "自由形態階層資訊整理工具",

        "File": "檔案",
        "&File": "檔案",
        "Edit": "編輯",
        "&Edit": "編輯",
        "Insert": "插入",
        "&Insert": "插入",
        "Format": "格式",
        "&Format": "格式",
        "Grid": "表格與階層",
        "View": "顯示方式",
        "&View": "顯示方式",
        "Search": "尋找",
        "&Search": "尋找",
        "Filter": "篩選",
        "&Filter": "篩選",
        "Program": "程式",
        "&Program": "程式",
        "Script": "腳本",
        "S&cript": "腳本",
        "Options": "選項",
        "&Options": "選項",
        "Window": "視窗",
        "&Window": "視窗",
        "Help": "輔助說明",
        "&Help": "輔助說明",

        "About TreeSheets": "關於 TreeSheets",
        "Services": "服務",
        "Hide TreeSheets": "隱藏 TreeSheets",
        "Hide Others": "隱藏其他",
        "Show All": "顯示全部",
        "Quit TreeSheets": "結束 TreeSheets",

        "New": "新增…",
        "New Sheet": "新增工作表",
        "Open…": "打開…",
        "Open": "打開",
        "Open Recent": "打開最近使用過的檔案",
        "Clear Recent": "清除最近記錄",
        "Clear Menu": "清除選單",
        "Recent files cleared.": "已清除最近開啟的檔案記錄。",
        "Open Example": "打開內建範例",
        "Open example...": "打開範例…",
        "Save": "儲存",
        "Save As…": "另存新檔…",
        "Save as...": "另存新檔…",
        "Save All": "全部儲存",
        "Set Password…": "設定密碼保護…",
        "Auto-Export": "儲存時自動匯出",
        "No HTML Auto-Export": "不自動匯出 HTML",
        "Auto-Export HTML (With Images)": "自動匯出 HTML（含圖片）",
        "Auto-Export HTML (Without Images)": "自動匯出 HTML（不含圖片）",
        "Auto-Export Vector PDF": "自動匯出向量 PDF",
        "Import": "輸入",
        "Import XML / OPML…": "輸入 XML / OPML…",
        "Import XML (Include Attributes)…": "輸入 XML（包含屬性）…",
        "Import CSV…": "輸入 CSV…",
        "Import TSV…": "輸入 TSV…",
        "Import Indented Text…": "輸入縮排大綱文字…",
        "Export": "輸出",
        "Export HTML (Sidecar Images)…": "輸出 HTML（附帶圖片檔案）…",
        "Export HTML (Embedded Images)…": "輸出 HTML（內嵌 Base64 圖片）…",
        "Export HTML (Tables Only)…": "輸出 HTML（僅表格）…",
        "Export HTML (Bulleted List)…": "輸出 HTML（項目符號清單）…",
        "Export HTML (Headings Outline)…": "輸出 HTML（標題大綱）…",
        "Export Vector PDF…": "輸出向量 PDF…",
        "Export as SVG…": "輸出向量 SVG…",
        "Export 2x Retina PNG…": "輸出 2x Retina PNG 圖片…",
        "Export XML…": "輸出 XML…",
        "Export CSV…": "輸出 CSV…",
        "Export TSV…": "輸出 TSV…",
        "Export Indented Text…": "輸出縮排文字…",
        "Export Markdown…": "輸出 Markdown…",
        "Export JSON…": "輸出 JSON…",
        "Page Setup…": "頁面設定…",
        "Page setup": "頁面設定",
        "Print…": "列印…",
        "Print": "列印",
        "Close Tab": "關閉標籤頁",
        "Close": "關閉",
        "&Close": "關閉",
        "Close Window": "關閉視窗",

        "Undo": "還原",
        "Redo": "重做",
        "Cut": "剪下",
        "Copy": "拷貝",
        "Copy Special": "特殊拷貝",
        "Copy with Images": "拷貝（內嵌圖片）",
        "Copy as Continuous Text": "拷貝為連續文字",
        "Copy Selection as PNG": "拷貝畫布為 PNG 點陣圖",
        "Copy Selection as SVG": "拷貝選取區域為 SVG",
        "SVG copied to clipboard": "已將 SVG 拷貝到剪貼簿",
        "Paste": "貼上",
        "Paste Special": "選擇性貼上",
        "Paste Style Only": "僅貼上樣式",
        "Paste as Plain Text": "貼上為純文字",
        "Paste as Table (TSV)": "按表格貼上（TSV）",
        "Select All": "全選目前表格",
        "Edit Cell": "編輯儲存格",
        "Edit Cell (Jump to End)": "編輯儲存格（游標移至末尾）",
        "Progress to First Cell in New Row": "推進至下一列首儲存格",
        "Progress to Next Cell on Right": "推進至右側相鄰儲存格",
        "Delete": "刪除儲存格內容",
        "Delete Before": "向前刪除",

        "Add Subgrid": "新增子表",
        "New Subgrid (Custom Size)…": "新增指定尺寸子表…",
        "New subgrid": "新增子表",
        "Remove Subgrid": "移除子表",
        "Add Image…": "插入圖片…",
        "Repeat Last Image": "重複插入上次圖片",
        "Remove Image": "移除圖片",
        "Browsing": "瀏覽與連結",
        "Edit Hyperlink…": "編輯連結…",
        "Open Link": "打開連結",
        "Open File": "打開檔案",
        "Jump to Matching Cell": "跳至同名儲存格",
        "Jump to Matching Cell (Reverse)": "跳至上一個同名儲存格",
        "Jump to Matching Image": "跳至同圖儲存格",
        "Jump to Matching Image (Reverse)": "跳至上一個同圖儲存格",
        "Edit Note…": "編輯備註…",
        "Toggle Checkbox": "切換核取方塊",
        "Add Cell as Tag": "將目前文字設為標籤",
        "Add Cell Text as Tag": "將儲存格文字設為標籤",
        "Remove Tag": "移除標籤",
        "Remove Cell Text from Tags": "從標籤中移除儲存格文字",
        "Selection": "選取與移動",
        "Move to Next Cell": "移至下一儲存格",
        "Move to Previous Cell": "移至上一儲存格",
        "Move Selection Left": "選取範圍左移",
        "Move Selection Right": "選取範圍右移",
        "Move Selection Up": "選取範圍上移",
        "Move Selection Down": "選取範圍下移",
        "Move Cells Left": "儲存格左移",
        "Move Cells Right": "儲存格右移",
        "Move Cells Up": "儲存格上移",
        "Move Cells Down": "儲存格下移",
        "Extend Selection Left": "向左擴展選取範圍",
        "Extend Selection Right": "向右擴展選取範圍",
        "Extend Selection Up": "向上擴展選取範圍",
        "Extend Selection Down": "向下擴展選取範圍",
        "Extend Selection Full Rows": "擴展選取範圍至整列",
        "Extend Selection Rows Left": "向左擴展至列首",
        "Extend Selection Rows Right": "向右擴展至列尾",
        "Extend Selection Full Columns": "擴展選取範圍至整欄",
        "Extend Selection Columns Up": "向上擴展至欄首",
        "Extend Selection Columns Down": "向下擴展至欄尾",
        "Select Parent": "選取父儲存格",
        "Select First Child": "選取首個子儲存格",
        "Grid Reorganization": "表格重組",
        "Layout & Render Style": "佈局與算繪樣式",
        "Vertical + Grid Style": "縱向佈局 + 網格樣式",
        "Vertical + Bubble Style": "縱向佈局 + 氣泡樣式",
        "Vertical + Line Style": "縱向佈局 + 連線樣式",
        "Horizontal + Grid Style": "橫向佈局 + 網格樣式",
        "Horizontal + Bubble Style": "橫向佈局 + 氣泡樣式",
        "Horizontal + Line Style": "橫向佈局 + 連線樣式",
        "Text Editing": "文字編輯",
        "Cursor Left": "游標左移",
        "Cursor Right": "游標右移",
        "Word Left": "左移一詞",
        "Word Right": "右移一詞",
        "Text Sizing": "字級與欄寬",
        "Increase Text Size (No Subgrids)": "增大字級（不含子表）",
        "Decrease Text Size (No Subgrids)": "減小字級（不含子表）",
        "Shrink Sub-grids": "縮小全部子表文字",
        "Increase Column Width (No Subgrids)": "增加欄寬（不含子表）",
        "Decrease Column Width (No Subgrids)": "減小欄寬（不含子表）",
        "Text Style": "文字樣式",
        "Apply Last Cell Color": "套用上次儲存格顏色",
        "Apply Last Text Color": "套用上次文字顏色",
        "Apply Last Border Color": "套用上次邊框顏色",
        "Open Cell Colors": "打開儲存格顏色面板",
        "Open Text Colors": "打開文字顏色面板",
        "Open Border Colors": "打開邊框顏色面板",
        "Open Image Dropdown": "打開符號圖示面板",
        "Border 0": "邊框 0",
        "Border 1": "邊框 1",
        "Border 2": "邊框 2",
        "Border 3": "邊框 3",
        "Border 4": "邊框 4",
        "Border 5": "邊框 5",
        "Insert Row Above": "在上方插入列",
        "Insert Row Below": "在下方插入列",
        "Insert Column Left": "在左側插入欄",
        "Insert Column Right": "在右側插入欄",
        "Delete Row": "刪除目前列",
        "Delete Column": "刪除目前欄",
        "Wrap in Parent": "外包父儲存格",
        "Collapse Cells": "合併選取儲存格",
        "Split Cell at Caret": "在游標處分割儲存格",
        "Hierarchy Swap (F8)": "階層互換（F8）",
        "Flatten Hierarchy": "展平階層",
        "Hierarchify": "轉為階層結構",
        "Transpose Grid": "轉置欄列",
        "Sort Ascending": "遞增排序",
        "Sort Descending": "遞減排序",
        "Fold / Unfold Subgrid": "摺疊 / 展開子表",
        "Fold All Subgrids": "摺疊全部子表",
        "Unfold All Subgrids": "展開全部子表",

        "Bold": "粗體",
        "Italic": "斜體",
        "Underline": "底線",
        "Strikethrough": "刪除線",
        "Monospace": "等寬字體",
        "Reset Text Style": "重置文字樣式",
        "Reset Colors": "重置顏色",
        "Increase Text Size": "增大字級",
        "Decrease Text Size": "減小字級",
        "Reset Text Size": "重置相對字級",
        "Increase Column Width": "增加欄寬",
        "Decrease Column Width": "減小欄寬",
        "Reset Column Width": "重置欄寬",
        "Align Auto": "自動水平對齊",
        "Align Left": "靠左對齊",
        "Align Center": "置中對齊",
        "Align Right": "靠右對齊",
        "Vertical Align Auto": "自動垂直對齊",
        "Align Top": "靠上對齊",
        "Align Middle": "垂直置中",
        "Align Bottom": "靠下對齊",
        "Toggle Child Orientation": "切換子表排列方向",
        "Vertical Orientation": "縱向排列",
        "Horizontal Orientation": "橫向排列",
        "Grid Draw Style": "網格樣式",
        "Bubble Draw Style": "氣泡樣式",
        "Line Draw Style": "連線大綱樣式",
        "Image Operations": "圖片處理",
        "Resize Image in Current View…": "調整本層顯示大小…",
        "Scale Image in Current View (%)…": "按百分比縮放本層顯示…",
        "Reset Image View Scale": "重置本層圖片縮放",
        "Resample Image Pixels (Width)…": "重新取樣圖片像素（按寬度）…",
        "Resample Image Pixels (%)…": "重新取樣圖片像素（按比例）…",
        "Convert Image to PNG": "轉換圖片為 PNG",
        "Convert Image to JPEG": "轉換圖片為 JPEG",
        "Save Selected Image(s) to Disk…": "輸出選取原圖到磁碟…",
        "Copy Selected Image Bitmap": "拷貝選取圖片到剪貼簿",

        "Zoom In": "進入下一階層",
        "Zoom Out": "返回上一階層",
        "Previous Sibling Subgrid": "上一個同級子表",
        "Next Sibling Subgrid": "下一個同級子表",
        "Increase Base Font Size": "放大全域基準字級",
        "Decrease Base Font Size": "縮小全域基準字級",
        "Reset Base Font Size": "重置全域基準字級",
        "Toggle Find Bar": "顯示 / 隱藏尋找列",
        "Toggle Find & Replace": "尋找與取代",
        "Toggle Format Inspector": "顯示 / 隱藏格式檢閱器",
        "Toggle Toolbar": "顯示 / 隱藏工具列",
        "Toggle Status Bar": "顯示 / 隱藏狀態列",
        "Tabs at Bottom": "標籤列置於底部",
        "Centered Document": "文件置中顯示",
        "Auto-Shrink Nested Text": "自動縮小深層文字",
        "Fast Line Rendering": "快速線條算繪",
        "Colored Inner Borders": "彩色內邊框",
        "Thin Insertion Selection": "啟用細線插入選取",
        "Fit Document to Viewport": "縮放至視窗寬度",
        "Invert Dark Appearance": "反色顯示",
        "Hover Cell Shadow": "游標懸停陰影",
        "Split Pane Right": "向右分割窗格",
        "Split Pane Down": "向下分割窗格",
        "Close Split Pane": "合併關閉目前分欄",
        "Next Tab": "下一個標籤頁",
        "Previous Tab": "上一個標籤頁",
        "Toggle Full Screen": "進入 / 離開全螢幕",

        "Find…": "尋找…",
        "Find & Replace…": "尋找與取代…",
        "Find Next": "尋找下一個",
        "Find Previous": "尋找上一個",
        "Case Sensitive": "區分大小寫",
        "Current View Only": "僅在目前階層內尋找",
        "Filter by Search Term": "僅顯示符合尋找詞的儲存格",
        "Filter by Tag…": "按標籤篩選…",
        "Filter by Date Range…": "按編輯日期範圍篩選…",
        "Filter Recent Edits (10%)": "顯示最近 10% 編輯",
        "Filter Recent Edits (25%)": "顯示最近 25% 編輯",
        "Filter Recent Edits (50%)": "顯示最近 50% 編輯",
        "More Recent Edits (+1%)": "擴大最近編輯範圍 (+1%)",
        "Fewer Recent Edits (-1%)": "縮小最近編輯範圍 (-1%)",
        "Filter Cells with Notes": "僅顯示含備註的儲存格",
        "Filter Same Background": "僅顯示相同背景色",
        "Filter Same Text": "僅顯示相同文字",
        "Filter Same Style": "僅顯示相同文字樣式",
        "Next Filtered Cell": "跳至下一個篩選結果",
        "Clear Filter": "清除篩選",
        "Filter Union Mode": "疊加篩選結果（聯集）",
        "Show Matching Subgrids": "篩選時包含下級子表",
        "Show Matching Full Rows": "篩選時顯示整列",

        "Execute Program": "執行表格程式",
        "Clear Program Views": "清空程式輸出檢視",
        "Mark as Data": "標記為一般資料",
        "Mark as Operation Code": "標記為程式指令",
        "Mark as Variable Assign": "標記為變數賦值",
        "Mark as Variable Read (Horizontal View)": "標記為變數讀取（橫向檢視）",
        "Mark as Horizontal View": "標記為橫向檢視",
        "Mark as Vertical View": "標記為縱向檢視",
        "Mark as Formula (=)": "標記為計算公式 (=)",
        "Freeze Formula to Data": "將公式結果固化為純文字",
        "Run Lobster Code…": "執行 Lobster 腳本程式碼…",
        "Run Lobster Script File…": "執行外部 Lobster 腳本檔案…",
        "Add Script to Menu…": "加入腳本至選單…",
        "Remove Script from Menu…": "從選單移除腳本…",
        "Enable Agent Socket Server": "啟用 Agent 自動化 Socket 服務",

        "Language": "介面語言",
        "Change language...": "切換介面語言…",
        "Corner Roundness": "圓角半徑",
        "Radius 0": "圓角 0",
        "Radius 1": "圓角 1",
        "Radius 2": "圓角 2",
        "Radius 3": "圓角 3",
        "Radius 4": "圓角 4",
        "Radius 5": "圓角 5",
        "Radius 6": "圓角 6",
        "Apply Tag…": "套用標籤…",
        "What size grid would you like to start with?": "您希望以多大尺寸的網格開始？",
        "What subgrid size would you like to start with?": "您希望建立多大尺寸的子表？",
        "Rows:": "列數：",
        "Columns:": "欄數：",
        "System Default": "跟隨系統預設",
        "English": "English（英文）",
        "Simplified Chinese": "简体中文",
        "Traditional Chinese": "繁體中文",
        "Create .bak Backup on Save": "儲存時產生 .bak 備份",
        "Auto-Save Recovery Copies": "自動儲存當機復原副本",
        "Auto-Reload Modified Files": "自動重新載入外部修改的檔案",
        "Auto-Save on Window Deactivate": "切換視窗時自動儲存",
        "Default Image Format: PNG": "預設圖片格式：PNG",
        "Default Image Format: JPEG": "預設圖片格式：JPEG",
        "Ctrl/Cmd Wheel Zooms View": "滾輪直接縮放檢視",
        "Default Column Width…": "設定預設欄寬…",
        "Document Background Color…": "設定文件背景色…",

        "Interactive Tutorial": "互動式入門教學",
        "Formula & Program Reference": "公式與程式操作參考",
        "Tutorial Webpage": "打開網頁版教學",
        "Lobster Script Reference": "Lobster 腳本 API 參考",
        "Tutorial web page could not be found.": "找不到教學網頁。",
        "Script reference could not be found.": "找不到腳本參考文件。",
        "Can paste or drop only exactly one file.": "一次只能貼上或拖放一個檔案。",
        "It seems that you are about to paste or drop a TreeSheets file. What would you like to do?": "您似乎正要貼上或拖放一個 TreeSheets 檔案。您希望如何處理？",
        "Open TreeSheets file": "開啟 TreeSheets 檔案",
        "Paste file path": "貼上檔案路徑",

        "Overview": "總覽",
        "View path": "目前階層路徑",
        "Cell (%c, %r)": "儲存格（%c，%r）",
        "Document tools": "文件工具",
        "Subgrid": "子表",
        "Image": "圖片",
        "More actions": "更多操作",
        "Find in document": "在文件中尋找…",
        "Previous match": "上一個符合項目",
        "Next match": "下一個符合項目",
        "Close search": "關閉尋找列",
        "Replace": "取代",
        "Replace with": "取代為…",
        "Replace next": "取代下一個",
        "Replace all": "全部取代",
        "Close inspector": "關閉格式側邊欄",
        "Select a cell to format it.": "選取一個或多個儲存格以設定格式。",
        "Text style": "文字樣式",
        "Relative size": "相對字級",
        "Alignment": "對齊與佈局",
        "Horizontal alignment": "水平對齊",
        "Vertical alignment": "垂直對齊",
        "Child layout": "子表方向",
        "Draw style": "繪製風格",
        "Grid spacing": "邊框間距",
        "Column width": "目前欄寬",
        "Cell appearance": "儲存格外觀",
        "Cell fill": "填滿",
        "Text color": "文字顏色",
        "Grid border": "表格邊框",
        "Symbol": "圖示",
        "Custom color": "自訂顏色",
        "Size in this view": "本層顯示尺寸",
        "Original pixels": "原圖尺寸",
        "Resize in this view…": "調整本層顯示大小…",
        "Reset": "重設",
        "Remove": "移除",
        "Scale %": "縮放比例",
        "Reset scale": "重置縮放",
        "Resample…": "重新取樣…",
        "Width (px)": "寬度（像素）",
        "Formula bar": "公式與內容列",
        "Link": "連結",
        "Note": "備註",
        "Tags": "文件標籤",
        "Add tag": "設為標籤",
        "Filter active": "篩選已啟用",
        "Ready": "就緒",
        "Saved": "已儲存",
        "Loaded": "已打開",
        "Exported": "已輸出",
        "Export failed": "輸出失敗",
        "No matching cell found.": "找不到符合的儲存格。",
        "No matching cell found!": "找不到符合的儲存格！",
        "No text in this cell.": "此儲存格中沒有文字。",
        "No matches for search.": "找不到搜尋相符項目。",
        "No search.": "尚未輸入搜尋內容。",
        "This operation requires a selection.": "此操作需要先選取儲存格。",
        "No cells selected.": "尚未選取儲存格。",
        "Text has been replaced.": "文字已取代。",
        "Now viewing TreeSheet to fit to the screen exactly, press F12 to return to normal.": "目前正以符合螢幕大小檢視 TreeSheet，按 F12 恢復正常比例。",
        "1:1 scale restored.": "已恢復 1:1 比例。",
        "Can't sort: make a 1xN selection to indicate what column to sort on, and what rows to affect": "無法排序：請選取 1xN 區域以指定要排序的欄及受影響的列。",
        "Open documents": "已打開的文件",
        "Resize panes": "拖移調整分欄比例",

        "OK": "好",
        "Apply": "套用",
        "Cancel": "取消",
        "Run": "執行",
        "Yes": "是",
        "No": "否",
        "Password": "密碼",
        "Confirm password": "確認密碼",
        "Enter the password for %s": "請輸入「%s」的存取密碼：",
        "An empty password removes password protection.": "留空密碼將移除目前文件的密碼保護。",
        "Passwords do not match.": "兩次輸入的密碼不一致。",
        "Save changes to \"%s\" before closing?": "關閉前是否儲存對「%s」的更改？",
        "Your changes will be lost if you don't save them.": "如果不儲存，您所做的修改將會遺失。",
        "Don't Save": "不儲存",
        "External File Modification": "檔案已在外部被修改",
        "File modification conflict!": "檔案修改衝突！",
        "%s\nhas been modified on disk by another program / computer:\nWould you like to discard your changes and re-load from disk?": "%s\n已被其他程式或電腦修改：\n是否要捨棄變更並從磁碟重新載入？",
        "\"%s\" was modified on disk while you have unsaved local edits.": "「%s」在磁碟上已被其他程式修改，而目前視窗仍有未儲存的本機編輯。",
        "Reload Disk Version": "重新載入磁碟版本",
        "Keep Local Edits": "保留本機修改",
        "Autosave load": "自動儲存復原",
        "A temporary autosave file exists, would you like to load it instead?": "存在臨時自動儲存的復原檔案，是否改為載入該復原副本？",
        "Recovery File Found": "發現自動復原副本",
        "A newer auto-save recovery copy exists for \"%s\". Load the recovery copy?": "偵測到「%s」存在自動儲存的復原副本，是否載入該復原副本？",
        "Load Recovery Copy": "載入復原副本",
        "Open Disk File": "打開原磁碟檔案",
        "File has been re-loaded because of modifications of another program / computer": "由於其他程式或電腦的修改，檔案已重新載入",
        "Target URL or Cell Title": "目標網址、檔案路徑或儲存格標題",
        "Empty to remove the link": "留空以移除連結",
        "Link to": "連結至",
        "Web page or file": "網頁或檔案",
        "Nearest cell with this text": "具有此文字的最近儲存格",
        "Link Type": "連結類型",
        "External URL or File": "外部網址或本機檔案",
        "Internal Cell Title": "文件內儲存格標題",
        "Remove Link": "移除連結",
        "From (YYYY-MM-DD)": "起始日期 (YYYY-MM-DD)",
        "To (YYYY-MM-DD)": "結束日期 (YYYY-MM-DD)",
        "Rows": "列數",
        "Columns": "欄數",
        "Paper size": "紙張大小",
        "Orientation": "方向",
        "Portrait": "直向",
        "Landscape": "橫向",
        "Margins (mm)": "頁邊距（公釐）",
        "Print scale width (px, 0 = auto fit)": "列印頁面像素寬度（0 表示自動適應）",
        "Set Print Scale": "設定列印縮放",
        "How many pixels wide should a page be? (0 for auto fit)": "頁面寬度應為多少像素？（輸入 0 表示自動調整）",
        "scale:": "縮放：",
        "Image Resize": "調整圖片大小",
        "Please enter the new image width:": "請輸入新的圖片寬度：",
        "Please enter the percentage you want the image scaled by:": "請輸入圖片縮放的百分比：",
        "Width": "寬度",
        "Enter a valid whole number.": "請輸入有效的整數。",
        "The margins must leave space on the page.": "頁邊距必須小於紙張寬高的一半。",
        "Print Preview": "預覽列印",
        "Print Preview…": "預覽列印…",
        "Export PDF…": "輸出 PDF…",
        "Set Print Scale…": "設定列印縮放…",
        "Scale (px)": "縮放寬度 (px)",
        "Auto": "自動適應",
        "Templates": "範本",
        "Examples": "範例",
        "Open File as Template…": "作為範本打開檔案…",
        "Add Files as Templates…": "加入檔案為範本…",
        "Save Current Document as Template…": "將目前文件存為範本…",
        "Remove Template…": "移除範本…",
        "Template name": "範本名稱",
        "Customize Shortcuts…": "自訂快捷鍵…",
        "Command": "指令",
        "Record Key": "錄製按鍵",
        "Press keys…": "請按下快捷鍵…",
        "Clear": "清除",
        "Reset All": "全部重置",
        "Minimize on Close": "關閉按鈕改為最小化",
        "Start Minimized": "啟動時最小化",
        "Save on Minimize and Exit": "最小化與結束時自動儲存",
        "Global Shortcut (Ctrl+Alt+Shift+Space)": "全域呼出快捷鍵 (Ctrl+Alt+Shift+Space)",
        "Could not register the shortcut %s.": "無法註冊全域快捷鍵 %s。",
        "Edited %s %s": "編輯於 %s %s",
        "Width %s": "欄寬 %s",
        "Size %s": "字級 %s",
        "%d characters": "%d 個字元",
        "%d cells": "%d 個儲存格",
        "Duplicate View in Split Right": "在右側分欄複製目前檢視",
        "Font…": "內文字體…",
        "Typewriter Font…": "等寬字體…",
        "Colors…": "自訂調色盤…",
        "Check for Updates…": "檢查更新…",
        "No subgrid created.": "未建立子網格。",
        "No image found to convert": "找不到可轉換的影像",
        "Images in selected cells have been converted to JPEG format.": "所選儲存格中的影像已轉換為 JPEG 格式。",
        "Images in selected cells have been converted to PNG format.": "所選儲存格中的影像已轉換為 PNG 格式。",
        "Save cancelled.": "已取消儲存。",
        "Image(s) have been saved to disk.": "影像已儲存到磁碟。",
        "Bitmap copied to clipboard": "點陣圖已複製到剪貼簿",
        "There are no images in the selection.": "選取範圍中沒有影像。",
        "This operation works on a single selected cell only.": "此操作僅適用於單一選取的儲存格。",
        "The document will be encrypted when saved.": "儲存時將加密該文件。",
        "The document will be saved unencrypted.": "該文件將以未加密形式儲存。",
        "Password unchanged.": "密碼未變更。",
        "Colors": "顏色",
        "Defaults": "恢復預設",
        "Cursor": "游標",
        "Hover shadow": "懸停陰影",
        "Search results": "搜尋結果",
        "Links": "連結",
        "Operations": "運算操作",
        "Variable assignments": "變數指派",
        "Variable reads": "變數讀取",
        "Views": "檢視",
        "Custom dropdown color": "自訂下拉色彩",
        "Nothing more to undo.": "沒有可復原的操作。",
        "Nothing more to redo.": "沒有可重做的操作。",
        "Run Lobster code": "執行 Lobster 程式碼",
        "Open from Menu…": "從選單打開…",
        "Open from Menu": "從選單打開",
        "Save and Add to Menu": "儲存並加入選單",
        "Please select the Lobster script to open:": "請選擇要打開的 Lobster 腳本：",
        "Please select the script to open:": "請選擇要打開的腳本：",
        "Choose Lobster file to write": "選擇要寫入的 Lobster 檔案",
        "Cannot open file.": "無法打開檔案。",
        "Error writing to file!": "寫入檔案出錯！",
        "Error writing to file.": "寫入檔案出錯。",
        "Error exporting to SVG file!": "輸出 SVG 檔案出錯！",
        "Error exporting to PDF file!": "輸出 PDF 檔案出錯！",
        "File exported successfully.": "檔案輸出成功。",
        "Choose image file to save:": "選擇要儲存的影像檔案：",
        "Export cancelled.": "已取消輸出。",
        "Open file cancelled.": "已取消打開檔案。",
        "New file cancelled.": "已取消新建檔案。",
        "Please save the document first.": "請先儲存文件。",
        "Agent socket: %s": "Agent 通訊端：%s",
        "Agent socket closed": "Agent 通訊端已關閉",
        "Keybinding cancelled.": "已取消快捷鍵設定。",
        "Invert in dark mode": "在深色模式中反轉",
        "Press F11 to exit fullscreen mode.": "按 F11 離開全螢幕模式。",
        "Hierarchy Transition": "層級切換動畫",
        "Smooth Camera Zoom": "鏡頭絲滑推拉",
        "Continuous physical camera zoom across the sheet with zero seams, blur, or extra overlay.": "整張表格如同同一張紙面，鏡頭順滑推近/拉遠，無割裂、無模糊、無額外藍塊閃爍。",
        "Keymap Preset": "鍵位方案",
        "MacBook Modern (Zero-Fn)": "MacBook 現代版（零 Fn 鍵）",
        "Original C++ TreeSheets shortcuts (PgUp/PgDn, F1–F12, Insert/Del).": "原版 C++ TreeSheets 鍵位（含 PgUp/PgDn、F1–F12、Insert/Del）。",
        "All-2-key MacBook shortcuts: ⌘=/⌘- zoom, ⌘D subgrid, ⌘\\ wrap, ⌘/ fold, ⌥=/⌥- size, ⌥→/← width, ⌘K palette, ⌘P jump.": "全 2 鍵極簡 MacBook 鍵位：⌘=/⌘- 推拉層級、⌘D 建子表、⌘\\ 包父格、⌘/ 折疊、⌥=/⌥- 字號、⌥→/← 欄寬、⌘K 命令、⌘P 速跳。",
        "Keymap Preset: MacBook Modern (Zero-Fn)": "鍵位方案：MacBook 現代版（零 Fn 鍵）",
        "Keymap Preset: Classic TreeSheets": "鍵位方案：經典原版 TreeSheets",
        "Keymap Preset: %s": "鍵位方案：%s",
        "MacBook Modern Tutorial": "MacBook 現代快捷鍵教學",
        "Shortcut Cheat Sheet": "快捷鍵速查表",
        "Opened MacBook Modern interactive tutorial.": "已打開 MacBook 現代快捷鍵互動教學。",
        "Opened Shortcut Cheat Sheet.": "已打開快捷鍵速查表。",
        "Updated Shortcut Cheat Sheet.": "已更新快捷鍵速查表。",
        "Live reference reflecting your active keymap preset and custom shortcuts. Switch presets in Options > Keymap Preset.": "即時同步目前鍵位方案與自訂按鍵，隨時可在「選項 > 鍵位方案」中切換。",
        "Shortcut": "快捷鍵",
        "Hierarchy & Navigation": "層級推拉與導航",
        "Subgrids & Structure": "子網格與結構",
        "Text Size, Width & Formatting": "字號、欄寬與格式",
        "Search, Editing & Help": "搜尋、編輯與說明",
        "Delete Subgrid": "刪除整張子網格",
        "Next Filter Match": "下一個過濾相符項",
        "Edit at End of Cell": "跳至格尾編輯",
        "Spatial Gather & Disperse": "空間推散與合圍",
        "Hero Zoom Morph": "空間焦點縮放",
        "Spatial Depth": "景深穿梭",
        "Radial Spotlight Iris": "光圈聚焦穿透",
        "Gentle Crossfade": "柔和淡入淡出",
        "Instant (Classic)": "無動畫（原版即時）",
        "Reload Plugins": "重新載入外掛",
        "Plugins reloaded.": "已重新載入外掛。",
        "Plugins reloaded (%d error(s)).": "已重新載入外掛（%d 個錯誤）。",
        "Install Plugin…": "安裝外掛…",
        "Plugin installed: %s": "已安裝外掛：%s",
        "Plugin updated: %s": "已更新外掛：%s",
        "Plugin install failed: %s": "外掛安裝失敗：%s",
        "Plugin uninstalled: %s": "已解除安裝外掛：%s",
        "Export Plugin": "匯出外掛",
        "Plugin exported: %s": "已匯出外掛：%s",
        "Plugin export failed: %s": "外掛匯出失敗：%s",
        "Show Spatial Depth HUD": "顯示空間層級指示器",
        "Show Spatial Minimap": "顯示空間上下文小地圖",
        "Return to parent level": "返回上一階層",
        "Choose a hierarchy level to jump to": "選擇要跳轉的階層",
        "Switch to the previous sibling subgrid": "切換到上一個同級子表",
        "Switch to the next sibling subgrid": "切換到下一個同級子表",
        "Quick Jump to Subgrid…": "快速跳轉至子網格…",
        "Back in View History": "返回檢視歷史",
        "Forward in View History": "前進檢視歷史",
        "View History": "檢視歷史",
        "Return to the previous view in navigation history": "返回導覽歷史中的上一個檢視",
        "Advance to the next view in navigation history": "前進到導覽歷史中的下一個檢視",
        "Unavailable": "不可用",
        "Shader Error": "著色器錯誤",
        "Please select file(s) to import:": "請選擇要匯入的檔案：",
        "File load error.": "檔案載入錯誤。",
        "New Plugin…": "新增外掛…",
        "Create New Plugin": "新增外掛",
        "Create a new transition, script, or theme plugin": "建立新的層級動畫、腳本或配色主題外掛",
        "Plugin Kind": "外掛類型",
        "Transition (.metal)": "動畫 (.metal)",
        "Script (.lobster)": "腳本 (.lobster)",
        "Theme (Colors)": "主題 (配色)",
        "Choose whether to scaffold a transition shader, Lobster script, or color theme": "選擇要建立的動畫著色器、Lobster 腳本或配色主題範本",
        "Display Name": "顯示名稱",
        "e.g. My Pulse Glow": "例如：我的脈衝光暈",
        "Enter a human-readable name for the new plugin": "輸入新外掛的顯示名稱",
        "Plugin ID": "外掛 ID",
        "e.g. my-pulse-glow": "例如：my-pulse-glow",
        "Unique identifier using letters, digits, hyphens, or underscores": "由字母、數字、連字號或底線組成的唯一識別碼",
        "Description (optional)": "簡介（選填）",
        "Short summary shown in Plugins Manager": "在外掛管理員中顯示的簡短說明",
        "Optional short description for this plugin": "此外掛的選填簡短說明",
        "Create": "建立",
        "Plugin created: %s": "已建立外掛：%s",
        "Plugin display name must not be empty.": "外掛顯示名稱不能為空。",
        "Plugin ID must not be empty.": "外掛 ID 不能為空。",
        "Jump to subgrid or section…": "跳轉到子網格或章節…",
        "No matching subgrids.": "沒有相符的子網格。",
        "No matching tagged cells.": "沒有相符的標籤儲存格。",
        "Current": "目前",
        "Recent": "最近",
        "Tag": "標籤",
        "Folded": "已摺疊",
        "Jump": "跳轉",
        "Filter subgrids by title or breadcrumb path": "按標題或階層路徑篩選子網格",
        "Filter subgrids by title, breadcrumb path, or #tag": "按標題、階層路徑或 #標籤 篩選",
        "Type #tag to filter tagged cells": "輸入 #標籤 可跳轉到標籤儲存格",
        "Command Palette…": "命令面板…",
        "Run command or plugin…": "執行命令或外掛…",
        "No matching commands or plugins.": "沒有相符的命令或外掛。",
        "Type #tag for tags or >cmd for commands": "輸入 #標籤 篩選標籤，或輸入 >命令 執行功能",
        "Filter subgrids, #tags, or >commands": "依標題、#標籤 或 >命令 篩選",
        "Transition": "過渡動畫",
        "Theme": "主題",
        "Run this command": "執行此命令",
        "Disabled": "不可用",
        "Jump to this subgrid": "跳轉到該子網格",
        "Jump to this tagged cell": "跳轉到該標籤儲存格",
        "only works in cell text mode": "僅在儲存格文字編輯模式下有效",
        "Copy Diagnostics": "複製診斷資訊",
        "Copy all plugin diagnostics to the clipboard": "將所有外掛診斷資訊複製到剪貼簿",
        "Plugin diagnostics copied to clipboard.": "已將外掛診斷資訊複製到剪貼簿。",
        "No plugin diagnostics to copy.": "沒有可複製的外掛診斷資訊。",
        "All": "全部",
        "Transitions": "過渡動畫",
        "Scripts": "腳本",
        "Themes": "主題",
        "Errors": "錯誤",
        "Backup Plugins…": "備份外掛…",
        "Backup all installed user plugins to a ZIP archive": "將所有已安裝的使用者外掛備份為 ZIP 壓縮檔",
        "Backed up %d user plugin(s).": "已備份 %d 個使用者外掛。",
        "No user plugins to back up.": "沒有可備份的使用者外掛。",
        "Restore Backup…": "還原備份…",
        "Restore user plugins from a backup ZIP archive": "從備份 ZIP 壓縮檔還原使用者外掛",
        "Restored %d plugin(s) from backup.": "已從備份還原 %d 個外掛。",
        "Install a plugin bundle (.tsplugin.zip, .tsplugin.json, folder) or backup ZIP": "安裝外掛封裝（.tsplugin.zip、.tsplugin.json、資料夾）或備份 ZIP",
        "Filter plugins by category": "依類別篩選外掛",
        "No plugins in this category.": "此類別下暫無外掛。",
        "Current subgrid": "目前子表",
        "Cell": "儲存格",
        "Off": "關閉",
        "Jump to this sibling subgrid": "跳轉到該同級子表",
        "Zoom out and select this cell": "返回父階層並選中該儲存格",
        "Filter transitions, scripts, and themes by name or ID": "按名稱或 ID 篩選動畫、腳本與主題外掛",
        "Preview %s": "預覽 %s",
        "Activate %s": "啟用 %s",
        "Apply %s": "套用 %s",
        "Run %s": "執行 %s",
        "Export %s": "匯出 %s",
        "Reveal %s in Finder": "在 Finder 中顯示 %s",
        "Uninstall %s": "解除安裝 %s",
        "Enable %s": "啟用 %s",
        "Plugin: %s": "外掛：%s",
        "Transition: %s": "層級動畫：%s",
        "Theme: %s": "配色主題：%s",
        "Filter plugins…": "篩選外掛…",
        "%d transitions · %d scripts · %d themes": "%d 個動畫 · %d 個腳本 · %d 個主題",
        "No plugins match \"%s\".": "沒有與「%s」相符的外掛。",
        "Invalid or corrupted plugin archive.": "無效或已損毀的外掛壓縮檔。",
        "Plugin archive is empty.": "外掛壓縮檔為空。",
        "Path traversal rejected in plugin archive.": "外掛壓縮檔包含非法路徑穿越，已拒絕匯入。",
        "Symbolic link rejected in plugin archive.": "外掛壓縮檔包含不安全的符號連結，已拒絕匯入。",
        "Plugin archive exceeds safety limits.": "外掛壓縮檔超出安全限制。",
        "Failed to create plugin archive.": "建立外掛壓縮檔失敗。",
        "Preview": "預覽",
        "Uninstall": "解除安裝",
        "Reveal in Finder": "在 Finder 中顯示",
        "Open Plugins Folder…": "打開外掛資料夾…",
        "Manage Plugins…": "管理外掛…",
        "Plugins": "外掛",
        "Hierarchy Transition Plugins": "層級切換動畫外掛",
        "Command / Script Plugins": "命令 / 腳本外掛",
        "Color Palette Themes": "配色方案主題",
        "Transition Speed": "切換速度",
        "Fast": "快速",
        "Smooth": "平滑",
        "Cinematic": "電影級",
        "Classic TreeSheets": "經典 TreeSheets",
        "Warm Paper": "暖紙閱讀",
        "Nordic Slate": "北歐深藍",
        "Original TreeSheets system color palette matching classic defaults.": "還原經典 TreeSheets 預設系統配色方案。",
        "Gentle warm paper and ink accents crafted for comfortable long writing sessions.": "柔和暖紙與墨色點綴，適合長時間舒適閱讀與寫作。",
        "Crisp Nordic blue and cool slate accents with high readability.": "清爽北歐深藍與冷灰石板配色，層次清晰易讀。",
        "Reset to Classic": "重設為經典配色",
        "Install Starter Samples": "安裝入門範例外掛",
        "Starter sample plugins installed.": "已安裝入門範例外掛。",
        "Theme applied: %s": "已套用主題：%s",
        "Theme plugin not found: %s": "找不到主題外掛：%s",
        "Theme reset to Classic TreeSheets.": "已重設為經典 TreeSheets 配色。",
        "Diagnostics": "診斷資訊",
        "Built-in": "內建",
        "User": "使用者",
        "Custom Metal": "自訂 Metal",
        "Active": "使用中",
        "Activate": "啟用",
        "Instant": "即時",
        "by": "作者：",
        "No script plugins installed. Click \"Open Plugins Folder…\" to add a .tsplugin.json + .lobster plugin.": "尚未安裝腳本外掛。點選「打開外掛資料夾…」以新增 .tsplugin.json 與 .lobster 外掛。",
        "Loaded %d plugin(s).": "已載入 %d 個外掛。",
        "Loaded %d plugin(s) (%d error(s)).": "已載入 %d 個外掛（%d 個錯誤）。",
        "No user plugins found.": "未找到使用者外掛。",
        "Script plugin not found: %s": "找不到腳本外掛：%s",
        "Script plugin '%s' is disabled.": "腳本外掛「%s」已停用。",
        "Script file not found: %s": "找不到腳本檔案：%s",
        "No document open.": "尚未開啟文件。",
        "Enter rows and columns between 1 and 256.": "請輸入 1 到 256 之間的列數與欄數。",
        "Surrounding cells smoothly disperse outward on zoom in and gather inward around your cell on zoom out.": "放大進入時周圍儲存格平滑向四周推散，縮小返回時從四周合圍歸位。",
        "Smoothly morphs between the focused cell and its sub-level so you always feel your spatial location.": "在焦點儲存格與其子層級之間平滑形變縮放，清晰呈現空間位置關係。",
        "Pronounced Z-axis parallax dive with soft backdrop dimming and luminous focus tracing.": "明顯的 Z 軸景深穿梭效果，伴隨柔和背景壓暗與焦點光環追蹤。",
        "Silky circular aperture spotlight expanding from or closing onto the hero cell at 120Hz.": "以 120Hz 絲滑圓形光圈聚光燈從焦點儲存格展開或收攏穿透。",
        "Subtle opacity crossfade with minimal motion.": "柔和的透明度淡入淡出，減少動態位移。",
        "Immediate hierarchy switch with no animation, matching classic C++ TreeSheets.": "無動畫即時切換層級，與經典 C++ TreeSheets 保持一致。",
        "Loaded %d transition plugin(s).": "已載入 %d 個層級切換外掛。",
        "Loaded %d transition plugin(s) (%d error(s)).": "已載入 %d 個層級切換外掛（%d 個錯誤）。",
        "No user transition plugins found.": "未找到使用者層級切換外掛。",
        "Plugins folder: %s": "外掛資料夾：%s",
        "Level %d": "第 %d 層",
        "Back": "返回上一層",
        "Back to Overview": "返回總覽",
        "No text selected.": "未選取文字。",
        "This operation doesn't work on thin selections.": "此操作不適用於細長的選取範圍。",
        "The passwords differ.": "兩次輸入的密碼不一致。",
        "There are no tags in this document.": "此文件中沒有標籤。",
        "Show cells with any of these tags:": "顯示含以下任一標籤的儲存格：",
        "Filter by tags": "依標籤篩選",
        "nothing to resize": "沒有可調整大小的項目",
        "Column width increased.": "已增加欄寬。",
        "Column width decreased.": "已縮減欄寬。",
        "Text size increased.": "已放大文字大小。",
        "Text size decreased.": "已縮小文字大小。",
        "Zoomed in.": "已放大。",
        "Zoomed out.": "已縮小。",
        "Saved %s successfully (in %lld milliseconds).": "已成功儲存 %s（耗時 %lld 毫秒）。",
        "Loaded %s (%d cells, %d characters) in %lld milliseconds.": "已載入 %s（%d 個儲存格，%d 個字元），耗時 %lld 毫秒。",
        "Edit File": "編輯檔案",
        "Edit %s": "編輯 %s",
        "Editing plugin file: %s": "正在編輯外掛檔案：%s",
        "Duplicate & Customize…": "複製並自訂…",
        "Duplicate & Customize %s": "複製並自訂 %s",
        "Duplicated plugin: %s": "已複製外掛：%s",
        "Please select example file(s) to load:": "請選擇要載入的範例檔案：",
        "Browse…": "瀏覽…",
        "This operation requires a cell that contains a grid.": "此操作需要包含網格的儲存格。",
        "More than one cell must be selected.": "必須選取多個儲存格。",
        "There is no content to collapse.": "沒有可摺疊的內容。",
        "Selected grid is not a table: cells must not already have sub-grids.": "選取的網格不是表格：儲存格不能已有子網格。",
        "Select a table with at least two columns.": "請選取至少包含兩欄的表格。",
        "Cannot move this cell up in the hierarchy.": "無法在階層中上移此儲存格。",
        "Can only swap a cell that has text.": "只能互換包含文字的儲存格。",
        "Can only move this cell into a Nx1 or 1xN grid.": "只能將此儲存格移入 Nx1 或 1xN 網格中。",
        "Can only move this cell from a Nx1 or 1xN grid.": "只能從 Nx1 或 1xN 網格中移動此儲存格。",
        "No image in this cell.": "此儲存格中沒有圖片。",
        "Uses": "使用",
        "Some icons are based on vscode-icons by Microsoft (CC BY 4.0):": "部分圖示基於 Microsoft 的 vscode-icons（CC BY 4.0）：",
        "Customize Colors": "自訂顏色",
        "Customize Colors for %s": "自訂 %s 的顏色",
        "Edit all 9 colors of this user theme inline": "在此內嵌編輯此使用者主題的全部 9 種顏色",
        "Save & Apply": "儲存並套用",
        "Restore saved colors for this theme": "還原此主題已儲存的顏色",
        "Save updated colors to this theme manifest and apply live": "將更新後的顏色儲存至此主題清單並立即套用",
        "Updated theme colors for %s.": "已更新主題「%s」的顏色。",
        "Built-in themes cannot be edited directly. Duplicate the theme first.": "內建主題無法直接編輯，請先複製後再自訂。",
        "Assign Shortcut…": "指派快捷鍵…",
        "Assign Shortcut for %s": "為 %s 指派快捷鍵",
        "Open Customize Shortcuts pre-selected to this plugin": "開啟自訂快捷鍵並預選此外掛",
        "Customize Transition": "自訂過渡效果",
        "Customize Transition for %s": "自訂 %s 的過渡參數",
        "Edit display name, duration, base preset, and Reduce Motion inline": "在此內嵌編輯顯示名稱、持續時間、基礎預設與減少動態效果",
        "Duration": "持續時間",
        "Base Preset": "基礎預設",
        "Respect Reduce Motion": "遵循減少動態效果",
        "Restore saved settings for this transition": "還原此過渡效果已儲存的參數",
        "Save updated settings to this transition manifest": "將更新後的參數儲存至此過渡效果清單",
        "Updated transition settings for %s.": "已更新過渡效果「%s」的參數。",
        "Built-in transitions cannot be edited directly. Duplicate the transition first.": "內建過渡效果無法直接編輯，請先複製後再自訂。",
        "Customize Script": "自訂腳本",
        "Customize Script for %s": "自訂 %s 的腳本資訊",
        "Edit display name, description, author, and version inline": "在此內嵌編輯顯示名稱、描述、作者與版本",
        "Description": "描述",
        "Author": "作者",
        "Version": "版本",
        "Restore saved metadata for this script": "還原此腳本已儲存的中繼資料",
        "Save updated metadata to this script manifest": "將更新後的中繼資料儲存至此腳本清單",
        "Updated script metadata for %s.": "已更新腳本「%s」的中繼資料。",
        "Edit Metal Shader": "編輯 Metal 著色器",
        "Metal Shader Source": "Metal 著色器原始碼",
        "Edit the Metal Shading Language fragment shader for this transition": "編輯此過渡效果的 Metal 著色語言片段著色器",
        "Shader OK": "著色器正常",
        "Save & Compile": "儲存並編譯",
        "Save Metal shader source and compile live on GPU": "儲存 Metal 著色器原始碼並在 GPU 上即時編譯",
        "Saved and compiled shader for %s.": "已儲存並編譯「%s」的著色器。",
        "Saved shader for %s (compile error detected).": "已儲存「%s」的著色器（偵測到編譯錯誤）。",
        "Edit Lobster Script": "編輯 Lobster 腳本",
        "Lobster Script Source": "Lobster 腳本原始碼",
        "Edit the Lobster source code for this script plugin": "編輯此腳本外掛的 Lobster 原始碼",
        "Save Script": "儲存腳本",
        "Save updated Lobster script source to disk": "將更新後的 Lobster 腳本原始碼儲存至磁碟",
        "Save & Run": "儲存並執行",
        "Save updated Lobster script source and run it on the active sheet": "儲存更新後的 Lobster 腳本原始碼並立即在目前工作表上執行",
        "Saved script source for %s.": "已儲存腳本「%s」的原始碼。",
        "Duplicate": "複製",
        "Duplicate Plugin": "複製外掛",
        "Duplicate %s": "複製 %s",
        "Create an editable copy of this plugin": "建立此外掛的可編輯複本",
        "Duplicated plugin as %s.": "已將外掛複製為 %s。"
    ]
}

@MainActor
@inline(__always)
func tr(_ key: String) -> String {
    AppLocalization.shared.tr(key)
}

@MainActor
@inline(__always)
func trLabel(_ key: String) -> String {
    AppLocalization.shared.label(key)
}
