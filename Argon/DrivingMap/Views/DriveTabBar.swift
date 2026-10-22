import SwiftUI

public struct DriveTabBar: View {
    @Binding public var selectedTab: DriveTab

    public var body: some View {
        HStack(spacing: 6) {
            ForEach(DriveTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    withAnimation(.spring(duration: 0.28)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 15, weight: .semibold))
                        if isSelected {
                            Text(tab.rawValue)
                                .font(.system(size: 13, weight: .bold))
                        }
                    }
                    .foregroundStyle(isSelected ? .white : .primary)
                    .padding(.horizontal, isSelected ? 16 : 14)
                    .padding(.vertical, 11)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isSelected ? Color.accentColor : Color.clear)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }
}
