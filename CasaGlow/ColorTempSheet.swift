//
//  ColorTempSheet.swift
//  CasaGlow
//
//  Created by Alex Morgan on 01/12/2025.
//

import SwiftUI

struct ColorTempSheet: View {
    @ObservedObject var vm: HomeAssistantViewModel
    var activeLightColorBinding: Binding<Color>
    var activeTempFractionBinding: Binding<Double>
    var impact: (UIImpactFeedbackGenerator.FeedbackStyle) -> Void

    var body: some View {
        if vm.isShowingColorBrowser {
            VStack {
                Spacer()

                VStack(spacing: 16) {
                    Capsule()
                        .fill(Color.white.opacity(0.4))
                        .frame(width: 40, height: 4)
                        .padding(.top, 8)

                    VStack(alignment: .center, spacing: 16) {
                        Text("Color")
                            .font(.headline)
                            .foregroundColor(.white.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HueRingColorPicker(color: activeLightColorBinding)
                            .frame(maxWidth: .infinity)
                            .frame(width: 260, height: 260)

                        Text("Temperature")
                            .font(.headline)
                            .foregroundColor(.white.opacity(0.9))
                            .padding(.top, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        TemperatureSlider(fraction: activeTempFractionBinding)
                            .frame(width: 260, height: 44)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(20)
                .background(.ultraThinMaterial)
                .cornerRadius(28)
                .shadow(color: Color.black.opacity(0.35), radius: 20, x: 0, y: 10)
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .offset(y: vm.colorSheetOffset)
            .gesture(
                DragGesture()
                    .onChanged { value in
                        let translation = value.translation.height
                        if translation > 0 { vm.colorSheetOffset = translation }
                    }
                    .onEnded { value in
                        let translation = value.translation.height
                        if translation > 80 {
                            impact(.light)
                            withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                vm.isShowingColorBrowser = false
                                vm.colorSheetOffset = 0
                            }
                        } else {
                            withAnimation(.spring(response: 0.60, dampingFraction: 0.9)) {
                                vm.colorSheetOffset = 0
                            }
                        }
                    }
            )
            .ignoresSafeArea()
            .transition(.move(edge: .bottom))
            .zIndex(2)
        }
    }
}

