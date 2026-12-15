import AppKit
import SwiftUI

struct FindBarView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var localization: AppLocalization
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case search
        case replace
    }

    var body: some View {
        let isReplacing = (workbench.findMode == .replace)
        let hasQuery = !workbench.settings.viewOptions.search.isEmpty

        VStack(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField(
                        localization.tr("Find in document"),
                        text: Binding(
                            get: { workbench.settings.viewOptions.search },
                            set: { next in
                                workbench.settings.viewOptions.search = next
                                workbench.bumpRevision()
                            }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($focusedField, equals: .search)
                    .onSubmit {
                        let reverse = NSEvent.modifierFlags.contains(.shift)
                        workbench.runCommand(reverse ? "SEARCHPREV" : "SEARCHNEXT")
                    }

                    if hasQuery {
                        Button {
                            workbench.runCommand("CLEARSEARCH")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(minWidth: 180, maxWidth: 320)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                )

                HStack(spacing: 2) {
                    Button {
                        workbench.runCommand("SEARCHPREV")
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasQuery)
                    .help(localization.tr("Previous match"))

                    Button {
                        workbench.runCommand("SEARCHNEXT")
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasQuery)
                    .help(localization.tr("Next match"))
                }

                Toggle(
                    "Aa",
                    isOn: Binding(
                        get: { workbench.settings.viewOptions.caseSensitive },
                        set: { _ in workbench.runCommand("CASESENSITIVESEARCH") }
                    )
                )
                .toggleStyle(.button)
                .controlSize(.small)
                .help(localization.tr("Case Sensitive"))

                Toggle(
                    localization.tr("Current View Only"),
                    isOn: Binding(
                        get: { workbench.settings.restrictSearchToView },
                        set: { _ in workbench.runCommand("RESTRICTVIEW") }
                    )
                )
                .toggleStyle(.button)
                .controlSize(.small)

                Button(localization.tr("Replace")) {
                    workbench.findMode = isReplacing ? .find : .replace
                    if workbench.findMode == .replace {
                        focusedField = .replace
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button {
                    dismissFindBar()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(localization.tr("Close search"))
            }

            if isReplacing {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField(
                            localization.tr("Replace with"),
                            text: $workbench.replaceText
                        )
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($focusedField, equals: .replace)
                        .onSubmit {
                            workbench.runCommand("REPLACEONCEJ")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(minWidth: 180, maxWidth: 320)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                    )

                    Button(localization.tr("Replace next")) {
                        workbench.runCommand("REPLACEONCEJ")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasQuery)

                    Button(localization.tr("Replace all")) {
                        workbench.runCommand("REPLACEALL")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasQuery)

                    Spacer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .bottom) {
            Divider()
        }
        .onAppear {
            focusedField = (workbench.findMode == .replace) ? .replace : .search
        }
        .onChange(of: workbench.findMode) { _, next in
            if next == .replace {
                focusedField = .replace
            } else if next == .find {
                focusedField = .search
            }
        }
        .onExitCommand {
            dismissFindBar()
        }
    }

    private func dismissFindBar() {
        workbench.findMode = nil
        workbench.bumpRevision()
    }
}
