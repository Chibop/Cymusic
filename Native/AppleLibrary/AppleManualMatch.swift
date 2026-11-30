import SwiftUI

@MainActor struct AppleManualMatch: View {
    let song: Song
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SearchScreen(appleOrigin: song, didChooseDownload: { dismiss() })
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}
