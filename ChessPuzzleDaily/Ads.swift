import Foundation
import SwiftUI
import UIKit
import GoogleMobileAds
import AppTrackingTransparency
import UserMessagingPlatform

// Port of AdManager.kt — real Google Mobile Ads SDK wiring, same shape as the Android build:
// a banner on the home screen only, an interstitial every few training/rush rounds, and a
// rewarded ad for hints and for the archive/streak-freeze unlocks.
//
// Portfolio rule (mirrors Android's `ADS_ENABLED = false` in AdManager.kt): real ads stay OFF
// until this is explicitly flipped to `true` for the production App Store build — a TestFlight
// build is still effectively "release", so a debug-only flag wouldn't protect testers the way it
// does on Android. While `adsEnabled` is false: the SDK never starts, the banner renders nothing,
// interstitials continue instantly, and rewarded ads grant the reward instantly.
let adsEnabled = true

/// True once the player owns "premium" (see Premium.swift) — ads stay off for them even once
/// `adsEnabled` above is flipped to true for everyone else.
@MainActor
private var premiumActive: Bool { PremiumStore.shared.isPremium }

/// Real AdMob identifiers (from the user's AdMob console — these are public identifiers meant to
/// ship inside the app binary, not secrets).
/// AdMob App ID (goes in Info.plist as `GADApplicationIdentifier`): ca-app-pub-9638598348702189~1410340420
enum AdUnitIds {
        static let banner = "ca-app-pub-9638598348702189/9097258753"
        static let interstitial = "ca-app-pub-9638598348702189/7541643663"
        static let rewarded = "ca-app-pub-9638598348702189/5167506621"
}

@MainActor
final class AdsState: ObservableObject {
    static let shared = AdsState()
    @Published var privacyOptions = false
}

@MainActor
enum AdsInit {
        private(set) static var ready = false

        private static var startRequested = false

        /// First the consent form (UMP, shown by Google only where the law requires it: EEA, UK, Switzerland),
        /// then Apple's tracking question, then the SDK. Call once at app launch.
        static func start() {
            guard adsEnabled, !premiumActive, !ready, !startRequested, !Shots.active else { return }
            startRequested = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                do {
                    try await ConsentInformation.shared.requestConsentInfoUpdate(with: RequestParameters())
                    if let vc = topViewController() { try await ConsentForm.loadAndPresentIfRequired(from: vc) }
                } catch {}
                if ATTrackingManager.trackingAuthorizationStatus == .notDetermined { _ = await ATTrackingManager.requestTrackingAuthorization() }
                AdsState.shared.privacyOptions = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
                guard ConsentInformation.shared.canRequestAds else { startRequested = false; return }
                startSDK()
            }
        }

        /// Lets a player change the decision about personalised ads later.
        static func showPrivacyOptions() {
            guard let vc = topViewController() else { return }
            Task { @MainActor in try? await ConsentForm.presentPrivacyOptionsForm(from: vc) }
        }

        private static func startSDK() {
                    MobileAds.shared.start { _ in
                                                        Task { @MainActor in
                                                                              ready = true
                                                                              InterstitialAdManager.preload()
                                                                              RewardedAdManager.preload()
                                                             }
                                           }
        }
}

/// The topmost presented view controller, used to present full-screen ads and to host the
/// banner's `rootViewController` (needed for click-through / store-sheet presentation).
private func topViewController() -> UIViewController? {
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }?.rootViewController
        var top = root
        while let presented = top?.presentedViewController { top = presented }
        return top
}

// MARK: - Interstitial

@MainActor
enum InterstitialAdManager {
        private static var ad: InterstitialAd?
        private static var loading = false
        private static var delegate: InterstitialDelegate?

        static func preload() {
                    guard adsEnabled, !premiumActive, AdsInit.ready, ad == nil, !loading else { return }
                    loading = true
                    Task { @MainActor in
                                      do {
                                                          ad = try await InterstitialAd.load(with: AdUnitIds.interstitial, request: GoogleMobileAds.Request())
                                      } catch {
                                                          ad = nil
                                      }
                                      loading = false
                         }
        }

        /// Shows the ad if one is ready; `completion` always runs exactly once. Premium owners never
        /// see it — this returns instantly, same as the no-fill path.
        static func show(_ completion: @escaping () -> Void) {
                    guard adsEnabled, !premiumActive, let a = ad, let vc = topViewController() else {
                                    completion()
                                    preload()
                                    return
                    }
                    ad = nil
                    let d = InterstitialDelegate { completion(); preload() }
                    delegate = d
                    a.fullScreenContentDelegate = d
                    a.present(from: vc)
        }
}

private final class InterstitialDelegate: NSObject, FullScreenContentDelegate {
        private var fired = false
        private let onDone: () -> Void
        init(_ onDone: @escaping () -> Void) { self.onDone = onDone }
        func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) { fire() }
        func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) { fire() }
        private func fire() { guard !fired else { return }; fired = true; onDone() }
}

// MARK: - Rewarded

@MainActor
enum RewardedAdManager {
        private static var ad: RewardedAd?
        private static var loading = false
        private static var delegate: RewardedDelegate?

        static func preload() {
                    guard adsEnabled, !premiumActive, AdsInit.ready, ad == nil, !loading else { return }
                    loading = true
                    Task { @MainActor in
                                      do {
                                                          ad = try await RewardedAd.load(with: AdUnitIds.rewarded, request: GoogleMobileAds.Request())
                                      } catch {
                                                          ad = nil
                                      }
                                      loading = false
                         }
        }

        /// `onEarned` runs only if the reward was granted. With ads off, no fill, or a premium
        /// owner, the reward is instant so the player is never blocked — same contract as the
        /// Android original.
        static func show(onEarned: @escaping () -> Void) {
                    guard adsEnabled, !premiumActive, let a = ad, let vc = topViewController() else {
                                    onEarned()
                                    preload()
                                    return
                    }
                    ad = nil
                    let d = RewardedDelegate { preload() }
                    delegate = d
                    a.fullScreenContentDelegate = d
                    a.present(from: vc) { onEarned() }
        }
}

private final class RewardedDelegate: NSObject, FullScreenContentDelegate {
        private let onDone: () -> Void
        init(_ onDone: @escaping () -> Void) { self.onDone = onDone }
        func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) { onDone() }
        func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) { onDone() }
}

// MARK: - Banner

/// Adaptive-width banner for the home screen only (never on the board). Renders nothing while
/// ads are off — mirrors Android's `BannerAd` composable.
struct BannerAdView: View {
        var body: some View {
                    if adsEnabled, !premiumActive, AdsInit.ready {
                                    BannerContainer().frame(height: 50)
                    }
        }
}

private struct BannerContainer: UIViewRepresentable {
        func makeUIView(context: Context) -> BannerView {
                    let width = UIScreen.main.bounds.width
                    let banner = BannerView(adSize: largeAnchoredAdaptiveBanner(width: width))
                    banner.adUnitID = AdUnitIds.banner
                    banner.rootViewController = topViewController()
                    banner.load(GoogleMobileAds.Request())
                    return banner
        }
        func updateUIView(_ uiView: BannerView, context: Context) {}
}
