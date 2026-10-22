import SwiftUI

public struct LayerPickerSheet: View {
    @Binding public var selectedLayer: MapLayerStyle
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ForEach(MapLayerStyle.allCases) { style in
                    Button {
                        selectedLayer = style
                        dismiss()
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: style == .standardVector ? "map.fill" : "globe.americas.fill")
                                .font(.title2)
                                .foregroundStyle(selectedLayer == style ? .white : .accentColor)
                                .frame(width: 48, height: 48)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(selectedLayer == style ? Color.accentColor : Color.accentColor.opacity(0.12))
                                )

                            VStack(alignment: .leading, spacing: 4) {
                                Text(style.rawValue)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(style == .standardVector
                                     ? "3D realistic terrain with live traffic and clean vector roads."
                                     : "High-resolution 3D satellite imagery with realistic elevation.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if selectedLayer == style {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(14)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Map Style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.height(290)])
        .presentationDragIndicator(.visible)
    }
}
