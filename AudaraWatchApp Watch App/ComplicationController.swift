import ClockKit
import SwiftUI
import WatchKit

class ComplicationController: NSObject, CLKComplicationDataSource {
    private enum PlaybackStateKey {
        static let isPlaying = "watch_complication_is_playing"
        static let progress = "watch_complication_progress"
        static let title = "watch_complication_title"
    }
    
    private struct PlaybackState {
        let isPlaying: Bool
        let progress: Double
        let title: String
    }

    private static var lastReloadDate: Date = .distantPast
    private static var lastIsPlaying: Bool?
    private static var lastTitle: String?
    private static let minReloadInterval: TimeInterval = 60
    
    // MARK: - Complication Configuration

    func getComplicationDescriptors(handler: @escaping ([CLKComplicationDescriptor]) -> Void) {
        let descriptors = [
            CLKComplicationDescriptor(
                identifier: "audara_player",
                displayName: "Audara Player",
                supportedFamilies: [
                    .modularSmall,
                    .utilitarianSmall,
                    .circularSmall
                ]
            )
        ]
        
        handler(descriptors)
    }
    
    func handleSharedComplicationDescriptors(_ complicationDescriptors: [CLKComplicationDescriptor]) {
        // Do any necessary work to support these newly shared complication descriptors
    }

    // MARK: - Timeline Configuration
    
    func getTimelineEndDate(for complication: CLKComplication, withHandler handler: @escaping (Date?) -> Void) {
        handler(Date().addingTimeInterval(60 * 60)) // 1 hour from now
    }
    
    func getPrivacyBehavior(for complication: CLKComplication, withHandler handler: @escaping (CLKComplicationPrivacyBehavior) -> Void) {
        // Call the handler with your desired behavior when the device is locked
        handler(.showOnLockScreen)
    }

    // MARK: - Timeline Population
    
    func getCurrentTimelineEntry(for complication: CLKComplication, withHandler handler: @escaping (CLKComplicationTimelineEntry?) -> Void) {
        // Call the handler with the current timeline entry
        let entry = createTimelineEntry(for: complication, date: Date())
        handler(entry)
    }
    
    func getTimelineEntries(for complication: CLKComplication, after date: Date, limit: Int, withHandler handler: @escaping ([CLKComplicationTimelineEntry]?) -> Void) {
        // Call the handler with the timeline entries after the given date
        let entries = createTimelineEntries(for: complication, after: date, limit: limit)
        handler(entries)
    }

    // MARK: - Sample Templates
    
    func getLocalizableSampleTemplate(for complication: CLKComplication, withHandler handler: @escaping (CLKComplicationTemplate?) -> Void) {
        // This method will be called once per supported complication, and the results will be cached
        let template = createSampleTemplate(for: complication)
        handler(template)
    }
    
    // MARK: - Helper Methods
    
    private func createTimelineEntry(for complication: CLKComplication, date: Date) -> CLKComplicationTimelineEntry? {
        guard let template = createTemplate(for: complication) else { return nil }
        return CLKComplicationTimelineEntry(date: date, complicationTemplate: template)
    }
    
    private func createTimelineEntries(for complication: CLKComplication, after date: Date, limit: Int) -> [CLKComplicationTimelineEntry] {
        var entries: [CLKComplicationTimelineEntry] = []
        
        // Create entries for the next few hours (simple example)
        for i in 1...min(limit, 12) {
            let entryDate = date.addingTimeInterval(TimeInterval(i * 3600)) // Every hour
            if let entry = createTimelineEntry(for: complication, date: entryDate) {
                entries.append(entry)
            }
        }
        
        return entries
    }
    
    private func createSampleTemplate(for complication: CLKComplication) -> CLKComplicationTemplate? {
        // Use current playback state title (defaults to "Audara" if none set)
        return createTemplate(for: complication, isPlaying: true, progress: 0.5)
    }
    
    private func createTemplate(for complication: CLKComplication, isPlaying: Bool? = nil, title: String? = nil, progress: Double? = nil) -> CLKComplicationTemplate? {
        let state = currentPlaybackState()
        let currentlyPlaying = isPlaying ?? state.isPlaying
        let playbackProgress = max(0.0, min(1.0, progress ?? state.progress))
        
        switch complication.family {
        case .modularSmall:
            return createModularSmallTemplate(isPlaying: currentlyPlaying, progress: playbackProgress)
            
        case .utilitarianSmall:
            return createUtilitarianSmallTemplate(isPlaying: currentlyPlaying)
            
        case .circularSmall:
            return createCircularSmallTemplate(isPlaying: currentlyPlaying, progress: playbackProgress)

        case .modularLarge,
             .utilitarianLarge,
             .extraLarge,
             .graphicCorner,
             .graphicCircular,
             .graphicBezel,
             .graphicRectangular,
             .graphicExtraLarge:
            return nil
            
        @unknown default:
            return nil
        }
    }
    
    // MARK: - Template Creation Methods
    
    private func createModularSmallTemplate(isPlaying: Bool, progress: Double) -> CLKComplicationTemplateModularSmallSimpleImage {
        let imageName = isPlaying ? "play.fill" : "pause.fill"
        let template = CLKComplicationTemplateModularSmallSimpleImage(
            imageProvider: CLKImageProvider(onePieceImage: createSystemImage(named: imageName))
        )
        template.tintColor = color(forProgress: progress)
        return template
    }
    
    private func createUtilitarianSmallTemplate(isPlaying: Bool) -> CLKComplicationTemplateUtilitarianSmallSquare {
        let imageName = isPlaying ? "play.fill" : "pause.fill"
        return CLKComplicationTemplateUtilitarianSmallSquare(
            imageProvider: CLKImageProvider(onePieceImage: createSystemImage(named: imageName))
        )
    }
    
    private func createCircularSmallTemplate(isPlaying: Bool, progress: Double) -> CLKComplicationTemplateCircularSmallSimpleImage {
        let imageName = isPlaying ? "play.fill" : "pause.fill"
        let template = CLKComplicationTemplateCircularSmallSimpleImage(
            imageProvider: CLKImageProvider(onePieceImage: createSystemImage(named: imageName))
        )
        template.tintColor = color(forProgress: progress)
        return template
    }
    
    private func createSystemImage(named name: String) -> UIImage {
        return UIImage(systemName: name) ?? UIImage()
    }

    private func currentPlaybackState() -> PlaybackState {
        let defaults = UserDefaults.standard
        let isPlaying = defaults.object(forKey: PlaybackStateKey.isPlaying) as? Bool ?? false
        let progress = defaults.object(forKey: PlaybackStateKey.progress) as? Double ?? 0.0
        let title = defaults.string(forKey: PlaybackStateKey.title) ?? "Audara"
        return PlaybackState(isPlaying: isPlaying, progress: progress, title: title)
    }

    private func color(forProgress progress: Double) -> UIColor {
        if progress >= 0.99 { return .green }
        return currentAccentUIColor()
    }

    private func currentAccentUIColor(defaults: UserDefaults = .standard) -> UIColor {
        if let stored = defaults.string(forKey: AppPreferenceKey.accentColor),
           let option = AccentColorOption(rawValue: stored) {
            return option.uiColor
        }
        return AccentColorOption.default.uiColor
    }

    static func updatePlaybackState(isPlaying: Bool, progress: Double, title: String?) {
        let defaults = UserDefaults.standard
        defaults.set(isPlaying, forKey: PlaybackStateKey.isPlaying)
        defaults.set(max(0.0, min(1.0, progress)), forKey: PlaybackStateKey.progress)
        let normalizedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedTitle, !normalizedTitle.isEmpty {
            defaults.set(normalizedTitle, forKey: PlaybackStateKey.title)
        }

        let now = Date()
        let playbackChanged = (lastIsPlaying != isPlaying)
        let titleChanged = (normalizedTitle?.isEmpty == false) && (lastTitle != normalizedTitle)
        let intervalElapsed = now.timeIntervalSince(lastReloadDate) >= minReloadInterval
        guard playbackChanged || titleChanged || intervalElapsed else { return }

        lastIsPlaying = isPlaying
        if let normalizedTitle, !normalizedTitle.isEmpty {
            lastTitle = normalizedTitle
        }
        lastReloadDate = now
        reloadAllComplications()
    }

    static func clearPlaybackState() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: PlaybackStateKey.isPlaying)
        defaults.removeObject(forKey: PlaybackStateKey.progress)
        defaults.removeObject(forKey: PlaybackStateKey.title)
        lastIsPlaying = nil
        lastTitle = nil
        lastReloadDate = Date()
        reloadAllComplications()
    }

    static func reloadAllComplications() {
        let server = CLKComplicationServer.sharedInstance()
        guard let complications = server.activeComplications else { return }
        for complication in complications {
            server.reloadTimeline(for: complication)
        }
    }
}
