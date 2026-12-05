import SwiftUI
import UIKit

final class OrientationManager {
    static let shared = OrientationManager()
    var mask: UIInterfaceOrientationMask = .portrait

    func setLandscape(_ landscape: Bool) {
        mask = landscape ? .landscape : .portrait
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        if #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        }
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

final class RedfruitAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationManager.shared.mask
    }
}

@main
struct RedfruitApp: App {
    @UIApplicationDelegateAdaptor(RedfruitAppDelegate.self) var appDelegate
    @StateObject private var app = AppState.shared

    var body: some Scene {
        WindowGroup {
            MainRootView()
                .environmentObject(app)
                .preferredColorScheme(.dark)
        }
    }
}

struct MainRootView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                ZStack {
                    PlayerScreenView(
                        isSeriesMode: false,
                        initialDrama: nil,
                        initialEpisodeIndex: nil,
                        initialStartMs: nil,
                        isTabActive: app.selectedTab == 0 && app.activeSeriesDrama == nil,
                        onClose: nil
                    )
                    .opacity(app.selectedTab == 0 ? 1 : 0)
                    .allowsHitTesting(app.selectedTab == 0)

                    if app.selectedTab == 1 {
                        BrowseTabView()
                    }
                    if app.selectedTab == 2 {
                        LibraryTabView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(1)

                // Bottom 52pt 3-Tab Navigation Bar (hidden during fullscreen)
                if !app.isFullscreen {
                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(app.selectedTab == 0 ? Color.clear : RFTheme.navSep)
                            .frame(height: 1)
                        HStack(spacing: 0) {
                            tabButton(index: 0, icon: "house", label: "首页")
                            tabButton(index: 1, icon: "magnifyingglass", label: "找剧")
                            tabButton(index: 2, icon: "bookmark", label: "追剧")
                        }
                        .frame(height: 52)
                        .background(RFTheme.bg)
                    }
                    .allowsHitTesting(!app.isPlayerGestureActive)
                    .zIndex(0)
                }
            }
            .background(RFTheme.bg.ignoresSafeArea())
            .statusBarHidden(app.isFullscreen)

            ToastOverlay(message: app.toastMessage)
        }
        .fullScreenCover(item: $app.activeSeriesDrama) { drama in
            ZStack {
                PlayerScreenView(
                    isSeriesMode: true,
                    initialDrama: drama,
                    initialEpisodeIndex: app.activeSeriesStartEpisode,
                    initialStartMs: app.activeSeriesStartMs,
                    isTabActive: true,
                    onClose: {
                        app.activeSeriesStartMs = nil
                        app.activeSeriesDrama = nil
                    }
                )
                .environmentObject(app)
                ToastOverlay(message: app.toastMessage)
            }
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $app.showLoginSheet) {
            LoginView()
                .environmentObject(app)
                .preferredColorScheme(.dark)
        }
    }

    private func tabButton(index: Int, icon: String, label: String) -> some View {
        let active = app.selectedTab == index
        return Button {
            guard !app.isPlayerGestureActive else { return }
            app.selectedTab = index
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .regular))
                    .foregroundColor(.white)
                    .opacity(active ? 1.0 : 0.52)
                Text(label)
                    .font(.system(size: 11, weight: active ? .bold : .regular))
                    .foregroundColor(active ? .white : RFTheme.textDim)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        // Keep top 10pt of the nav bar as a non-clickable buffer on Home so dragging the seek bar never mis-taps tabs
        .padding(.top, app.selectedTab == 0 ? 10 : 0)
    }
}
