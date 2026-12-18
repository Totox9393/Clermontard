import SwiftUI

struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("clermontard.hasEntered") private var entered = false
    @State private var logoVisible = false
    @State private var titleVisible = false
    @State private var continueVisible = false
    @State private var loadingProgress = 0.08
    @State private var loadingLabel = "Préparation du réseau T2C…"
    @State private var loadingFailed = false

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            if entered {
                MainTabsView().transition(.opacity)
            } else {
                VStack(spacing: 0) {
                    Spacer(minLength: 32)
                    VStack(spacing: 30) {
                        BrandHeader(large: true)
                            .opacity(logoVisible ? 1 : 0)
                            .scaleEffect(logoVisible || reduceMotion ? 1 : 0.82)
                            .offset(y: logoVisible || reduceMotion ? 0 : 14)
                        VStack(spacing: 12) {
                            Text("Déplacez vous dans l'agglomération Clermontoise et découvrez les meilleures options de transport en commun.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .opacity(titleVisible ? 1 : 0)
                        .offset(y: titleVisible || reduceMotion ? 0 : 12)
                    }
                    Spacer(minLength: 32)
                    VStack(spacing: 10) {
                        ProgressView(value: loadingProgress)
                            .tint(Color(hex: "C60024"))
                        HStack(spacing: 7) {
                            if loadingProgress >= 1 {
                                Image(systemName: loadingFailed ? "exclamationmark.circle" : "checkmark.circle.fill")
                            }
                            Text(loadingLabel)
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                    .opacity(titleVisible ? 1 : 0)
                    .padding(.bottom, 24)
                    Button {
                        withAnimation(.easeInOut(duration: reduceMotion ? 0 : 0.3)) { entered = true }
                    } label: {
                        Text("Continuer")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .overlay(alignment: .trailing) { Image(systemName: "arrow.right") }
                            .padding(20)
                            .foregroundStyle(.white)
                            .background(Color(hex: "C60024"), in: Capsule())
                    }
                    .opacity(continueVisible ? 1 : 0)
                    .offset(y: continueVisible || reduceMotion ? 0 : 8)
                    .disabled(!continueVisible)
                    .accessibilityHidden(!continueVisible)
                    .padding(.bottom, 28)
                }
                .padding(.horizontal, 28)
                .frame(maxWidth: 480)
                .task { await preloadNetwork() }
                .task {
                    await playIntroduction()
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.4)) {
                        continueVisible = true
                    }
                }
            }
        }
        .tint(Color(hex: "C60024"))
    }

    @MainActor
    private func playIntroduction() async {
        if reduceMotion {
            logoVisible = true
            titleVisible = true
            return
        }
        withAnimation(.spring(response: 0.75, dampingFraction: 0.8)) { logoVisible = true }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        withAnimation(.easeOut(duration: 0.55)) { titleVisible = true }
        do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
    }

    @MainActor
    private func preloadNetwork() async {
        do {
            loadingProgress = 0.18
            loadingLabel = "Chargement des arrêts…"
            _ = try await T2CService.shared.networkCatalog()
            guard !Task.isCancelled else { return }
            loadingProgress = 1
            loadingLabel = "Réseau prêt"
        } catch {
            loadingFailed = true
            loadingProgress = 1
            loadingLabel = "Chargement incomplet — vous pourrez réessayer dans l’app"
        }
    }
}

struct MainTabsView: View {
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label("Accueil", systemImage: "house.fill") }
            ItineraryView()
                .tabItem { Label("Itinéraire", systemImage: "arrow.triangle.turn.up.right.diamond.fill") }
            ThermometerView()
                .tabItem { Label("Lignes", systemImage: "point.3.connected.trianglepath.dotted") }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await T2CService.shared.flushPendingTimetableWrites() }
            }
        }
    }
}

struct BrandTitle: View {
    var large = false
    @State private var appeared = false

    var body: some View {
        Text("ClermonTard")
            .font(.system(size: large ? 40 : 32, weight: .bold, design: .default))
            .tracking(large ? -1.8 : -1.2)
            .lineLimit(1).minimumScaleFactor(0.65)
            .opacity(appeared ? 1 : 0.72)
            .scaleEffect(appeared ? 1 : 0.96)
            .offset(y: appeared ? 0 : 3)
            .onAppear {
                withAnimation(.spring(response: 0.65, dampingFraction: 0.72).delay(0.08)) {
                    appeared = true
                }
            }
    }
}

struct BrandHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    var large = false

    var body: some View {
        Image(colorScheme == .dark ? "title_dark" : "title_light")
            .resizable()
            .scaledToFit()
            .frame(maxWidth: large ? 320 : 240)
            .accessibilityLabel("ClermonTard")
            .frame(maxWidth: .infinity)
    }
}

#Preview { ContentView() }
