import ObjectiveC
import Testing
@testable import SweepCore

/// A whole volume holds over 14 million folders; each 16 bytes here costs about 225 MB there.
@Test func dirNodeStaysAt192Bytes() {
    #expect(class_getInstanceSize(DirNode.self) <= 192)
}

@Test func deepTreesCountDepthPastTheStoredLimit() {
    // Parents are unowned: keep every node alive, and let them go from the top down.
    var chain = [DirNode(name: "/", parent: nil)]
    for i in 0..<70_000 { chain.append(DirNode(name: "\(i)", parent: chain[chain.count - 1])) }
    #expect(chain[65_534].depth == 65_534)
    #expect(chain[70_000].depth == 70_000)
}
