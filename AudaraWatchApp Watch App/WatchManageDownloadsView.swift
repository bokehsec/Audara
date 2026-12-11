import SwiftUI

struct WatchManageDownloadsView: View {
    var body: some View {
        List {
            NavigationLink(value: WatchRoute.iPhoneLibrary) {
                HStack(spacing: 8) {
                    Image(systemName: "iphone")
                        .font(.title3)
                    Text("iPhone Audiobooks")
                    Spacer()
                }
            }

            NavigationLink(value: WatchRoute.syncQueue) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3)
                    Text("Sync Queue")
                    Spacer()
                }
            }
        }
        .navigationTitle("Manage Downloads")
    }
}
