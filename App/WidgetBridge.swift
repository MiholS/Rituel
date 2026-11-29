import Foundation
import WidgetKit

/// Called from Objective-C (main.m) via NSClassFromString("RituelWidgetBridge").
@objc(RituelWidgetBridge)
final class RituelWidgetBridge: NSObject {
    @objc static func reload() {
        if #available(iOS 14.0, *) {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}
