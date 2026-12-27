import Foundation
import UIKit
import WebKit
import Capacitor
import StoreKit

/// ResponderDealsBridgePlugin — iOS counterpart of the Android shell's
/// native surface for ResponderDeals: Discounts (the ResponderDeals.com
/// directory companion). A document-start user script defines the exact
/// JS-facing objects the shipped web core calls:
///   AndroidBridge { setSubScreen, openUrl, openStore, refreshData }
///   ReviewBridge  { requestReview }
/// (window.Android is aliased to AndroidBridge, as on Android.)
///
/// LIVE DIRECTORY DATA (the v1.0.1 contract, identical to the Android
/// shell): on page load and on AndroidBridge.refreshData(), the shell
/// fetches the site's current directory file
/// (https://responderdeals.com/listings.json) and hands the raw payload
/// base64-encoded to `window.__rdRemoteData(b64)`; any failure calls
/// `window.__rdRemoteError()`. The page validates the payload against
/// the directory schema and adopts it only if it is at least as
/// complete as the bundled snapshot — the bundled copy is the floor and
/// the app works fully offline on it. That fetch is the app's ONLY
/// network use: a read of one public file. Nothing about the user is
/// sent (no accounts, no analytics, no tracking; the User-Agent is the
/// app's own static identifier string, exactly as on Android).
///
/// openUrl opens provider / site URLs externally (UIApplication.open —
/// the iOS equivalent of the Android shell's ACTION_VIEW hand-off).
/// openStore maps the cross-promo sibling package names to their App
/// Store product pages (direct IDs where the sibling has an ASC record;
/// an App Store search for ScanOnce, which has none yet); our own
/// package maps to SKStoreReviewController, like the Android review
/// fallback. ReviewBridge.requestReview maps to
/// SKStoreReviewController, with completion pushed through
/// `window.__onReviewResult`, like the Android shell. Safe-area insets
/// are pushed through `window.__setInsets`, mirroring the Android
/// shell's CSS-var transport. There are NO in-app purchases, no
/// sign-in, and no paywall anywhere in this app: it is a free
/// site-companion.
@objc(ResponderDealsBridgePlugin)
public class ResponderDealsBridgePlugin: CAPPlugin, CAPBridgedPlugin {

    public let identifier = "ResponderDealsBridgePlugin"
    public let jsName = "ResponderDealsBridge"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "openStore", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openUrl", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "refreshData", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "reviewRequest", returnType: CAPPluginReturnPromise)
    ]

    private static let dataURL = "https://responderdeals.com/listings.json"

    /// Cross-promo sibling package -> App Store app ID (ASC census
    /// 2026-12-27). ScanOnce has no ASC record yet, so it falls through
    /// to the search fallback below.
    private static let siblingStoreIDs: [String: String] = [
        "com.mergifystudios.pocketrescue": "6845259961",
        "com.mergifystudios.kdpprinttoolkit": "6845267900",
        "com.mergifystudios.podprofitcalc": "6845268695",
        "com.mergifystudios.massagesoapnotes": "6845266262",
        "com.mergifystudios.mileageonce": "6845272031",
        "com.mergifystudios.shiftpaycheck": "6845265400"
    ]

    private static let shimJS = #"""
(function(){
  if (window.AndroidBridge) return;
  function plugin(){ return window.Capacitor && window.Capacitor.Plugins && window.Capacitor.Plugins.ResponderDealsBridge; }
  function callNative(name, opts){ var p = plugin(); if (p && p[name]) { try { var r = p[name](opts || {}); if (r && r.catch) r.catch(function(){}); } catch(e){} } }
  window.AndroidBridge = {
    setSubScreen: function(sub){ window.__rdSubScreen = sub; },
    openUrl: function(url){ callNative('openUrl', {url: url || ''}); },
    openStore: function(pkg){ callNative('openStore', {pkg: pkg || ''}); },
    refreshData: function(){ callNative('refreshData', {}); }
  };
  window.Android = window.AndroidBridge;
  window.ReviewBridge = {
    requestReview: function(){ callNative('reviewRequest', {}); }
  };
  // Launch fetch — the iOS equivalent of the Android shell's
  // onPageFinished fetch: once the page (and its inline core, which
  // defines __rdRemoteData) has fully loaded, ask native for the live
  // directory. The network round-trip itself covers any residual
  // timing gap; failures land in __rdRemoteError and keep the bundled
  // data, untouched.
  window.addEventListener('load', function(){ setTimeout(function(){ callNative('refreshData', {}); }, 50); });
  // Safe-area insets -> the page's __setInsets transport (Android parity).
  function probeInsets(){ try {
    var d = document.createElement('div');
    d.style.cssText = 'position:fixed;top:0;left:0;width:0;visibility:hidden;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)';
    (document.documentElement || document.body).appendChild(d);
    var cs = getComputedStyle(d);
    var t = parseFloat(cs.paddingTop) || 0, b = parseFloat(cs.paddingBottom) || 0;
    d.remove();
    if (window.__setInsets) window.__setInsets(Math.round(t), Math.round(b));
  } catch(e){} }
  document.addEventListener('DOMContentLoaded', function(){ probeInsets(); setTimeout(probeInsets, 600); });
  window.addEventListener('resize', probeInsets);
})();
"""#

    private var fetchInFlight = false
    private let fetchLock = NSLock()

    override public func load() {
        if let webView = bridge?.webView {
            webView.configuration.userContentController.addUserScript(
                WKUserScript(source: ResponderDealsBridgePlugin.shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func appDidBecomeActive() {
        eval("window.__onNativeResume&&window.__onNativeResume()")
    }

    private func eval(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.bridge?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    // MARK: - Live directory fetch (Android fetchRemoteData parity)

    @objc func refreshData(_ call: CAPPluginCall) {
        fetchRemoteData()
        call.resolve()
    }

    private func fetchRemoteData() {
        fetchLock.lock()
        if fetchInFlight { fetchLock.unlock(); return }
        fetchInFlight = true
        fetchLock.unlock()

        guard let url = URL(string: ResponderDealsBridgePlugin.dataURL) else {
            finishFetch(payload: nil)
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("ResponderDealsApp/1.0.1 (iOS)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        let task = session.dataTask(with: req) { [weak self] data, response, _ in
            var payload: String? = nil
            if let http = response as? HTTPURLResponse, http.statusCode == 200,
               let data = data, data.count <= 4_000_000 {
                payload = data.base64EncodedString()
            }
            self?.finishFetch(payload: payload)
        }
        task.resume()
    }

    private func finishFetch(payload: String?) {
        fetchLock.lock()
        fetchInFlight = false
        fetchLock.unlock()
        if let p = payload {
            eval("window.__rdRemoteData&&window.__rdRemoteData('\(p)')")
        } else {
            eval("window.__rdRemoteError&&window.__rdRemoteError()")
        }
    }

    // MARK: - AndroidBridge.openUrl (provider / site hand-off)

    @objc func openUrl(_ call: CAPPluginCall) {
        let raw = call.getString("url") ?? ""
        DispatchQueue.main.async {
            if let url = URL(string: raw), url.scheme?.hasPrefix("http") == true {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }
        call.resolve()
    }

    // MARK: - AndroidBridge.openStore (cross-promo card)

    @objc func openStore(_ call: CAPPluginCall) {
        let pkg = call.getString("pkg") ?? ""
        DispatchQueue.main.async {
            if pkg == Bundle.main.bundleIdentifier {
                if let scene = self.bridge?.viewController?.view.window?.windowScene {
                    SKStoreReviewController.requestReview(in: scene)
                }
            } else if let appID = ResponderDealsBridgePlugin.siblingStoreIDs[pkg],
                      let url = URL(string: "https://apps.apple.com/app/id\(appID)") {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            } else if !pkg.isEmpty {
                let term = pkg.split(separator: ".").last.map(String.init) ?? pkg
                if let url = URL(string: "https://apps.apple.com/search?term=\(term)") {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            }
        }
        call.resolve()
    }

    // MARK: - ReviewBridge (gated in-app review prompt)

    @objc func reviewRequest(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            if let scene = self?.bridge?.viewController?.view.window?.windowScene {
                SKStoreReviewController.requestReview(in: scene)
            }
            self?.eval("window.__onReviewResult&&window.__onReviewResult(true)")
        }
        call.resolve()
    }
}
