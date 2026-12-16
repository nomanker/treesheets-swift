import AppKit
import SwiftUI

struct FindBarView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    var windowWidth: CGFloat = 1024

    @State private var focusedField: Field? = nil
    @State private var targetField: Field? = nil
    @State private var localFocusToken: Int = 1

    private enum Field: Hashable {
        case search
        case replace
    }

    private func requestFocus(_ field: Field) {
        targetField = field
        focusedField = field
        localFocusToken &+= 1
    }

    var body: some View {
        let isReplacing = (workbench.findMode == .replace)
        let hasQuery = !workbench.settings.viewOptions.search.isEmpty
        let rowGap: CGFloat = windowWidth <= 420 ? 3 : 6

        HStack(spacing: 0) {
            Spacer(minLength: 0)

            VStack(spacing: 5) {
                // Row 1: Search Input + Prev/Next + Replace Toggle (`aria-expanded`) + Close (`FindBar.tsx` lines 13–32)
                HStack(spacing: rowGap) {
                    HStack(spacing: 6) {
                        ToolIconView(icon: .find, size: 15)
                            .foregroundStyle(WorkbenchPalette.secondary)

                        ZStack(alignment: .leading) {
                            if !hasQuery {
                                Text(localization.tr("Find in document"))
                                    .font(.system(size: 13))
                                    .foregroundStyle(WorkbenchPalette.secondary.opacity(0.68))
                                    .lineLimit(1)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }

                            WorkbenchTextField(
                                fieldIdentifier: "search",
                                text: Binding(
                                    get: { workbench.settings.viewOptions.search },
                                    set: { next in
                                        workbench.updateSearch(next)
                                        workbench.bumpRevision()
                                    }
                                ),
                                accessibilityLabelText: localization.tr("Find in document"),
                                focusToken: localFocusToken,
                                shouldRequestFocus: targetField == .search,
                                onFocusChange: { isFocused in
                                    if isFocused {
                                        if focusedField != .search {
                                            focusedField = .search
                                        }
                                    } else if focusedField == .search {
                                        focusedField = nil
                                    }
                                },
                                onReturn: { isShift in
                                    workbench.runCommand(isShift ? "SEARCHPREV" : "SEARCHNEXT")
                                },
                                onEscape: {
                                    workbench.closeFindBar()
                                },
                                onTab: { isBacktab in
                                    if !isBacktab && isReplacing {
                                        requestFocus(.replace)
                                    } else {
                                        focusedField = nil
                                        targetField = nil
                                        workbench.focusActiveCanvas()
                                    }
                                }
                            )
                            .frame(maxWidth: .infinity)
                        }

                        if hasQuery && focusedField == .search {
                            Button {
                                focusedField = nil
                                targetField = nil
                                workbench.runCommand("CLEARSEARCH")
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(WorkbenchPalette.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(localization.tr("Clear"))
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(WorkbenchPalette.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(
                                focusedField == .search ? WorkbenchPalette.accent : WorkbenchPalette.line,
                                lineWidth: focusedField == .search ? 1.5 : 1
                            )
                    )

                    HStack(spacing: 0) {
                        WorkbenchToolButton(
                            icon: .prev,
                            tooltip: localization.tr("Previous match"),
                            disabled: !hasQuery,
                            width: 26,
                            height: 26,
                            iconSize: 14
                        ) { _ in
                            workbench.runCommand("SEARCHPREV")
                        }

                        WorkbenchToolButton(
                            icon: .next,
                            tooltip: localization.tr("Next match"),
                            disabled: !hasQuery,
                            width: 26,
                            height: 26,
                            iconSize: 14
                        ) { _ in
                            workbench.runCommand("SEARCHNEXT")
                        }
                    }

                    WorkbenchPanelButton(
                        title: localization.tr("Replace"),
                        expanded: isReplacing
                    ) {
                        workbench.runCommand(isReplacing ? "FIND" : "REPLACE")
                    }

                    WorkbenchToolButton(
                        icon: .close,
                        tooltip: localization.tr("Close search"),
                        width: 26,
                        height: 26,
                        iconSize: 14
                    ) { _ in
                        workbench.closeFindBar()
                    }
                }

                // Row 2: Replace Input + Replace next + Replace all (`FindBar.tsx` lines 33–41)
                if isReplacing {
                    HStack(spacing: rowGap) {
                        HStack(spacing: 6) {
                            ZStack(alignment: .leading) {
                                if workbench.replaceText.isEmpty {
                                    Text(localization.tr("Replace with"))
                                        .font(.system(size: 13))
                                        .foregroundStyle(WorkbenchPalette.secondary.opacity(0.68))
                                        .lineLimit(1)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }

                                WorkbenchTextField(
                                    fieldIdentifier: "replace",
                                    text: Binding(
                                        get: { workbench.replaceText },
                                        set: { next in
                                            workbench.replaceText = next
                                        }
                                    ),
                                    accessibilityLabelText: localization.tr("Replace with"),
                                    focusToken: localFocusToken,
                                    shouldRequestFocus: targetField == .replace,
                                    onFocusChange: { isFocused in
                                        if isFocused {
                                            if focusedField != .replace {
                                                focusedField = .replace
                                            }
                                        } else if focusedField == .replace {
                                            focusedField = nil
                                        }
                                    },
                                    onReturn: { _ in
                                        workbench.runCommand("REPLACEONCEJ")
                                    },
                                    onEscape: {
                                        workbench.closeFindBar()
                                    },
                                    onTab: { isBacktab in
                                        if isBacktab {
                                            requestFocus(.search)
                                        } else {
                                            focusedField = nil
                                            targetField = nil
                                            workbench.focusActiveCanvas()
                                        }
                                    }
                                )
                                .frame(maxWidth: .infinity)
                            }

                            if !workbench.replaceText.isEmpty && focusedField == .replace {
                                Button {
                                    focusedField = nil
                                    targetField = nil
                                    workbench.runCommand("CLEARREPLACE")
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(WorkbenchPalette.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(localization.tr("Clear"))
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(WorkbenchPalette.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(
                                    focusedField == .replace ? WorkbenchPalette.accent : WorkbenchPalette.line,
                                    lineWidth: focusedField == .replace ? 1.5 : 1
                                )
                        )

                        WorkbenchPanelButton(
                            title: localization.tr("Replace next"),
                            disabled: !hasQuery
                        ) {
                            workbench.runCommand("REPLACEONCEJ")
                        }

                        WorkbenchPanelButton(
                            title: localization.tr("Replace all"),
                            disabled: !hasQuery
                        ) {
                            workbench.runCommand("REPLACEALL")
                        }
                    }
                }
            }
            .frame(maxWidth: 640)
        }
        .padding(.horizontal, windowWidth <= 420 ? 6 : 12)
        .padding(.vertical, 6)
        .background(WorkbenchPalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(WorkbenchPalette.line)
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localization.tr("Search"))
        .onAppear {
            requestFocus((workbench.findMode == .replace) ? .replace : .search)
        }
        .onChange(of: workbench.findMode) { _, next in
            if next == .replace {
                requestFocus(.replace)
            } else if next == .find {
                requestFocus(.search)
            }
        }
        .onChange(of: workbench.findFocusToken) { _, _ in
            requestFocus((workbench.findMode == .replace) ? .replace : .search)
        }
        .onKeyPress(.escape) {
            workbench.closeFindBar()
            return .handled
        }
        .onExitCommand {
            workbench.closeFindBar()
        }
    }
}
