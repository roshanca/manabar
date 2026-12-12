import AppKit
import SwiftUI

/// Root popover: one section per enabled provider, divided by rules, plus a
/// bottom action bar.
struct PopoverView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var backgroundOpacity: Double {
        (reduceTransparency || colorSchemeContrast == .increased) ? 1.0 : 0.78
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("ManaBar")
                    .font(.title3.bold())
                Spacer()
                if appState.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else if let lastRefresh = appState.lastRefresh {
                    Text("updated \(RelativeReset.ageString(lastRefresh))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            let providers = ProviderID.allCases.filter { appState.settings.enabledProviders.contains($0) }
            if providers.isEmpty {
                Text("No providers enabled — open Settings to pick some.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                    if index > 0 {
                        Divider()
                            .padding(.vertical, 2)
                    }
                    ProviderSectionView(providerID: provider)
                }
            }

            Divider()

            HStack(spacing: 12) {
                Button {
                    Task { await appState.refresh(trigger: .manual) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(appState.isRefreshing)

                Spacer()

                Button {
                    openSettings()
                    NSApp.activate()
                } label: {
                    Label("Settings", systemImage: "gear")
                }

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Label("Quit", systemImage: "power")
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(14)
        .frame(width: 360)
        .background(Color(.windowBackgroundColor).opacity(backgroundOpacity).ignoresSafeArea())
        .onAppear {
            // Opening the popover always fetches fresh data.
            Task { await appState.refresh() }
        }
    }
}
