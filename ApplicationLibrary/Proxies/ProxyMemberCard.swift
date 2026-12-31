import Library
import SwiftUI

struct ProxyMemberCard: View {
    let member: ProxyMember
    let order: ProxySortOrder
    let url: String
    let isSelected: Bool
    let isTesting: Bool
    let isChangingRouting: Bool
    let onSelect: (() -> Void)?
    let onTest: () -> Void
    let onQuality: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            controls
            if member.supportsQualityHistory {
                qualityButton
            }
        }
        .background(isSelected ? Color.accentColor.opacity(0.13) : ProxyCatUI.pageBackground, in: shape)
        .overlay { shape.strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : .primary.opacity(0.06)) }
        .contextMenu {
            if member.supportsQualityHistory {
                Button(action: onQuality) {
                    Label("Quality history", systemImage: "chart.xyaxis.line")
                }
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            if let onSelect {
                Button {
                    if !isSelected { HapticFeedback.selection.play() }
                    onSelect()
                } label: {
                    details
                }
                .buttonStyle(.plain)
                .disabled(isChangingRouting)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                details
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Button {
                HapticFeedback.impact.play()
                onTest()
            } label: {
                Group {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(member.delay.map { String(localized: "\($0) ms", bundle: .main) } ?? "—")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(delayTint)
                    }
                }
                .padding(.horizontal, 4)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isTesting)
            .accessibilityLabel(Text("Test latency"))
            .accessibilityValue(member.delay.map { Text("\($0) ms") } ?? Text("No latency measurement"))
        }
        .padding(.trailing, 4)
    }

    private var qualityButton: some View {
        Button(action: onQuality) {
            HStack(spacing: 5) {
                Image(systemName: "chart.xyaxis.line")
                if order == .jitterAscending, let summary = member.qualitySummary {
                    Text("Jitter")
                    Spacer(minLength: 0)
                    if let jitter = summary.jitter {
                        Text("\(jitter, format: .number.precision(.fractionLength(0...1))) ms")
                    } else {
                        Text(verbatim: "—")
                    }
                } else if let rate = member.qualitySummary?.availability {
                    Text("Availability")
                    Spacer(minLength: 0)
                    Text(rate, format: .percent.precision(.fractionLength(0...1)))
                } else {
                    Text("Quality history")
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                }
            }
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Quality history"))
        .accessibilityIdentifier("proxies.quality.\(member.name)")
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10) }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(member.name)
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            if let description = member.selectedLeaf ?? member.node?.type {
                Text(description)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.leading, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var delayTint: Color {
        guard let delay = member.delay else { return .secondary }
        let isHTTPS = url.lowercased().hasPrefix("https:")
        if delay >= (isHTTPS ? 1500 : 500) { return .red }
        if delay >= (isHTTPS ? 800 : 200) { return .orange }
        return .green
    }
}

struct ProxySearchField: View {
    @Binding var text: String
    let prompt: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .proxyCatUncapitalizedInput()
                .autocorrectionDisabled()
                .submitLabel(.search)
                .frame(minHeight: 44)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Clear search"))
            }
        }
        .font(.subheadline)
        .padding(.leading, 12)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct ProxyIconButton: View {
    let title: LocalizedStringKey
    let symbol: String
    var isBusy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol)
                }
            }
            .proxyIconStyle()
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityLabel(Text(title))
    }
}

extension View {
    func proxyIconStyle() -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .frame(width: 44, height: 44)
            .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
    }
}
