import Library
import SwiftUI

struct ModuleDebugView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var modules: [MitmModule]
    @State private var selected: UUID?
    @State private var scratch = ModuleDebugSample.exampleModule()
    @State private var sample = ModuleDebugSample()
    @State private var running = false
    @State private var result: ModuleDebugResult?
    @State private var error: String?

    init(modules: [MitmModule], initialID: UUID?) {
        _modules = State(initialValue: modules)
        _selected = State(initialValue: initialID)
    }

    private var module: MitmModule {
        modules.first { $0.id == selected } ?? scratch
    }

    var body: some View {
        Form {
            moduleSection
            Section("HTTP Request") {
                Picker("Method", selection: $sample.method) {
                    ForEach(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"], id: \.self) { method in
                        Text(verbatim: method).tag(method)
                    }
                }
                .accessibilityIdentifier("moduleDebug.method")
                TextField("URL", text: $sample.url, axis: .vertical)
                    .lineLimit(1...4)
                    .accessibilityIdentifier("moduleDebug.url")
                    #if os(iOS)
                    .keyboardType(.URL)
                    #endif
                TextField("Test URL regex (optional)", text: $sample.pattern, axis: .vertical)
                    .font(.callout.monospaced())
                    .lineLimit(1...4)
                    .accessibilityIdentifier("moduleDebug.pattern")
                editor("Headers", text: $sample.requestHeaders, id: "requestHeaders")
                editor("Request Body", text: $sample.requestBody, id: "requestBody")
            }
            Section {
                LabeledContent("Status") {
                    TextField("Status", text: $sample.status)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("moduleDebug.status")
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
                editor("Headers", text: $sample.responseHeaders, id: "responseHeaders")
                editor("Response Body", text: $sample.responseBody, id: "responseBody")
            } header: {
                Text("HTTP Response")
            } footer: {
                Text("Enter one header per line. Each text body can be up to 128 KiB.")
            }
            Section {
                Button("Reset Sample") { sample = ModuleDebugSample() }
            }
        }
        .disabled(running)
        .proxyCatForm()
        .autocorrectionDisabled()
        .proxyCatUncapitalizedInput()
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .navigationTitle("Module Debug Workbench")
        .proxyCatInlineTitle()
        .toolbar {
            ToolbarItem(placement: .proxyCatLeading) { Button("Close") { dismiss() } }
            ToolbarItem(placement: .proxyCatTrailing) {
                if running {
                    ProgressView().controlSize(.small)
                } else {
                    Button { running = true } label: {
                        Label("Run Test", systemImage: "play.fill")
                    }
                    .disabled(sample.url.isEmpty || module.source.isEmpty)
                    .accessibilityIdentifier("moduleDebug.run")
                }
            }
        }
        .navigationDestination(isPresented: Binding(
            get: { result != nil }, set: { if !$0 { result = nil } }
        )) {
            if let result { ModuleDebugResultsView(result: result) }
        }
        .onChange(of: selected) { sample.values.removeAll() }
        .task(id: running) {
            guard running else { return }
            defer { running = false }
            let input = sample, source = module
            do {
                let report = try await Task.detached(priority: .userInitiated) { try input.run(source) }.value
                if !Task.isCancelled { result = report }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .errorAlert($error)
    }

    private var moduleSection: some View {
        Section {
            Picker("Module", selection: $selected) {
                Text("Example or Pasted Module").tag(nil as UUID?)
                ForEach(modules) { item in
                    Text(verbatim: item.name).tag(Optional(item.id))
                }
            }
            .accessibilityIdentifier("moduleDebug.module")
            if selected == nil {
                DisclosureGroup("Source") {
                    TextEditor(text: $scratch.source)
                        .font(.callout.monospaced())
                        .frame(minHeight: 200)
                        .accessibilityLabel("Source")
                        .accessibilityIdentifier("moduleDebug.source")
                    Button("Restore Example") { scratch = ModuleDebugSample.exampleModule() }
                }
            } else if !module.parameters.isEmpty {
                DisclosureGroup("Module Parameters") {
                    ForEach(module.parameters) { parameter in parameterField(parameter) }
                    Text("Tests start with module defaults. Overrides last only for this session.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("Use synthetic samples without secrets. Network access, storage, notifications and proxy controls are disabled. Nothing is saved.")
        }
    }

    private func parameterField(_ parameter: ModuleParameter) -> some View {
        let binding = Binding(
            get: { sample.values[parameter.key] ?? parameter.defaultValue },
            set: { sample.values[parameter.key] = $0 }
        )
        let title = parameter.title.isEmpty ? parameter.key : parameter.title
        return Group {
            if parameter.kind == "toggle" {
                Toggle(title, isOn: Binding(
                    get: { binding.wrappedValue == "true" },
                    set: { binding.wrappedValue = $0 ? "true" : "false" }
                ))
            } else if parameter.kind == "choice" && !parameter.choices.isEmpty {
                Picker(title, selection: binding) {
                    ForEach(parameter.choices, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            } else {
                LabeledContent(title) {
                    TextField(title, text: binding).labelsHidden()
                }
            }
        }
        .accessibilityIdentifier("moduleDebug.parameter.\(parameter.key)")
    }

    private func editor(_ title: LocalizedStringKey, text: Binding<String>, id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.callout.monospaced())
                .frame(minHeight: 72, idealHeight: 90)
                .accessibilityLabel(Text(title))
                .accessibilityIdentifier("moduleDebug.\(id)")
        }
    }
}
