//
//  LightDropDelegate.swift
//  CasaGlow
//
//  Created by Alex Morgan on 01/12/2025.
//

import SwiftUI
import UniformTypeIdentifiers

struct LightDropDelegate: DropDelegate {
    let itemId: String
    @Binding var currentDraggingId: String?
    @Binding var lightOrder: [String]
    @Binding var isEditingOverview: Bool

    func dropEntered(info: DropInfo) {
        guard isEditingOverview else { return }
        
        guard
            let current = currentDraggingId,
            current != itemId,
            let fromIndex = lightOrder.firstIndex(of: current),
            let toIndex = lightOrder.firstIndex(of: itemId)
        else { return }

        // The reorder spring lives on the grid (.animation(value: lightOrder)),
        // so just mutate the order here. Wrapping it in another withAnimation
        // stacked a second, competing animation on the same change.
        lightOrder.move(
            fromOffsets: IndexSet(integer: fromIndex),
            toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex
        )
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        currentDraggingId = nil
        return true
    }
}
