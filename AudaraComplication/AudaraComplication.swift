import WidgetKit
import SwiftUI

// MARK: - Timeline Entry

struct AudaraEntry: TimelineEntry {
    let date: Date
}

// MARK: - Timeline Provider

struct AudaraProvider: TimelineProvider {
    func placeholder(in context: Context) -> AudaraEntry {
        AudaraEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (AudaraEntry) -> Void) {
        completion(AudaraEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AudaraEntry>) -> Void) {
        completion(Timeline(entries: [AudaraEntry(date: Date())], policy: .never))
    }
}

// MARK: - Complication View

struct AudaraComplicationView: View {
    var entry: AudaraEntry
    @Environment(\.widgetRenderingMode) private var widgetRenderingMode

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            if widgetRenderingMode == .accented {
                Image(systemName: "headphones")
                    .font(.system(size: 28, weight: .semibold))
                    .widgetAccentable()
            } else {
                Image("AudaraIcon")
                    .resizable()
                    .scaledToFit()
                    .clipShape(Circle())
            }
        }
    }
}

// MARK: - Widget

struct AudaraComplication: Widget {
    let kind: String = "AudaraComplication"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AudaraProvider()) { entry in
            AudaraComplicationView(entry: entry)
                .containerBackground(.clear, for: .widget)
                .widgetURL(URL(string: "audara://open"))
        }
        .configurationDisplayName("Audara")
        .description("Open Audara audiobook player.")
        .supportedFamilies([.accessoryCircular])
    }
}

// MARK: - Bundle Entry Point

@main
struct AudaraComplicationBundle: WidgetBundle {
    var body: some Widget {
        AudaraComplication()
    }
}
