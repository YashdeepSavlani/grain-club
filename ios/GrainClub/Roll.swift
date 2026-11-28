import SwiftUI
import UIKit

/// One shot kept in Grain Club: its original picture and how it was developed.
struct RollItem: Codable, Identifiable, Equatable {
    let id: String
    let date: Date
    var lookId: String
    var flash: Bool
    var hearts: Bool
    var dateOn: Bool
    var leak: Float
    var number: Int
}

/// Keeps every shot's original so it can be developed again with another look later.
final class RollStore: ObservableObject {
    static let shared = RollStore()
    @Published private(set) var items: [RollItem] = []
    private let dir: URL
    private let thumbs = NSCache<NSString, UIImage>()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        dir = docs.appendingPathComponent("roll", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")),
           let list = try? JSONDecoder().decode([RollItem].self, from: data) {
            items = list
        }
    }

    func originalURL(_ id: String) -> URL { dir.appendingPathComponent("\(id)-original.jpg") }
    func previewURL(_ id: String) -> URL { dir.appendingPathComponent("\(id)-preview.jpg") }
    func thumbURL(_ id: String) -> URL { dir.appendingPathComponent("\(id)-thumb.jpg") }

    func thumb(_ id: String) -> UIImage? {
        if let t = thumbs.object(forKey: id as NSString) { return t }
        guard let t = UIImage(contentsOfFile: thumbURL(id).path) else { return nil }
        thumbs.setObject(t, forKey: id as NSString)
        return t
    }

    /// Files are written on the calling (background) thread; the list updates on the main thread.
    func add(_ item: RollItem, original: Data, preview: Data, thumb: Data) {
        try? original.write(to: originalURL(item.id), options: .atomic)
        try? preview.write(to: previewURL(item.id), options: .atomic)
        try? thumb.write(to: thumbURL(item.id), options: .atomic)
        DispatchQueue.main.async {
            self.items.insert(item, at: 0)
            self.save()
        }
    }

    func delete(_ id: String) {
        for u in [originalURL(id), previewURL(id), thumbURL(id)] { try? FileManager.default.removeItem(at: u) }
        thumbs.removeObject(forKey: id as NSString)
        items.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: dir.appendingPathComponent("index.json"), options: .atomic)
        }
    }
}

private let amberRoll = Color(red: 1, green: 0.698, blue: 0.141)

/// The roll: every photo taken in Grain Club, each one can be developed again with another look.
struct RollScreen: View {
    @ObservedObject var model: CameraModel
    @ObservedObject private var store = RollStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var open: RollItem?
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        NavigationView {
            ScrollView {
                LazyVGrid(columns: cols, spacing: 2) {
                    ForEach(store.items) { item in
                        Button { open = item } label: {
                            Color.white.opacity(0.06)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(RollThumb(id: item.id).allowsHitTesting(false))
                                .clipped()
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .overlay {
                if store.items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "camera").font(.system(size: 34)).foregroundColor(.secondary)
                        Text("No photos yet").font(.headline)
                        Text("Photos you take in Grain Club appear here, ready to develop again with another look.")
                            .font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(40)
                }
            }
            .navigationTitle("Roll")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { dismiss() } label: { Label("Camera", systemImage: "chevron.left") }.tint(amberRoll)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { model.openPhotos() } label: { Image(systemName: "photo.on.rectangle") }.tint(amberRoll)
                        .accessibilityLabel("Open Photos")
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $open) { item in RollDetail(item: item, model: model) }
    }
}

private struct RollThumb: View {
    let id: String
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            if let i = image { Image(uiImage: i).resizable().scaledToFill() }
        }
        .onAppear {
            if image == nil {
                DispatchQueue.global(qos: .userInitiated).async {
                    let t = RollStore.shared.thumb(id)
                    DispatchQueue.main.async { image = t }
                }
            }
        }
    }
}

/// One photo from the roll, with a look strip to develop it again.
struct RollDetail: View {
    let item: RollItem
    @ObservedObject var model: CameraModel
    @Environment(\.dismiss) private var dismiss
    @State private var lookId: String
    @State private var image: UIImage?
    @State private var pending: Develop.Result?
    @State private var busy = false
    @State private var confirmDelete = false

    init(item: RollItem, model: CameraModel) {
        self.item = item
        self.model = model
        _lookId = State(initialValue: item.lookId)
    }

    private var look: Look? { LookStore.all.first { $0.id == lookId } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: { Label("Roll", systemImage: "chevron.left") }
                Spacer()
                VStack(spacing: 1) {
                    Text(look?.name ?? "").font(.system(size: 15, weight: .semibold))
                    Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 11)).foregroundColor(.secondary)
                }
                Spacer()
                Button { confirmDelete = true } label: { Image(systemName: "trash") }.accessibilityLabel("Delete")
            }
            .tint(amberRoll)
            .padding(.horizontal, 16)
            .frame(height: 50)

            ZStack {
                if let i = image {
                    Image(uiImage: i).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .transition(.opacity)
                }
                if busy { ProgressView().tint(.white).scaleEffect(1.3) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(12)
            .animation(.easeOut(duration: 0.25), value: image)

            Text("Develop again with another look").font(.system(size: 12)).foregroundColor(.secondary)
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(LookStore.all) { l in
                            Button { lookId = l.id } label: {
                                HStack(spacing: 6) {
                                    Circle().fill(LinearGradient(colors: l.swatches, startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 16, height: 16)
                                    Text(l.name).font(.system(size: 13, weight: l.id == lookId ? .semibold : .regular))
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 36)
                                .background(Capsule().fill(l.id == lookId ? amberRoll.opacity(0.2) : Color.white.opacity(0.08)))
                                .overlay(Capsule().strokeBorder(l.id == lookId ? amberRoll : Color.clear, lineWidth: 1.5))
                                .foregroundColor(l.id == lookId ? amberRoll : .white)
                            }
                            .id(l.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .onAppear { reader.scrollTo(lookId, anchor: .center) }
            }

            Button(action: save) {
                Text(pending == nil ? "Saved in Photos" : "Save to Photos")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Capsule().fill(pending == nil ? Color.white.opacity(0.1) : amberRoll))
                    .foregroundColor(pending == nil ? .secondary : .black)
            }
            .disabled(pending == nil || busy)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            DispatchQueue.global(qos: .userInitiated).async {
                let p = UIImage(contentsOfFile: RollStore.shared.previewURL(item.id).path)
                DispatchQueue.main.async { if image == nil { image = p } }
            }
        }
        .onChange(of: lookId) { _ in redevelop() }
        .confirmationDialog("Delete this photo from the roll?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { RollStore.shared.delete(item.id); dismiss() }
        } message: {
            Text("Copies already saved in Photos stay there.")
        }
    }

    private func redevelop() {
        guard let renderer = model.renderer, let l = look else { return }
        busy = true
        let it = item
        DispatchQueue.global(qos: .userInitiated).async {
            var res: Develop.Result?
            if let ui = UIImage(contentsOfFile: RollStore.shared.originalURL(it.id).path), let cg = Develop.upright(ui) {
                res = Develop.photo(source: cg, renderer: renderer, look: l, flash: it.flash, hearts: it.hearts,
                                    date: it.dateOn, leak: it.leak, number: it.number)
            }
            DispatchQueue.main.async {
                busy = false
                if let r = res {
                    pending = l.id == it.lookId ? nil : r
                    image = UIImage(data: r.preview)
                } else {
                    model.say("That photo could not be developed again.")
                }
            }
        }
    }

    private func save() {
        guard let r = pending, let l = look else { return }
        busy = true
        let it = item
        Library.save(r.jpeg) { ok in
            if ok, let original = try? Data(contentsOf: RollStore.shared.originalURL(it.id)) {
                let copy = RollItem(id: UUID().uuidString, date: Date(), lookId: l.id, flash: it.flash, hearts: it.hearts,
                                dateOn: it.dateOn, leak: it.leak, number: it.number)
                RollStore.shared.add(copy, original: original, preview: r.preview, thumb: r.thumbJPEG)
            }
            DispatchQueue.main.async {
                busy = false
                if ok { pending = nil; UINotificationFeedbackGenerator().notificationOccurred(.success) }
                else { model.say("Allow Grain Club to add photos in Settings, then try again.", seconds: 4) }
            }
        }
    }
}
