import SwiftUI
import UIKit

@main
struct PhotoFlipApp: App {
    @StateObject private var library = PhotoLibraryModel()
    @AppStorage("appearance") private var appearance = "system"
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            GalleryView(library: library)
                .tint(Princess.rose)
                .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
                .environment(\.locale, Locale(identifier: "ko_KR"))
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { library.refresh() }
                    if phase == .background { library.cancel() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    library.memoryWarning()
                }
        }
    }
}

enum Princess {
    static let rose = adaptive(light: 0xA02E5A, dark: 0xFFA9C9)
    static let paper = adaptive(light: 0xFFFAF6, dark: 0x1C151A)
    static let blush = adaptive(light: 0xF8E6EB, dark: 0x3B2330)
    static let accent = adaptive(light: 0x9B2C58, dark: 0xFFB3CF)
    static let onAccent = adaptive(light: 0xFFFFFF, dark: 0x3A1626)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            let hex = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
}

struct RoseButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 48)
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
            .foregroundStyle(Princess.onAccent)
            .background(Princess.accent, in: RoundedRectangle(cornerRadius: 16))
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}
