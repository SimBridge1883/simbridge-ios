import SwiftUI
import UIKit

// MARK: - Root

/// The native SIMBridge app (v2.0). No web page anywhere — every screen is
/// SwiftUI talking straight to the Android through Bridge.
struct RootView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var toastHold: String?

    var body: some View {
        ZStack {
            TabView {
                ChatsView()
                    .tabItem { Label("Messages", systemImage: "message.fill") }
                RecentsView()
                    .tabItem { Label("Recents", systemImage: "clock.fill") }
                KeypadView()
                    .tabItem { Label("Keypad", systemImage: "circle.grid.3x3.fill") }
                ContactsView()
                    .tabItem { Label("Contacts", systemImage: "person.2.fill") }
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }
            }
            .tint(.blue)

            // toast — small acknowledgement chips (send/dtmf/ring/buzz)
            if let msg = bridge.toast {
                VStack {
                    Spacer()
                    Text(msg)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(radius: 8)
                        .padding(.bottom, 60)
                }
                .transition(.opacity)
            }

            // OTP chip — the bank code, big and tappable (3.87 parity)
            if let otp = bridge.otp {
                OTPCardView(otp: otp)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // full-screen call overlay (ringing / active) — replaces everything
            if bridge.call.isLive {
                CallOverlayView()
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: bridge.toast)
        .animation(.easeInOut(duration: 0.25), value: bridge.otp?.id)
        .animation(.easeInOut(duration: 0.2), value: bridge.call.isLive)
        .onChange(of: bridge.toast) { msg in
            guard msg != nil else { return }
            toastHold = msg
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                if bridge.toast == toastHold { bridge.toast = nil }
                toastHold = nil
            }
        }
        .onChange(of: bridge.otp?.id) { _ in
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                if let o = bridge.otp, Date().timeIntervalSince(o.at) > 119 { bridge.otp = nil }
            }
        }
    }
}

// MARK: - Connection banner

struct LinkBanner: View {
    @ObservedObject var bridge = Bridge.shared
    var body: some View {
        if !bridge.linked {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.8)
                Text("Reconnecting to Android…")
                    .font(.footnote.weight(.medium))
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.yellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 12)
        }
    }
}

// MARK: - Chats

struct ChatsView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var showNew = false

    var body: some View {
        NavigationStack {
            Group {
                if bridge.threads.isEmpty {
                    VStack(spacing: 10) {
                        LinkBanner()
                        Spacer()
                        Image(systemName: "message.fill").font(.system(size: 42)).foregroundColor(.gray)
                        Text("No messages yet").foregroundColor(.gray)
                        Spacer()
                    }
                } else {
                    List {
                        LinkBanner().listRowSeparator(.hidden).listRowBackground(Color.clear)
                        ForEach(bridge.threads) { th in
                            NavigationLink(value: th.address) {
                                ChatRow(thread: th, name: display(th))
                            }
                            .simultaneousGesture(TapGesture().onEnded {
                                if let i = bridge.threads.firstIndex(where: { $0.address == th.address }) {
                                    bridge.threads[i].unread = 0
                                }
                                bridge.setViewing(th.address)
                            })
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Messages")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                }
            }
            .navigationDestination(for: String.self) { addr in
                ChatView(address: addr)
            }
            .sheet(isPresented: $showNew) { NewMessageView() }
            .onDisappear { bridge.setViewing("") }
        }
    }

    private func display(_ th: SBThread) -> String {
        if !th.name.isEmpty { return th.name }
        return bridge.resolveName(th.address) ?? th.address
    }
}

struct ChatRow: View {
    var thread: SBThread
    var name: String

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            AvatarView(name: name)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(name).font(.body.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Text(timeLabel(thread.date))
                        .font(.caption2).foregroundColor(.secondary)
                }
                HStack {
                    Text(thread.messages.last?.body ?? "")
                        .font(.subheadline).foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if thread.unread > 0 {
                        Text("\(thread.unread)")
                            .font(.caption2.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(Color.blue))
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func timeLabel(_ ms: Double) -> String {
        guard ms > 0 else { return "" }
        let d = Date(timeIntervalSince1970: ms / 1000)
        if Calendar.current.isDateInToday(d) {
            return DateFormatter.cachedTime.string(from: d)
        }
        return DateFormatter.cachedDay.string(from: d)
    }
}

struct AvatarView: View {
    var name: String
    var body: some View {
        ZStack {
            Circle().fill(colorFor(name))
            Text(String(name.prefix(1)).uppercased())
                .font(.body.weight(.semibold)).foregroundColor(.white)
        }
        .frame(width: 40, height: 40)
    }

    private func colorFor(_ s: String) -> Color {
        let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .indigo]
        // UNSIGNED fold: wrapping Int arithmetic can go NEGATIVE for emoji-heavy
        // names (crash law: negative modulo → index out of range → brk 1).
        var h: UInt = 0
        for ch in s.unicodeScalars { h = (h &* 31 &+ UInt(ch.value)) }
        return palette[Int(h % UInt(palette.count))]
    }
}

struct ChatView: View {
    var address: String
    @ObservedObject var bridge = Bridge.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var composerFocus: Bool

    var thread: SBThread? { bridge.threads.first(where: { $0.address == address }) }

    var body: some View {
        VStack(spacing: 0) {
            if !bridge.linked { LinkBanner().padding(.top, 6) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(thread?.messages ?? []) { m in
                            BubbleView(msg: m).id(m.id)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                }
                .onChange(of: thread?.messages.count ?? 0) { _ in
                    if let last = thread?.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onAppear {
                    if let last = thread?.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            composer
        }
        .navigationTitle(title())
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { bridge.setViewing(address) }
        .onDisappear { bridge.setViewing("") }
    }

    private func title() -> String {
        if let th = thread, !th.name.isEmpty { return th.name }
        return bridge.resolveName(address) ?? address
    }

    private var composer: some View {
        HStack(spacing: 10) {
            TextField("Message", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                .focused($composerFocus)
            Button {
                let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { return }
                draft = ""
                bridge.sendSMS(address, body)
                appendOptimistic(body)
                composerFocus = false
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(draft.isEmpty ? Color.gray : Color.blue)
            }
            .disabled(draft.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Outgoing messages appear instantly; sms.sent ack + the next sync confirm.
    private func appendOptimistic(_ body: String) {
        guard let i = bridge.threads.firstIndex(where: { $0.address == address }) else { return }
        let now = Date().timeIntervalSince1970 * 1000
        bridge.threads[i].messages.append(
            SBMessage(id: "local-\(now)", dir: "out", body: body, date: now))
        bridge.threads[i].date = now
    }
}

struct BubbleView: View {
    var msg: SBMessage
    var isOut: Bool { msg.dir == "out" }

    var body: some View {
        HStack {
            if isOut { Spacer(minLength: 48) }
            VStack(alignment: isOut ? .trailing : .leading, spacing: 2) {
                Text(msg.body)
                    .font(.body)
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .background(isOut ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.regularMaterial),
                                in: RoundedRectangle(cornerRadius: 18))
                    .foregroundColor(isOut ? .white : .primary)
                Text(DateFormatter.cachedTime.string(from: Date(timeIntervalSince1970: msg.date / 1000)))
                    .font(.system(size: 10)).foregroundColor(.secondary)
            }
            if !isOut { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: isOut ? .trailing : .leading)
    }
}

struct NewMessageView: View {
    @ObservedObject var bridge = Bridge.shared
    @Environment(\.dismiss) private var dismiss
    @State private var to = ""
    @State private var msgText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("To") {
                    TextField("Phone number", text: $to)
                        .keyboardType(.phonePad)
                }
                Section("Message") {
                    TextField("Text message", text: $msgText, axis: .vertical).lineLimit(3...6)
                }
                if !bridge.contacts.isEmpty {
                    Section("Contacts") {
                        ForEach(bridge.contacts) { c in
                            Button { to = c.num } label: {
                                HStack {
                                    Text(c.name.isEmpty ? c.num : c.name)
                                    Spacer()
                                    Text(c.num).font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("New Message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Send") {
                        let t = to.trimmingCharacters(in: .whitespaces)
                        let b = msgText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty, !b.isEmpty else { return }
                        bridge.sendSMS(t, b)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Recents

struct RecentsView: View {
    @ObservedObject var bridge = Bridge.shared

    var body: some View {
        NavigationStack {
            Group {
                if bridge.recents.isEmpty {
                    VStack(spacing: 10) {
                        LinkBanner()
                        Spacer()
                        Image(systemName: "clock.fill").font(.system(size: 42)).foregroundColor(.gray)
                        Text("No recent calls").foregroundColor(.gray)
                        Spacer()
                    }
                } else {
                    List {
                        LinkBanner().listRowSeparator(.hidden).listRowBackground(Color.clear)
                        ForEach(bridge.recents) { r in
                            HStack(spacing: 12) {
                                Image(systemName: icon(r))
                                    .foregroundColor(r.missed ? .red : .green)
                                    .frame(width: 26)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bridge.resolveName(r.number) ?? r.number)
                                        .foregroundColor(r.missed ? .red : .primary)
                                        .font(.body.weight(.semibold))
                                    HStack(spacing: 6) {
                                        Image(systemName: r.dir == "out" ? "arrow.up.right" : "arrow.down.left")
                                            .font(.caption2)
                                        Text(r.dir == "out" ? "Outgoing" : "Incoming")
                                        if !r.dur.isEmpty { Text("· \(r.dur)") }
                                    }
                                    .font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                Text(DateFormatter.cachedDay.string(from: Date(timeIntervalSince1970: r.date / 1000)))
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            .swipeActions {
                                Button { bridge.dial(r.number) } label: {
                                    Label("Call", systemImage: "phone.fill")
                                }
                                .tint(.green)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Recents")
        }
    }

    private func icon(_ r: CallRecord) -> String {
        if r.missed { return "phone.badge.xmark" }
        return r.dir == "out" ? "phone.arrow.up.right.fill" : "phone.arrow.down.left.fill"
    }
}

// MARK: - Keypad

struct KeypadView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var digits = ""

    private let keys: [(String, String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"), ("4", "GHI"), ("5", "JKL"),
        ("6", "MNO"), ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"), ("*", ""), ("0", "+"), ("#", "")
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 4) {
                LinkBanner()
                Spacer(minLength: 0)
                Text(digits.isEmpty ? " " : digits)
                    .font(.system(size: 34, weight: .light))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 28)
                    .frame(height: 56)
                if !digits.isEmpty {
                    HStack {
                        Spacer()
                        Button {
                            if !digits.isEmpty { digits.removeLast() }
                        } label: {
                            Image(systemName: "delete.left").font(.title3)
                        }
                        .padding(.trailing, 36)
                    }
                    .frame(height: 22)
                } else {
                    Text("Dial any number — it rings on your Android SIM")
                        .font(.footnote).foregroundColor(.secondary)
                        .frame(height: 22)
                }
                Spacer(minLength: 0)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 14) {
                    ForEach(keys, id: \.0) { k in
                        Button {
                            digits += k.0
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            VStack(spacing: 0) {
                                Text(k.0).font(.system(size: 32, weight: .light))
                                if !k.1.isEmpty {
                                    Text(k.1).font(.system(size: 9, weight: .semibold)).tracking(2)
                                } else { Text(" ").font(.system(size: 9)) }
                            }
                            .frame(width: 74, height: 74)
                            .background(.quaternary, in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 36)
                Spacer(minLength: 0)
                HStack {
                    Spacer()
                    Button {
                        let num = digits.trimmingCharacters(in: .whitespaces)
                        guard !num.isEmpty else { return }
                        bridge.dial(num)
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 74, height: 74)
                            .background(digits.isEmpty ? Color.green.opacity(0.4) : Color.green, in: Circle())
                    }
                    .disabled(digits.isEmpty)
                    Spacer()
                }
                Spacer(minLength: 0)
            }
            .navigationTitle("")
        }
    }
}

// MARK: - Contacts

struct ContactsView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var showAdd = false

    var body: some View {
        NavigationStack {
            Group {
                if bridge.contacts.isEmpty {
                    VStack(spacing: 10) {
                        LinkBanner()
                        Spacer()
                        Image(systemName: "person.2.fill").font(.system(size: 42)).foregroundColor(.gray)
                        Text("No contacts on the Android").foregroundColor(.gray)
                        Spacer()
                    }
                } else {
                    List {
                        LinkBanner().listRowSeparator(.hidden).listRowBackground(Color.clear)
                        ForEach(bridge.contacts.sorted { $0.name < $1.name }) { c in
                            NavigationLink {
                                ContactDetailView(contact: c)
                            } label: {
                                HStack(spacing: 12) {
                                    AvatarView(name: c.name.isEmpty ? c.num : c.name)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(c.name.isEmpty ? c.num : c.name).font(.body.weight(.semibold))
                                        Text(c.num).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Contacts")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showAdd) { AddContactView() }
        }
    }
}

struct ContactDetailView: View {
    var contact: SBContact
    @ObservedObject var bridge = Bridge.shared
    @State private var smsText = ""

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    VStack(spacing: 8) {
                        AvatarView(name: contact.name.isEmpty ? contact.num : contact.name)
                            .frame(width: 64, height: 64)
                        Text(contact.name.isEmpty ? contact.num : contact.name).font(.title3.weight(.semibold))
                        Text(contact.num).font(.footnote).foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 6)
            }
            Section {
                Button {
                    bridge.dial(contact.num)
                } label: {
                    Label("Call via Android SIM", systemImage: "phone.fill").foregroundColor(.green)
                }
            }
            Section("Send message") {
                TextField("Message", text: $smsText, axis: .vertical).lineLimit(2...5)
                Button {
                    let b = smsText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !b.isEmpty else { return }
                    bridge.sendSMS(contact.num, b)
                    smsText = ""
                    bridge.toast = "Message sent"
                } label: {
                    Label("Send", systemImage: "arrow.up.circle.fill").foregroundColor(.blue)
                }
                .disabled(smsText.isEmpty)
            }
        }
        .navigationTitle("Contact")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AddContactView: View {
    @ObservedObject var bridge = Bridge.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var num = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Contact") {
                    TextField("Name", text: $name)
                    TextField("Phone number", text: $num).keyboardType(.phonePad)
                }
            }
            .navigationTitle("New Contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        let n = name.trimmingCharacters(in: .whitespaces)
                        let p = num.trimmingCharacters(in: .whitespaces)
                        guard !n.isEmpty, !p.isEmpty else { return }
                        bridge.addContact(name: n, num: p)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var showLog = false

    var body: some View {
        NavigationStack {
            Form {
                // LIVE status card (docked here since 3.85 — now native)
                Section("Android phone") {
                    HStack(spacing: 12) {
                        Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                            .font(.system(size: 30)).foregroundColor(.blue)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(bridge.status.device.isEmpty ? "Android device" : bridge.status.device)
                                .font(.body.weight(.semibold))
                            HStack(spacing: 6) {
                                Circle().fill(bridge.linked ? Color.green : Color.orange).frame(width: 8, height: 8)
                                Text(bridge.linked ? "LIVE · connected" : "connecting…")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    statusRow("Battery", icon: "battery.100",
                              text: bridge.status.battery >= 0
                                ? "\(bridge.status.battery)%\(bridge.status.charging ? " · charging" : "")" : "—")
                    statusRow("Signal", icon: "antenna.radiowaves.left.and.right",
                              text: bridge.status.signal >= 0 ? "\(bridge.status.signal) bars" : "—")
                    statusRow("SIM line", icon: "simcard",
                              text: bridge.status.sim.isEmpty ? "— \(bridge.status.simCount) SIM(s)" : "\(bridge.status.sim) · \(bridge.status.simCount) SIM(s)")
                    // 3.87 parity: mobile data / hotspot switches viewable from the iPhone
                    HStack(spacing: 10) {
                        chip("Mobile data", on: bridge.status.mobileData, onIcon: "antenna.radiowaves.left.and.right", offIcon: "antenna.radiowaves.left.and.right.slash")
                        chip("Hotspot", on: bridge.status.hotspotOn, onIcon: "wifi", offIcon: "wifi.slash")
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }

                Section("Find my phone") {
                    Button {
                        bridge.ringDevice()
                    } label: {
                        Label("Ring my Android (even on silent)", systemImage: "bell.fill").foregroundColor(.primary)
                    }
                    Button {
                        bridge.buzzDevice()
                    } label: {
                        Label("Buzz my Android", systemImage: "iphone.radiowaves.left.and.right").foregroundColor(.primary)
                    }
                }

                Section("Call audio") {
                    HStack {
                        Label("HD call audio", systemImage: "hifispeaker.2")
                        Spacer()
                        Text(bridge.hdLive ? "live" : "relay mode")
                            .font(.caption).foregroundColor(bridge.hdLive ? .green : .secondary)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Your voice: iPhone mic → Android speaker → into the call (relay — this ROM blocks the raw engine).")
                        Text("Their voice: reaches this phone ONLY while the ANDROID CALL IS ON SPEAKERPHONE — the Android's mic then hears them and streams here. Do not turn the Android speakerphone off during a call.")
                        Text("Keep the two phones close to each other while talking.")
                    }
                    .font(.caption).foregroundColor(.secondary)
                }

                Section("Wake push (no cloud)") {
                    Button { bridge.testPush() } label: {
                        Label("Send test notification", systemImage: "bell.badge").foregroundColor(.primary)
                    }
                    Button { bridge.testCallPush() } label: {
                        Label("Test call push", systemImage: "phone.badge.checkmark").foregroundColor(.primary)
                    }
                    Text("\(bridge.status.pushStatus.isEmpty ? "—" : bridge.status.pushStatus) · \(bridge.status.pushSubs) subscriber(s)")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("Connection") {
                    Button { showLog = true } label: {
                        Label("Connection log", systemImage: "doc.text.magnifyingglass").foregroundColor(.primary)
                    }
                    Button(role: .destructive) {
                        AppDelegate.shared?.forgetFlowNative()
                    } label: {
                        Label("Forget Android phone", systemImage: "xmark.circle")
                    }
                }

                Section {
                    Text("SIMBridge \(AppInfo.version) — your Android SIM, usable from your iPhone. Direct local connection, no cloud, no server.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showLog) { LogSheet() }
        }
    }

    private func statusRow(_ title: String, icon: String, text: String) -> some View {
        HStack {
            Label(title, systemImage: icon).foregroundColor(.primary)
            Spacer()
            Text(text).foregroundColor(.secondary).font(.callout)
        }
    }

    @ViewBuilder
    private func chip(_ title: String, on: Bool, onIcon: String, offIcon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: on ? onIcon : offIcon).font(.caption)
            Text(title).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(on ? Color.green.opacity(0.16) : Color.gray.opacity(0.14),
                    in: Capsule())
        .foregroundColor(on ? .green : .secondary)
    }
}

struct LogSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                Text(ConnectionLog.shared.text.isEmpty ? "No entries yet." : ConnectionLog.shared.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .navigationTitle("Connection log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }
}

// MARK: - OTP card

struct OTPCardView: View {
    var otp: OTPInfo
    @ObservedObject var bridge = Bridge.shared
    @State private var copied = false

    var body: some View {
        VStack {
            Spacer()
            Button {
                UIPasteboard.general.string = otp.code
                copied = true
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { bridge.otp = nil }
            } label: {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(copied ? "COPIED ✓" : "CODE — tap to copy")
                            .font(.caption.weight(.semibold)).tracking(0.6)
                            .foregroundColor(.green)
                        Text(otp.code)
                            .font(.system(size: 36, weight: .heavy, design: .rounded))
                            .kerning(4)
                            .foregroundColor(.white)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc.fill")
                            .font(.title3).foregroundColor(.green)
                        Text(bridge.resolveName(otp.from) ?? otp.from)
                            .font(.caption2).foregroundColor(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(16)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.green.opacity(0.5), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                .padding(.horizontal, 14)
            }
            .buttonStyle(.plain)
            .padding(.bottom, 40)
        }
    }
}

// MARK: - Call overlay (native call screen + DTMF)

struct CallOverlayView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var dtmfOpen = false
    @State private var lastDigit: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer(minLength: 20)
                // glass who-card
                VStack(spacing: 6) {
                    Text(bridge.call.isLive ? whoLabel() : "")
                        .font(.caption.weight(.medium)).tracking(0.8)
                        .foregroundColor(.white.opacity(0.6))
                    Text(whoName())
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(whoSub())
                        .font(.callout).foregroundColor(.white.opacity(0.65))
                }
                .padding(.horizontal, 30)
                .padding(.vertical, 18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26))
                .padding(.horizontal, 30)
                Spacer()

                if bridge.call.isOnActiveCall && dtmfOpen {
                    DTMFGrid { d in
                        bridge.sendDTMF(d)
                        lastDigit = d
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            if lastDigit == d { lastDigit = nil }
                        }
                    }
                    .padding(.horizontal, 40)
                    Spacer()
                } else {
                    Spacer()
                }

                if bridge.call.isDialing {
                    // outgoing — one red cancel; the offhook event flips to active
                    CircleButton(icon: "phone.down.fill", color: .red, size: 76) {
                        bridge.endCall()
                    }
                    .padding(.bottom, 60)
                } else if bridge.call.isRinging {
                    // incoming — classic iOS answer/decline pair
                    HStack(spacing: 84) {
                        CircleButton(icon: "phone.down.fill", color: .red, size: 76) {
                            bridge.endCall()
                        }
                        CircleButton(icon: "phone.fill", color: .green, size: 76) {
                            bridge.answer()
                            AudioEngine.shared.start()
                        }
                    }
                    .padding(.bottom, 60)
                } else if bridge.call.isOnActiveCall {
                    // grid: mute / keypad / speaker
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 18) {
                        GridBtn(icon: "mic.slash.fill", label: "mute", active: bridge.callMuted) {
                            bridge.setMute(!bridge.callMuted)
                        }
                        GridBtn(icon: "circle.grid.3x3.fill", label: "keypad", active: dtmfOpen) {
                            withAnimation(.easeInOut(duration: 0.18)) { dtmfOpen.toggle() }
                        }
                        GridBtn(icon: "speaker.wave.3.fill", label: "speaker", active: bridge.callSpeaker) {
                            bridge.setSpeaker(!bridge.callSpeaker)
                        }
                    }
                    .padding(.horizontal, 44)
                    CircleButton(icon: "phone.down.fill", color: .red, size: 72) {
                        bridge.endCall()
                    }
                    .padding(.top, 26).padding(.bottom, 50)
                }
            }
        }
    }

    private func whoName() -> String {
        switch bridge.call {
        case .dialing(let n, let nm): return nm ?? (n.isEmpty ? "Unknown" : n)
        case .ringing(let n, let nm): return nm ?? (n.isEmpty ? "Unknown" : n)
        case .active(let n, let nm, _): return nm ?? (n.isEmpty ? "Unknown" : n)
        case .idle: return ""
        }
    }

    private func whoLabel() -> String {
        switch bridge.call {
        case .dialing: return "CALLING · VIA ANDROID SIM"
        case .ringing: return "INCOMING CALL · VIA ANDROID SIM"
        case .active: return "CONNECTED · VIA ANDROID SIM"
        case .idle: return ""
        }
    }

    private func whoSub() -> String {
        switch bridge.call {
        case .dialing(let n, _): return n.isEmpty ? "" : n
        case .ringing(let n, _): return n.isEmpty ? "" : n
        case .active(let n, _, let t):
            let mm = String(format: "%02d", t / 60)
            let ss = String(format: "%02d", t % 60)
            return n.isEmpty ? "\(mm):\(ss)" : "\(n) · \(mm):\(ss)"
        case .idle: return ""
        }
    }
}

struct DTMFGrid: View {
    var onKey: (String) -> Void
    private let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 26), count: 3), spacing: 16) {
            ForEach(keys, id: \.self) { k in
                Button { onKey(k) } label: {
                    Text(k)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundColor(.white)
                        .frame(width: 70, height: 70)
                        .background(.quinary, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct CircleButton: View {
    var icon: String
    var color: Color
    var size: CGFloat
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * 0.38))
                .foregroundColor(.white)
                .frame(width: size, height: size)
                .background(color, in: Circle())
        }
        .buttonStyle(.plain)
    }
}

struct GridBtn: View {
    var icon: String
    var label: String
    var active: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(active ? .black : .white)
                    .frame(width: 62, height: 62)
                    .background(active ? Color.white : Color.white.opacity(0.16), in: Circle())
                Text(label).font(.caption2).foregroundColor(.white.opacity(0.75))
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - shared formatters

extension DateFormatter {
    static let cachedTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    static let cachedDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()
}

extension AppInfo {
    static var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "v\(v) (\(b))"
    }
}

// MARK: - app info

enum AppInfo { }
