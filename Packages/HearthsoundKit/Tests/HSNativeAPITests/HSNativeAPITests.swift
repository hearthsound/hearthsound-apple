// SPDX-License-Identifier: MPL-2.0
// HSNativeAPITests: verifies the normalized OpenAPI types decode a nullable
// Recently Played item with all properties present.
import Foundation
import Testing
import HSNativeAPI

@Test func decodesRecentList() throws {
    let json = """
    {"items":[{"kind":"playlist","playedAt":1,"album":null,
     "playlist":{"id":"pl_1","name":"Mix","songCount":2,"covers":[]}}]}
    """
    let list = try JSONDecoder().decode(
        Components.Schemas.RecentList.self,
        from: Data(json.utf8)
    )
    #expect(list.items[0].playlist?.name == "Mix")
    #expect(list.items[0].album == nil)
}
