import AppKit
import SwiftUI

struct SidebarView: View {
    @Environment(AppState.self) private var appState
    @Namespace private var glassNamespace

    var body: some View {
        VStack(spacing: 0) {
            header
            tabList
            if appState.isSyncing {
                syncStatusFooter
            }
        }
        .background(SidebarGlassBackground(cornerRadius: 20))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 10, y: 3)
        .padding(8)
        .frame(minWidth: 200)
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 4) {
            Text(T("ImmiCloud"))
                .font(.headline)
            if appState.config.isDryRun {
                Text(T("DRY RUN"))
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.orange, in: Capsule())
                    .help(T("Dry Run is active — syncs will simulate without uploading or writing to the ledger"))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    // MARK: - Tabs

    private var tabList: some View {
        ScrollView {
            // A GlassEffectContainer is what lets one row's glass melt into the next
            // while the selection moves — the official Liquid Glass behaviour.
            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 4) {
                    ForEach(SidebarTab.allCases) { tab in
                        SidebarRow(
                            tab: tab,
                            title: T(tab.rawValue),
                            tooltip: T(tooltipForTab(tab)),
                            badge: badge(for: tab),
                            isSelected: appState.selectedTab == tab
                        ) {
                            appState.selectedTab = tab
                        }
                        .glassEffectID(tab.rawValue, in: glassNamespace)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 10)      // keeps the first row's glass clear of the panel edge
                .padding(.bottom, 12)
            }
        }
        .scrollIndicators(.never)
    }

    // MARK: - Sync Footer

    private var syncStatusFooter: some View {
        VStack(spacing: 6) {
            Divider()
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(T(appState.syncProgress.phase.rawValue))
                        .font(.caption.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if appState.syncProgress.totalAssets > 0 {
                        Text("\(appState.syncProgress.processedAssets)/\(appState.syncProgress.totalAssets) — \(Int(appState.syncProgress.progressFraction * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .padding(.bottom, 8)
    }

    // MARK: - Badges

    private func badge(for tab: SidebarTab) -> Int {
        switch tab {
        case .history:
            return appState.ledgerStats.failedCount
        case .selectiveSync:
            return appState.selectedAssetCount
        case .conflicts:
            return appState.unresolvedConflictCount
        default:
            return 0
        }
    }

    // MARK: - Tooltips

    private func tooltipForTab(_ tab: SidebarTab) -> String {
        switch tab {
        case .dashboard:
            return "Overview of sync status and ledger statistics (Cmd+1)"
        case .sync:
            return "Start, monitor, and manage sync operations (Cmd+2)"
        case .selectiveSync:
            return "Manually select specific assets to sync"
        case .albums:
            return "Create and sync albums to your Immich server"
        case .history:
            return "View sync session history and ledger records (Cmd+3)"
        case .serverDiff:
            return "Compare local ledger with Immich server"
        case .conflicts:
            return "Review and resolve sync conflicts"
        case .preview:
            return "Scan and browse your Photos library assets (Cmd+4)"
        case .logs:
            return "View detailed log events for debugging (Cmd+5)"
        case .settings:
            return "Configure server, sync options, and preferences (Cmd+6)"
        }
    }
}

// MARK: - Row

/// One sidebar entry. The selected row carries tinted, interactive Liquid Glass;
/// the others stay quiet so the panel keeps a single point of focus.
private struct SidebarRow: View {
    let tab: SidebarTab
    let title: String
    let tooltip: String
    let badge: Int
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.icon)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if !isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(isHovering ? 0.07 : 0))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovering = hovering }
        }
        // A fixed blue rather than the system accent: the system accent here is
        // graphite, which made the glass read as plain grey.
        .glassEffect(
            isSelected
                ? .regular.tint(Color(red: 0.16, green: 0.47, blue: 0.96).opacity(0.75)).interactive()
                : .identity,
            in: .rect(cornerRadius: 10)
        )
        .glassEffectTransition(.materialize)
    }
}
