import AppKit
import Testing

@testable import CoreEQ

extension SnapshotTests {
    /// What the menu's drawn rows offer VoiceOver, which sees neither the dot
    /// nor the chevron.
    @MainActor
    @Suite
    struct MenuRowTests {
        @Test func voiceOverCanPressTheRow() {
            var presses = 0
            let row = MenuRowView(title: "Rock", height: 34) { presses += 1 }
            #expect(row.accessibilityPerformPress())
            #expect(presses == 1)
        }

        /// Counted rather than read, so it holds in every language.
        @Test func voiceOverHearsTheDotAndTheList() {
            func parts(_ row: MenuRowView) -> Int {
                (row.accessibilityValue() as? String)?.components(separatedBy: ", ").count ?? 0
            }
            let row = MenuRowView(
                title: "Rock", height: 34, accessory: .disclosure(expanded: false)
            ) {}
            #expect(parts(row) == 1)
            row.setMarker(true)
            #expect(parts(row) == 2)
            row.setMarker(false)
            #expect(parts(row) == 1)
            #expect(parts(MenuRowView(title: "Rock", height: 34) {}) == 0)
        }
    }
}
