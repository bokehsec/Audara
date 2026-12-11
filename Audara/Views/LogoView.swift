//
//  LogoView.swift
//  Audara
//

import SwiftUI

struct LogoView: View {
    let colorScheme: ColorScheme
    var size: CGFloat = 128
    @State private var logoLoadFailed: Bool = false
    @State private var retryCount: Int = 0

    var body: some View {
        Group {
            if logoLoadFailed && retryCount > 2 {
                // Fallback when logo asset fails to load
                VStack {
                    Image(systemName: "headphones")
                        .font(.system(size: 48, weight: .light))
                        .foregroundColor(MartianTheme.textPrimary)
                    Text("AUDARA")
                        .font(.caption)
                        .fontWeight(.medium)
                        .tracking(2.0)
                        .foregroundColor(MartianTheme.textPrimary)
                }
                .frame(width: 96, height: 96)
                .onAppear {
                    #if DEBUG
                    print("🎨 Using fallback logo due to asset loading failure")
                    #endif
                }
            } else {
                Image("AudaraLogo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .onAppear {
                        #if DEBUG
                        print("🎨 Logo appearing - Color Scheme: \(colorScheme == .light ? "Light" : "Dark"), Retry: \(retryCount)")
                        #endif
                        logoLoadFailed = false
                    }
                    .onChange(of: colorScheme) { oldScheme, newScheme in
                        #if DEBUG
                        print("🎨 Color scheme changed: \(oldScheme == .light ? "Light" : "Dark") -> \(newScheme == .light ? "Light" : "Dark")")
                        #endif
                        logoLoadFailed = false
                        retryCount = 0
                    }
                    .onDisappear {
                        // If the image disappears immediately, it might indicate loading issues
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            if logoLoadFailed {
                                #if DEBUG
                                print("🎨 Logo loading may have failed - retry count: \(retryCount)")
                                #endif
                                retryCount += 1
                            }
                        }
                    }
                    .id("AudaraLogo-\(colorScheme == .light ? "light" : "dark")-\(retryCount)-\(Int(size))")
                    // Force refresh when color scheme changes by using unique ID
                    .animation(.easeInOut(duration: 0.3), value: colorScheme)
            }
        }
    }
}
