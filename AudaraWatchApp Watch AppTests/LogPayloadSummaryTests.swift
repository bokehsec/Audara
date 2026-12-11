import Testing
import Foundation
@testable import AudaraWatchApp_Watch_App

struct LogPayloadSummaryTests {
    @Test
    func largeValuesAreSummarisedNotPrinted() {
        let summary = Log.payloadSummary([
            "action": "libraryUpdate",
            "artwork": Data(count: 4096),
            "audiobooks": [["id": "a"], ["id": "b"]],
            "context": ["x": 1, "y": 2, "z": 3],
            "notes": String(repeating: "n", count: 200)
        ])
        #expect(summary == "{action=libraryUpdate, artwork=<4096 bytes>, audiobooks=[2 items], context={3 keys}, notes=<200 chars>}")
    }
}
