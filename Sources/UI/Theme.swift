import SwiftUI

enum RFTheme {
    static let bg = Color(hex: 0x0B0B0C)
    static let panel = Color(hex: 0x16161A)
    static let panelUp = Color(hex: 0x1F1F25)
    static let text = Color(hex: 0xF5F5F7)
    static let textDim = Color(hex: 0x9A9AA2)
    static let textFaint = Color(hex: 0x6E6E76)
    static let accent = Color(hex: 0xFF3B30)
    static let gold = Color(hex: 0xFFC53D)
    static let sheetBg = Color(hex: 0x1B1B20)
    static let popupBg = Color(hex: 0x25252B)
    static let epSelectedBg = Color(hex: 0x2A1416)
    static let epSelectedText = Color(hex: 0xFF655D)
    static let statusBg = Color(hex: 0x111115).opacity(0.867)
    static let navSep = Color.white.opacity(0.10)
    static let topTabIdle = Color.white.opacity(0.72)
    static let playArrow = Color.white.opacity(0.80)

    static let rankGold = Color(hex: 0xE5A93C)
    static let rankSilver = Color(hex: 0x9EA4B0)
    static let rankBronze = Color(hex: 0xC57B45)
    static let rankOther = Color(hex: 0x16161A).opacity(0.73)

    static let scrimTop = LinearGradient(
        colors: [Color.black.opacity(0.60), Color.black.opacity(0.22), Color.clear],
        startPoint: .top, endPoint: .bottom
    )
    static let scrimBottom = LinearGradient(
        colors: [Color.clear, Color.black.opacity(0.20), Color.black.opacity(0.75)],
        startPoint: .top, endPoint: .bottom
    )

    static func rankBadgeColor(_ rank: Int) -> Color {
        switch rank {
        case 1: return rankGold
        case 2: return rankSilver
        case 3: return rankBronze
        default: return rankOther
        }
    }

    static func speedLabel(_ speed: Float) -> String {
        let rounded = (speed * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.01 {
            return "\(Int(rounded.rounded()))×"
        }
        return String(format: "%g×", rounded)
    }

    static func clock(_ ms: Int64) -> String {
        let totalSec = max(0, Int(ms / 1000))
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    static var windowSafeAreaInsets: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let keyWin = active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
        return keyWin?.safeAreaInsets ?? .zero
    }

    static var windowTopSafeArea: CGFloat {
        windowSafeAreaInsets.top
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xff) / 255.0
        let g = Double((hex >> 8) & 0xff) / 255.0
        let b = Double(hex & 0xff) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

struct RemotePosterImage: View {
    let url: String
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RFTheme.panelUp
            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            }
        }
        .clipped()
        .task(id: url) {
            image = nil
            guard !url.isEmpty else { return }
            image = await PosterCache.shared.image(for: url)
        }
    }
}

struct ToastOverlay: View {
    let message: String?

    var body: some View {
        if let msg = message, !msg.isEmpty {
            VStack {
                Spacer()
                Text(msg)
                    .font(.system(size: 13))
                    .foregroundColor(RFTheme.text)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(RFTheme.statusBg)
                    .cornerRadius(18)
                    .padding(.bottom, 86)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}
