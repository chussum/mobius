import SwiftUI

/// macOS 26(Tahoe)부터 시스템 창·팝오버가 Liquid Glass(배경이 비치는 유리 질감)로 바뀌었다.
/// 새 SDK로 빌드하면 MenuBarExtra 창이 훨씬 투명해져, 예전처럼 카드에 얇은 머티리얼을 깔면
/// 밝은 바탕화면에서 회색 글씨가 묻힌다(2026-12-05 사용자 스크린샷).
/// → macOS 26 이상에서는 카드를 불투명에 가까운 판(platter)으로 두고 모서리를 키운다.
/// 유리 위에 유리를 또 얹지 않는다 — 유리는 버튼 같은 컨트롤에만 쓴다(Apple HIG).
/// macOS 14~15에서는 예전 모양 그대로다(배포 최소 버전 macOS 14 유지).
enum ModernStyle {
    static var isGlassOS: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    /// 카드 모서리 — Tahoe는 창·컨트롤 모서리가 커졌다.
    static var cardRadius: CGFloat { isGlassOS ? 16 : 12 }
    /// 팝오버 위에 뜨는 안내 시트 모서리.
    static var sheetRadius: CGFloat { isGlassOS ? 20 : 14 }
}

extension View {
    /// 계정 카드 배경. 활성 카드는 더 진하고 강조색 테두리가 붙는다.
    @ViewBuilder
    func accountCardBackground(isActive: Bool, accent: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModernStyle.cardRadius, style: .continuous)
        if ModernStyle.isGlassOS {
            // controlBackgroundColor = 라이트 모드 흰색, 다크 모드 짙은 회색 — 모드에 맞춰 바뀐다.
            self.background(
                shape.fill(Color(nsColor: .controlBackgroundColor)
                    .opacity(isActive ? 0.92 : 0.62))
                    .overlay(shape.strokeBorder(
                        isActive ? accent.opacity(0.55) : Color.primary.opacity(0.07),
                        lineWidth: 1))
                    .shadow(color: .black.opacity(isActive ? 0.08 : 0.04), radius: 3, y: 1))
        } else {
            self.background(
                shape.fill(isActive ? AnyShapeStyle(.thickMaterial) : AnyShapeStyle(.ultraThinMaterial))
                    .overlay(shape.stroke(isActive ? accent.opacity(0.5) : .clear, lineWidth: 1)))
        }
    }

    /// 푸터의 아이콘 버튼(설정·종료) — Tahoe에서는 동그란 유리 버튼.
    @ViewBuilder
    func footerIconButtonStyle() -> some View {
        if #available(macOS 26, *) {
            self.buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.regular)
        } else {
            self.buttonStyle(.plain).foregroundStyle(.secondary)
        }
    }
}

