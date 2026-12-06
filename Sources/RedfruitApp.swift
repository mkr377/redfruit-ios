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

    // Bottom nav touch state (mirrors Android PlayerRootLayout)
    @State private var navTouchOrigin: CGPoint? = nil
    @State private var navTouchMode: Int = 0 // 0=candidate, 1=seeking, 2=cancelled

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
                        bottomNavBar
                            .frame(height: 52)
                            .background(RFTheme.bg)
                    }
                    .allowsHitTesting(!app.isPlayerGestureActive && !app.isModalSheetOpen)
                    .zIndex(0)
                }
            }
            .background(RFTheme.bg.ignoresSafeArea())
            .ignoresSafeArea(edges: app.isFullscreen ? .all : [])
            .allowsHitTesting(app.activeSeriesDrama == nil)

            // Series player presented as a top-level overlay (eliminates fullScreenCover secondary vertical dismiss animation and reveals underlying page during edge swipe-back)
            if let drama = app.activeSeriesDrama {
                PlayerScreenView(
                    isSeriesMode: true,
                    initialDrama: drama,
                    initialEpisodeIndex: app.activeSeriesStartEpisode,
                    initialStartMs: app.activeSeriesStartMs,
                    initialVideoSize: app.activeSeriesVideoSize,
                    isTabActive: true,
                    onClose: {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            app.activeSeriesStartMs = nil
                            app.activeSeriesVideoSize = nil
                            app.activeSeriesDrama = nil
                        }
                    }
                )
                .id(drama.id)
                .environmentObject(app)
                .transition(.move(edge: .trailing))
                .zIndex(50)
            }

            ToastOverlay(message: app.toastMessage)
                .zIndex(100)
        }
        .statusBarHidden(app.isFullscreen)
        .persistentSystemOverlays(app.isFullscreen ? .hidden : .automatic)
        .sheet(isPresented: $app.showLoginSheet) {
            LoginView()
                .environmentObject(app)
                .preferredColorScheme(.dark)
        }
    }

    private var bottomNavBar: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                tabItemView(index: 0, icon: "house", label: "首页")
                tabItemView(index: 1, icon: "magnifyingglass", label: "找剧")
                tabItemView(index: 2, icon: "bookmark", label: "追剧")
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { val in
                        if navTouchOrigin == nil {
                            navTouchOrigin = val.startLocation
                            navTouchMode = 0
                        }
                        let dx = val.translation.width
                        let dy = val.translation.height
                        let absX = abs(dx)
                        let absY = abs(dy)

                        if navTouchMode == 0 {
                            if app.selectedTab == 0 && absX > 8 && absX > absY {
                                navTouchMode = 1
                                app.onHomeNavSeekBegin?()
                            } else if absX > 10 || absY > 10 {
                                navTouchMode = 2
                            }
                        }

                        if navTouchMode == 1 {
                            app.onHomeNavSeekChange?(dx, max(1, geo.size.width))
                        }
                    }
                    .onEnded { val in
                        let mode = navTouchMode
                        let origin = navTouchOrigin ?? val.startLocation
                        navTouchOrigin = nil
                        navTouchMode = 0

                        if mode == 1 {
                            app.onHomeNavSeekEnd?(val.translation.width, max(1, geo.size.width))
                        } else if mode == 0 {
                            let dx = abs(val.translation.width)
                            let dy = abs(val.translation.height)
                            if dx <= 10 && dy <= 10 && !app.isPlayerGestureActive {
                                let seg = max(1, geo.size.width / 3.0)
                                let idx = max(0, min(2, Int(origin.x / seg)))
                                app.selectedTab = idx
                            }
                        }
                    }
            )
            .onChange(of: app.selectedTab) { _ in
                if navTouchMode == 1 { app.onHomeNavSeekCancel?() }
                navTouchOrigin = nil
                navTouchMode = 0
            }
        }
    }

    private func tabItemView(index: Int, icon: String, label: String) -> some View {
        let active = app.selectedTab == index
        return VStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .regular))
                .foregroundColor(.white)
                .opacity(active ? 1.0 : 0.52)
            Text(label)
                .font(.system(size: 11, weight: active ? .bold : .regular))
                .foregroundColor(active ? .white : RFTheme.textDim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
