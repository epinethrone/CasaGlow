//
//  ReorderLightsView.swift
//  CasaGlow
//
//  Created by Alex Morgan on 01/12/2025.
//

import SwiftUI
struct ReorderLightsView: View {
    @Binding var lightOrder: [String]
    let configs: [LightConfig]

    var body: some View {
        NavigationStack {
            List {
                ForEach(lightOrder, id: \.self) { id in
                    if let config = configs.first(where: { $0.id == id }) {
                        HStack {
                            Text(config.fallbackName)
                                .font(.body)
                            Spacer()
                        }
                    } else {
                        Text(id)
                            .foregroundColor(.secondary)
                    }
                }
                .onMove { indices, newOffset in
                    lightOrder.move(fromOffsets: indices, toOffset: newOffset)
                }
            }
            .navigationTitle("Reorder lights")
        }
    }
}
