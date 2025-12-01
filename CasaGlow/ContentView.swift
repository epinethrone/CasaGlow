import SwiftUI

struct ContentView: View {
    var body: some View {
        LightDashboardView()  // or whatever you named the new view
    }
}

struct LightDashboardView: View {
    var body: some View {
        Text("Light dashboard goes here")
    }
}

#Preview {
    ContentView()
}
