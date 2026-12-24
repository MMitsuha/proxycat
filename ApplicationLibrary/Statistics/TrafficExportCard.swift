import Library
import SwiftUI
import UniformTypeIdentifiers

struct TrafficExportCard: View {
    let analysis: TrafficAnalysis
    let daily: [DailyUsageEntry]
    @Environment(ProfileStore.self) private var profiles
    @State private var includeDomains = false
    @State private var document: TrafficCSV?
    @State private var showExporter = false
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if analysis.domainsEnabled {
                Toggle("Include Domains in CSV", isOn: $includeDomains)
                    .accessibilityIdentifier("statistics.csv.domains")
                Divider()
            }
            Button {
                let names = profiles.profiles.reduce(into: [String: String]()) { result, profile in
                    result[profile.id.uuidString] = profile.name
                }
                document = TrafficCSV(analysis: analysis, daily: daily, names: names, includeDomains: includeDomains)
                showExporter = true
            } label: {
                Label("Export CSV", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .disabled(daily.isEmpty && analysis.isEmpty)
            .accessibilityIdentifier("statistics.export")
            Text("Exports daily totals, hourly usage and breakdowns for the selected dates.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .proxyCatCard()
        .fileExporter(
            isPresented: $showExporter, document: document, contentType: .commaSeparatedText,
            defaultFilename: "ProxyCat-Traffic"
        ) { result in
            if case let .failure(error) = result { exportError = error.localizedDescription }
        }
        .onChange(of: showExporter) { _, visible in
            if !visible { document = nil; includeDomains = false }
        }
        .onChange(of: analysis.domainsEnabled) { includeDomains = false }
        .errorAlert($exportError)
    }
}

/// Let the document writer do the CSV formatting off the main actor. No
/// temporary report with sensitive names is left behind in the app group.
private struct TrafficCSV: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    let contents: @Sendable () -> Data

    init(analysis: TrafficAnalysis, daily: [DailyUsageEntry], names: [String: String], includeDomains: Bool) {
        contents = { analysis.csv(daily: daily, profileNames: names, includeDomains: includeDomains) }
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        contents = { data }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: contents())
    }
}
