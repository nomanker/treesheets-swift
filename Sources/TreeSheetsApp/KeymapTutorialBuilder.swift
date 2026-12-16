import Foundation
import TreeSheetsCore

/// Generates rich, interactive native TreeSheets `.cts` documents for:
/// 1. The **MacBook Modern (Zero-Fn) 5-Minute Interactive Tutorial** (`HELP_MACBOOK_TUTORIAL`)
/// 2. The **Live Dynamic Shortcut Cheat Sheet** (`HELP_SHORTCUT_CHEATSHEET`) reflecting the active
///    `KeymapPreset` plus every custom user `CUSTKEY` override in real time.
@MainActor
enum KeymapTutorialBuilder {

    /// Converts standard RGB hex (`0xRRGGBB`) to TreeSheets native `0xBBGGRR`.
    private static func bgr(_ rgb: UInt32) -> UInt32 {
        let r = (rgb >> 16) & 0xff
        let g = (rgb >> 8) & 0xff
        let b = rgb & 0xff
        return (b << 16) | (g << 8) | r
    }

    private static func makeCell(
        _ text: String,
        bgRGB: UInt32 = 0xFFFFFF,
        fgRGB: UInt32 = 0x1F2937,
        size: Int32 = 0,
        style: TextStyleFlags = [],
        grid: Grid? = nil
    ) -> Cell {
        var c = Cell(text: text, grid: grid)
        c.background = bgr(bgRGB)
        c.color = bgr(fgRGB)
        c.size = size
        c.style = style.rawValue
        return c
    }

    private static func makeColumnGrid(
        cells: [Cell],
        width: Int = 52,
        borderRGB: UInt32 = 0xCBD5E1,
        spacing: Int = 4,
        folded: Bool = false
    ) -> Grid {
        var g = try! Grid(
            cols: 1,
            rows: max(1, cells.count),
            defaultWidth: width,
            border: bgr(borderRGB),
            spacing: spacing,
            folded: folded,
            horizontal: false,
            cells: cells.isEmpty ? [Cell()] : cells
        )
        g.widths = [width]
        return g
    }

    private static func makeTableGrid(
        rows: [[Cell]],
        colWidths: [Int],
        borderRGB: UInt32 = 0xCBD5E1,
        spacing: Int = 3,
        folded: Bool = false
    ) -> Grid {
        let cols = max(1, colWidths.count)
        let rowCount = max(1, rows.count)
        var flat: [Cell] = []
        flat.reserveCapacity(cols * rowCount)
        for r in rows {
            for idx in 0..<cols {
                flat.append(idx < r.count ? r[idx] : Cell())
            }
        }
        var g = try! Grid(
            cols: cols,
            rows: rowCount,
            defaultWidth: colWidths.first ?? 30,
            border: bgr(borderRGB),
            spacing: spacing,
            folded: folded,
            horizontal: cols >= rowCount,
            cells: flat
        )
        g.widths = colWidths
        return g
    }

    // MARK: - 1. Interactive MacBook Modern (Zero-Fn) Tutorial Document

    static func tutorialDocumentName(for localization: AppLocalization) -> String {
        switch localization.resolvedCatalog {
        case "zh_CN":
            return "MacBook 快捷键教程.cts"
        case "zh_TW":
            return "MacBook 快捷鍵教學.cts"
        default:
            return "MacBook Modern Tutorial.cts"
        }
    }

    static func buildMacBookTutorialSheet(localization: AppLocalization) -> Sheet {
        let lang = localization.resolvedCatalog
        if lang == "zh_CN" || lang == "zh_TW" {
            return buildChineseMacBookTutorial(traditional: lang == "zh_TW")
        }
        return buildEnglishMacBookTutorial()
    }

    private static func buildChineseMacBookTutorial(traditional: Bool) -> Sheet {
        func t(_ sc: String, _ tc: String) -> String { traditional ? tc : sc }

        // Interactive 3-level nested "探索乐园" subgrid for practicing ⌘= / ⌘- / ⌘[ / ⌘]
        let level3Grid = makeColumnGrid(
            cells: [
                makeCell(
                    t("🎉 恭喜！你已经到达第 3 层！", "🎉 恭喜！你已經到達第 3 層！"),
                    bgRGB: 0xECFDF5, fgRGB: 0x065F46, style: [.bold]
                ),
                makeCell(
                    t("现在连按两次 ⌘- 一路丝滑退回顶层，或者按 ⌘[ / ⌘] 像浏览器一样前进后退！",
                      "現在連按兩次 ⌘- 一路絲滑退回頂層，或者按 ⌘[ / ⌘] 像瀏覽器一樣前進後退！"),
                    bgRGB: 0xFFFFFF, fgRGB: 0x334155
                )
            ],
            width: 44,
            borderRGB: 0x6EE7B7
        )

        let level2Grid = makeTableGrid(
            rows: [
                [
                    makeCell(t("第 2 层 · 选中我再按 ⌘= 继续往里钻！", "第 2 層 · 選中我再按 ⌘= 繼續往裡鑽！"),
                             bgRGB: 0xEFF6FF, fgRGB: 0x1D4ED8, style: [.bold], grid: level3Grid),
                    makeCell(t("隔壁兄弟格（按 ⌘⌥] 可横向滑过来）", "隔壁兄弟格（按 ⌘⌥] 可橫向滑過來）"),
                             bgRGB: 0xF8FAFC, fgRGB: 0x475569)
                ]
            ],
            colWidths: [42, 30],
            borderRGB: 0x93C5FD
        )

        let practiceFoldGrid = makeTableGrid(
            rows: [
                [
                    makeCell(t("项目", "項目"), bgRGB: 0xF1F5F9, style: [.bold]),
                    makeCell(t("状态", "狀態"), bgRGB: 0xF1F5F9, style: [.bold])
                ],
                [
                    makeCell(t("喝杯咖啡", "喝杯咖啡")),
                    makeCell(t("已完成 ✓", "已完成 ✓"), fgRGB: 0x059669)
                ],
                [
                    makeCell(t("学会 ⌘/ 一键折叠", "學會 ⌘/ 一鍵折疊")),
                    makeCell(t("按 ⌘/ 试试看！", "按 ⌘/ 試試看！"), fgRGB: 0x2563EB)
                ]
            ],
            colWidths: [22, 18],
            borderRGB: 0xCBD5E1
        )

        let practiceMoveGrid = makeTableGrid(
            rows: [
                [
                    makeCell(t("A · 选中我按 ⌘→ 往右挪", "A · 選中我按 ⌘→ 往右挪"), bgRGB: 0xFEFCE8, fgRGB: 0x854D0E),
                    makeCell(t("B · 选中我按 ⌘↓ 往下挪", "B · 選中我按 ⌘↓ 往下挪"), bgRGB: 0xFFFFFF)
                ],
                [
                    makeCell(t("C · 拖拽或 ⇧+方向 框选多格", "C · 拖曳或 ⇧+方向 框選多格"), bgRGB: 0xFFFFFF),
                    makeCell(t("D · 按 ⌘Z 随时撤回", "D · 按 ⌘Z 隨時撤回"), bgRGB: 0xFFFFFF)
                ]
            ],
            colWidths: [26, 26],
            borderRGB: 0xFDE047
        )

        let golden12Grid = makeTableGrid(
            rows: [
                [
                    makeCell(t("操作", "操作"), bgRGB: 0xEFF6FF, fgRGB: 0x1E3A8A, style: [.bold]),
                    makeCell(t("MacBook 现代键", "MacBook 現代鍵"), bgRGB: 0xEFF6FF, fgRGB: 0x1E3A8A, style: [.bold])
                ],
                [makeCell(t("进入 / 退出子层级", "進入 / 退出子層級")), makeCell("⌘=  /  ⌘-", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("视图 后退 / 前进", "視圖 後退 / 前進")), makeCell("⌘[  /  ⌘]", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("当前格新建子网格", "當前格新建子網格")), makeCell("⌘D", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("折叠 / 全部折叠 / 展开", "折疊 / 全部折疊 / 展開")), makeCell("⌘/  /  ⌘⇧/  /  ⌘⌥/", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("放大 / 缩小格子字号", "放大 / 縮小格子字號")), makeCell("⌥=  /  ⌥-", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("加宽 / 缩窄列宽", "加寬 / 縮窄列寬")), makeCell("⌥→  /  ⌥←", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("搜索 & 下一个 / 上一个", "搜尋 & 下一個 / 上一個")), makeCell("⌘F  →  ⌘G / ⌘⇧G", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("万能命令面板 / 速跳子表", "萬能命令面板 / 速跳子表")), makeCell("⌘K  /  ⌘P", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("删格子 / 删整张子表", "刪格子 / 刪整張子表")), makeCell("⌘⌫  /  ⇧⌫", fgRGB: 0x1D4ED8, style: [.bold, .fixed])],
                [makeCell(t("跳格尾编辑 / 包裹进父格", "跳格尾編輯 / 包裹進父格")), makeCell("⇧↵  /  ⌘\\", fgRGB: 0x1D4ED8, style: [.bold, .fixed])]
            ],
            colWidths: [28, 24],
            borderRGB: 0x93C5FD
        )

        // Left column: Steps 1–5 (Core editing, subgrid creation, smooth camera zoom, fold, delete)
        let leftColumn = makeColumnGrid(
            cells: [
                makeCell(t("第一部分：核心 5 招（零 Fn 键！）", "第一部分：核心 5 招（零 Fn 鍵！）"),
                         bgRGB: 0xEFF6FF, fgRGB: 0x1D4ED8, size: -1, style: [.bold]),

                makeCell(
                    t("(1) 直接打字 & 编辑：点击下方空白练习格，直接输入文字；按 ↵ 结束并跳到下一行。想从格尾继续补字，按 ⇧↵（告别 F2！）。",
                      "(1) 直接打字 & 編輯：點擊下方空白練習格，直接輸入文字；按 ↵ 結束並跳到下一行。想從格尾繼續補字，按 ⇧↵（告別 F2！）。"),
                    bgRGB: 0xFFFFFF
                ),
                makeCell(t("👉 点这里试着打几个字，再按 ↵ 试试", "👉 點這裡試著打幾個字，再按 ↵ 試試"),
                         bgRGB: 0xFEFCE8, fgRGB: 0x713F12),

                makeCell(
                    t("(2) 用 ⌘D 新建子网格（把 ⌘G 还给了查找！）：选中下方练习格，按 ⌘D 就能在格子里长出一张子表，连续按 ↵ 就能一直往下加行。",
                      "(2) 用 ⌘D 新建子網格（把 ⌘G 還給了尋找！）：選中下方練習格，按 ⌘D 就能在格子裡長出一張子表，連續按 ↵ 就能一直往下加行。"),
                    bgRGB: 0xFFFFFF
                ),
                makeCell(t("👉 选中我，按 ⌘D 长出你的第一张子表！", "👉 選中我，按 ⌘D 長出你的第一張子表！"),
                         bgRGB: 0xFEFCE8, fgRGB: 0x713F12),

                makeCell(
                    t("(3) 用 ⌘= 丝滑钻入、⌘- 退回上层：选中下面的「探索乐园」按 ⌘= 感受镜头推入！也可以用触控板双指捏合或 ⌘+滚轮。",
                      "(3) 用 ⌘= 絲滑鑽入、⌘- 退回上層：選中下面的「探索樂園」按 ⌘= 感受鏡頭推入！也可以用觸控板雙指捏合或 ⌘+滾輪。"),
                    bgRGB: 0xFFFFFF
                ),
                makeCell(t("🚀 探索乐园（选中我按 ⌘= 钻进来！） #练习", "🚀 探索樂園（選中我按 ⌘= 鑽進來！） #練習"),
                         bgRGB: 0xEFF6FF, fgRGB: 0x1E40AF, style: [.bold], grid: level2Grid),

                makeCell(
                    t("(4) 用 ⌘/ 一键折叠/展开子网格（告别 ⌘+Fn+F10！）：选中下方带子表的格子，反复按 ⌘/ 试试；⌘⇧/ 全部折叠，⌘⌥/ 全部展开。",
                      "(4) 用 ⌘/ 一鍵折疊/展開子網格（告別 ⌘+Fn+F10！）：選中下方帶子表的格子，反覆按 ⌘/ 試試；⌘⇧/ 全部折疊，⌘⌥/ 全部展開。"),
                    bgRGB: 0xFFFFFF
                ),
                makeCell(t("📦 折叠练习区（选中我按 ⌘/ 试试！）", "📦 折疊練習區（選中我按 ⌘/ 試試！）"),
                         bgRGB: 0xF8FAFC, style: [.bold], grid: practiceFoldGrid),

                makeCell(
                    t("(5) 干脆利落地删除：普通删字用 ⌫、按词删用 ⌥⌫；删整格用 ⌘⌫、删整张子表用 ⇧⌫；随时 ⌘Z 撤回、⌘⇧Z 重做。",
                      "(5) 乾脆俐落地刪除：普通刪字用 ⌫、按詞刪用 ⌥⌫；刪整格用 ⌘⌫、刪整張子表用 ⇧⌫；隨時 ⌘Z 撤回、⌘⇧Z 重做。"),
                    bgRGB: 0xFFFFFF
                )
            ],
            width: 56,
            borderRGB: 0xCBD5E1
        )

        // Right column: Steps 6–10 (Size/width, move, search, command palette, golden cheat sheet)
        let rightColumn = makeColumnGrid(
            cells: [
                makeCell(t("第二部分：排版、搜索与全局闪现", "第二部分：排版、搜尋與全局閃現"),
                         bgRGB: 0xECFDF5, fgRGB: 0x065F46, size: -1, style: [.bold]),

                makeCell(
                    t("(6) 全 2 键改字号 & 拉列宽：选中下方练习格，按 ⌥= / ⌥- 调字号，按 ⌥→ / ⌥← 像拉尺子一样调列宽（编辑文字时 ⌥←/→ 依然按词跳光标）；⌘R 重置列宽。",
                      "(6) 全 2 鍵改字號 & 拉欄寬：選中下方練習格，按 ⌥= / ⌥- 調字號，按 ⌥→ / ⌥← 像拉尺子一樣調欄寬（編輯文字時 ⌥←/→ 依然按詞跳游標）；⌘R 重設欄寬。"),
                    bgRGB: 0xFFFFFF
                ),
                makeCell(t("👉 选中我：按 ⌥= 变大、⌥- 变小，按 ⌥→ 拉宽我！", "👉 選中我：按 ⌥= 變大、⌥- 變小，按 ⌥→ 拉寬我！"),
                         bgRGB: 0xECFDF5, fgRGB: 0x065F46),

                makeCell(
                    t("(7) 挪格子 & 一键包父格（全 2 键！）：按 ⌘ + ↑↓←→ 直接搬运格子；选中一或多个格子按 ⌘\\（回车上方）就能瞬间套上一层新父格。",
                      "(7) 挪格子 & 一鍵包父格（全 2 鍵！）：按 ⌘ + ↑↓←→ 直接搬運格子；選中一或多個格子按 ⌘\\（回車上方）就能瞬間套上一層新父格。"),
                    bgRGB: 0xFFFFFF
                ),
                makeCell(t("🧩 移动练习板", "🧩 移動練習板"), bgRGB: 0xF8FAFC, style: [.bold], grid: practiceMoveGrid),

                makeCell(
                    t("(8) Mac 标准搜索：按 ⌘F 输入「探索」回车，再连按 ⌘G 跳下一个、⌘⇧G 跳上一个（和 Safari / Chrome / VS Code 完全一致！）。",
                      "(8) Mac 標準搜尋：按 ⌘F 輸入「探索」回車，再連按 ⌘G 跳下一個、⌘⇧G 跳上一個（和 Safari / Chrome / VS Code 完全一致！）。"),
                    bgRGB: 0xFFFFFF
                ),

                makeCell(
                    t("(9) 全 2 键闪现双雄：按 ⌘K 打开万能命令面板（搜任何菜单、动画、主题、脚本）；按 ⌘P 瞬间跳到任意子表或 #标签！",
                      "(9) 全 2 鍵閃現雙雄：按 ⌘K 打開萬能命令面板（搜任何選單、動畫、主題、腳本）；按 ⌘P 瞬間跳到任意子表或 #標籤！"),
                    bgRGB: 0xFFFFFF
                ),

                makeCell(
                    t("(10) 12 个黄金键速查（随时可在「选项 > 键位方案」切回经典原版，或按「帮助 > 快捷键速查表」查看全部 160 键）：",
                      "(10) 12 個黃金鍵速查（隨時可在「選項 > 鍵位方案」切回經典原版，或按「幫助 > 快捷鍵速查表」查看全部 160 鍵）："),
                    bgRGB: 0xFFFFFF, style: [.bold], grid: golden12Grid
                )
            ],
            width: 56,
            borderRGB: 0xCBD5E1
        )

        let bodyRow = makeTableGrid(
            rows: [[
                makeCell(t("左侧 · 边看边敲", "左側 · 邊看邊敲"), bgRGB: 0xF8FAFC, fgRGB: 0x475569, style: [.bold], grid: leftColumn),
                makeCell(t("右侧 · 进阶提效", "右側 · 進階提效"), bgRGB: 0xF8FAFC, fgRGB: 0x475569, style: [.bold], grid: rightColumn)
            ]],
            colWidths: [60, 60],
            borderRGB: 0xCBD5E1,
            spacing: 6
        )

        let titleCell = makeCell(
            t("欢迎使用 TreeSheets · MacBook 现代快捷键 5 分钟互动教程",
              "歡迎使用 TreeSheets · MacBook 現代快捷鍵 5 分鐘互動教學"),
            bgRGB: 0xEFF6FF, fgRGB: 0x1D4ED8, size: -4, style: [.bold]
        )
        let subtitleCell = makeCell(
            t("这份文档本身就是一张可随意编辑的 TreeSheet！跟着 (1)→(10) 直接在黄色/绿色练习格里动手按一遍，零 Fn 键、5 分钟形成肌肉记忆。",
              "這份文件本身就是一張可隨意編輯的 TreeSheet！跟著 (1)→(10) 直接在黃色/綠色練習格裡動手按一遍，零 Fn 鍵、5 分鐘形成肌肉記憶。"),
            bgRGB: 0xFFFFFF, fgRGB: 0x475569
        )
        let bodyCell = makeCell("", bgRGB: 0xFFFFFF, grid: bodyRow)

        var root = Cell()
        root.background = bgr(0xE2E8F0)
        root.grid = makeColumnGrid(
            cells: [titleCell, subtitleCell, bodyCell],
            width: 124,
            borderRGB: 0x94A3B8,
            spacing: 5
        )
        var sheet = Sheet(root: root, images: [], tags: [], selection: GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), view: [], autoExport: 0)
        sheet.setTag(t("练习", "練習"), background: bgr(0xDBEAFE), foreground: bgr(0x1D4ED8))
        return sheet
    }

    private static func buildEnglishMacBookTutorial() -> Sheet {
        let level3Grid = makeColumnGrid(
            cells: [
                makeCell("🎉 Level 3 reached!", bgRGB: 0xECFDF5, fgRGB: 0x065F46, style: [.bold]),
                makeCell("Press ⌘- twice to glide smoothly back out, or use ⌘[ / ⌘] for Back/Forward view history.", bgRGB: 0xFFFFFF)
            ],
            width: 44, borderRGB: 0x6EE7B7
        )
        let level2Grid = makeTableGrid(
            rows: [[
                makeCell("Level 2 · Select me & press ⌘= to dive deeper!", bgRGB: 0xEFF6FF, fgRGB: 0x1D4ED8, style: [.bold], grid: level3Grid),
                makeCell("Sibling cell (try ⌘⌥] to glide laterally)", bgRGB: 0xF8FAFC, fgRGB: 0x475569)
            ]],
            colWidths: [40, 30], borderRGB: 0x93C5FD
        )
        let foldGrid = makeTableGrid(
            rows: [
                [makeCell("Task", bgRGB: 0xF1F5F9, style: [.bold]), makeCell("Status", bgRGB: 0xF1F5F9, style: [.bold])],
                [makeCell("Try ⌘/ to fold & unfold"), makeCell("Instant!", fgRGB: 0x2563EB)]
            ],
            colWidths: [24, 16], borderRGB: 0xCBD5E1
        )
        let leftCol = makeColumnGrid(
            cells: [
                makeCell("Part 1: Zero-Fn Essentials", bgRGB: 0xEFF6FF, fgRGB: 0x1D4ED8, size: -1, style: [.bold]),
                makeCell("(1) Type directly in any cell; press ↵ to commit & move down, or ⇧↵ to edit at end of cell.", bgRGB: 0xFFFFFF),
                makeCell("👉 Click me and type anything!", bgRGB: 0xFEFCE8, fgRGB: 0x713F12),
                makeCell("(2) Press ⌘D to create a nested subgrid inside the selected cell (⌘G is now Find Next!).", bgRGB: 0xFFFFFF),
                makeCell("👉 Select me & press ⌘D!", bgRGB: 0xFEFCE8, fgRGB: 0x713F12),
                makeCell("(3) Press ⌘= to zoom in smoothly and ⌘- to zoom back out (or pinch / ⌘+scroll).", bgRGB: 0xFFFFFF),
                makeCell("🚀 Playground (Select me & press ⌘=!) #practice", bgRGB: 0xEFF6FF, fgRGB: 0x1E40AF, style: [.bold], grid: level2Grid),
                makeCell("(4) Press ⌘/ to fold/unfold (⌘⇧/ Fold All, ⌘⌥/ Unfold All).", bgRGB: 0xFFFFFF),
                makeCell("📦 Fold Practice (Select me & press ⌘/)", bgRGB: 0xF8FAFC, style: [.bold], grid: foldGrid),
                makeCell("(5) Delete cell: ⌘⌫ · Delete entire subgrid: ⇧⌫ · Delete word: ⌥⌫ · Undo: ⌘Z.", bgRGB: 0xFFFFFF)
            ],
            width: 54
        )
        let rightCol = makeColumnGrid(
            cells: [
                makeCell("Part 2: Sizing, Search & Instant Jump", bgRGB: 0xECFDF5, fgRGB: 0x065F46, size: -1, style: [.bold]),
                makeCell("(6) Cell text size: ⌥= / ⌥- · Column width: ⌥→ / ⌥← · Reset width: ⌘R.", bgRGB: 0xFFFFFF),
                makeCell("👉 Select me & press ⌥= or ⌥→!", bgRGB: 0xECFDF5, fgRGB: 0x065F46),
                makeCell("(7) Move cells with ⌘+Arrows · Wrap selection in parent with ⌘\\.", bgRGB: 0xFFFFFF),
                makeCell("(8) Standard macOS Find: ⌘F, then ⌘G (Next) and ⌘⇧G (Previous).", bgRGB: 0xFFFFFF),
                makeCell("(9) Command Palette: ⌘K · Quick Jump to subgrid/#tag: ⌘P.", bgRGB: 0xFFFFFF),
                makeCell("(10) Switch presets anytime in Options > Keymap Preset, or open Help > Shortcut Cheat Sheet.", bgRGB: 0xFFFFFF)
            ],
            width: 54
        )
        let bodyRow = makeTableGrid(
            rows: [[
                makeCell("Hands-On Basics", bgRGB: 0xF8FAFC, fgRGB: 0x475569, style: [.bold], grid: leftCol),
                makeCell("Pro Speedups", bgRGB: 0xF8FAFC, fgRGB: 0x475569, style: [.bold], grid: rightCol)
            ]],
            colWidths: [58, 58], borderRGB: 0xCBD5E1, spacing: 6
        )
        var root = Cell()
        root.background = bgr(0xE2E8F0)
        root.grid = makeColumnGrid(
            cells: [
                makeCell("TreeSheets · MacBook Modern (Zero-Fn) Interactive Tutorial", bgRGB: 0xEFF6FF, fgRGB: 0x1D4ED8, size: -4, style: [.bold]),
                makeCell("Follow steps (1)–(10) directly inside this sheet. Zero Fn, PageUp/PageDown, or F-keys required!", bgRGB: 0xFFFFFF, fgRGB: 0x475569),
                makeCell("", bgRGB: 0xFFFFFF, grid: bodyRow)
            ],
            width: 120, borderRGB: 0x94A3B8, spacing: 5
        )
        var sheet = Sheet(root: root, images: [], tags: [], selection: GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), view: [], autoExport: 0)
        sheet.setTag("practice", background: bgr(0xDBEAFE), foreground: bgr(0x1D4ED8))
        return sheet
    }

    // MARK: - 2. Dynamic Live Shortcut Cheat Sheet (Matches Active Preset + Custom Overrides)

    static func cheatSheetDocumentName(for localization: AppLocalization) -> String {
        switch localization.resolvedCatalog {
        case "zh_CN":
            return "快捷键速查表.cts"
        case "zh_TW":
            return "快捷鍵速查表.cts"
        default:
            return "Shortcut Cheat Sheet.cts"
        }
    }

    static func buildShortcutCheatSheet(workbench: WorkbenchState) -> Sheet {
        let loc = workbench.localization
        let preset = workbench.settings.keymapPreset
        let presetTitle = loc.tr(preset.localizationKey)

        func keyCell(_ cmdID: String) -> Cell {
            let eff = workbench.effectiveShortcut(for: cmdID)
            let display = eff.isEmpty ? "—" : ShortcutManager.displayString(for: eff)
            return makeCell(display, bgRGB: 0xFFFFFF, fgRGB: 0x1D4ED8, style: [.bold, .fixed])
        }

        func sectionCell(titleKey: String, accentBg: UInt32, accentFg: UInt32, entries: [(String, String)]) -> Cell {
            var rows: [[Cell]] = [[
                makeCell(loc.tr("Command"), bgRGB: accentBg, fgRGB: accentFg, style: [.bold]),
                makeCell(loc.tr("Shortcut"), bgRGB: accentBg, fgRGB: accentFg, style: [.bold])
            ]]
            for (cmdID, labelKey) in entries {
                rows.append([
                    makeCell(loc.tr(labelKey), bgRGB: 0xFFFFFF, fgRGB: 0x1F2937),
                    keyCell(cmdID)
                ])
            }
            let grid = makeTableGrid(rows: rows, colWidths: [34, 18], borderRGB: 0xCBD5E1, spacing: 2)
            return makeCell(loc.tr(titleKey), bgRGB: accentBg, fgRGB: accentFg, size: -1, style: [.bold], grid: grid)
        }

        let zoomSection = sectionCell(
            titleKey: "Hierarchy & Navigation",
            accentBg: 0xEFF6FF, accentFg: 0x1D4ED8,
            entries: [
                ("ZOOMIN", "Zoom In"),
                ("ZOOMOUT", "Zoom Out"),
                ("VIEWBACK", "Back in View History"),
                ("VIEWFORWARD", "Forward in View History"),
                ("PREVSIBLING", "Previous Sibling Subgrid"),
                ("NEXTSIBLING", "Next Sibling Subgrid"),
                ("QUICKJUMP", "Quick Jump to Subgrid…"),
                ("COMMANDPALETTE", "Command Palette…"),
                ("FULLSCREEN", "Toggle Full Screen"),
                ("SCALED", "Fit Document to Viewport")
            ]
        )

        let gridSection = sectionCell(
            titleKey: "Subgrids & Structure",
            accentBg: 0xECFDF5, accentFg: 0x065F46,
            entries: [
                ("ENTERGRID", "Add Subgrid"),
                ("ENTERGRIDN", "New Subgrid (Custom Size)…"),
                ("FOLD", "Fold / Unfold Subgrid"),
                ("FOLDALL", "Fold All Subgrids"),
                ("UNFOLDALL", "Unfold All Subgrids"),
                ("WRAP", "Wrap in Parent"),
                ("HSWAP", "Hierarchy Swap (F8)"),
                ("COLLAPSE", "Collapse Cells"),
                ("TRANSPOSE", "Transpose Grid"),
                ("DELETE", "Delete"),
                ("DELGRID", "Delete Subgrid")
            ]
        )

        let styleSection = sectionCell(
            titleKey: "Text Size, Width & Formatting",
            accentBg: 0xFEFCE8, accentFg: 0x854D0E,
            entries: [
                ("INCSIZE", "Increase Text Size"),
                ("DECSIZE", "Decrease Text Size"),
                ("INCWIDTH", "Increase Column Width"),
                ("DECWIDTH", "Decrease Column Width"),
                ("RESETWIDTH", "Reset Column Width"),
                ("INCFONTSIZE", "Increase Base Font Size"),
                ("DECFONTSIZE", "Decrease Base Font Size"),
                ("RESETFONTSIZE", "Reset Base Font Size"),
                ("BOLD", "Bold"),
                ("ITALIC", "Italic"),
                ("TOGGLECHECK", "Toggle Checkbox")
            ]
        )

        let searchEditSection = sectionCell(
            titleKey: "Search, Editing & Help",
            accentBg: 0xF5F3FF, accentFg: 0x5B21B6,
            entries: [
                ("FIND", "Find…"),
                ("REPLACE", "Find & Replace…"),
                ("SEARCHNEXT", "Find Next"),
                ("SEARCHPREV", "Find Previous"),
                ("FILTERMATCHNEXT", "Next Filter Match"),
                ("FILTEROFF", "Clear Filter"),
                ("ENTERCELL_JUMPTOEND", "Edit at End of Cell"),
                ("HYPERLINK", "Edit Hyperlink…"),
                ("EDITNOTE", "Edit Note…"),
                ("EXECUTE", "Execute Program"),
                ("HELP", "Interactive Tutorial")
            ]
        )

        let grid2x2 = makeTableGrid(
            rows: [
                [zoomSection, gridSection],
                [styleSection, searchEditSection]
            ],
            colWidths: [56, 56],
            borderRGB: 0x94A3B8,
            spacing: 6
        )

        let title = makeCell(
            "\(loc.tr("Shortcut Cheat Sheet")) — \(presetTitle)",
            bgRGB: 0xEFF6FF, fgRGB: 0x1D4ED8, size: -4, style: [.bold]
        )
        let noteText = loc.tr("Live reference reflecting your active keymap preset and custom shortcuts. Switch presets in Options > Keymap Preset.")
        let subtitle = makeCell(noteText, bgRGB: 0xFFFFFF, fgRGB: 0x475569)

        var root = Cell()
        root.background = bgr(0xE2E8F0)
        root.grid = makeColumnGrid(
            cells: [title, subtitle, makeCell("", bgRGB: 0xFFFFFF, grid: grid2x2)],
            width: 118,
            borderRGB: 0x94A3B8,
            spacing: 5
        )
        return Sheet(root: root, images: [], tags: [], selection: GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), view: [], autoExport: 0)
    }
}
