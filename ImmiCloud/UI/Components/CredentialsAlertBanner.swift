import SwiftUI

/// Shown when the stored credentials cannot be opened on this Mac.
///
/// The wrapping key is derived from the hardware UUID, so a `credentials.enc` carried over from
/// another machine is undecryptable by design. Without this banner the app just logged
/// "Skipping scheduled sync — no valid credentials" every six hours and looked idle.
struct CredentialsAlertBanner: View {
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "key.slash.fill")
                .font(.subheadline)
            VStack(alignment: .leading, spacing: 2) {
                Text(T("Server credentials can't be read on this Mac"))
                    .font(.subheadline.bold())
                Text(T("The key is encrypted for the machine it was saved on. Enter the API key again in Settings to resume syncing."))
                    .font(.caption)
                    .opacity(0.9)
            }
            Spacer()
            Button(T("Open Settings"), action: openSettings)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.red.gradient, in: RoundedRectangle(cornerRadius: 10))
    }
}
