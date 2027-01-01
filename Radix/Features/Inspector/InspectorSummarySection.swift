import SwiftUI

/// The actions act on the current selection.
struct InspectorSummarySection: View, Equatable {
    let node: FileNodeRecord
    let availability: FileNodeActionAvailability
    let allowsMoveToTrash: Bool
    let actions: SelectedFileActions

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.node == rhs.node && lhs.availability == rhs.availability
            && lhs.allowsMoveToTrash == rhs.allowsMoveToTrash
    }

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: node.systemImageName)
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 4) {
                    Text(node.displayName)
                        .font(.headline)
                        .lineLimit(2)

                    if node.isSynthetic {
                        Text("Estimated storage that macOS reports as used but that Radix could not attribute to a regular file path.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(node.url.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .help(node.url.path)
                    }
                }

                Spacer(minLength: 4)

                if showsMoreMenu {
                    InspectorMoreMenu(
                        availability: availability,
                        allowsMoveToTrash: allowsMoveToTrash,
                        actions: actions
                    )
                    .equatable()
                }
            }
        }
    }

    private var showsMoreMenu: Bool {
        availability.canOpen
            || availability.canCopyPath
            || (availability.canMoveToTrash && allowsMoveToTrash)
    }
}

/// Stays as it is while the same actions apply. They act on the current selection.
private struct InspectorMoreMenu: View, Equatable {
    let availability: FileNodeActionAvailability
    let allowsMoveToTrash: Bool
    let actions: SelectedFileActions

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.availability == rhs.availability && lhs.allowsMoveToTrash == rhs.allowsMoveToTrash
    }

    var body: some View {
        Menu {
            if availability.canOpen {
                Button(FileNodeAction.open.title) {
                    actions.perform(.open)
                }
            }

            if availability.canCopyPath {
                Button(FileNodeAction.copyPath.title) {
                    actions.perform(.copyPath)
                }
            }

            if availability.canMoveToTrash && allowsMoveToTrash {
                Divider()

                Button(
                    FileNodeAction.moveToTrash.title,
                    systemImage: FileNodeAction.moveToTrash.systemImageName,
                    role: .destructive
                ) {
                    actions.perform(.moveToTrash)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("More Actions")
        .accessibilityLabel("More Actions")
    }
}
