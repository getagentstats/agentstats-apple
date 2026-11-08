#if canImport(SwiftUI)
import SwiftUI

extension View {
    /// Record a screen view each time this view appears.
    ///
    /// ```swift
    /// NavigationStack {
    ///     HomeView().trackScreen("Home")
    /// }
    /// ```
    public func trackScreen(_ name: String, _ props: [String: PropValue]? = nil) -> some View {
        onAppear { AgentStats.screen(name, props) }
    }
}
#endif
