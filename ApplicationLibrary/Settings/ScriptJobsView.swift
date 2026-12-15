import Library
import SwiftUI

struct ScriptJobsView: View {
    @Environment(CommandClient.self) private var client
    var node: String? = nil
    @State private var jobs: [ScriptJobInfo]?
    @State private var loadError: String?
    @State private var refreshID = UUID()

    var body: some View {
        Form {
            if let node {
                LabeledContent("Node", value: node)
            }
            Section {
                if !client.isConnected {
                    Text("Connect to the VPN to run script jobs.")
                } else if let loadError {
                    Text(verbatim: loadError)
                        .textSelection(.enabled)
                } else if let jobs {
                    if jobs.isEmpty {
                        if node != nil {
                            Text("No enabled node scripts.").foregroundStyle(.secondary)
                        } else {
                            Text("No enabled script jobs in the active profile or modules.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(jobs) { job in
                        NavigationLink {
                            ScriptJobRunView(job: job, node: node)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: job.name)
                                if let cron = job.cron {
                                    Text(verbatim: cron)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            Section {
                ScriptNotificationPermissionRow()
            }
        }
        .proxyCatForm()
        .navigationTitle(node == nil ? Text("Script Jobs") : Text("Node Scripts"))
        .toolbar {
            Button {
                refreshID = UUID()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(!client.isConnected)
        }
        .onChange(of: client.isConnected) { refreshID = UUID() }
        .task(id: refreshID) {
            jobs = nil
            loadError = nil
            guard client.isConnected else { return }
            do {
                let available = try await client.listScriptJobs()
                if !Task.isCancelled {
                    jobs = node == nil ? available : available.filter { $0.kind == "generic" }
                }
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        }
    }
}

private struct ScriptJobRunView: View {
    let job: ScriptJobInfo
    let node: String?

    @Environment(CommandClient.self) private var client
    @State private var input = ""
    @State private var isRunning = false
    @State private var output: String?
    @State private var failure: String?

    var body: some View {
        Form {
            Section {
                if let node {
                    LabeledContent("Node", value: node)
                } else {
                    TextField("Script input (optional)", text: $input, axis: .vertical)
                        .lineLimit(1...8)
                        .autocorrectionDisabled()
                        .proxyCatUncapitalizedInput()
                        .accessibilityIdentifier("scriptJob.input")
                        .disabled(isRunning)
                }
                Button {
                    isRunning = true
                    output = nil
                    failure = nil
                    Task {
                        defer { isRunning = false }
                        do {
                            output = try await client.runScriptJob(job, input: node ?? input)
                        } catch {
                            failure = error.localizedDescription
                        }
                    }
                } label: {
                    if isRunning {
                        ProgressView()
                    } else {
                        Label("Run Script", systemImage: "play.fill")
                    }
                }
                .accessibilityIdentifier("scriptJob.run")
                .disabled(!client.isConnected || isRunning)
                if !client.isConnected {
                    Text("Connect to the VPN to run script jobs.")
                        .foregroundStyle(.secondary)
                }
            }
            if let failure {
                Section("Action failed") {
                    Text(verbatim: failure).textSelection(.enabled)
                }
            } else if let output {
                Section("Script Output") {
                    if output.isEmpty {
                        Text("Script completed without output.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: output)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .proxyCatForm()
        .navigationTitle(Text(verbatim: job.name))
    }
}
