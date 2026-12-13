import SwiftUI

/// Interactive "Limit resets" row for providers with spendable reset credits
/// (Codex rate-limit reset credits today). The collapsed row matches the
/// extras styling — label left, "N available" right; tapping it expands an
/// earliest-first list of the unexpired credits, where only the earliest
/// carries a Use button. Use swaps the list for an inline confirm; a
/// confirmed claim spends one credit and the post-claim refresh drops the
/// count in place.
struct ResetsRowView: View {
    let resets: ResetCredits
    @Environment(AppState.self) private var appState

    /// The row's step in the use flow. `.confirm` mints a fresh idempotency
    /// key bound to the displayed credit ID so dismissing or collapsing a
    /// failed claim can never carry its key into a later confirmation. Only
    /// `.result`'s Try again button replays the same `(creditID, requestID)`
    /// pair after a transport failure.
    private enum Phase: Equatable {
        case list
        case confirm(creditID: String?, requestID: String)
        case claiming
        case result(message: String, retryCreditID: String?, retryRequestID: String?, retryable: Bool, isError: Bool)
    }

    @State private var expanded = false
    @State private var phase: Phase = .list

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if expanded {
                switch phase {
                case .list: list
                case .confirm(let creditID, let requestID):
                    confirm(creditID: creditID, requestID: requestID)
                case .claiming: claiming
                case .result(let message, let retryCreditID, let retryRequestID, let retryable, let isError):
                    result(message,
                           retryCreditID: retryCreditID,
                           retryRequestID: retryRequestID,
                           retryable: retryable,
                           isError: isError)
                }
            }
        }
        .onChange(of: resets.items) { _, newItems in
            guard case .confirm(let creditID, _) = phase else { return }
            if let creditID, resets.detailsLoaded, !newItems.contains(where: { $0.id == creditID }) {
                phase = .list
            }
        }
        .onChange(of: appState.isAutoClaimingCodexReset) { _, isAutoClaiming in
            guard isAutoClaiming, case .confirm = phase else { return }
            phase = .list
        }
    }

    // MARK: - Header

    private var header: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                expanded.toggle()
                if !expanded { dismissToList() }
            }
        } label: {
            HStack {
                Text("Limit resets")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if appState.settings.codexAutoUseExpiringReset {
                    Text("Auto")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.blue.opacity(0.15), in: .capsule)
                        .foregroundStyle(.blue)
                }
                Spacer()
                Text("\(resets.count) available")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Credit list

    private var list: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            VStack(alignment: .leading, spacing: 4) {
                if resets.detailsLoaded && !resets.items.isEmpty {
                    ForEach(Array(resets.items.enumerated()), id: \.element.id) { index, item in
                        entry(dot: severityColor(item.expiry, now: context.date),
                              label: item.expiry.map(expiryLabel) ?? "No expiry",
                              detail: item.expiry.map { countdown($0, now: context.date) } ?? "",
                              showUse: index == 0,
                              creditID: item.id)
                    }
                } else if !resets.expiries.isEmpty {
                    // Partial detail list (e.g. missing or duplicate credit IDs):
                    // show expiries read-only without binding Use to a mismatched ID.
                    ForEach(Array(resets.expiries.enumerated()), id: \.offset) { _, expiry in
                        entry(dot: severityColor(expiry, now: context.date),
                              label: expiryLabel(expiry),
                              detail: countdown(expiry, now: context.date),
                              showUse: false,
                              creditID: nil)
                    }
                    Text("Refresh to use — credit IDs incomplete.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    // The detail list is best-effort; the claim re-fetches it,
                    // so Use still works when expiries never arrived.
                    entry(dot: severityColor(nil, now: context.date),
                          label: "Earliest credit",
                          detail: "expiry unknown",
                          showUse: true,
                          creditID: nil)
                }
                if appState.settings.codexAutoUseExpiringReset {
                    Text("Auto-use: \(appState.settings.codexAutoResetLeadTime.shortLabel) before expiry · \(appState.settings.codexAutoResetMinUsage.shortLabel) used")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
        }
    }

    private func entry(dot: Color, label: String, detail: String, showUse: Bool, creditID: String?) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dot)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption)
                .lineLimit(1)
            Spacer(minLength: 8)
            // Use stays on the earliest even when `applicable_available_count`
            // is 0 — the consume answer's nothing_to_reset is authoritative.
            if showUse {
                if appState.isAutoClaimingCodexReset {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Auto-using…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button("Use") {
                        phase = .confirm(creditID: creditID, requestID: UUID().uuidString)
                    }
                    .controlSize(.mini)
                }
            } else {
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Confirm / claim / result

    private func confirm(creditID: String?, requestID: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Use a limit reset?")
                .font(.caption.weight(.semibold))
            Text("Spends your earliest credit to reset Codex limits now. This can't be undone.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if resets.usableNow == 0 {
                Text("No window needs resetting yet — a reset may have no effect.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Use reset") { claim(creditID: creditID, requestID: requestID) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Cancel") { phase = .list }
                    .controlSize(.small)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 6))
    }

    private var claiming: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.mini)
            Text("Using reset…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func result(
        _ message: String,
        retryCreditID: String?,
        retryRequestID: String?,
        retryable: Bool,
        isError: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message)
                .font(.caption)
                .foregroundStyle(isError ? .red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if retryable, let retryRequestID {
                    Button("Try again") {
                        claim(creditID: retryCreditID, requestID: retryRequestID)
                    }
                    .controlSize(.small)
                }
                Button("Dismiss") { dismissToList() }
                    .controlSize(.small)
            }
        }
    }

    private func dismissToList() {
        if case .result(_, _, let abandonedRequestID?, _, _) = phase {
            Task {
                await CodexResetClaimService.shared.clearPendingClaim(redeemRequestID: abandonedRequestID)
            }
        }
        phase = .list
    }

    private func claim(creditID: String?, requestID: String) {
        phase = .claiming
        Task {
            let outcome = await appState.claimCodexReset(creditID: creditID, redeemRequestID: requestID)
            switch outcome {
            case .success:
                phase = .result(message: "Reset claimed — limits refreshing.", retryCreditID: nil, retryRequestID: nil, retryable: false, isError: false)
            case .nothingToReset:
                phase = .result(message: "Nothing to reset yet — the current limits are still running.", retryCreditID: nil, retryRequestID: nil, retryable: false, isError: false)
            case .noCredit:
                phase = .result(message: "That reset is no longer available.", retryCreditID: nil, retryRequestID: nil, retryable: false, isError: true)
            case .authExpired:
                phase = .result(message: "Codex sign-in expired — re-run codex login.", retryCreditID: nil, retryRequestID: nil, retryable: false, isError: true)
            case .cancelled:
                phase = .list
            case .failed(let message):
                phase = .result(message: message, retryCreditID: creditID, retryRequestID: requestID, retryable: true, isError: true)
            }
        }
    }

    // MARK: - Formatting

    /// "tomorrow at 9:00 PM", "Sunday at 9:00 PM", "Nov 28 at 12:00 AM".
    private func expiryLabel(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "today at \(time)" }
        if calendar.isDateInTomorrow(date) { return "tomorrow at \(time)" }
        if date.timeIntervalSinceNow < 7 * 86_400 {
            return "\(date.formatted(.dateTime.weekday(.wide))) at \(time)"
        }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }

    private func countdown(_ date: Date, now: Date) -> String {
        let interval = date.timeIntervalSince(now)
        return interval <= 0 ? "expired" : RelativeReset.durationString(interval)
    }

    /// Expiry-warning dot colors: red under 48 h, orange under 7 d,
    /// mana blue otherwise. nil expiry (detail list missing) is neutral.
    private func severityColor(_ expiry: Date?, now: Date) -> Color {
        guard let expiry else { return .secondary }
        let remaining = expiry.timeIntervalSince(now)
        if remaining < 48 * 3600 { return .red }
        if remaining < 7 * 86_400 { return .orange }
        return Color(red: 0.25, green: 0.55, blue: 1.0)
    }
}
