import SwiftUI
import UIKit
import ReplayKit

let accent = Color(red: 0.49, green: 0.30, blue: 1.0)
let cardBG = Color(red: 0.10, green: 0.11, blue: 0.14)

@main
struct WizSyncProApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(accent)
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            HomeView().tabItem { Label("Home", systemImage: "house.fill") }
            BulbsView().tabItem { Label("Bulbs", systemImage: "lightbulb.fill") }
            ScenesView().tabItem { Label("Scenes", systemImage: "sparkles") }
            SettingsView().tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
        }
    }
}

/// Hosts the (invisible) system broadcast picker so it can be triggered from our own button.
struct PickerHost: UIViewRepresentable {
    let picker: RPSystemBroadcastPickerView
    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero)
        picker.alpha = 0.011
        v.addSubview(picker)
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct Card<Content: View>: View {
    let content: Content
    init(@ViewBuilder _ content: () -> Content) { self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardBG, in: RoundedRectangle(cornerRadius: 18))
    }
}

func intBinding(_ b: Binding<Int>) -> Binding<Double> {
    Binding(get: { Double(b.wrappedValue) }, set: { b.wrappedValue = Int($0.rounded()) })
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject var m: AppModel
    @State private var strobeAlert = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                HStack {
                    Text("WiZ Sync Pro").font(.title.bold())
                    Spacer()
                    Text(m.activeBulbs.isEmpty ? "No bulbs" : "💡 \(m.activeBulbs.count) bulb\(m.activeBulbs.count == 1 ? "" : "s")")
                        .font(.footnote).padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }

                HStack(spacing: 10) {
                    ForEach(SyncMode.allCases, id: \.self) { mode in
                        let selected = m.settings.mode == mode
                        Button {
                            if !m.running { m.settings.mode = mode }
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: mode.icon).font(.title2)
                                Text(mode.title).font(.subheadline.bold())
                            }
                            .frame(maxWidth: .infinity, minHeight: 72)
                            .background(selected ? accent.opacity(0.25) : cardBG, in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16).stroke(selected ? accent : .clear, lineWidth: 2))
                            .opacity(m.running && !selected ? 0.4 : 1)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Circle()
                    .fill(m.preview)
                    .frame(width: 110, height: 110)
                    .shadow(color: m.preview.opacity(0.7), radius: m.running ? 30 : 0)
                    .animation(.easeInOut(duration: 0.25), value: m.preview)
                    .padding(.top, 6)

                Text(m.status).font(.subheadline).foregroundStyle(accent.opacity(0.9)).multilineTextAlignment(.center)

                Button {
                    if m.running { m.stop() } else { m.startTapped() }
                } label: {
                    Label(m.running ? "STOP" : "START \(m.settings.mode.title.uppercased())",
                          systemImage: m.running ? "stop.fill" : "play.fill")
                        .font(.title3.bold())
                        .frame(maxWidth: .infinity, minHeight: 60)
                        .background(m.running ? Color.red.opacity(0.85) : accent, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .background(PickerHost(picker: m.picker).frame(width: 1, height: 1))

                HStack(spacing: 10) {
                    Button { m.normalWhite() } label: {
                        Label("Normal White", systemImage: "lightbulb").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    Menu {
                        Button("Off") { m.setSleep(minutes: 0) }
                        Button("30 minutes") { m.setSleep(minutes: 30) }
                        Button("1 hour") { m.setSleep(minutes: 60) }
                        Button("2 hours") { m.setSleep(minutes: 120) }
                        Button("When the movie ends") { m.setSleep(minutes: -1) }
                    } label: {
                        Label("Sleep: \(m.sleepLabel)", systemImage: "moon").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }

                Card {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(m.presets.filter { $0.mode == m.settings.mode }, id: \.name) { p in
                                Button(p.name) { m.apply(p) }.buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                    }
                    Text("☀️ Brightness: \(m.settings.maxBrightness)%").font(.subheadline.bold())
                    Slider(value: intBinding($m.settings.maxBrightness), in: 20...100, step: 5)

                    switch m.settings.mode {
                    case .movie: movieOptions
                    case .music: musicOptions
                    case .party: partyOptions
                    }
                }
            }
            .padding()
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .alert("Flashing light warning", isPresented: $strobeAlert) {
            Button("I understand") { m.settings.strobeAccepted = true; m.settings.effect = 2 }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Strobe flashes quickly. Don't use it if anyone in the room has epilepsy or is sensitive to flashing lights.")
        }
    }

    @ViewBuilder private var movieOptions: some View {
        Toggle("🔊 Sync with movie audio", isOn: $m.settings.audioOn)
        if m.settings.audioOn {
            Picker("Audio effect", selection: $m.settings.audioStyle) {
                Text("Smooth").tag(0); Text("Balanced").tag(1); Text("Punchy").tag(2)
            }
            .pickerStyle(.segmented)
        }
        Text("START opens iPhone Screen Recording — tap **Start Broadcast**, then open YouTube or VLC. Netflix / Prime show black, so they can't be synced.")
            .font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private var musicOptions: some View {
        Picker("Colors", selection: $m.settings.palette) {
            Text("Neon").tag(0); Text("Chill").tag(1); Text("Sunset").tag(2)
        }
        .pickerStyle(.segmented)
        if m.activeBulbs.count >= 2 {
            Picker("Light style", selection: $m.settings.musicStyle) {
                Text("All same color").tag(0); Text("Each bulb different").tag(1)
                Text("Chase around the room").tag(2); Text("Bass split (by wall)").tag(3)
            }
        }
        Text("Keep the iPhone 1–2 ft from the speaker. Music keeps running when you lock the phone.")
            .font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private var partyOptions: some View {
        Picker("Effect", selection: Binding(get: { m.settings.effect }, set: { v in
            if v == 2 && !m.settings.strobeAccepted { strobeAlert = true } else { m.settings.effect = v }
        })) {
            Text("Rainbow wave").tag(0); Text("Police").tag(1); Text("Strobe ⚠︎").tag(2)
            Text("Breathing").tag(3); Text("Disco").tag(4)
        }
        Text("Speed: \(m.settings.effectSpeed)").font(.subheadline)
        Slider(value: intBinding($m.settings.effectSpeed), in: 1...10, step: 1)
        Text("Party effects run while the app is open.").font(.footnote).foregroundStyle(.secondary)
    }
}

// MARK: - Bulbs

struct BulbsView: View {
    @EnvironmentObject var m: AppModel
    @State private var showAdd = false
    @State private var newIP = ""
    @State private var renaming: Bulb?
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Button { m.scan() } label: {
                            Label(m.scanning ? "Searching…" : "Find bulbs", systemImage: "magnifyingglass")
                        }
                        .disabled(m.scanning)
                        Spacer()
                        Button { showAdd = true } label: { Label("Add by IP", systemImage: "plus") }
                    }
                    .buttonStyle(.borderless)
                } footer: {
                    Text("iPhone and bulbs must be on the same 2.4 GHz Wi-Fi. If nothing is found, allow Local Network: Settings → WiZ Sync Pro.")
                }

                if m.bulbs.isEmpty {
                    Text("No bulbs yet — tap Find bulbs.").foregroundStyle(.secondary)
                }

                ForEach(m.bulbs) { b in
                    Section {
                        HStack {
                            Circle().fill(m.online[b.id] == true ? Color.green : m.online[b.id] == false ? Color.red : Color.gray)
                                .frame(width: 10, height: 10)
                            VStack(alignment: .leading) {
                                Text(b.name).font(.headline)
                                Text(b.ip).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Menu {
                                ForEach(Role.allCases, id: \.self) { r in
                                    Button("\(r.name) — \(r.help)") { m.update(b) { $0.role = r.rawValue } }
                                }
                            } label: {
                                Text((Role(rawValue: b.role) ?? .front).name + " ▾")
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(accent.opacity(0.25), in: Capsule())
                            }
                            Menu {
                                Button { m.identify(b) } label: { Label("Identify (blink)", systemImage: "light.max") }
                                Button { newName = b.name; renaming = b } label: { Label("Rename", systemImage: "pencil") }
                                Button(role: .destructive) { m.remove(b) } label: { Label("Remove", systemImage: "trash") }
                            } label: {
                                Image(systemName: "ellipsis.circle").font(.title3)
                            }
                        }
                        HStack {
                            Image(systemName: "sun.max")
                            Slider(value: Binding(get: { Double(b.brightness) },
                                                  set: { v in m.update(b) { $0.brightness = Int(v) } }),
                                   in: 20...100, step: 5)
                            Text("\(b.brightness)%").font(.caption).frame(width: 40)
                        }
                    }
                }

                Section {
                    Button("Test all bulbs (red → green → blue)") {
                        let ips = (m.activeBulbs.isEmpty ? m.bulbs : m.activeBulbs).map(\.ip)
                        Task {
                            for json in [WizJSON.color(255, 0, 0, dim: 80), WizJSON.color(0, 255, 0, dim: 80),
                                         WizJSON.color(0, 0, 255, dim: 80), WizJSON.normalWhite] {
                                _ = await WizClient.sendToAll(ips, json)
                                try? await Task.sleep(nanoseconds: 600_000_000)
                            }
                        }
                    }
                } footer: {
                    Text("Role = where the bulb is. Front: behind the screen · Back: behind you · Left/Right: side walls.")
                }
            }
            .navigationTitle("Bulbs")
            .task { await m.checkOnline() }
            .refreshable { await m.checkOnline() }
            .alert("Add bulb by IP", isPresented: $showAdd) {
                TextField("192.168.1.50", text: $newIP).keyboardType(.decimalPad)
                Button("Add") { m.addBulb(ip: newIP); newIP = "" }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Rename bulb", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Save") { if let b = renaming, !newName.isEmpty { m.update(b) { $0.name = newName } }; renaming = nil }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
        }
    }
}

// MARK: - Scenes

struct ScenesView: View {
    @EnvironmentObject var m: AppModel
    @State private var color = Color.orange
    @State private var kelvin = 3000.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Card {
                        Text("WIZ SCENES").font(.caption.bold()).foregroundStyle(accent)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
                            ForEach(0..<WizJSON.scenes.count, id: \.self) { i in
                                let scene = WizJSON.scenes[i]
                                Button { m.applyScene(scene.0, scene.1) } label: {
                                    Text(scene.1).font(.subheadline).frame(maxWidth: .infinity, minHeight: 40)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        Text("Scene speed: \(m.settings.sceneSpeed)").font(.subheadline)
                        Slider(value: intBinding($m.settings.sceneSpeed), in: 20...200, step: 10)
                    }
                    Card {
                        Text("COLOR").font(.caption.bold()).foregroundStyle(accent)
                        ColorPicker("Pick a color", selection: $color, supportsOpacity: false)
                        Button("Set this color") { m.applyColor(color) }.buttonStyle(.borderedProminent)
                    }
                    Card {
                        Text("WHITE").font(.caption.bold()).foregroundStyle(accent)
                        Text("Warm ← \(Int(kelvin)) K → Cool").font(.subheadline)
                        Slider(value: $kelvin, in: 2200...6500, step: 100)
                        Button("Set white") { m.applyWhite(kelvin: Int(kelvin)) }.buttonStyle(.borderedProminent)
                    }
                }
                .padding()
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Scenes")
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        NavigationStack {
            Form {
                Section("General") {
                    Picker("When sync stops", selection: $m.settings.afterStop) {
                        Text("Restore previous light").tag(0); Text("Normal White").tag(1); Text("Turn off").tag(2)
                    }
                    Picker("Sleep timer ends with", selection: $m.settings.sleepAction) {
                        Text("Normal White").tag(1); Text("Turn off").tag(2)
                    }
                    Toggle("Pro mode (advanced options)", isOn: $m.settings.proMode)
                }
                if m.settings.proMode {
                    Section("Advanced") {
                        VStack(alignment: .leading) {
                            Text("Smoothness: \(m.settings.smoothnessMs) ms")
                            Slider(value: intBinding($m.settings.smoothnessMs), in: 100...350, step: 10)
                        }
                        VStack(alignment: .leading) {
                            Text(String(format: "Music sensitivity: %.2fx (lower = more flashes)", m.settings.sensitivity))
                            Slider(value: $m.settings.sensitivity, in: 1.1...2.0, step: 0.05)
                        }
                        VStack(alignment: .leading) {
                            Text("Light delay: \(m.settings.delayMs) ms (Echo Dot / Bluetooth lag)")
                            Slider(value: intBinding($m.settings.delayMs), in: 0...400, step: 10)
                        }
                        Picker("Beat detection", selection: $m.settings.beatBass) {
                            Text("Bass (dhol & kick)").tag(true); Text("Volume").tag(false)
                        }
                        Toggle("BPM lock", isOn: $m.settings.bpmLock)
                        Toggle("Ignore subtitles", isOn: $m.settings.subtitleIgnore)
                        Toggle("Real warm white", isOn: $m.settings.warmWhite)
                        Button("Reset advanced to default") { m.resetAdvanced() }
                    }
                }
                Section("How Movie sync works on iPhone") {
                    Text("iPhone apps can't see other apps' screens, so WiZ Sync Pro uses iOS Screen Recording. START → Start Broadcast. To stop: tap STOP here, or the red status-bar pill.")
                        .font(.footnote)
                    Text("Tip: add Screen Recording to Control Center (Settings → Control Center). Long-press it → WiZ Sync Pro → Start Broadcast.")
                        .font(.footnote)
                }
                Section {
                    Text("WiZ Sync Pro · free & ad-free · works fully offline on your Wi-Fi")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }
}
