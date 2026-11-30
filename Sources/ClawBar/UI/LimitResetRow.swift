import SwiftUI

struct LimitResetRow: View {
    let offers: [LimitResetOffer]?
    let now: Date
    var lastCheckedAt: Date? = nil
    @State private var isExpanded = false

    var body: some View {
        Group {
            if let offers {
                inventory(offers.filter { $0.isAvailable(at: now) })
            } else {
                usageLink("Offer details unavailable · Open Claude Usage")
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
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
                row(withLastCheck("No resets available")) {
                    Text(0, format: .number).monospacedDigit()
                }
            } else {
                let subtitle = withLastCheck(expiresNext.map { "Next expiry \(expiryText($0))" } ?? "No expiry")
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

    private func withLastCheck(_ subtitle: String) -> String {
        guard let lastCheckedAt else { return subtitle }
        return "\(subtitle) · Last checked \(resetDescription(lastCheckedAt, relativeTo: now))"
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
            Link("View in Claude Usage", destination: ClaudeCode.usagePage)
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
