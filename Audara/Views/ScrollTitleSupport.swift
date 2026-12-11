import SwiftUI

enum ScrollTitleHeaderLayout {
    static let titleBottomSpacing: CGFloat = 16
    static let firstSectionTopSpacing: CGFloat = 18
    static let sectionBottomSpacing: CGFloat = 22
}


struct ScrollTitleSectionBackground: View {
    var body: some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(MartianTheme.background.opacity(0.001))

            LinearGradient(
                // Solid behind the title so rows scrolling underneath never show through it;
                // only the strip below the title fades out.
                stops: [
                    .init(color: MartianTheme.background, location: 0),
                    .init(color: MartianTheme.background, location: 0.78),
                    .init(color: MartianTheme.background.opacity(0), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

