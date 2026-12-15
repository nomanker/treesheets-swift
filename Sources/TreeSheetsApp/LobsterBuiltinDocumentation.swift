import Foundation

/// Complete TreeSheets `ts.*` Lobster builtin documentation table & HTML generator matching
/// `TSDumpBuiltinDoc()` (`upstream/src/lobster_impl.cpp:36-816, 872`, `tsapp.h:56-59, 116-118`,
/// and `docs/script_reference.html`).
extension LobsterScriptEngine {
    struct BuiltinDocEntry: Sendable, Equatable {
        let name: String
        let params: String
        let returns: String
        let description: String
    }

    nonisolated static let treesheetsBuiltinDocs: [BuiltinDocEntry] = [
        BuiltinDocEntry(name: "ts.goto_root", params: "", returns: "", description: "makes the root of the document the current cell. this is the default at the start of any script, so this function is only needed to return there."),
        BuiltinDocEntry(name: "ts.goto_view", params: "", returns: "", description: "makes what the user has zoomed into the current cell"),
        BuiltinDocEntry(name: "ts.zoom", params: "levels: int", returns: "int", description: "zooms the view in (levels > 0) towards the selection, or out (levels < 0), by that many levels, like View > Zoom In / Zoom Out. returns whether the view changed."),
        BuiltinDocEntry(name: "ts.zoom_to_root", params: "", returns: "int", description: "zooms the view out all the way to the root. returns whether the view changed."),
        BuiltinDocEntry(name: "ts.has_selection", params: "", returns: "int", description: "whether there is a selection"),
        BuiltinDocEntry(name: "ts.goto_selection", params: "", returns: "", description: "makes the current cell the one selected, or the first of a selection"),
        BuiltinDocEntry(name: "ts.has_parent", params: "", returns: "int", description: "whether the current cell has a parent (is the root cell)"),
        BuiltinDocEntry(name: "ts.goto_parent", params: "", returns: "", description: "makes the current cell the parent of the current cell, if any"),
        BuiltinDocEntry(name: "ts.num_children", params: "", returns: "int", description: "returns the total number of children of the current cell (rows * columns). returns 0 if this cell doesn't have a sub-grid at all."),
        BuiltinDocEntry(name: "ts.num_columns_rows", params: "", returns: "int2", description: "returns the number of columns and rows in the current cell"),
        BuiltinDocEntry(name: "ts.selection", params: "", returns: "int2, int2", description: "returns the (xs,ys) and (x,y) of the current selection, or zeroes if none"),
        BuiltinDocEntry(name: "ts.goto_child", params: "n: int", returns: "", description: "makes the current cell the nth child of the current cell. it is a runtime error if the current cell has no sub-grid, or n is not in 0..num_children() - 1."),
        BuiltinDocEntry(name: "ts.goto_column_row", params: "col: int, row: int", returns: "", description: "makes the current cell the child at col / row. it is a runtime error if the current cell has no sub-grid, or col / row is outside of it (see num_columns_rows())."),
        BuiltinDocEntry(name: "ts.select", params: "", returns: "", description: "selects the current cell in the document, unfolding, zooming and scrolling to show it once the script is done. it is a runtime error if the current cell is the root, which has no parent grid to select it in."),
        BuiltinDocEntry(name: "ts.select_range", params: "position: int2, size: int2", returns: "", description: "selects the cells denoted by position/size in the grid of the current cell (see selection()), unfolding, zooming and scrolling to show them once the script is done. it is a runtime error if the current cell has no sub-grid, or the cells are not all inside it."),
        BuiltinDocEntry(name: "ts.sort_selection", params: "descending: bool = false", returns: "", description: "sorts the rows of the selection (see select_range()) by their text, like Sort Ascending / Descending: on its first column, then on the columns after it, ignoring case. whole rows move, with their sub-grids. it is a runtime error unless the selection has cells in at least two rows, or is a single column."),
        BuiltinDocEntry(name: "ts.get_text", params: "", returns: "string", description: "gets the text of the current cell."),
        BuiltinDocEntry(name: "ts.get_note", params: "", returns: "string", description: "gets the note of the current cell."),
        BuiltinDocEntry(name: "ts.get_formula", params: "", returns: "string", description: "gets the formula of the current cell if it is a formula (see set_formula), or else an empty string. its text (see get_text) is the result."),
        BuiltinDocEntry(name: "ts.set_formula", params: "formula: string", returns: "", description: "makes the current cell a formula such as \"=SUM(Expenses) - 10\", which calculates its text: arithmetic over numbers and SUM, MIN, MAX, AVG, MEDIAN and COUNT of the numbers in the grid of the cell whose text is the name in parentheses (in quotes if it has a comma or parenthesis), the nearest one first, and with TREE in front (e.g. TREESUM) also the data in all its sub-grids. SUBSET(name, columns, rows) is part of a grid, e.g. \"=MAX(SUBSET(Sales, 0, 1-))\", with columns and rows from 0 at the top left as a number, an inclusive range (0-2, 3-, -4) or - for all, and TREESUBSET(name, columns, rows, levels) also takes those of the sub-grids of these cells, counting the levels in the range (0 is the named grid). Instead of a name, both take another SUBSET() or TREESUBSET(), whose cells' grids they use, e.g. \"=SUM(SUBSET(SUBSET(Sales, 1, 0), 2-, -))\". A formula can also result in text: a name or SUBSET() without a number is its one text, & joins text and 'text' is literal, e.g. \"=Root & '/docs/report.pdf'\", with LEN(text), LEFT(text, count), RIGHT(text, count), MID(text, start, count) from 1, UPPER(text), LOWER(text), TRIM(text), SUBSTITUTE(text, old, new) and TITLE(), the text of the cell whose grid the formula is in. an empty formula makes it data again, as does set_text()."),
        BuiltinDocEntry(name: "ts.set_text", params: "text: string", returns: "", description: "sets the text of the current cell"),
        BuiltinDocEntry(name: "ts.set_note", params: "text: string", returns: "", description: "sets the note of the current cell"),
        BuiltinDocEntry(name: "ts.create_grid", params: "cols: int, rows: int", returns: "", description: "creates a grid in the current cell if there is not one yet. cols and rows must be at least 1, and cols * rows at most 65536, or this is a runtime error."),
        BuiltinDocEntry(name: "ts.insert_column", params: "c: int", returns: "", description: "inserts a column before column c in an existing grid"),
        BuiltinDocEntry(name: "ts.insert_row", params: "r: int", returns: "", description: "inserts a row before row r in an existing grid"),
        BuiltinDocEntry(name: "ts.delete", params: "position: int2, size: int2", returns: "", description: "clears the cells denoted by position/size. also removes columns/rows if they become completely empty, or the entire grid."),
        BuiltinDocEntry(name: "ts.set_background_color", params: "color: float4, recursive: bool = false", returns: "", description: "sets the background color of the current cell. with recursive, also of all cells nested inside it"),
        BuiltinDocEntry(name: "ts.set_text_color", params: "color: float4, recursive: bool = false", returns: "", description: "sets the text color of the current cell. with recursive, also of all cells nested inside it"),
        BuiltinDocEntry(name: "ts.set_text_filtered", params: "filtered: bool", returns: "", description: "sets the text filtered of the current cell"),
        BuiltinDocEntry(name: "ts.is_text_filtered", params: "", returns: "int", description: "whether the text of the current cell is filtered"),
        BuiltinDocEntry(name: "ts.set_border_color", params: "color: float4, recursive: bool = false", returns: "", description: "sets the border color of the current grid. with recursive, also of all grids nested inside it"),
        BuiltinDocEntry(name: "ts.get_relative_size", params: "", returns: "int", description: "returns the relative text size of the current cell"),
        BuiltinDocEntry(name: "ts.set_relative_size", params: "size: int", returns: "", description: "sets the relative size (0 is normal, -1 is smaller etc.) of the current cell"),
        BuiltinDocEntry(name: "ts.set_style_bits", params: "stylebits: int", returns: "", description: "sets one or more styles (bold = 1, italic = 2, fixed = 4, underline = 8, strikethru = 16) on the current cell"),
        BuiltinDocEntry(name: "ts.get_style_bits", params: "", returns: "int", description: "returns the stylebits of the current cell"),
        BuiltinDocEntry(name: "ts.set_span_style_bits", params: "start: int, size: int, stylebits: int", returns: "", description: "sets the styles (see set_style_bits) of size bytes of the text of the current cell from byte start, counted like find_string(get_text(), ...) does. the rest keeps its style. set_style_bits() and set_text() make the whole text one style and color again."),
        BuiltinDocEntry(name: "ts.get_span_style_bits", params: "pos: int", returns: "int", description: "returns the stylebits of the character at byte pos of the text of the current cell"),
        BuiltinDocEntry(name: "ts.set_span_text_color", params: "start: int, size: int, color: float4", returns: "", description: "sets the text color of size bytes of the text of the current cell from byte start (see set_span_style_bits)."),
        BuiltinDocEntry(name: "ts.get_span_text_color", params: "pos: int", returns: "float4", description: "returns the text color of the character at byte pos of the text of the current cell"),
        BuiltinDocEntry(name: "ts.set_link", params: "start: int, size: int, target: string, internal: bool = false", returns: "", description: "links size bytes of the text of the current cell from byte start (see set_span_style_bits) to target: a URL or a file (relative to the document), or with internal the nearest cell whose text is target, as formulas find names. what was linked there before is replaced, and an empty target removes the links there. set_text() removes all links."),
        BuiltinDocEntry(name: "ts.get_link", params: "pos: int", returns: "string, int", description: "returns the target of the link of the character at byte pos of the text of the current cell (empty if it has none), and whether the link is internal (see set_link)"),
        BuiltinDocEntry(name: "ts.set_text_alignment", params: "alignment: int", returns: "", description: "sets the text alignment of the current cell (automatic = 0, left = 1, center = 2, right = 3). Automatic aligns right-to-left text (such as Arabic or Hebrew) right, and all other text left"),
        BuiltinDocEntry(name: "ts.get_text_alignment", params: "", returns: "int", description: "returns the text alignment of the current cell (see set_text_alignment)"),
        BuiltinDocEntry(name: "ts.set_vertical_alignment", params: "alignment: int", returns: "", description: "sets the vertical alignment of the current cell's text and grid in the height of its row (automatic = 0, top = 1, middle = 2, bottom = 3). Automatic is top, except for cells without a grid in line style, which are centered"),
        BuiltinDocEntry(name: "ts.get_vertical_alignment", params: "", returns: "int", description: "returns the vertical alignment of the current cell (see set_vertical_alignment)"),
        BuiltinDocEntry(name: "ts.get_render_style", params: "", returns: "int", description: "returns how the grid of the current cell is drawn (grid = 0, bubble = 1, line = 2), as set with the Layout & Render Style menu"),
        BuiltinDocEntry(name: "ts.is_vertical_layout", params: "", returns: "int", description: "whether the grid of the current cell is laid out vertically, below its text, rather than horizontally, next to it (see the Layout & Render Style menu)"),
        BuiltinDocEntry(name: "ts.set_status_message", params: "message: string", returns: "", description: "sets the status message in TreeSheets"),
        BuiltinDocEntry(name: "ts.agent_result", params: "result: string", returns: "", description: "reports a value back to the connected agent for the current eval request, if any"),
        BuiltinDocEntry(name: "ts.close_agent_socket", params: "", returns: "", description: "closes the agent socket once the current eval request is answered, as unchecking Script > Agent Socket does"),
        BuiltinDocEntry(name: "ts.get_filename_from_user", params: "is_save: int", returns: "string", description: "gets a filename using a file dialog. empty string if cancelled."),
        BuiltinDocEntry(name: "ts.get_filename", params: "", returns: "string", description: "gets the current documents file name"),
        BuiltinDocEntry(name: "ts.get_open_filenames", params: "", returns: "[string]", description: "gets the file names of all open documents, in tab order (an empty string for a document that was never saved). switch to one with load_document"),
        BuiltinDocEntry(name: "ts.load_document", params: "filename: string, password: string = nil", returns: "int", description: "loads a document, and makes it the active one. if it is already open (the same file, even by another path), switches to its tab instead, without reloading it, so unsaved changes are kept. to return, call it again with the get_filename from before. an encrypted document is decrypted with password if given (a wrong one fails without asking), otherwise a dialog asks for it. returns false if failed."),
        BuiltinDocEntry(name: "ts.new_document", params: "cols: int, rows: int", returns: "", description: "opens a new, unsaved document in a new tab with a root grid of the given size, and makes it the active one. cols and rows must be at least 1, and cols * rows at most 65536, or this is a runtime error."),
        BuiltinDocEntry(name: "ts.save_document", params: "saveas: int", returns: "int", description: "saves the current document to disk, same as the Save (saveas=false) / Save As (saveas=true) menu actions. if the document has no filename yet, always shows a save dialog. returns false if the save failed or the dialog was cancelled."),
        BuiltinDocEntry(name: "ts.save_document_as", params: "filename: string", returns: "int", description: "saves the current document to the given filename, without ever showing a save dialog (unlike save_document(true)). appends .cts if filename has no extension, and makes this the document's filename for subsequent save_document() calls. returns false if failed."),
        BuiltinDocEntry(name: "ts.set_password", params: "password: string", returns: "int", description: "sets the password to encrypt the current document with, from its next save on (same as the Set Password menu action). an empty password makes it save unencrypted again. returns false if failed."),
        BuiltinDocEntry(name: "ts.set_autoexport", params: "html: int, pdf: bool", returns: "", description: "sets the exports made alongside the current document whenever it is saved (same as the Autoexport menu items): html 0 = none, 1 = HTML with images, 2 = HTML without images, and pdf = true for a PDF too (only in builds with PDF export). the HTML and PDF are written in the background, so they are there shortly after the save. stored in the document, which needs saving afterwards."),
        BuiltinDocEntry(name: "ts.get_autoexport", params: "", returns: "int, int", description: "returns the exports made alongside the current document whenever it is saved, as html and pdf (see set_autoexport)"),
        BuiltinDocEntry(name: "ts.set_window_size", params: "width: int, height: int", returns: "", description: "resizes the window"),
        BuiltinDocEntry(name: "ts.get_last_edit", params: "", returns: "int", description: "gets the timestamp of the last edit in milliseconds since the Unix/C epoch"),
        BuiltinDocEntry(name: "ts.get_current_time", params: "", returns: "int", description: "gets the current timestamp in milliseconds since the Unix/C epoch"),
        BuiltinDocEntry(name: "ts.is_tag", params: "", returns: "int", description: "whether the current cell text is a tag"),
        BuiltinDocEntry(name: "ts.has_image", params: "", returns: "int", description: "whether the current cell has an image"),
        BuiltinDocEntry(name: "ts.get_column_width", params: "", returns: "int", description: "get the column width of the current cell"),
        BuiltinDocEntry(name: "ts.set_column_width", params: "width: int", returns: "", description: "set the column width of the current cell"),
        BuiltinDocEntry(name: "ts.remove_image", params: "", returns: "", description: "remove image in the current cell"),
        BuiltinDocEntry(name: "ts.set_image", params: "filename: string", returns: "int", description: "set image for the current cell"),
        BuiltinDocEntry(name: "ts.set_image_display_scale", params: "scale: int", returns: "", description: "set display scale (in integer percentage)"),
        BuiltinDocEntry(name: "ts.undo", params: "", returns: "int", description: "undoes the last edit, if any. returns whether there was one."),
        BuiltinDocEntry(name: "ts.redo", params: "", returns: "int", description: "redoes the last undone edit, if any. returns whether there was one."),
        BuiltinDocEntry(name: "ts.is_grid", params: "", returns: "int", description: "whether the current cell has a sub-grid"),
        BuiltinDocEntry(name: "ts.get_cell_type", params: "", returns: "int", description: "returns the evaluation type of the current cell: 0 = data, 1 = operation, 2 = variable assign, 3 = horizontal view, 4 = variable read, 5 = vertical view, 6 = formula (see set_formula)"),
        BuiltinDocEntry(name: "ts.is_folded", params: "", returns: "int", description: "whether the current cell's grid is folded (collapsed)"),
        BuiltinDocEntry(name: "ts.set_folded", params: "folded: bool", returns: "", description: "folds or unfolds the current cell's grid"),
        BuiltinDocEntry(name: "ts.get_background_color", params: "", returns: "float4", description: "gets the background color of the current cell"),
        BuiltinDocEntry(name: "ts.get_text_color", params: "", returns: "float4", description: "gets the text color of the current cell"),
        BuiltinDocEntry(name: "ts.get_border_color", params: "", returns: "float4", description: "gets the border color of the current grid"),
        BuiltinDocEntry(name: "ts.get_version", params: "", returns: "string", description: "returns the TreeSheets version string"),
        BuiltinDocEntry(name: "ts.get_executable_path", params: "", returns: "string", description: "returns the path of the running TreeSheets executable"),
        BuiltinDocEntry(name: "ts.get_data_path", params: "relpath: string", returns: "string", description: "returns the path of a data file or folder of TreeSheets, such as \"scripts/\": next to the executable if it exists there, else in the installed data folder"),
        BuiltinDocEntry(name: "ts.get_doc_path", params: "relpath: string", returns: "string", description: "returns the path of a documentation file or folder of TreeSheets, such as \"examples/\" or \"docs/\": next to the executable if it exists there, else in the installed doc folder"),
        BuiltinDocEntry(name: "ts.find_exact", params: "text: string", returns: "int", description: "searches the subtree of the current cell (including itself) for a cell whose text exactly equals the given string, and makes it current if found. returns whether a match was found."),
        BuiltinDocEntry(name: "ts.copy_current", params: "", returns: "", description: "deep-clones the current cell, including its subtree, into an in-process scripting clipboard, for use with paste_into_current()"),
        BuiltinDocEntry(name: "ts.paste_into_current", params: "", returns: "int", description: "pastes the contents of the scripting clipboard (see copy_current()) into the current cell, the same way a manual paste would. returns false if nothing has been copied yet, or the current cell has no parent (is the root)."),
        BuiltinDocEntry(name: "ts.get_subtree_text", params: "format: int", returns: "string", description: "exports the subtree of the current cell to text in one call: 0 = plain indented text, 1 = csv, 2 = xml. much cheaper than manually walking the subtree with goto_child/get_text in a loop."),
        BuiltinDocEntry(name: "ts.set_cell_type", params: "type: int", returns: "", description: "sets the evaluation type of the current cell (see get_cell_type), same as the Program menu items. like there, a cell only becomes an operation (1) if its text is one, otherwise it becomes data. a formula (6) takes its text as formula. any other type than 0..6 is a runtime error."),
        BuiltinDocEntry(name: "ts.evaluate", params: "format: int", returns: "string", description: "evaluates the current cell the way Program > Run evaluates the whole document (which is what this does on the root cell): fills in the result views in its grid, and returns the result in the given format (see get_subtree_text), or an empty string if there is none. can be undone like any other edit."),
        BuiltinDocEntry(name: "ts.grid_count", params: "", returns: "int", description: "returns the number of cells in the grid of the current cell whose text is a number. cells with other text and empty cells are skipped, as is anything inside sub-grids (only the direct children count). this is also what grid_sum, grid_min, grid_max, grid_avg and grid_median aggregate."),
        BuiltinDocEntry(name: "ts.grid_sum", params: "", returns: "float", description: "returns the sum of the numbers in the grid of the current cell (see grid_count), or 0 if there are none"),
        BuiltinDocEntry(name: "ts.grid_min", params: "", returns: "float", description: "returns the smallest number in the grid of the current cell (see grid_count), or 0 if there are none"),
        BuiltinDocEntry(name: "ts.grid_max", params: "", returns: "float", description: "returns the largest number in the grid of the current cell (see grid_count), or 0 if there are none"),
        BuiltinDocEntry(name: "ts.grid_avg", params: "", returns: "float", description: "returns the average of the numbers in the grid of the current cell (see grid_count), or 0 if there are none"),
        BuiltinDocEntry(name: "ts.grid_median", params: "", returns: "float", description: "returns the median of the numbers in the grid of the current cell (see grid_count), i.e. the middle one when sorted, or the average of the two middle ones if their count is even. 0 if there are none."),
        BuiltinDocEntry(name: "ts.get_path", params: "", returns: "[int]", description: "returns where the current cell is: its child index (see goto_child) in the grid of each cell from the root down, which is empty for the root. goto_path returns there, also in a later script, as long as the cells on the way stay where they are."),
        BuiltinDocEntry(name: "ts.goto_path", params: "path: [int]", returns: "", description: "makes the cell at path (see get_path) the current one. it is a runtime error if the path isn't in the document."),
        BuiltinDocEntry(name: "ts.find_text", params: "text: string, ignorecase: bool = false", returns: "[[int]]", description: "returns the paths (see get_path) of the cells in the subtree of the current cell (including itself) whose text contains text, in document order, ignoring case if ignorecase is true."),
        BuiltinDocEntry(name: "ts.export_image", params: "filename: string", returns: "int", description: "saves the current cell as it is drawn in the current view (see goto_view), with what is inside it, as a PNG image, or WebP if filename ends in .webp (in builds that support it), like File > Export > Image does for the whole view. returns false if the cell isn't drawn in the current view (it is inside a folded grid or outside the zoomed in cell), or the file couldn't be written."),
        BuiltinDocEntry(name: "ts.get_screen_rect", params: "", returns: "int2, int2", description: "returns the (x,y) position on the screen and the (xs,ys) size in pixels of where the current cell is drawn in the window, as of now: changes the script makes to the view, such as select(), show only after it is done. zeroes if the cell isn't drawn in the current view (see export_image)."),
        BuiltinDocEntry(name: "ts.is_modified", params: "", returns: "int", description: "whether the current document has changes that are not saved yet")
    ]

    nonisolated private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    nonisolated static func generateBuiltinDocHTML() -> String {
        var html = """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">
        <html>
        <head>
        <title>lobster builtin function reference</title>
        <meta http-equiv="Content-Type" content="text/html; charset=UTF-8" />
        <style type="text/css">table.a, tr.a, td.a {font-size: 10pt;border: 1pt solid #DDDDDD; border-Collapse: collapse; max-width: 88em}</style>
        </head>
        <body><center><table border=0><tr><td>
        <p>lobster builtin functions:(file auto generated by compiler, do not modify)</p></td></tr><tr class="a" valign=top><td><h3>treesheets</h3></td></tr>
        <tr><td><table class="a" border=1 cellspacing=0 cellpadding=4>
        """
        for entry in treesheetsBuiltinDocs {
            let formattedParams: String
            if entry.params.isEmpty {
                formattedParams = ""
            } else {
                formattedParams = entry.params
                    .components(separatedBy: ", ")
                    .map { part -> String in
                        if let colonRange = part.range(of: ": ") {
                            let paramName = escapeHTML(String(part[..<colonRange.lowerBound]))
                            let typeAndDefault = String(part[colonRange.upperBound...])
                            if let eqRange = typeAndDefault.range(of: " = ") {
                                let typeStr = escapeHTML(String(typeAndDefault[..<eqRange.lowerBound]))
                                let defStr = escapeHTML(String(typeAndDefault[eqRange.upperBound...]))
                                return "\(paramName)<font color=\"#666666\">: \(typeStr)</font> = \(defStr)"
                            }
                            return "\(paramName)<font color=\"#666666\">: \(escapeHTML(typeAndDefault))</font>"
                        }
                        return escapeHTML(part)
                    }
                    .joined(separator: ", ")
            }
            let formattedReturns: String
            if entry.returns.isEmpty {
                formattedReturns = ""
            } else {
                let parts = entry.returns
                    .components(separatedBy: ", ")
                    .map { "<font color=\"#666666\">\(escapeHTML($0))</font>" }
                    .joined(separator: ", ")
                formattedReturns = " -> \(parts)"
            }
            html += "<tr class=\"a\" valign=top><td class=\"a\"><tt><b>\(escapeHTML(entry.name))</b>(\(formattedParams))\(formattedReturns)</tt></td><td class=\"a\">\(escapeHTML(entry.description))</td></tr>\n"
        }
        html += "</table></td></tr></table></center></body>\n</html>\n"
        return html
    }

    @discardableResult
    nonisolated static func dumpBuiltinDoc(to explicitOutputURL: URL? = nil) throws -> (url: URL, html: String) {
        let outputURL = (explicitOutputURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("builtin_functions_reference.html")).standardizedFileURL
        let html = generateBuiltinDocHTML()
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(html.utf8).write(to: outputURL, options: .atomic)
        return (outputURL, html)
    }
}
