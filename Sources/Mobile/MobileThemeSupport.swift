import SwiftUI

extension ContentShapeKinds {
    /// The shared desktop controls shape their keyboard focus ring. A phone has none, so the shape goes to
    /// the pointer hover effect of an iPad and the shared files stay as the parent writes them.
    static let focusEffect: ContentShapeKinds = .hoverEffect
}
