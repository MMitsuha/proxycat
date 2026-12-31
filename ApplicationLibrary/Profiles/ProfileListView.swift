import Library
import SwiftUI
import UniformTypeIdentifiers

struct ProfileListView: View {
    @Environment(ProfileStore.self) private var profileStore
    @AppStorage(ProfileTip.visibilityKey) private var showProfileTips = true
    @State private var currentTip: ProfileTip?
    @State private var showImporter = false
    @State private var actionError: String?
    @State private var pendingRemoteEdit: EditorSheet?
    @State private var presentedSheet: EditorSheet?
    @State private var shareItem: ProfileShareItem?
    @State private var isSelecting = false
    @State private var selection: Set<UUID> = []
    @State private var searchText = ""
    @State private var refreshing: Set<UUID> = []

    /// Selected profiles in catalog order — the order the merge uses to
    /// decide which occurrence of a duplicated name wins.
    private var selectedProfiles: [Profile] {
        profileStore.profiles.filter { selection.contains($0.id) }
    }

    var body: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let showOverview = !isSelecting && query.isEmpty
        let active = showOverview ? profileStore.active : nil
        let profiles = listedProfiles(query: query, excluding: active?.id)
        let selectedCount = isSelecting ? selectedProfiles.count : 0
        return List {
            if showOverview {
                if let active {
                    Section {
                        profileItem(active, featured: true)
                        ProfileActiveShortcuts(
                            onEdit: { openEditor(for: active, using: EditorSheet.editing) },
                            onNodes: { openEditor(for: active, using: EditorSheet.nodes) },
                            onModules: { presentedSheet = .modules(active) }
                        )
                    } header: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                            Text("Active Profile")
                        }
                    }
                }
                Section {
                    let subscriptions = profileStore.profiles.filter { $0.remoteURL != nil }
                    if !subscriptions.isEmpty {
                        NavigationLink {
                            SubscriptionOverview()
                        } label: {
                            HStack(spacing: 12) {
                                ProxyCatRowLabel(title: "Subscriptions", systemImage: "chart.pie.fill", tint: .indigo)
                                Spacer()
                                Text(subscriptions.count.formatted()).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("profiles.subscriptions")
                    }
                    modulesLink
                }
            }

            if profileStore.profiles.isEmpty {
                ProxyCatEmptyState(
                    title: "No profiles",
                    systemImage: "doc.text",
                    description: "Import a YAML config or paste one in."
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if !profiles.isEmpty {
                Section {
                    ForEach(profiles) { profile in
                        if isSelecting {
                            ProfileSelectionRow(
                                profile: profile,
                                isActive: profileStore.activeProfileID == profile.id,
                                isSelected: selection.contains(profile.id),
                                isRefreshing: refreshing.contains(profile.id)
                            ) {
                                toggle(profile)
                            }
                        } else {
                            profileItem(profile)
                        }
                    }
                } header: {
                    HStack {
                        if isSelecting {
                            Text("Selected")
                            Spacer()
                            Text(verbatim: "\(selectedCount) / \(profileStore.profiles.count)")
                                .monospacedDigit()
                        } else if active != nil {
                            Text("Other Profiles")
                            Spacer()
                            Text(profiles.count.formatted()).monospacedDigit()
                        }
                    }
                }
            }

            if showOverview, showProfileTips, let currentTip {
                Section {
                    ProfileTipRow(tip: currentTip)
                        .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.proxyCatGrouped)
        .proxyCatSectionSpacing(14)
        .overlay {
            if !query.isEmpty && profiles.isEmpty && !profileStore.profiles.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .proxyCatSearchable(text: $searchText, prompt: "Search profiles")
        .onAppear {
            if currentTip == nil { currentTip = ProfileTip.all.randomElement() }
        }
        .accessibilityIdentifier("profiles.list")
        .navigationTitle("Profiles")
        .refreshable { await refreshAllRemote() }
        .toolbar {
            #if os(macOS)
            ToolbarItem {
                Button {
                    Task { await refreshAllRemote() }
                } label: {
                    Label("Refresh Remote Profiles", systemImage: "arrow.clockwise")
                }
                .disabled(!profileStore.profiles.contains { $0.remoteURL != nil })
            }
            #endif
            if isSelecting {
                ToolbarItem(placement: .proxyCatLeading) {
                    Button("Done") { exitSelection() }
                }
                ToolbarItem(placement: .proxyCatTrailing) {
                    Button {
                        presentedSheet = .merging
                    } label: {
                        Label("Merge", systemImage: "arrow.triangle.merge")
                    }
                    .disabled(selectedCount < 2)
                    .accessibilityIdentifier("profiles.merge")
                }
            } else {
                if profileStore.profiles.count >= 2 {
                    ToolbarItem(placement: .proxyCatLeading) {
                        Button("Select") { isSelecting = true }
                            .accessibilityIdentifier("profiles.select")
                    }
                }
                ToolbarItem(placement: .proxyCatTrailing) {
                    Menu {
                        Button {
                            showImporter = true
                        } label: {
                            Label("Import YAML", systemImage: "square.and.arrow.down")
                        }
                        #if os(macOS)
                        .keyboardShortcut("o")
                        #endif
                        Button {
                            presentedSheet = .downloading
                        } label: {
                            Label("Download from URL", systemImage: "arrow.down.circle")
                        }
                        Button {
                            presentedSheet = .creating
                        } label: {
                            Label("New / Paste YAML", systemImage: "doc.text.below.ecg")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .accessibilityLabel(Text("Add"))
                            .accessibilityIdentifier("profiles.add")
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [
                UTType(filenameExtension: "yaml") ?? .plainText,
                UTType(filenameExtension: "yml") ?? .plainText,
                .plainText,
            ],
            allowsMultipleSelection: false
        ) { result in
            Task { await importFile(result) }
        }
        .sheet(item: $presentedSheet) { sheet in
            NavigationStack {
                switch sheet {
                case .creating:
                    ProfileEditorView(mode: .create)
                case let .editing(profile):
                    ProfileEditorView(mode: .edit(profile))
                case let .nodes(profile):
                    ProfileNodesView(profile: profile)
                case let .modules(profile):
                    ModuleListView(profile: profile)
                case let .subscription(profile):
                    SubscriptionEditor(profile: profile, alertsEnabled: profileStore.subscriptionAlertsEnabled(for: profile))
                case .downloading:
                    ProfileDownloadView()
                case .merging:
                    ProfileMergeView(profiles: selectedProfiles, onFinish: exitSelection)
                }
            }
            .proxyCatSheetFrame(minWidth: 640, idealWidth: 720, minHeight: 460, idealHeight: 530)
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(url: item.url)
        }
        .remoteProfileEditAlert($pendingRemoteEdit) { presentedSheet = $0 }
        .errorAlert($actionError, title: "Action failed", hapticFeedback: true)
    }

    @ViewBuilder
    private func profileActions(_ profile: Profile) -> some View {
        Button {
            openEditor(for: profile, using: EditorSheet.editing)
        } label: {
            Label("Edit", systemImage: "pencil")
        }
        .tint(.blue)
        Button {
            openEditor(for: profile, using: EditorSheet.nodes)
        } label: {
            Label("Manage Nodes", systemImage: "point.3.connected.trianglepath.dotted")
        }
        .tint(.teal)
        Button {
            presentedSheet = .modules(profile)
        } label: {
            Label("Surge Modules", systemImage: "shield.lefthalf.filled")
        }
        .tint(.indigo)
        Button {
            share(profile)
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .tint(.green)
        if profile.remoteURL != nil {
            Button {
                refresh(profile)
            } label: {
                Label("Update Now", systemImage: "arrow.clockwise")
            }
            .disabled(refreshing.contains(profile.id))
            .tint(.orange)
        }
    }

    private func openEditor(for profile: Profile, using makeSheet: (Profile) -> EditorSheet) {
        let sheet = makeSheet(profile)
        if profile.remoteURL != nil {
            pendingRemoteEdit = sheet
        } else {
            presentedSheet = sheet
        }
    }

    @ViewBuilder
    private func automaticUpdateToggle(_ profile: Profile) -> some View {
        if profile.remoteURL != nil {
            Toggle("Automatic Updates", isOn: Binding(
                get: { profile.automaticallyUpdates },
                set: { enabled in
                    run { try profileStore.setAutomaticUpdates(enabled, for: profile) }
                }
            ))
        }
    }

    private func deleteAction(_ profile: Profile) -> some View {
        Button(role: .destructive) {
            run { try profileStore.delete(profile) }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private func activate(_ profile: Profile) {
        run {
            let wasActive = profileStore.activeProfileID == profile.id
            try profileStore.setActive(profile)
            if !wasActive { HapticFeedback.selection.play() }
        }
    }

    private func toggle(_ profile: Profile) {
        if selection.contains(profile.id) {
            selection.remove(profile.id)
        } else {
            selection.insert(profile.id)
        }
        HapticFeedback.selection.play()
    }

    private func exitSelection() {
        isSelecting = false
        selection = []
    }

    /// Runs a throwing block and surfaces any thrown error in the alert.
    /// Replaces a sea of `try?` calls that previously swallowed disk and
    /// IPC errors silently, leaving the user with no feedback when a
    /// swipe action failed.
    private func run(_ block: () throws -> Void) {
        do { try block() } catch { actionError = error.localizedDescription }
    }

    private func refresh(_ profile: Profile) {
        Task {
            do {
                guard refreshing.insert(profile.id).inserted else { return }
                defer { refreshing.remove(profile.id) }
                try await profileStore.refreshRemote(profile)
            } catch where Self.isCancellation(error) {
                return
            } catch {
                guard !Task.isCancelled else { return }
                actionError = error.localizedDescription
            }
        }
    }

    private func importFile(_ result: Result<[URL], Error>) async {
        do {
            guard let url = try result.get().first else { return }
            try await profileStore.importYAML(from: url)
            HapticFeedback.success.play()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func share(_ profile: Profile) {
        run { shareItem = try ProfileShareItem(profile) }
    }

    /// Re-downloads every profile that has a `remoteURL`. Errors from
    /// individual refreshes are collected so a single failure doesn't
    /// abort the rest — the user sees the first failure in the alert
    /// and can swipe-refresh again to retry.
    private func refreshAllRemote() async {
        let targets = Set(profileStore.profiles.compactMap { profile in
            profile.remoteURL != nil && !refreshing.contains(profile.id) ? profile.id : nil
        })
        guard !targets.isEmpty else { return }
        refreshing.formUnion(targets)
        defer { refreshing.subtract(targets) }
        let result = await profileStore.refreshRemoteProfiles { targets.contains($0.id) }
        guard !Task.isCancelled else { return }
        if let firstError = result.firstError {
            actionError = firstError
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private func listedProfiles(query: String, excluding featuredID: UUID?) -> [Profile] {
        if let featuredID { return profileStore.profiles.filter { $0.id != featuredID } }
        guard !query.isEmpty else { return profileStore.profiles }
        return profileStore.profiles.filter { profile in
            profile.name.localizedStandardContains(query)
                || profile.remoteURL?.host()?.localizedStandardContains(query) == true
        }
    }

    private var modulesLink: some View {
        NavigationLink {
            ModuleListView()
        } label: {
            HStack(spacing: 12) {
                ProxyCatRowLabel(title: "Modules", systemImage: "puzzlepiece.extension.fill", tint: .teal)
                Spacer()
                ModuleCount()
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("profiles.modules")
    }

    private func profileItem(_ profile: Profile, featured: Bool = false) -> some View {
        let isActive = profileStore.activeProfileID == profile.id
        return HStack(spacing: 8) {
            Button {
                activate(profile)
            } label: {
                ProfileRowView(
                    profile: profile,
                    isActive: isActive,
                    isSelecting: isSelecting,
                    isRefreshing: refreshing.contains(profile.id),
                    featured: featured
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profile.row.\(profile.id.uuidString)")
            .accessibilityAddTraits(isActive ? .isSelected : [])
            Menu {
                menuActions(profile)
            } label: {
                Label("Profile Actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .fixedSize()
            #else
            .buttonStyle(.borderless)
            #endif
            .accessibilityIdentifier("profile.actions.\(profile.id.uuidString)")
            .accessibilityLabel(Text(verbatim: "\(String(localized: "Profile Actions")): \(profile.name)"))
            .help("Profile Actions")
        }
        .contextMenu { menuActions(profile) }
        #if os(iOS)
        .swipeActions(edge: .leading, allowsFullSwipe: false) { profileActions(profile) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { deleteAction(profile) }
        #endif
    }

    @ViewBuilder
    private func menuActions(_ profile: Profile) -> some View {
        if profile.remoteURL != nil {
            Button {
                presentedSheet = .subscription(profile)
            } label: {
                Label("Subscription Details", systemImage: "chart.pie")
            }
        }
        profileActions(profile)
        automaticUpdateToggle(profile)
        Divider()
        deleteAction(profile)
    }

    private enum EditorSheet: Identifiable {
        case creating
        case downloading
        case merging
        case editing(Profile)
        case nodes(Profile)
        case modules(Profile)
        case subscription(Profile)

        var id: String {
            switch self {
            case .creating: return "creating"
            case .downloading: return "downloading"
            case .merging: return "merging"
            case let .editing(profile): return "editing-\(profile.id.uuidString)"
            case let .nodes(profile): return "nodes-\(profile.id.uuidString)"
            case let .modules(profile): return "modules-\(profile.id.uuidString)"
            case let .subscription(profile): return "subscription-\(profile.id.uuidString)"
            }
        }
    }
}
