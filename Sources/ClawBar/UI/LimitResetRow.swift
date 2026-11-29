import SwiftUI

struct LimitResetRow: View {
    @ObservedObject var connection: LimitResetConnection
    let now: Date
    let openSettings: () -> Void
    @State private var isExpanded: Bool

    init(connection: LimitResetConnection, now: Date, openSettings: @escaping () -> Void,
         startsExpanded: Bool = false) {
        self.connection = connection
        self.now = now
        self.openSettings = openSettings
        _isExpanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        Group {
            if connection.isEnabled {
                switch connection.status {
                case .idle:
                    checkButton("Check for offers from Claude Code")
                case .checking:
                    row("Checking Claude Code…") {
                        ProgressView().controlSize(.small)
                    }
                case .loaded(let offers):
                    inventory(offers.filter { $0.isAvailable(at: now) })
                case .failed(let message):
                    checkButton(message)
                }
            } else if CurrentBuild.isDevelopment {
                Button(action: openSettings) {
                    row("Enable reset offers in Settings") {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens ClawBar Settings to connect to Claude Code.")
            } else {
                usageLink("Check availability and expiry in Claude")
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
    }

    private func checkButton(_ subtitle: String) -> some View {
        Button(action: { connection.refresh() }) {
            row(subtitle) {
                Image(systemName: "arrow.clockwise")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Check reset offers from Claude Code.")
    }

    private func usageLink(_ subtitle: String) -> some View {
        Link(destination: ClaudeCode.usagePage) {
            row(subtitle) {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Claude Usage.")
    }

    private func inventory(_ offers: [LimitResetOffer]) -> some View {
        let count = offers.reduce(0) { $0 + $1.remaining }
        let expiresNext = offers.compactMap(\.expiresAt).min()
        return VStack(alignment: .leading, spacing: 0) {
            if count == 0 {
                Button(action: { connection.refresh() }) {
                    row("No resets available") {
                        Text(0, format: .number).monospacedDigit()
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Check reset offers from Claude Code.")
            } else {
                let subtitle = expiresNext.map { "Next expiry \(expiryText($0))" } ?? "No expiry"
                Button {
                    isExpanded.toggle()
                } label: {
                    row(subtitle, hasOffers: true) {
                        Text(count, format: .number).monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Limit resets, \(count) available")
                .accessibilityValue(subtitle)
                .accessibilityHint(isExpanded ? "Hide expiry details" : "Show expiry details")
                .help("Offers from your signed-in Claude Code account.")
                if isExpanded {
                    details(offers)
                }
            }
        }
        .onChange(of: count) { _, current in
            if current == 0 { isExpanded = false }
        }
    }

    private func row<Trailing: View>(
        _ subtitle: String, hasOffers: Bool = false, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.counterclockwise")
                .foregroundStyle(hasOffers ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Limit resets").fontWeight(.medium)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            trailing()
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func details(_ offers: [LimitResetOffer]) -> some View {
        let groups = Dictionary(grouping: offers, by: \.expiresAt)
        let dates = groups.keys.compactMap { $0 }.sorted()
        let undated = groups[nil]?.reduce(0) { $0 + $1.remaining } ?? 0
        let rows = VStack(alignment: .leading, spacing: 6) {
            ForEach(dates, id: \.self) { expiry in
                if expiry != dates.first { Divider() }
                expiryRow(expiryText(expiry), count: groups[expiry, default: []].reduce(0) { $0 + $1.remaining })
            }
            if undated > 0 {
                if !dates.isEmpty { Divider() }
                expiryRow("No expiry", count: undated)
            }
        }
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .vertical) {
                rows.fixedSize(horizontal: false, vertical: true)
                ScrollView { rows }
            }
            .frame(maxHeight: 125)
            .padding(8)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Link("View in Claude Usage", destination: ClaudeCode.usagePage)
                Spacer()
                Button("Check Now") { connection.refresh() }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .font(.system(size: 10))
        }
        .padding(.leading, 20)
        .padding(.bottom, 10)
    }

    private func expiryRow(_ label: String, count: Int) -> some View {
        HStack {
            Text(label)
            Spacer(minLength: 8)
            Text(count, format: .number).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func expiryText(_ date: Date) -> String {
        let day = date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        return "\(day) · \(clockTime(date))"
    }
}
