import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

// MARK: ============================================================
//  ROOT — Apple-Phone-style tab bar + global overlays (OTP / call)
// ============================================================

struct RootView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var toastHold: String?
    @State private var selectedTab = 1
    @State private var kbUp = false

    var body: some View {
        ZStack {
            // ---- tab content (native bar hidden; custom floating glass bar below) ----
            ZStack {
                MessagesView()
                    .opacity(selectedTab == 0 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 0)
                RecentsView()
                    .opacity(selectedTab == 1 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 1)
                KeypadView()
                    .opacity(selectedTab == 2 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 2)
                ContactsView()
                    .opacity(selectedTab == 3 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 3)
                FilesTabView()
                    .opacity(selectedTab == 4 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 4)
                SettingsView()
                    .opacity(selectedTab == 5 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 5)
            }
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: kbUp ? 0 : 74) }

            // toast — small acknowledgement chips (send/dtmf/ring/buzz)
            if let msg = bridge.toast {
                VStack {
                    Spacer()
                    Text(msg)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(radius: 8)
                        .padding(.bottom, 96)
                }
                .transition(.opacity)
            }

            // OTP chip — the bank code, big and tappable
            if let otp = bridge.otp {
                OTPCardView(otp: otp)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // full-screen call overlay (dialing / ringing / active)
            if bridge.call.isLive {
                CallOverlayView()
                    .transition(.opacity)
                    .zIndex(10)
            }

            // floating glass tab bar — hidden during calls, while typing, and inside a conversation
            if !bridge.call.isLive && !kbUp && bridge.viewedAddress.isEmpty {
                VStack {
                    Spacer()
                    GlassTabBar(selected: $selectedTab)
                }
                .transition(.opacity)
                .zIndex(11)
            }
        }
        .tint(.blue)
        .onChange(of: bridge.pendingChatAddress) { addr in
            // NOTIF-TAP LAW: SMS banner tapped → show the Messages tab;
            // MessagesView consumes the address and pushes the chat.
            if !addr.isEmpty { selectedTab = 0 }
        }
        .onChange(of: bridge.pendingTab) { t in
            if let t { selectedTab = t; bridge.pendingTab = nil }
        }
        .animation(.easeInOut(duration: 0.2), value: bridge.toast)
        .animation(.easeInOut(duration: 0.25), value: bridge.otp?.id)
        .animation(.easeInOut(duration: 0.2), value: bridge.call.isLive)
        .animation(.easeInOut(duration: 0.15), value: kbUp)
        .animation(.easeInOut(duration: 0.18), value: selectedTab)   // cross-fade between tabs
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
            selectedTab = 0   // jump to Messages so the thread is right there
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                if let o = bridge.otp, Date().timeIntervalSince(o.at) > 119 { bridge.otp = nil }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            kbUp = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            kbUp = false
        }
    }
}

// MARK: - Floating glass tab bar (iOS liquid-glass: translucent capsule,
//  sliding selection pill, spring morph between tabs)

struct GlassTabBar: View {
    @Binding var selected: Int
    @Namespace private var pillNS

    var body: some View {
        HStack(spacing: 0) {
            tabBtn(0, "message.fill", "Messages")
            tabBtn(1, "clock.fill", "Recents")
            tabBtn(2, "circle.grid.3x3.fill", "Keypad")
            tabBtn(3, "person.crop.circle.fill", "Contacts")
            tabBtn(4, "folder.fill", "Files")
            tabBtn(5, "gearshape.fill", "Settings")
        }
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(.ultraThinMaterial)
                .opacity(0.72)                       // true liquid-glass translucency
        )
        .overlay(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(
                    LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.08)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.6
                )
        )
        .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
        .padding(.horizontal, 18)
    }

    private func tabBtn(_ tag: Int, _ icon: String, _ label: String) -> some View {
        Button {
            guard selected != tag else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                selected = tag
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .semibold))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background {
                if selected == tag {
                    // iOS-26-style glass bubble that SLIDES between tabs
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
                        .matchedGeometryEffect(id: "pill", in: pillNS)
                }
            }
            .foregroundColor(selected == tag ? .blue : Color(UIColor.systemGray))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Connection banner (kept for chat/settings contexts)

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

// MARK: ============================================================
//  FAVORITES — Apple Phone tab 1 (starred contacts, quick dial)
// ============================================================

final class FavoritesStore: ObservableObject {
    static let shared = FavoritesStore()
    @Published var entries: [String] = []   // "num|name|label"
    private let key = "sb_favorites"

    init() {
        entries = UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    func isFav(_ num: String) -> Bool {
        entries.contains { $0.components(separatedBy: "|").first == num }
    }

    func toggle(_ num: String, name: String, label: String) {
        if isFav(num) {
            entries.removeAll { $0.components(separatedBy: "|").first == num }
        } else {
            entries.append([num, name, label].joined(separator: "|"))
        }
        UserDefaults.standard.set(entries, forKey: key)
    }

    var parsed: [(num: String, name: String, label: String)] {
        entries.map {
            let p = $0.components(separatedBy: "|")
            return (p.count > 0 ? p[0] : "", p.count > 1 ? p[1] : "", p.count > 2 ? p[2] : "")
        }
    }
}

struct FavoritesView: View {
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var favs = FavoritesStore.shared

    var body: some View {
        NavigationStack {
            Group {
                if favs.parsed.isEmpty {
                    VStack(spacing: 10) {
                        LinkBanner()
                        Spacer()
                        Image(systemName: "star").font(.system(size: 44)).foregroundColor(.gray.opacity(0.7))
                        Text("No Favorites").font(.title3.weight(.semibold)).foregroundColor(.gray)
                        Text("Tap a contact, then ★ Add to Favorites.")
                            .font(.footnote).foregroundColor(.gray.opacity(0.8))
                        Spacer()
                    }
                } else {
                    List {
                        LinkBanner().listRowSeparator(.hidden).listRowBackground(Color.clear)
                        ForEach(Array(favs.parsed.enumerated()), id: \.offset) { _, f in
                            Button { bridge.dial(f.num) } label: {
                                HStack(spacing: 12) {
                                    AvatarView(name: f.name.isEmpty ? f.num : f.name)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(f.name.isEmpty ? f.num : f.name)
                                            .font(.body.weight(.semibold)).foregroundColor(.primary)
                                        if !f.label.isEmpty {
                                            Text(f.label).font(.caption).foregroundColor(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "info.circle").foregroundColor(.blue)
                                }
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    favs.toggle(f.num, name: f.name, label: f.label)
                                } label: { Label("Remove from Favorites", systemImage: "star.slash") }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Favorites")
        }
    }
}

// MARK: ============================================================
//  RECENTS — Apple Phone tab 2 (All/Missed pill, search, (i) cards)
// ============================================================

struct RecentsView: View {
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var local = MsgLocalStore.shared
    @State private var missedOnly = false
    @State private var search = ""
    @State private var detail: CallRecord?
    @State private var editMode = false
    @State private var selected: Set<String> = []
    @State private var showClearAll = false

    private var filtered: [CallRecord] {
        var list = bridge.recents.filter { !local.hiddenRecents.contains($0.id) }
        if missedOnly { list = list.filter { $0.missed } }
        if !search.isEmpty {
            let q = search.lowercased()
            list = list.filter {
                (bridge.resolveName($0.number) ?? "").lowercased().contains(q) || $0.number.contains(search)
            }
        }
        return list
    }

    var body: some View {
        NavigationStack {
            List {
                LinkBanner().listRowSeparator(.hidden).listRowBackground(Color.clear)
                ForEach(filtered) { r in
                    rowView(r)
                }
                if filtered.isEmpty {
                    VStack(spacing: 8) {
                        Text(missedOnly ? "No Missed Calls" : "No Recent Calls")
                            .foregroundColor(.gray).padding(.top, 40)
                    }
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search")
            .navigationTitle("Recents")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(editMode ? "Done" : "Edit") {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            editMode.toggle()
                            if !editMode { selected = [] }
                        }
                    }
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 0) {
                        segBtn("All", active: !missedOnly) { missedOnly = false }
                        segBtn("Missed", active: missedOnly) { missedOnly = true }
                    }
                    .background(.quaternary, in: Capsule())
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if editMode {
                        Button { showClearAll = true } label: {
                            Text("Clear All").foregroundColor(.red)
                        }
                        .disabled(filtered.isEmpty)
                    }
                }
            }
            .confirmationDialog("Clear All Recents?", isPresented: $showClearAll,
                                titleVisibility: .visible) {
                Button("Clear All", role: .destructive) {
                    local.hideRecents(filtered.map(\.id))
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
                Button("Cancel", role: .cancel) { }
            }
            .overlay(alignment: .bottom) {
                if editMode {
                    HStack {
                        Spacer()
                        Button {
                            local.hideRecents(Array(selected))
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            selected = []
                        } label: {
                            Label("Delete", systemImage: "trash.fill")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .background(.regularMaterial, in: Capsule())
                                .shadow(radius: 6)
                        }
                        .buttonStyle(.plain)
                        .tint(.red)
                        .disabled(selected.isEmpty)
                        .opacity(selected.isEmpty ? 0.4 : 1)
                    }
                    .padding(.horizontal, 22).padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.18), value: editMode)
            .animation(.easeInOut(duration: 0.15), value: selected)
            .navigationDestination(item: $detail) { r in
                CallDetailView(record: r)
            }
        }
    }

    @ViewBuilder
    private func rowView(_ r: CallRecord) -> some View {
        if editMode {
            HStack(spacing: 10) {
                SelectCircle(on: selected.contains(r.id))
                RecentRow(record: r, name: bridge.resolveName(r.number)) {
                    toggleSel(r.id)
                }
            }
        } else {
            RecentRow(record: r, name: bridge.resolveName(r.number)) {
                detail = r
            }
        }
    }

    private func toggleSel(_ id: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    @ViewBuilder
    private func segBtn(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(active ? Color(UIColor.systemBackground) : Color.clear, in: Capsule())
                .foregroundColor(active ? .primary : .secondary)
        }
        .buttonStyle(.plain)
    }
}

struct RecentRow: View {
    var record: CallRecord
    var name: String?
    var onInfo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: name ?? record.number)
            VStack(alignment: .leading, spacing: 2) {
                Text(name ?? record.number)
                    .font(.body.weight(.semibold))
                    .foregroundColor(record.missed ? .red : .primary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: record.dir == "out" ? "arrow.up.right" : "arrow.down.left")
                        .font(.caption2)
                    Text(record.dir == "out" ? "Outgoing" : "Incoming")
                    if !record.dur.isEmpty { Text("· \(record.dur)") }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(dayLabel(record.date))
                    .font(.callout).foregroundColor(.secondary)
                Button(action: onInfo) {
                    Image(systemName: "info.circle")
                        .font(.body).foregroundColor(.blue)
                }
                .buttonStyle(.plain)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // Apple behavior: tapping the row shows the info card; the (i) too.
            onInfo()
        }
    }

    private func dayLabel(_ ms: Double) -> String {
        guard ms > 0 else { return "" }
        let d = Date(timeIntervalSince1970: ms / 1000)
        if Calendar.current.isDateInToday(d) { return DateFormatter.cachedTime.string(from: d) }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday" }
        return DateFormatter.cachedDay.string(from: d)
    }
}

/// Apple-Phone-style call detail card (glass sections, callback buttons).
struct CallDetailView: View {
    var record: CallRecord
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var favs = FavoritesStore.shared
    @Environment(\.dismiss) private var dismiss

    private var number: String { record.number }
    private var display: String { bridge.resolveName(number) ?? number }
    private var history: [CallRecord] {
        bridge.recents.filter { bridge.normalized($0.number) == bridge.normalized(number) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(spacing: 10) {
                    AvatarView(name: display)
                        .frame(width: 72, height: 72)
                        .font(.system(size: 30, weight: .semibold))
                    Text(display).font(.title3.weight(.bold))
                    Text(number).font(.callout).foregroundColor(.secondary)
                }
                .padding(.top, 8)

                // action row
                HStack(spacing: 22) {
                    actionBtn("message.fill", label: "Message") {
                        bridge.toast = "Open the Messages tab to text \(display)"
                    }
                    actionBtn("phone.fill", label: "Call") { bridge.dial(number) }
                    actionBtn("video.fill", label: "Video") { bridge.dial(number) }
                    actionBtn(favs.isFav(number) ? "star.fill" : "star", label: "Favorite") {
                        favs.toggle(number, name: display, label: "")
                    }
                    .tint(favs.isFav(number) ? .yellow : .blue)
                }
                .padding(.vertical, 6)

                // numbers / identity card
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("phone").font(.subheadline)
                        Text("RECENT").font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                        Spacer()
                    }
                    .padding(12)
                    Divider().padding(.leading, 12)
                    HStack {
                        Text(number).font(.body.weight(.medium))
                        Spacer()
                        Button { bridge.dial(number) } label: {
                            Image(systemName: "phone.fill").foregroundColor(.blue)
                        }
                    }
                    .padding(12)
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))

                // call history for this number
                if !history.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Call History").font(.headline).padding(12)
                        ForEach(history) { r in
                            Divider().padding(.leading, 12)
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.dir == "out" ? "Outgoing Call" : (r.missed ? "Missed Call" : "Incoming Call"))
                                        .font(.body)
                                        .foregroundColor(r.missed ? .red : .primary)
                                    if !r.dur.isEmpty { Text(r.dur).font(.caption).foregroundColor(.secondary) }
                                }
                                Spacer()
                                Text(DateFormatter.cachedDateTime.string(from: Date(timeIntervalSince1970: r.date / 1000)))
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            .padding(12)
                        }
                    }
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { Text("Edit").foregroundColor(.blue) }
        }
    }

    @ViewBuilder
    private func actionBtn(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.title3)
                Text(label).font(.caption2)
            }
            .frame(width: 64, height: 54)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .foregroundColor(.blue)
    }
}

// MARK: ============================================================
//  KEYPAD — Apple Phone tab (digits + live contact suggestions)
// ============================================================

struct KeypadView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var digits = ""
    @State private var showAddContact = false

    private let gridCols = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    private let keys: [(String, String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"), ("4", "GHI"), ("5", "JKL"),
        ("6", "MNO"), ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"), ("*", ""), ("0", "+"), ("#", "")
    ]

    private var matches: [SBContact] {
        guard !digits.isEmpty else { return [] }
        let d = String(digits.filter { $0.isNumber })
        var out = bridge.contacts.filter { c in
            let n = bridge.normalized(c.num)
            return !d.isEmpty && (n.hasSuffix(d) || n.contains(d))
        }
        // T9-ish name match (latin letters only)
        let t9 = t9Digits(digits)
        if !t9.isEmpty {
            out += bridge.contacts.filter { c in t9Digits(c.name).hasPrefix(t9) }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.num).inserted }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 4) {
                LinkBanner()
                Spacer(minLength: 0)

                Text(digits.isEmpty ? " " : digits)
                    .font(.system(size: 36, weight: .light))
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .padding(.horizontal, 28)
                    .frame(height: 56)

                // Apple-style suggestion box under the digits
                if !matches.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(matches.prefix(1)) { c in
                            Button {
                                digits = c.num
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "person.crop.circle").foregroundColor(.secondary)
                                    Text(c.name.isEmpty ? c.num : c.name)
                                        .foregroundColor(.primary).lineLimit(1)
                                    Spacer()
                                    Text(c.num).foregroundColor(.secondary).font(.callout)
                                }
                                .padding(.horizontal, 14).padding(.vertical, 10)
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 40)
                            HStack {
                                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                                Text("\(max(matches.count - 1, 0)) More Result\(matches.count > 2 ? "s" : "")")
                                    .foregroundColor(.primary).font(.body)
                                Spacer()
                            }
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .opacity(matches.count > 1 ? 1 : 0)
                        }
                    }
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 24)
                    .frame(height: matches.count > 1 ? 92 : 46)
                } else if digits.isEmpty {
                    Text("")
                        .frame(height: 46)
                } else {
                    Text("")
                        .frame(height: 46)
                }

                Spacer(minLength: 0)

                LazyVGrid(columns: gridCols, spacing: 14) {
                    ForEach(keys, id: \.0) { k in
                        Button {
                            digits += k.0
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            VStack(spacing: 0) {
                                Text(k.0).font(.system(size: 34, weight: .light))
                                if !k.1.isEmpty {
                                    Text(k.1).font(.system(size: 9, weight: .semibold)).tracking(2)
                                } else { Text(" ").font(.system(size: 9)) }
                            }
                            .frame(width: 76, height: 76)
                            .background(.quaternary, in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 34)

                Spacer(minLength: 0)

                LazyVGrid(columns: gridCols, spacing: 0) {
                    Color.clear.frame(height: 76)
                    Button {
                        let num = digits.trimmingCharacters(in: .whitespaces)
                        guard !num.isEmpty else { return }
                        bridge.dial(num)
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 76, height: 76)
                            .background(digits.isEmpty ? Color.green.opacity(0.4) : Color.green, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(digits.isEmpty)
                    if !digits.isEmpty {
                        Button {
                            digits.removeLast()
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            Image(systemName: "delete.left")
                                .font(.title2).foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 76, maxHeight: 76)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Color.clear.frame(height: 76)
                    }
                }
                .padding(.horizontal, 34)
                .padding(.bottom, 58)      // keeps call/backspace clear of the floating tab bar
                Spacer(minLength: 0)
            }
            .navigationTitle("")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showAddContact = true } label: {
                        Image(systemName: "person.crop.circle.badge.plus")
                    }
                    .disabled(digits.filter { $0.isNumber }.isEmpty)
                }
            }
            .sheet(isPresented: $showAddContact) {
                AddContactView(prefill: digits)
            }
        }
    }

    private func t9Digits(_ s: String) -> String {
        let map: [Character: String] = ["a": "2", "b": "2", "c": "2", "d": "3", "e": "3", "f": "3",
                                        "g": "4", "h": "4", "i": "4", "j": "5", "k": "5", "l": "5",
                                        "m": "6", "n": "6", "o": "6", "p": "7", "q": "7", "r": "7", "s": "7",
                                        "t": "8", "u": "8", "v": "8", "w": "9", "x": "9", "y": "9", "z": "9"]
        return s.lowercased().compactMap { map[$0] }.joined()
    }
}

// MARK: ============================================================
//  CONTACTS — Apple Phone tab (sections + index rail + detail card)
// ============================================================

struct ContactsView: View {
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var favs = FavoritesStore.shared
    @State private var search = ""
    @State private var showAdd = false

    private struct Section_ { let letter: String; let items: [SBContact] }

    private var sections: [Section_] {
        let q = search.lowercased()
        var list = bridge.contacts
        if !q.isEmpty {
            list = list.filter {
                $0.name.lowercased().contains(q) || $0.num.contains(search)
            }
        }
        // merge duplicate names (multi-number people stay separate Apple-style rows? Apple shows one row per contact) → group by name
        var byName: [String: SBContact] = [:]
        var order: [String] = []
        for c in list.sorted(by: { $0.name.lowercased() < $1.name.lowercased() }) {
            let key = c.name.isEmpty ? c.num : c.name
            if byName[key] == nil { byName[key] = c; order.append(key) }
        }
        var buckets: [String: [SBContact]] = [:]
        for key in order {
            let c = byName[key]!
            let letter = firstLetter(key)
            buckets[letter, default: []].append(c)
        }
        return buckets.keys.sorted { a, b in
            let aLatin = a.first?.isLetter == true && a.first?.isASCII == true
            let bLatin = b.first?.isLetter == true && b.first?.isASCII == true
            if aLatin != bLatin { return aLatin }   // A–Z first, then Persian, then #
            if a == "#" { return false }
            if b == "#" { return true }
            return a < b
        }.map { Section_(letter: $0, items: buckets[$0]!) }
    }

    private func firstLetter(_ s: String) -> String {
        guard let f = s.first, let u = String(f).uppercased().first else { return "#" }
        if u.isLetter { return String(u).uppercased() }   // Latin + Persian letters keep their own section
        return "#"                                        // digits & symbols share ONE "#" bucket
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    LinkBanner().listRowSeparator(.hidden).listRowBackground(Color.clear)
                    if !favs.parsed.isEmpty {
                        Section(header: Text("Favorites")
                            .font(.title3.weight(.bold))
                            .foregroundColor(.primary)) {
                            ForEach(Array(favs.parsed.enumerated()), id: \.offset) { _, f in
                                NavigationLink {
                                    ContactDetailView(contact: SBContact(id: f.num,
                                                                         name: f.name.isEmpty ? f.num : f.name,
                                                                         num: f.num, label: f.label))
                                } label: {
                                    HStack(spacing: 12) {
                                        AvatarView(name: f.name.isEmpty ? f.num : f.name)
                                        Text(f.name.isEmpty ? f.num : f.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundColor(.primary)
                                        Spacer()
                                        Image(systemName: "star.fill")
                                            .font(.caption)
                                            .foregroundColor(.yellow)
                                    }
                                }
                            }
                        }
                    }
                    ForEach(sections, id: \.letter) { sec in
                        Section(header: Text(sec.letter)
                            .font(.title3.weight(.bold))
                            .foregroundColor(.primary)) {
                            Color.clear
                                .frame(width: 0, height: 0)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .id("sec-\(sec.letter)")   // scroll anchor INSIDE the section (header ids are unreliable)
                            ForEach(sec.items) { c in
                                NavigationLink {
                                    ContactDetailView(contact: c)
                                } label: {
                                    HStack(spacing: 12) {
                                        AvatarView(name: c.name.isEmpty ? c.num : c.name)
                                        Text(c.name.isEmpty ? c.num : c.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundColor(.primary)
                                    }
                                }
                            }
                        }
                    }
                    if sections.isEmpty {
                        VStack(spacing: 8) {
                            Text("No Contacts").foregroundColor(.gray).padding(.top, 40)
                        }
                        .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "Search")
                .overlay(alignment: .trailing) {
                    // Apple's A–Z index rail — tap or SLIDE a finger to jump sections
                    if sections.count > 1 {
                        IndexRail(letters: sections.map(\.letter)) { letter in
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo("sec-\(letter)", anchor: .top)
                            }
                        }
                        .padding(.trailing, 3)
                        .padding(.top, 2)
                        .padding(.bottom, 92)   // stays above the floating glass bar
                    }
                }
            }
            .navigationTitle("Contacts")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showAdd) { AddContactView(prefill: "") }
        }
    }
}

/// Right-edge section index rail (A–Z + Persian): tap or DRAG a finger to jump.
struct IndexRail: View {
    let letters: [String]
    var onPick: (String) -> Void
    @State private var lastIdx = -1

    var body: some View {
        GeometryReader { geo in
            let n = max(letters.count, 1)
            VStack(spacing: 0) {
                ForEach(letters, id: \.self) { l in
                    Text(l)
                        .font(.system(size: 11, weight: .semibold))
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .foregroundColor(.blue)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let idx = min(n - 1, max(0, Int(g.location.y / max(geo.size.height, 1) * Double(n))))
                        if idx != lastIdx {
                            lastIdx = idx
                            UISelectionFeedbackGenerator().selectionChanged()
                            onPick(letters[idx])
                        }
                    }
                    .onEnded { _ in lastIdx = -1 }
            )
        }
        .frame(width: 22)
    }
}

/// Apple-Phone-style contact detail (hero + glass action cards).
struct ContactDetailView: View {
    var contact: SBContact
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var favs = FavoritesStore.shared
    @State private var smsText = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(spacing: 10) {
                    AvatarView(name: contact.name.isEmpty ? contact.num : contact.name)
                        .frame(width: 72, height: 72)
                        .font(.system(size: 30, weight: .semibold))
                    Text(contact.name.isEmpty ? contact.num : contact.name)
                        .font(.title3.weight(.bold))
                }
                .padding(.top, 8)

                HStack(spacing: 22) {
                    detailAction("message.fill", "Message") {
                        bridge.sendSMS(contact.num, smsText.isEmpty ? "👋" : smsText)
                        bridge.toast = "Message sent to \(contact.name.isEmpty ? contact.num : contact.name)"
                        smsText = ""
                    }
                    detailAction("phone.fill", "Call") { bridge.dial(contact.num) }
                    detailAction("video.fill", "Video") { bridge.dial(contact.num) }
                    detailAction("mail.fill", "Mail") { bridge.toast = "Mail is not part of SIMBridge" }
                }
                .padding(.vertical, 6)

                // number card
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(contact.label.isEmpty ? "phone" : contact.label).font(.subheadline)
                        Spacer()
                    }
                    .padding(12)
                    Divider().padding(.leading, 12)
                    HStack {
                        Text(contact.num).font(.body.weight(.medium))
                        Spacer()
                        Button { bridge.dial(contact.num) } label: {
                            Image(systemName: "phone.fill").foregroundColor(.blue)
                        }
                    }
                    .padding(12)
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))

                // favorite row
                Button {
                    favs.toggle(contact.num, name: contact.name, label: contact.label)
                } label: {
                    HStack {
                        Image(systemName: favs.isFav(contact.num) ? "star.fill" : "star")
                            .foregroundColor(favs.isFav(contact.num) ? .yellow : .blue)
                        Text(favs.isFav(contact.num) ? "Remove from Favorites" : "Add to Favorites")
                            .foregroundColor(.blue)
                        Spacer()
                    }
                    .padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain)

                // quick SMS composer
                VStack(alignment: .leading, spacing: 8) {
                    Text("Send message").font(.headline)
                    TextField("Message text", text: $smsText, axis: .vertical)
                        .lineLimit(1...4)
                        .padding(10)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    Button {
                        let b = smsText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !b.isEmpty else { return }
                        bridge.sendSMS(contact.num, b)
                        smsText = ""
                        bridge.toast = "Message sent"
                    } label: {
                        Label("Send", systemImage: "arrow.up.circle.fill")
                            .foregroundColor(.blue)
                    }
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func detailAction(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.title3)
                Text(label).font(.caption2)
            }
            .frame(width: 64, height: 54)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .foregroundColor(.blue)
    }
}

// MARK: - Local (sync-proof) message/recents state: pins, read flags, deletions

final class MsgLocalStore: ObservableObject {
    static let shared = MsgLocalStore()
    @Published var pins: Set<String>          // pinned thread addresses (ordered display: pinned first)
    @Published var forcedRead: Set<String>    // threads forced unread=0 after every sync
    @Published var forcedUnread: Set<String>  // threads forced unread>=1 after every sync
    @Published var hiddenThreads: Set<String> // "deleted" conversations (stay dead across syncs)
    @Published var hiddenRecents: Set<String> // "deleted" recent-call ids (stay dead across syncs)

    private init() {
        let d = UserDefaults.standard
        pins = Set(d.stringArray(forKey: "sb_pins") ?? [])
        forcedRead = Set(d.stringArray(forKey: "sb_read") ?? [])
        forcedUnread = Set(d.stringArray(forKey: "sb_unread") ?? [])
        hiddenThreads = Set(d.stringArray(forKey: "sb_hidthr") ?? [])
        hiddenRecents = Set(d.stringArray(forKey: "sb_hidrec") ?? [])
    }

    private func save(_ v: Set<String>, _ key: String) {
        UserDefaults.standard.set(Array(v), forKey: key)
    }
    func togglePin(_ a: String) {
        if pins.contains(a) { pins.remove(a) } else { pins.insert(a) }
        save(pins, "sb_pins")
    }
    func markRead(_ a: String) { forcedRead.insert(a); forcedUnread.remove(a); save(forcedRead, "sb_read"); save(forcedUnread, "sb_unread") }
    func markUnread(_ a: String) { forcedUnread.insert(a); forcedRead.remove(a); save(forcedRead, "sb_read"); save(forcedUnread, "sb_unread") }
    func hideThread(_ a: String) { hiddenThreads.insert(a); save(hiddenThreads, "sb_hidthr") }
    func hideThreads(_ s: [String]) { hiddenThreads.formUnion(s); save(hiddenThreads, "sb_hidthr") }
    func hideRecent(_ id: String) { hiddenRecents.insert(id); save(hiddenRecents, "sb_hidrec") }
    func hideRecents(_ s: [String]) { hiddenRecents.formUnion(s); save(hiddenRecents, "sb_hidrec") }
}

/// iOS-style selection circle (empty ring / blue check).
struct SelectCircle: View {
    var on: Bool
    var body: some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 22))
            .foregroundColor(on ? .blue : Color(UIColor.systemGray3))
    }
}

// MARK: ============================================================
//  MESSAGES — Apple Messages-flavored list (avatars, select mode,
//  pins, read/unread, delete) — all functional on the local model
// ============================================================

struct MessagesView: View {
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var local = MsgLocalStore.shared
    @State private var showNew = false
    @State private var selectMode = false
    @State private var selected: Set<String> = []
    @State private var navPath: [String] = []
    @State private var showPinEditor = false

    private struct Row_ { let th: SBThread; let name: String; let pinned: Bool }

    private var rows: [Row_] {
        bridge.threads
            .filter { !local.hiddenThreads.contains($0.address) }
            .map { th in
                var t = th
                if local.forcedRead.contains(t.address) { t.unread = 0 }
                if local.forcedUnread.contains(t.address) { t.unread = max(t.unread, 1) }
                return Row_(th: t, name: display(t), pinned: local.pins.contains(t.address))
            }
            .sorted { a, b in
                if a.pinned != b.pinned { return a.pinned }   // pins on top
                return a.th.date > b.th.date
            }
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if rows.isEmpty {
                    VStack(spacing: 10) {
                        LinkBanner()
                        Spacer()
                        Image(systemName: "message").font(.system(size: 44)).foregroundColor(.gray.opacity(0.7))
                        Text("No Messages").font(.title3.weight(.semibold)).foregroundColor(.gray)
                        Spacer()
                    }
                } else {
                    List {
                        LinkBanner().listRowSeparator(.hidden).listRowBackground(Color.clear)
                        ForEach(rows, id: \.th.address) { r in
                            rowView(r)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(selectMode ? "Select Messages" : "Messages")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if selectMode {
                        Button { exitSelect() } label: {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title3).foregroundColor(.blue)
                        }
                    } else {
                        Button("Edit") { withAnimation(.easeInOut(duration: 0.18)) { selectMode = true } }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                }
            }
            .overlay(alignment: .bottom) {
                if selectMode {
                    HStack(spacing: 12) {
                        if selected.isEmpty {
                            pillBtn("Read All", icon: "envelope.open.fill", tint: .blue) {
                                for r in rows { local.markRead(r.th.address) }
                            }
                        } else {
                            pillBtn("Unread", icon: "envelope.badge.fill", tint: .blue) {
                                for a in selected { local.markUnread(a) }
                            }
                        }
                        Spacer()
                        pillBtn("Delete", icon: "trash.fill", tint: .red) {
                            local.hideThreads(Array(selected))
                            selected = []
                        }
                        .disabled(selected.isEmpty)
                        .opacity(selected.isEmpty ? 0.4 : 1)
                    }
                    .padding(.horizontal, 22).padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.18), value: selectMode)
            .animation(.easeInOut(duration: 0.15), value: selected)
            .navigationDestination(for: String.self) { addr in
                ChatView(address: addr)
            }
            .onChange(of: bridge.pendingChatAddress) { addr in
                // NOTIF-TAP LAW: a tapped SMS banner opens THAT chat. Consume
                // the pending address once (RootView already switched the tab).
                guard !addr.isEmpty else { return }
                if navPath.last != addr { navPath.append(addr) }
                bridge.pendingChatAddress = ""
            }
            .sheet(isPresented: $showNew) { NewMessageView() }
            .sheet(isPresented: $showPinEditor) { PinEditorView() }
            // NO onDisappear-setViewing here! (TAB-LAW, field IMG_3659/3662: this
            // fired when the chat was PUSHED — after ChatView.onAppear had set the
            // address — and wiped it, so the floating bar stayed over the chat.)
            // ChatView.onAppear/onDisappear own the viewing state now.
        }
    }

    @ViewBuilder
    private func rowView(_ r: Row_) -> some View {
        if selectMode {
            Button { toggleSel(r.th.address) } label: {
                HStack(spacing: 10) {
                    SelectCircle(on: selected.contains(r.th.address))
                    MessagesRow(thread: r.th, name: r.name)
                }
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: r.th.address) {
                MessagesRow(thread: r.th, name: r.name)
                    .overlay(alignment: .trailing) {
                        if r.pinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundColor(.orange)
                                .offset(x: -14)
                        }
                    }
            }
            // OPEN-LAW (field: taps sometimes swallowed — mutating bridge.threads
            // inside a simultaneousGesture raced the push and cancelled it).
            // Navigation-only here; read-state is handled inside ChatView.onAppear.
            .contextMenu {
                Button { local.togglePin(r.th.address) } label: {
                    Label(r.pinned ? "Unpin" : "Pin", systemImage: "pin.fill")
                }
                Button { local.markUnread(r.th.address) } label: {
                    Label("Mark as Unread", systemImage: "envelope.badge")
                }
                Button { local.markRead(r.th.address) } label: {
                    Label("Mark as Read", systemImage: "envelope.open")
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selectMode = true
                        selected.insert(r.th.address)
                    }
                } label: { Label("Select Messages", systemImage: "checkmark.circle") }
                Divider()
                Button(role: .destructive) { local.hideThread(r.th.address) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private func toggleSel(_ a: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        if selected.contains(a) { selected.remove(a) } else { selected.insert(a) }
    }

    private func exitSelect() {
        withAnimation(.easeInOut(duration: 0.18)) {
            selectMode = false
            selected = []
        }
    }

    @ViewBuilder
    private func pillBtn(_ title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .shadow(radius: 6)
        }
        .buttonStyle(.plain)
        .tint(tint)
    }

    private func display(_ th: SBThread) -> String {
        if !th.name.isEmpty { return th.name }
        return bridge.resolveName(th.address) ?? th.address
    }
}

/// Edit Pins — choose which conversations stay pinned on top.
struct PinEditorView: View {
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var local = MsgLocalStore.shared
    @Environment(\.dismiss) private var dismiss

    private var candidates: [SBThread] {
        bridge.threads
            .filter { !local.hiddenThreads.contains($0.address) }
            .sorted { $0.date > $1.date }
    }

    var body: some View {
        NavigationStack {
            List(candidates) { th in
                Button {
                    local.togglePin(th.address)
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    HStack(spacing: 12) {
                        SelectCircle(on: local.pins.contains(th.address))
                        AvatarView(name: title(th))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(th)).font(.body.weight(.semibold)).foregroundColor(.primary)
                            Text(th.address).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if local.pins.contains(th.address) {
                            Image(systemName: "pin.fill").font(.caption).foregroundColor(.orange)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Edit Pins")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }

    private func title(_ th: SBThread) -> String {
        if !th.name.isEmpty { return th.name }
        return bridge.resolveName(th.address) ?? th.address
    }
}

struct MessagesRow: View {
    @ObservedObject var bridge = Bridge.shared
    var thread: SBThread
    var name: String

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            AvatarView(name: name)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(name).font(.body.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Text(timeLabel(thread.date)).font(.caption2).foregroundColor(.secondary)
                }
                HStack {
                    Text(thread.messages.last?.body ?? "")
                        .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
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
        .swipeActions(edge: .trailing) {
            Button { bridge.dial(thread.address) } label: { Label("Call", systemImage: "phone.fill") }
                .tint(.green)
        }
    }

    private func timeLabel(_ ms: Double) -> String {
        guard ms > 0 else { return "" }
        let d = Date(timeIntervalSince1970: ms / 1000)
        if Calendar.current.isDateInToday(d) { return DateFormatter.cachedTime.string(from: d) }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday" }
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
        var h: UInt = 0
        for ch in s.unicodeScalars { h = (h &* 31 &+ UInt(ch.value)) }
        return palette[Int(h % UInt(palette.count))]
    }
}

// MARK: ============================================================
//  CHAT (thread detail) — unchanged behavior, kept for parity
// ============================================================

struct ChatView: View {
    var address: String
    @ObservedObject var bridge = Bridge.shared
    @ObservedObject var local = MsgLocalStore.shared
            @State private var draft = ""
    @FocusState private var composerFocus: Bool

    var thread: SBThread? { bridge.threads.first(where: { normalized($0.address) == normalized(address) }) }

    private func normalized(_ n: String) -> String { bridge.normalized(n) }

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
        .onAppear {
            bridge.setViewing(address)
            // read-state moved here (OPEN-LAW): mutating threads during the
            // row tap raced the push; by now the chat is safely on screen.
            local.markRead(address)
            if let i = bridge.threads.firstIndex(where: { $0.address == address }) {
                if bridge.threads[i].unread != 0 {
                    bridge.threads[i].unread = 0
                }
            }
        }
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

    private func appendOptimistic(_ body: String) {
        guard let i = bridge.threads.firstIndex(where: { normalized($0.address) == normalized(address) }) else { return }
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
                ToolbarItem(placement: .navigationBarLeading) { Button("Cancel") { dismiss() } }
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

struct AddContactView: View {
    @ObservedObject var bridge = Bridge.shared
    @Environment(\.dismiss) private var dismiss
    var prefill: String = ""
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
            .onAppear { if num.isEmpty && !prefill.isEmpty { num = prefill } }
        }
    }
}

// MARK: ============================================================
//  SETTINGS — native surfaces for every web-app capability
// ============================================================

struct SettingsView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var showLog = false

    var body: some View {
        NavigationStack {
            Form {
                // LIVE status card (Android device)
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
                    HStack(spacing: 10) {
                        chip("Mobile data", on: bridge.status.mobileData,
                             onIcon: "antenna.radiowaves.left.and.right", offIcon: "antenna.radiowaves.left.and.right.slash")
                        chip("Hotspot", on: bridge.status.hotspotOn, onIcon: "wifi", offIcon: "wifi.slash")
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }

                Section("Find my phone") {
                    Button { bridge.ringDevice() } label: {
                        Label("Ring my Android (even on silent)", systemImage: "bell.fill").foregroundColor(.primary)
                    }
                    Button { bridge.buzzDevice() } label: {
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
                        Text("With the audio ENGINE live (ENGINE LIVE in the Android log), both directions stream directly — no speakerphone needed.")
                    }
                    .font(.caption).foregroundColor(.secondary)
                }

                Section("Wake (Bluetooth beacon — no web app)") {
                    Button { WakeMonitor.shared.requestEnable() } label: {
                        Label("Enable wake (Allow Always when asked)", systemImage: "dot.radiowaves.left.and.right")
                            .foregroundColor(.primary)
                    }
                    Text(WakeMonitor.shared.statusText)
                        .font(.caption).foregroundColor(.secondary)
                    Button { bridge.testBeacon() } label: {
                        Label("Test wake beacon", systemImage: "wave.3.right").foregroundColor(.primary)
                    }
                    Text("When this app is fully closed, the Android rings a silent Bluetooth beacon for 30 s — iOS relaunches the app and the call / SMS still arrives. No web app, no cloud, $0.")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Section("Diagnostics") {
                    Button { bridge.testBeacon() } label: {
                        Label("Fire the Android wake beacon now", systemImage: "dot.radiowaves.right").foregroundColor(.primary)
                    }
                    Button { showLog = true } label: {
                        Label("Connection log", systemImage: "doc.text.magnifyingglass").foregroundColor(.primary)
                    }
                }

                Section {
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
        .background(on ? Color.green.opacity(0.16) : Color.gray.opacity(0.14), in: Capsule())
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
            .safeAreaInset(edge: .bottom) {
                // FIELD BUILD BADGE: every field round shows exactly which build
                // is running — no more guessing from screenshots.
                Text("SIMBridge v2.0 (build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.bottom, 6)
            }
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
            .padding(.bottom, 94)
        }
    }
}

// MARK: - Call overlay (native call screen + DTMF) — unchanged behavior

struct CallOverlayView: View {
    @ObservedObject var bridge = Bridge.shared
    @State private var dtmfOpen = false
    @State private var lastDigit: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer(minLength: 20)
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
                    DTMFGrid(pressed: lastDigit) { d in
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
                    CircleButton(icon: "phone.down.fill", color: .red, size: 76) {
                        bridge.endCall()
                    }
                    .padding(.bottom, 60)
                } else if bridge.call.isRinging {
                    HStack(spacing: 84) {
                        CircleButton(icon: "phone.down.fill", color: .red, size: 76) {
                            bridge.endCall()
                        }
                        CircleButton(icon: "phone.fill", color: .green, size: 76) {
                            // BUILD-29 RACE LAW: fulfil the CXAnswerCallAction
                            // FIRST so CallKit owns the one activation; never
                            // NativeLink.start() here (it raced CallKit → crash).
                            CallCenter.shared.answerFromApp()
                            bridge.answer()
                        }
                    }
                    .padding(.bottom, 60)
                } else if bridge.call.isOnActiveCall {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 18) {
                        GridBtn(icon: "mic.slash.fill", label: "mute", active: bridge.callMuted) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            bridge.setMute(!bridge.callMuted)
                        }
                        GridBtn(icon: "circle.grid.3x3.fill", label: "keypad", active: dtmfOpen) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.easeInOut(duration: 0.18)) { dtmfOpen.toggle() }
                        }
                        GridBtn(icon: "speaker.wave.3.fill", label: "speaker", active: bridge.callSpeaker) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
    var pressed: String? = nil
    private let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 26), count: 3), spacing: 16) {
            ForEach(keys, id: \.self) { k in
                Button { onKey(k) } label: {
                    Text(k)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundColor(.white)
                        .frame(width: 70, height: 70)
                        .background(pressed == k ? Color.blue : Color(UIColor.quaternaryLabel).opacity(0.35), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.6))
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

// MARK: - shared formatters + app info

enum AppInfo { }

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
    static let cachedDateTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy/MM/dd · HH:mm"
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

// MARK: - navigationDestination(item:) helper (iOS 16.0-compatible, for non-Hashable CallRecord)

extension View {
    /// `navigationDestination(item:)` for `CallRecord?`.
    /// Implemented on top of the iOS 16.0 `navigationDestination(isPresented:)` API
    /// because the system `item:` overload requires a Hashable payload.
    func navigationDestination(item: Binding<CallRecord?>, @ViewBuilder destination: @escaping (CallRecord) -> some View) -> some View {
        navigationDestination(isPresented: Binding(
            get: { item.wrappedValue != nil },
            set: { on in if !on { item.wrappedValue = nil } }),
            destination: {
                if let r = item.wrappedValue { destination(r) } else { EmptyView() }
            })
    }
}

// MARK: - BUILD-31 Files tab — EXACT twinimy dashboard design (colored category
// tiles + Phone Storage + "Send to Android Phone" send tiles), plus the
// BUILD-30 device-to-device transfer engine UI (progress rows).
// Remote browsing hits the Android's existing endpoints THROUGH THE LOCAL
// TUNNEL (plain HTTP, no TLS pain): files.list / file.thumb / file.get /
// files.browse — token-gated, identical to the 3.77 web app.

struct CatMeta: Identifiable {
    let kind: String; let title: String; let color: Color; let icon: String
    var id: String { kind }
}

private extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255.0,
                  green: Double((hex >> 8) & 0xFF) / 255.0,
                  blue: Double(hex & 0xFF) / 255.0)
    }
}

let TWINIMY_CATS: [CatMeta] = [
    .init(kind: "photos",    title: "Photos",     color: Color(hex: 0xE8A33D), icon: "photo.on.rectangle"),
    .init(kind: "videos",    title: "Videos",     color: Color(hex: 0xE5535F), icon: "video.fill"),
    .init(kind: "documents", title: "Documents",  color: Color(hex: 0x4285F4), icon: "doc.text.fill"),
    .init(kind: "audio",     title: "Audio",      color: Color(hex: 0xB84FD1), icon: "music.note"),
    .init(kind: "downloads", title: "Downloads",  color: Color(hex: 0x43B06A), icon: "arrow.down.circle.fill"),
    .init(kind: "recent",    title: "Recent",     color: Color(hex: 0x38B9C2), icon: "clock.fill"),
    .init(kind: "archives",  title: "Archives",   color: Color(hex: 0x9C7B5B), icon: "archivebox.fill"),
    .init(kind: "apps",      title: "Apps (APK)", color: Color(hex: 0x5B67E8), icon: "square.and.arrow.down.on.square.fill")
]

struct RemoteFile: Identifiable {
    let id: Int64
    let name: String
    let mime: String
    let size: Int64
    let date: Int64
    let dur: Int64
    let kind: String   // "" for browse rows
    var isImage: Bool { mime.hasPrefix("image/") }
    var isVideo: Bool { mime.hasPrefix("video/") }
}

struct FilesTabView: View {
    @ObservedObject var bridge = Bridge.shared
    // dashboard | category listing | phone-storage browse — the web app's filesView states
    @State private var cat: CatMeta?
    @State private var browsing = false
    @State private var browsePath: [String] = []
    @State private var items: [RemoteFile] = []
    @State private var folders: [String] = []
    @State private var loading = false
    @State private var noAccess = false
    @State private var loadErr = ""
    @State private var photoItem: PhotosPickerItem?
    @State private var showFiles = false
    @State private var shareURL: URL?
    @State private var busyFile = ""

    private var dimmed: Bool { !bridge.linked }

    var body: some View {
        Group {
            if let c = cat {
                listPane(title: c.title, back: { cat = nil })
            } else if browsing {
                listPane(title: "Phone Storage", back: {
                    if !browsePath.isEmpty { browsePath.removeLast(); loadBrowse() } else { browsing = false }
                })
            } else {
                dashboard
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: photoItem) { item in
            guard let item else { return }
            photoItem = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    bridge.toast = "Cannot load photo"; return
                }
                let ct = item.supportedContentTypes.first
                let mime = ct?.preferredMIMEType ?? "image/jpeg"
                var ext = ct?.preferredFilenameExtension ?? ""
                if ext.isEmpty { ext = mime.contains("png") ? "png" : mime.contains("mp4") ? "mp4" : "jpg" }
                bridge.sendMediaData(data, name: "IMG_\(Int(Date().timeIntervalSince1970)).\(ext)",
                                     mime: mime, localPath: nil, preview: mime.hasPrefix("image/") ? data : nil)
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: false) { res in
            // NEW-SDK LAW (CI Xcode 27): the label is allowsMultipleSelection and
            // the completion ALWAYS hands back [URL] — even for single selection.
            if case .success(let urls) = res, let url = urls.first { bridge.sendFileURL(url) }
        }
        .sheet(item: Binding(get: { shareURL.map(ShareItem.init) }, set: { shareURL = $0?.url })) { it in
            ActivityShareSheet(items: [it.url])
        }
    }

    // ---------------- dashboard (twinimy tiles) ----------------

    private var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                    ForEach(TWINIMY_CATS) { c in
                        Button {
                            guard !dimmed else { return }
                            cat = c
                            load(c.kind)
                        } label: {
                            tile(color: c.color, icon: c.icon, title: c.title)
                        }
                        .buttonStyle(.plain)
                        .opacity(dimmed ? 0.42 : 1)
                    }
                }
                .padding(.horizontal, 14).padding(.top, 12)

                Button {
                    guard !dimmed else { return }
                    browsing = true; browsePath = []
                    loadBrowse()
                } label: {
                    HStack(spacing: 10) {
                        tileIcon(color: Color(hex: 0x8B5CF6), icon: "iphone.gen3.radiowaves.left.and.right")
                        Text("Phone Storage").font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                        Spacer()
                        Text("›").font(.system(size: 17)).foregroundColor(Color(hex: 0x5B5B60))
                    }
                    .padding(11)
                    .background(Color(hex: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .opacity(dimmed ? 0.42 : 1)
                .padding(.horizontal, 14).padding(.top, 9)

                Text("Open a file to preview it here; it is copied to this iPhone only when you save it.")
                    .font(.system(size: 12.5)).foregroundColor(Color(hex: 0x8E8E93))
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity)
                    .padding(.horizontal, 22).padding(.top, 10)

                Text("Send to Android Phone")
                    .font(.system(size: 17, weight: .bold)).foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.top, 12)

                HStack(spacing: 10) {
                    PhotosPicker(selection: $photoItem, matching: .any(of: [.images, .videos])) {
                        sendTile(icon: "photo.on.rectangle", label: Text("Photos\n& Videos").font(.system(size: 13, weight: .semibold)))
                    }
                    .buttonStyle(.plain)
                    .opacity(dimmed ? 0.42 : 1)
                    .disabled(dimmed)

                    Button {
                        guard !dimmed else { return }
                        showFiles = true
                    } label: {
                        sendTile(icon: "doc.text.fill", label: Text("Files").font(.system(size: 13, weight: .semibold)))
                    }
                    .buttonStyle(.plain)
                    .opacity(dimmed ? 0.42 : 1)
                    .disabled(dimmed)
                }
                .padding(.horizontal, 14).padding(.top, 8)

                Text("They are saved in Download › SIMBridge on the Android phone, and show in its gallery and file apps.")
                    .font(.system(size: 12.5)).foregroundColor(Color(hex: 0x8E8E93))
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity)
                    .padding(.horizontal, 22).padding(.top, 10)

                if !bridge.media.isEmpty {
                    Text("Transfers")
                        .font(.system(size: 17, weight: .bold)).foregroundColor(.white)
                        .padding(.horizontal, 16).padding(.top, 14)
                    VStack(spacing: 6) {
                        ForEach(bridge.media) { m in TransferRow(media: m) }
                    }
                    .padding(.horizontal, 14).padding(.top, 6)
                }
                Spacer(minLength: 90)
            }
        }
    }

    private func tile(color: Color, icon: String, title: String) -> some View {
        HStack(spacing: 10) {
            tileIcon(color: color, icon: icon)
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(Color(hex: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 14))
    }

    private func tileIcon(color: Color, icon: String) -> some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(color)
            .frame(width: 42, height: 42)
            .overlay(Image(systemName: icon).font(.system(size: 18)).foregroundColor(.white))
    }

    private func sendTile(icon: String, label: Text) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 22))
                .foregroundColor(Color(hex: 0xA78BFA))
            label.foregroundColor(.white)
            Spacer()
            Image(systemName: "arrow.up.circle")
                .font(.system(size: 20))
                .foregroundColor(Color(hex: 0xA78BFA))
        }
        .padding(11)
        .background(Color(hex: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 14))
    }

    // ---------------- listing panes (category + storage browse) ----------------

    private func listPane(title: String, back: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { back() } label: {
                    Text("‹ Back").font(.system(size: 16)).foregroundColor(.blue)
                }
                Spacer()
                Text(title).font(.system(size: 17, weight: .semibold)).foregroundColor(.white)
                Spacer()
                Color.clear.frame(width: 46, height: 1)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)

            if !browsePath.isEmpty {
                Text(browsePath.joined(separator: " › "))
                    .font(.system(size: 11)).foregroundColor(Color(hex: 0x8E8E93))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 6)
            }

            if noAccess {
                Spacer()
                Text("This needs \"All files access\" for SIMBridge on the Android phone (Settings → Apps → SIMBridge → Permissions).")
                    .font(.system(size: 13)).foregroundColor(Color(hex: 0x8E8E93))
                    .multilineTextAlignment(.center).padding(.horizontal, 30)
                Spacer()
            } else if loading {
                Spacer(); ProgressView().tint(.white); Spacer()
            } else if !loadErr.isEmpty {
                Spacer()
                Text(loadErr).font(.system(size: 13)).foregroundColor(Color(hex: 0x8E8E93))
                    .multilineTextAlignment(.center).padding(.horizontal, 30)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if !folders.isEmpty {
                            // FIELD (IMG_3672): folders were tiny rows wasting the
                            // width — twinimy-style 2-column cards, big touch targets.
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                                ForEach(folders, id: \.self) { f in
                                    Button {
                                        browsePath.append(f)
                                        loadBrowse()
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: "folder.fill")
                                                .font(.system(size: 30))
                                                .foregroundColor(Color(hex: 0x5B67E8))
                                            Text(f)
                                                .foregroundColor(.white)
                                                .font(.system(size: 14.5, weight: .semibold))
                                                .lineLimit(2)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(14)
                                        .background(Color(hex: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 16))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 12).padding(.top, 8)
                        }
                        ForEach(items) { f in
                            FileRow(file: f, busy: busyFile == f.name) {
                                open(f)
                            }
                        }
                        if folders.isEmpty && items.isEmpty {
                            Text("Empty.").foregroundColor(Color(hex: 0x8E8E93)).font(.system(size: 13))
                                .padding(.top, 24)
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
            Spacer(minLength: 84)
        }
    }

    private func open(_ f: RemoteFile) {
        guard !dimmed, busyFile.isEmpty else { return }
        busyFile = f.name
        let q = f.kind.isEmpty
            ? "" // browse downloads are not wired in 3.77 either without All-Files ids
            : "&kind=\(f.kind)&id=\(f.id)"
        guard !q.isEmpty else { busyFile = ""; return }
        var comps = URLComponents(string: "http://127.0.0.1:8443/file.get")!
        comps.queryItems = [URLQueryItem(name: "t", value: bridge.token),
                            URLQueryItem(name: "kind", value: f.kind),
                            URLQueryItem(name: "id", value: String(f.id))]
        let task = URLSession.shared.downloadTask(with: comps.url!) { url, resp, _ in
            defer { DispatchQueue.main.async { busyFile = "" } }
            guard let url, let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                DispatchQueue.main.async { bridge.toast = "Download failed" }
                return
            }
            let dir = FileManager.default.temporaryDirectory
            let out = dir.appendingPathComponent(f.name)
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.moveItem(at: url, to: out)
            DispatchQueue.main.async { shareURL = out }
        }
        task.resume()
    }

    // ---------------- network (plain HTTP through the local Tunnel) ----------------

    private func load(_ kind: String) {
        loading = true; noAccess = false; loadErr = ""; items = []; folders = []
        var comps = URLComponents(string: "http://127.0.0.1:8443/files.list")!
        comps.queryItems = [URLQueryItem(name: "t", value: bridge.token),
                            URLQueryItem(name: "kind", value: kind)]
        fetch(comps.url!) { json in
            guard let json else {
                loading = false
                loadErr = "Not connected to the Android — wait for the green bar."
                return
            }
            loading = false
            if json["access"] as? Bool != true { noAccess = true; return }
            let arr = json["items"] as? [[String: Any]] ?? []
            items = arr.map {
                RemoteFile(id: ($0["id"] as? NSNumber)?.int64Value ?? 0,
                           name: $0["name"] as? String ?? "?",
                           mime: $0["mime"] as? String ?? "",
                           size: ($0["size"] as? NSNumber)?.int64Value ?? 0,
                           date: ($0["date"] as? NSNumber)?.int64Value ?? 0,
                           dur: ($0["dur"] as? NSNumber)?.int64Value ?? 0,
                           kind: kind)
            }
        }
    }

    private func loadBrowse() {
        loading = true; noAccess = false; loadErr = ""; items = []; folders = []
        var comps = URLComponents(string: "http://127.0.0.1:8443/files.browse")!
        comps.queryItems = [URLQueryItem(name: "t", value: bridge.token),
                            URLQueryItem(name: "path", value: browsePath.joined(separator: "/"))]
        fetch(comps.url!) { json in
            guard let json else {
                loading = false
                loadErr = "Not connected to the Android — wait for the green bar."
                return
            }
            loading = false
            if json["access"] as? Bool != true { noAccess = true; return }
            folders = json["folders"] as? [String] ?? []
            let arr = json["files"] as? [[String: Any]] ?? []
            items = arr.map {
                RemoteFile(id: ($0["id"] as? NSNumber)?.int64Value ?? 0,
                           name: $0["name"] as? String ?? "?",
                           mime: $0["mime"] as? String ?? "",
                           size: ($0["size"] as? NSNumber)?.int64Value ?? 0,
                           date: ($0["date"] as? NSNumber)?.int64Value ?? 0,
                           dur: ($0["dur"] as? NSNumber)?.int64Value ?? 0,
                           kind: "")
            }
        }
    }

    private func fetch(_ url: URL, done: @escaping ([String: Any]?) -> Void) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async { done(nil) }
                return
            }
            DispatchQueue.main.async { done(j) }
        }.resume()
    }
}

/// One listing row (twinimy frow): thumbnail if media, name + size · date.
struct FileRow: View {
    let file: RemoteFile
    let busy: Bool
    let action: () -> Void
    @State private var thumb: UIImage?

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                if file.isImage || file.isVideo {
                    Group {
                        if let thumb { Image(uiImage: thumb).resizable().scaledToFill() }
                        else { Color(hex: 0x2C2C2E) }
                    }
                    .frame(width: 58, height: 58).clipped().cornerRadius(12)
                } else {
                    Image(systemName: "doc.fill")
                        .font(.system(size: 24)).foregroundColor(Color(hex: 0x8E8E93))
                        .frame(width: 58, height: 58)
                        .background(Color(hex: 0x2C2C2E)).cornerRadius(12)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.name).foregroundColor(.white).font(.system(size: 15, weight: .medium)).lineLimit(1)
                    Text("\(fmtSize(file.size))\(file.dur > 0 ? " · \(fmtDur(file.dur))" : "")\(file.date > 0 ? " · " + fmtDate(file.date) : "")")
                        .foregroundColor(Color(hex: 0x8E8E93)).font(.system(size: 13))
                }
                Spacer()
                if busy { ProgressView().tint(.white) }
            }
            .padding(.vertical, 10).padding(.horizontal, 12)
            .background(Color(hex: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 12)
        }
        .buttonStyle(.plain)
        .onAppear { loadThumb() }
    }

    private func loadThumb() {
        guard thumb == nil, file.kind == "photos" || file.kind == "videos" || file.kind == "docs" || file.kind == "recent" || file.kind == "downloads" || file.kind == "documents",
              file.isImage || file.isVideo else { return }
        var comps = URLComponents(string: "http://127.0.0.1:8443/file.thumb")!
        comps.queryItems = [URLQueryItem(name: "t", value: Bridge.shared.token),
                            URLQueryItem(name: "kind", value: file.kind),
                            URLQueryItem(name: "id", value: String(file.id))]
        URLSession.shared.dataTask(with: comps.url!) { data, resp, _ in
            guard let data, let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let img = UIImage(data: data) else { return }
            DispatchQueue.main.async { thumb = img }
        }.resume()
    }

    private func fmtSize(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
    private func fmtDur(_ ms: Int64) -> String {
        let s = Int(ms / 1000)
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }
    private func fmtDate(_ ts: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f.string(from: Date(timeIntervalSince1970: Double(ts)))
    }
}

/// Transfer engine row (BUILD-30) — outgoing/incoming progress in the Files tab.
struct TransferRow: View {
    @ObservedObject var media: SBMedia

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: media.outgoing ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .foregroundColor(media.outgoing ? .blue : .green)
                .font(.system(size: 22))
            VStack(alignment: .leading, spacing: 3) {
                Text(media.name).foregroundColor(.white).font(.system(size: 14)).lineLimit(1)
                Text("\(ByteCountFormatter.string(fromByteCount: Int64(media.size), countStyle: .file)) · \(media.failed ? "Failed" : media.progress < 1 ? "Sending…" : "Done")")
                    .foregroundColor(Color(hex: 0x8E8E93)).font(.system(size: 12))
                if media.progress < 1 && !media.failed {
                    ProgressView(value: media.progress).tint(.blue)
                }
            }
            Spacer()
        }
        .padding(10)
        .background(Color(hex: 0x1C1C1E), in: RoundedRectangle(cornerRadius: 14))
        .opacity(media.failed ? 0.55 : 1)
    }
}

private struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// Light wrapper: the standard share sheet (Save Image, Files, AirDrop…).
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
