import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case projects, machines, portOverview, logs

    var id: Self { self }

    var title: String {
        switch self {
        case .projects: "Projects"
        case .machines: "Machines"
        case .portOverview: "Port Overview"
        case .logs: "Logs"
        }
    }

    var symbol: String {
        switch self {
        case .projects: "folder"
        case .machines: "server.rack"
        case .portOverview: "tablecells"
        case .logs: "text.alignleft"
        }
    }
}

/// Navigation state for the main window. Owned by MainWindowController so it
/// survives the window being closed and reopened.
@MainActor @Observable
final class MainViewModel {
    var selection: SidebarItem? = .projects
}

struct MainView: View {
    let model: MainViewModel

    var body: some View {
        // Explicit binding rather than @State/@Bindable: SwiftUI's own macros
        // aren't available when building with only the Command Line Tools.
        let selection = Binding(get: { model.selection }, set: { model.selection = $0 })
        NavigationSplitView {
            List(SidebarItem.allCases, selection: selection) { item in
                Label(item.title, systemImage: item.symbol)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
            if let selection = model.selection {
                ContentUnavailableView(
                    selection.title,
                    systemImage: selection.symbol,
                    description: Text("Coming in a later milestone.")
                )
            } else {
                ContentUnavailableView("Select an item", systemImage: "sidebar.left")
            }
        }
    }
}
