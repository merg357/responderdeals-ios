import UIKit
import Capacitor

/// Bridge view controller for ResponderDeals. Registers the app-local
/// ResponderDealsBridgePlugin plugin before the page loads.
class ViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(ResponderDealsBridgePlugin())
    }
}
