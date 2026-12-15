import Library
import SwiftUI
import UniformTypeIdentifiers

public struct ProfileListView: View {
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
    @State private var showMerge = false

    public init() {}

    /// Selected profiles in catalog order — the order the merge uses to
    /// decide which occurrence of a duplicated name wins.
    private var selectedProfiles: [Profile] {
        profileStore.profiles.filter { selection.contains($0.id) }
    }

    public var body: some View {
        List {
            if !isSelecting {
                Section {
                    NavigationLink {
                        ModuleListView()
                    } label: {
                        HStack(spacing: 12) {
                            ProxyCatIconTile(systemImage: "puzzlepiece.extension", tint: .teal)
                            Text("Modules")
                            Spacer()
                            let modules = ModuleStore.shared.modules
                            if !modules.isEmpty {
                                Text(verbatim: "\(modules.filter(\.enabled).count) / \(modules.count)")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("profiles.modules")
                }
            }
            if showProfileTips, let currentTip {
                Section {
                    ProfileTipRow(tip: currentTip)
                        #if os(macOS)
                        .padding(.vertical, 12)
                        #else
                        .listRowInsets(EdgeInsets(
                            top: 12,
                            leading: ProxyCatUI.cardPadding,
                            bottom: 12,
                            trailing: ProxyCatUI.cardPadding
                        ))
                        #endif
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
            }
            ForEach(profileStore.profiles) { profile in
                if isSelecting {
                    selectionRow(profile)
                } else {
                    #if os(macOS)
                    HStack(spacing: 10) {
                        Button {
                            activate(profile)
                        } label: {
                            profileRow(profile)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("profile.row.\(profile.id.uuidString)")
                        .accessibilityAddTraits(profileStore.activeProfileID == profile.id ? .isSelected : [])

                        Menu {
                            profileActions(profile)
                            automaticUpdateToggle(profile)
                            Divider()
                            deleteAction(profile)
                        } label: {
                            Label("Profile Actions", systemImage: "ellipsis.circle")
                                .labelStyle(.iconOnly)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Profile Actions")
                    }
                    .contextMenu {
                        profileActions(profile)
                        automaticUpdateToggle(profile)
                        Divider()
                        deleteAction(profile)
                    }
                    #else
                    profileRow(profile)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            activate(profile)
                        }
                        .accessibilityIdentifier("profile.row.\(profile.id.uuidString)")
                        .accessibilityAddTraits(profileStore.activeProfileID == profile.id ? .isSelected : [])
                        .contextMenu {
                            profileActions(profile)
                            automaticUpdateToggle(profile)
                            Divider()
                            deleteAction(profile)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            profileActions(profile)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            deleteAction(profile)
                        }
                    #endif
                }
            }
        }
        #if os(iOS)
        .listSectionSpacing(12)
        #endif
        .onAppear {
            currentTip = ProfileTip.all.randomElement()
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
                        showMerge = true
                    } label: {
                        Label("Merge", systemImage: "arrow.triangle.merge")
                    }
                    .disabled(selectedProfiles.count < 2)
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
        .sheet(isPresented: $showMerge) {
            NavigationStack {
                ProfileMergeView(profiles: selectedProfiles) {
                    exitSelection()
                }
            }
            #if os(macOS)
            .frame(minWidth: 640, idealWidth: 720, minHeight: 460, idealHeight: 530)
            #endif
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
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                Task {
                    do {
                        _ = try await profileStore.importYAML(from: url)
                        HapticFeedback.success.play()
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            case let .failure(error):
                actionError = error.localizedDescription
            }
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
                case let .mitm(profile):
                    MitmProfileConfigView(profile: profile)
                case .downloading:
                    ProfileDownloadView()
                }
            }
            #if os(macOS)
            .frame(minWidth: 640, idealWidth: 720, minHeight: 460, idealHeight: 530)
            #endif
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(url: item.url)
        }
        .alert(
            "Edit Remote Profile?",
            isPresented: Binding(
                get: { pendingRemoteEdit != nil },
                set: { if !$0 { pendingRemoteEdit = nil } }
            ),
            presenting: pendingRemoteEdit
        ) { sheet in
            Button("Cancel", role: .cancel) {}
            Button("Continue Editing") { presentedSheet = sheet }
        } message: { _ in
            Text("The next update will overwrite your local changes to this profile.")
        }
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
            openEditor(for: profile, using: EditorSheet.mitm)
        } label: {
            Label("MITM", systemImage: "shield.lefthalf.filled")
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

    /// Multi-select mode replaces tap-to-activate with tap-to-toggle so
    /// two or more profiles can be combined into a new one.
    @ViewBuilder
    private func selectionRow(_ profile: Profile) -> some View {
        Button {
            toggle(profile)
        } label: {
            HStack(spacing: 12) {
                selectionIcon(selected: selection.contains(profile.id))
                profileRow(profile)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("profile.row.\(profile.id.uuidString)")
        .accessibilityAddTraits(selection.contains(profile.id) ? .isSelected : [])
    }

    private func selectionIcon(selected: Bool) -> some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 20, weight: .light))
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .accessibilityHidden(true)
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
                try await profileStore.refreshRemote(profile)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func share(_ profile: Profile) {
        do {
            shareItem = try ProfileShareItem(profile)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// Re-downloads every profile that has a `remoteURL`. Errors from
    /// individual refreshes are collected so a single failure doesn't
    /// abort the rest — the user sees the first failure in the alert
    /// and can swipe-refresh again to retry.
    private func refreshAllRemote() async {
        let remotes = profileStore.profiles.filter { $0.remoteURL != nil }
        guard !remotes.isEmpty else { return }
        var firstError: String?
        for profile in remotes {
            do {
                try await profileStore.refreshRemote(profile)
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
        }
        if let firstError {
            actionError = firstError
        }
    }

    @ViewBuilder
    private func profileRow(_ profile: Profile) -> some View {
        let isActive = profileStore.activeProfileID == profile.id
        HStack(spacing: 12) {
            ProxyCatIconTile(
                systemImage: profile.remoteURL == nil ? "doc.text" : "cloud",
                tint: isActive ? .accentColor : .secondary
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).foregroundStyle(.primary)
                if let url = profile.remoteURL {
                    Text(url.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let date = profile.lastUpdated {
                    Text("Edited \(date.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private enum EditorSheet: Identifiable {
        case creating
        case downloading
        case editing(Profile)
        case nodes(Profile)
        case mitm(Profile)

        var id: String {
            switch self {
            case .creating: return "creating"
            case .downloading: return "downloading"
            case let .editing(profile): return "editing-\(profile.id.uuidString)"
            case let .nodes(profile): return "nodes-\(profile.id.uuidString)"
            case let .mitm(profile): return "mitm-\(profile.id.uuidString)"
            }
        }
    }
}
