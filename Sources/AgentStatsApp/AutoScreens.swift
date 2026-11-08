#if canImport(UIKit) && !os(watchOS)
import UIKit

/// Opt-in screen views for UIKit apps (`Options.autoTrackScreens`): each view controller that appears is a
/// screen, named by its title or its class without "ViewController". Containers (navigation, tab, split,
/// page) and SwiftUI's hosting controllers are skipped: SwiftUI screens use `.trackScreen()`.
@MainActor
enum AutoScreens {
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        let cls: AnyClass = UIViewController.self
        guard let original = class_getInstanceMethod(cls, #selector(UIViewController.viewDidAppear(_:))),
              let swizzled = class_getInstanceMethod(cls, #selector(UIViewController.agentstats_viewDidAppear(_:))) else { return }
        method_exchangeImplementations(original, swizzled)
    }

    static func name(of controller: UIViewController) -> String? {
        if controller is UINavigationController || controller is UITabBarController || controller is UISplitViewController
            || controller is UIPageViewController || controller is UIAlertController { return nil }
        let type = String(describing: Swift.type(of: controller))
        if type.hasPrefix("UI") || type.hasPrefix("_") || type.contains("Hosting") || type.contains("SwiftUI") { return nil }
        if let title = controller.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        for suffix in ["ViewController", "Controller", "VC"] where type.hasSuffix(suffix) && type.count > suffix.count {
            return String(type.dropLast(suffix.count))
        }
        return type
    }
}

extension UIViewController {
    @objc func agentstats_viewDidAppear(_ animated: Bool) {
        agentstats_viewDidAppear(animated) // the original, after the exchange
        if let name = AutoScreens.name(of: self) { AgentStats.screen(name) }
    }
}
#endif
