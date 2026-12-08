// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import SwiftUI

/// The look of the phone screens. The picture on the glasses is not affected.
enum Theme {
    static let accent = Color(red: 0.36, green: 0.78, blue: 1.0)
    static let row = Color.white.opacity(0.08)
    static let go = [Color(red: 0.20, green: 0.62, blue: 1.0), Color(red: 0.36, green: 0.20, blue: 0.86)]
    static let stop = [Color(red: 1.0, green: 0.42, blue: 0.40), Color(red: 0.66, green: 0.08, blue: 0.30)]
}

/// Dark blue depth behind every page.
struct Backdrop: View {
    var body: some View {
        MeshGradient(
            width: 3, height: 3,
            points: [[0, 0], [0.5, 0], [1, 0],
                     [0, 0.45], [0.65, 0.35], [1, 0.55],
                     [0, 1], [0.5, 1], [1, 1]],
            colors: [Color(red: 0.05, green: 0.07, blue: 0.18), Color(red: 0.10, green: 0.08, blue: 0.30), Color(red: 0.03, green: 0.04, blue: 0.12),
                     Color(red: 0.03, green: 0.10, blue: 0.22), Color(red: 0.07, green: 0.06, blue: 0.20), Color(red: 0.11, green: 0.04, blue: 0.20),
                     Color(red: 0.01, green: 0.02, blue: 0.06), Color(red: 0.02, green: 0.03, blue: 0.09), Color(red: 0.01, green: 0.01, blue: 0.04)])
        .ignoresSafeArea()
    }
}

extension View {
    /// A panel lit from above, lifted off the background.
    func raised(_ radius: CGFloat = 18) -> some View {
        background {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(LinearGradient(colors: [Color.white.opacity(0.14), Color.white.opacity(0.04)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.40), Color.white.opacity(0.04)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.5), radius: 12, y: 8)
        }
    }
}

/// A thick round button that sinks when pressed.
struct OrbStyle: ButtonStyle {
    let colors: [Color]

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed
        configuration.label
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.35), radius: 2, y: 2)
            .frame(width: 148, height: 148)
            .background {
                ZStack {
                    // The side of the button, seen below its face.
                    Circle().fill(colors[1]).brightness(-0.25).offset(y: down ? 3 : 11)
                    Circle().fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                    Circle().fill(RadialGradient(colors: [Color.white.opacity(0.5), .clear],
                                                 center: UnitPoint(x: 0.32, y: 0.2), startRadius: 2, endRadius: 92))
                    Circle().strokeBorder(Color.white.opacity(0.3), lineWidth: 1.5)
                }
            }
            .shadow(color: colors[0].opacity(0.55), radius: down ? 12 : 28, y: down ? 6 : 18)
            .offset(y: down ? 7 : 0)
            .padding(.bottom, 14)
            .contentShape(Circle())
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: down)
    }
}

/// Whether something is plugged in.
struct Chip: View {
    let symbol: String
    let title: String
    let on: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(on ? Color.green : Color.secondary)
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .raised(14)
    }
}

/// One live number.
struct Tile: View {
    let title: String
    let symbol: String
    let value: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .raised()
    }
}
