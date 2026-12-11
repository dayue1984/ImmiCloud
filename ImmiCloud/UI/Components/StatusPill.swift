import SwiftUI

struct StatusPill: View {
    let status: AssetStatus

    var body: some View {
        Text(label)
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color, in: Capsule())
            .help(statusDescription)
    }

    private var statusDescription: String {
        switch status {
        case .new: return T("New — discovered in Photos but not yet processed")
        case .uploaded: return T("Uploaded — successfully sent to Immich and recorded in ledger")
        case .blocked: return T("Blocked — duplicate content fingerprint found under a different ID")
        case .ignored: return T("Ignored — excluded by filter rules")
        case .failed: return T("Failed — upload encountered an error, will retry on next sync")
        }
    }

    private var label: String {
        switch status {
        case .new: return T("New")
        case .uploaded: return T("Uploaded")
        case .blocked: return T("Blocked")
        case .ignored: return T("Skipped")
        case .failed: return T("Error")
        }
    }

    private var color: Color {
        switch status {
        case .new: return .blue
        case .uploaded: return .green
        case .blocked: return .orange
        case .ignored: return .gray
        case .failed: return .red
        }
    }
}
