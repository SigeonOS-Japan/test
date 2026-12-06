//
//  FileManagerProApp.swift
//  FileManager Pro (Read-Only)
//
//  A READ-ONLY file browser for iOS:
//   • Browse the app sandbox, the system root "/", and any folder you grant
//     access to (On My iPhone, iCloud Drive, USB drives, other apps' folders)
//   • Preview (Quick Look), share, inspect file info, search, sort
//   • No delete, rename, move, copy, create, import or edit functionality:
//     the code contains no write APIs against the browsed files.
//
//  Requires: iOS 16+, Xcode 15+, SwiftUI App template.
//  Replace the template's App file and ContentView with this file.
//  No Info.plist changes are required.
//

import SwiftUI
import UIKit
import QuickLook
import UniformTypeIdentifiers

// MARK: - App

@main
struct FileManagerProApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct RootView: View {
    @StateObject private var nav = NavModel()
    @StateObject private var store = LocationStore()

    var body: some View {
        NavigationStack(path: $nav.path) {
            HomeView()
                .navigationDestination(for: URL.self) { url in
                    BrowserView(url: url)
                }
        }
        .environmentObject(nav)
        .environmentObject(store)
    }
}

// MARK: - Shared models

@MainActor
final class NavModel: ObservableObject {
    @Published var path: [URL] = []

    /// Jump to a folder: pops back if it's already in the stack, otherwise pushes.
    func go(to url: URL) {
        let target = url.standardizedFileURL
        if let i = path.firstIndex(where: { $0.standardizedFileURL == target }) {
            path = Array(path.prefix(i + 1))
        } else {
            path.append(target)
        }
    }
}

struct IdentURL: Identifiable {
    let url: URL
    var id: URL { url }
}

struct FileItem: Identifiable, Hashable, Sendable {
    var id: URL { url }
    let url: URL
    let name: String
    let isDirectory: Bool
    let isSymlink: Bool
    let isHidden: Bool
    let size: Int64
    let modified: Date?
    var ext: String { url.pathExtension.lowercased() }
}

// MARK: - Saved locations (security-scoped bookmarks, used only to read)

struct SavedLocation: Codable, Identifiable {
    let id: UUID
    var name: String
    var bookmark: Data
}

@MainActor
final class LocationStore: ObservableObject {
    @Published var locations: [SavedLocation] = []
    private var resolved: [UUID: URL] = [:]
    private let key = "savedLocations.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SavedLocation].self, from: data) {
            locations = decoded
            for loc in decoded { resolve(loc) }
        }
    }

    private func resolve(_ loc: SavedLocation) {
        var stale = false
        if let url = try? URL(resolvingBookmarkData: loc.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
            _ = url.startAccessingSecurityScopedResource()
            resolved[loc.id] = url
        }
    }

    func url(for loc: SavedLocation) -> URL? { resolved[loc.id] }

    func add(_ url: URL) {
        _ = url.startAccessingSecurityScopedResource()
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        let loc = SavedLocation(id: UUID(), name: url.lastPathComponent, bookmark: data)
        locations.append(loc)
        resolved[loc.id] = url
        save()
    }

    /// Removes the bookmark only. The folder itself is never touched.
    func remove(at offsets: IndexSet) {
        for i in offsets {
            let loc = locations[i]
            resolved[loc.id]?.stopAccessingSecurityScopedResource()
            resolved[loc.id] = nil
        }
        locations.remove(atOffsets: offsets)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(locations) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - Read-only filesystem helpers

enum FS {
    nonisolated static func list(_ url: URL, showHidden: Bool) -> Result<[FileItem], Error> {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        do {
            let urls = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                  options: showHidden ? [] : [.skipsHiddenFiles])
            let items: [FileItem] = urls.map { u in
                let rv = try? u.resourceValues(forKeys: Set(keys))
                var isDir: ObjCBool = false
                fm.fileExists(atPath: u.path, isDirectory: &isDir)
                return FileItem(
                    url: u,
                    name: u.lastPathComponent,
                    isDirectory: isDir.boolValue,
                    isSymlink: rv?.isSymbolicLink ?? false,
                    isHidden: u.lastPathComponent.hasPrefix(".") || (rv?.isHidden ?? false),
                    size: Int64(rv?.fileSize ?? 0),
                    modified: rv?.contentModificationDate
                )
            }
            return .success(items)
        } catch {
            return .failure(error)
        }
    }

    nonisolated static func describe(_ error: Error) -> String {
        let ns = error as NSError
        let denied = [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(ns.code)
            || ns.localizedDescription.lowercased().contains("permission")
        if denied {
            return "Permission denied. iOS sandboxing blocks this location for third-party apps."
        }
        return ns.localizedDescription
    }

    nonisolated static func directorySize(_ url: URL) -> (size: Int64, files: Int, folders: Int) {
        var size: Int64 = 0, files = 0, folders = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isDirectoryKey]
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys,
                                                     options: [], errorHandler: { _, _ in true }) else {
            return (0, 0, 0)
        }
        for case let u as URL in e {
            let rv = try? u.resourceValues(forKeys: Set(keys))
            if rv?.isDirectory == true { folders += 1 } else {
                files += 1
                size += Int64(rv?.totalFileAllocatedSize ?? 0)
            }
        }
        return (size, files, folders)
    }
}

func formatBytes(_ v: Int64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f.string(fromByteCount: v)
}

func icon(for item: FileItem) -> (name: String, color: Color) {
    if item.isDirectory { return ("folder.fill", .blue) }
    guard let t = UTType(filenameExtension: item.ext) else { return ("doc", .gray) }
    if t.conforms(to: .image) { return ("photo", .pink) }
    if t.conforms(to: .movie) || t.conforms(to: .video) { return ("film", .purple) }
    if t.conforms(to: .audio) { return ("music.note", .red) }
    if t.conforms(to: .pdf) { return ("doc.richtext", .red) }
    if t.conforms(to: .archive) { return ("doc.zipper", .brown) }
    if t.conforms(to: .sourceCode) { return ("chevron.left.forwardslash.chevron.right", .orange) }
    if t.conforms(to: .json) || t.conforms(to: .propertyList) || t.conforms(to: .xml) { return ("curlybraces", .teal) }
    if t.conforms(to: .text) { return ("doc.text", .gray) }
    if t.conforms(to: .database) { return ("cylinder", .indigo) }
    return ("doc", .gray)
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject var store: LocationStore
    @State private var addingLocation = false

    private let fm = FileManager.default

    private var sandbox: [(String, String, URL)] {
        var rows: [(String, String, URL)] = []
        if let u = fm.urls(for: .documentDirectory, in: .userDomainMask).first { rows.append(("Documents", "doc.fill", u)) }
        if let u = fm.urls(for: .libraryDirectory, in: .userDomainMask).first { rows.append(("Library", "books.vertical.fill", u)) }
        if let u = fm.urls(for: .cachesDirectory, in: .userDomainMask).first { rows.append(("Caches", "tray.full.fill", u)) }
        if let u = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first { rows.append(("Application Support", "gearshape.fill", u)) }
        rows.append(("Temporary", "clock.fill", URL(fileURLWithPath: NSTemporaryDirectory())))
        rows.append(("App Container", "shippingbox.fill", URL(fileURLWithPath: NSHomeDirectory())))
        rows.append(("App Bundle", "app.fill", Bundle.main.bundleURL))
        return rows
    }

    private let system: [(String, String, String)] = [
        ("Root  /", "externaldrive.fill", "/"),
        ("/System", "cpu", "/System"),
        ("/usr", "terminal.fill", "/usr"),
        ("/Applications", "square.grid.2x2.fill", "/Applications"),
        ("/private/var", "lock.fill", "/private/var"),
        ("/var/mobile", "person.fill", "/var/mobile")
    ]

    var body: some View {
        List {
            Section("Disk") { DiskSummary() }

            Section("This App (Sandbox)") {
                ForEach(sandbox, id: \.0) { row in
                    NavigationLink(value: row.2) {
                        Label(row.0, systemImage: row.1)
                    }
                }
            }

            Section {
                ForEach(system, id: \.0) { row in
                    NavigationLink(value: URL(fileURLWithPath: row.2)) {
                        Label(row.0, systemImage: row.1)
                    }
                }
            } header: {
                Text("System (restricted by iOS)")
            } footer: {
                Text("On a non-jailbroken iPhone, iOS blocks most system folders. Whatever your app is allowed to read will show; the rest reports \"Permission denied\".")
            }

            Section {
                ForEach(store.locations) { loc in
                    if let url = store.url(for: loc) {
                        NavigationLink(value: url) {
                            Label(loc.name, systemImage: "folder.badge.person.crop")
                        }
                    } else {
                        Label("\(loc.name) (unavailable)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                }
                .onDelete(perform: store.remove)

                Button {
                    addingLocation = true
                } label: {
                    Label("Add Location…", systemImage: "plus.circle.fill")
                }
            } header: {
                Text("Added Locations")
            } footer: {
                Text("Add On My iPhone, iCloud Drive, USB drives, SMB shares or other apps' folders to browse them. Swiping to remove a location only forgets the shortcut; no files are deleted.")
            }
        }
        .navigationTitle("Files (Read-Only)")
        .fileImporter(isPresented: $addingLocation, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { store.add(url) }
        }
    }
}

struct DiskSummary: View {
    var body: some View {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        let total = Int64(v?.volumeTotalCapacity ?? 0)
        let free = v?.volumeAvailableCapacityForImportantUsage ?? 0
        let used = max(total - free, 0)
        VStack(alignment: .leading, spacing: 8) {
            Text("\(formatBytes(used)) used of \(formatBytes(total))").font(.headline)
            ProgressView(value: total > 0 ? Double(used) / Double(total) : 0)
            Text("\(formatBytes(free)) available").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Browser view model (read-only)

@MainActor
final class BrowserVM: ObservableObject {
    let url: URL
    @Published var items: [FileItem] = []
    @Published var error: String?
    @Published var alertMessage: String?
    @Published var loading = false
    @Published var showHidden = false

    init(url: URL) { self.url = url }

    func load() async {
        loading = true
        let u = url
        let hidden = showHidden
        let result = await Task.detached(priority: .userInitiated) { FS.list(u, showHidden: hidden) }.value
        switch result {
        case .success(let list): items = list; error = nil
        case .failure(let e): items = []; error = FS.describe(e)
        }
        loading = false
    }
}

// MARK: - Browser view

enum SortKey: String, CaseIterable, Identifiable {
    case name = "Name", size = "Size", date = "Date Modified", kind = "Kind"
    var id: String { rawValue }
}

struct BrowserView: View {
    let url: URL
    @StateObject private var vm: BrowserVM
    @EnvironmentObject private var nav: NavModel

    @State private var search = ""
    @State private var sortKey: SortKey = .name
    @State private var ascending = true

    @State private var preview: IdentURL?
    @State private var infoItem: FileItem?
    @State private var promptGoTo = false
    @State private var goToText = ""

    init(url: URL) {
        self.url = url
        _vm = StateObject(wrappedValue: BrowserVM(url: url))
    }

    private var shown: [FileItem] {
        let filtered = search.isEmpty ? vm.items : vm.items.filter { $0.name.localizedCaseInsensitiveContains(search) }
        return filtered.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let result: ComparisonResult
            switch sortKey {
            case .name: result = a.name.localizedStandardCompare(b.name)
            case .size: result = compare(a.size, b.size)
            case .date: result = compare(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .kind: result = a.ext.compare(b.ext)
            }
            if result == .orderedSame { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    private func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }

    private var crumbs: [(String, URL)] {
        var result: [(String, URL)] = []
        var current = URL(fileURLWithPath: "/")
        result.append(("/", current))
        for comp in url.standardizedFileURL.pathComponents.dropFirst() {
            current.appendPathComponent(comp)
            result.append((comp, current))
        }
        return result
    }

    var body: some View {
        List {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(crumbs.enumerated()), id: \.offset) { idx, crumb in
                            if idx > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary) }
                            Button(crumb.0) { nav.go(to: crumb.1) }
                                .buttonStyle(.plain)
                                .font(.caption.monospaced())
                                .foregroundStyle(idx == crumbs.count - 1 ? Color.primary : Color.accentColor)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .listRowInsets(EdgeInsets())
            }

            if let e = vm.error {
                Section {
                    Label(e, systemImage: "lock.fill").foregroundStyle(.orange)
                }
            }

            Section(vm.loading ? "Loading…" : "\(shown.count) items") {
                ForEach(shown) { item in
                    rowLink(item)
                        .contextMenu { menu(for: item) }
                        .swipeActions(edge: .trailing) {
                            Button { infoItem = item } label: { Label("Info", systemImage: "info.circle") }.tint(.blue)
                        }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search, prompt: "Search this folder")
        .navigationTitle(url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .task { await vm.load() }
        .refreshable { await vm.load() }
        .onChange(of: vm.showHidden) { _ in Task { await vm.load() } }
        .sheet(item: $preview) { p in QuickLookView(url: p.url).ignoresSafeArea() }
        .sheet(item: $infoItem) { InfoSheet(item: $0) }
        .alert("Go to Path", isPresented: $promptGoTo) {
            TextField("/path/to/folder", text: $goToText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Go") {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: goToText, isDirectory: &isDir), isDir.boolValue {
                    nav.go(to: URL(fileURLWithPath: goToText))
                } else {
                    vm.alertMessage = "That folder doesn't exist or isn't visible to this app."
                }
            }
        }
        .alert("Notice", isPresented: Binding(get: { vm.alertMessage != nil }, set: { if !$0 { vm.alertMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(vm.alertMessage ?? "") }
    }

    // MARK: Rows

    @ViewBuilder
    private func rowLink(_ item: FileItem) -> some View {
        if item.isDirectory {
            NavigationLink(value: item.url) { FileRow(item: item) }
        } else {
            Button { preview = IdentURL(url: item.url) } label: { FileRow(item: item) }
                .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func menu(for item: FileItem) -> some View {
        if !item.isDirectory {
            Button { preview = IdentURL(url: item.url) } label: { Label("Preview", systemImage: "eye") }
        }
        Button { infoItem = item } label: { Label("Get Info", systemImage: "info.circle") }
        Button { UIPasteboard.general.string = item.url.path } label: { Label("Copy Path", systemImage: "link") }
        if !item.isDirectory {
            ShareLink(item: item.url) { Label("Share", systemImage: "square.and.arrow.up") }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Section {
                    Button { goToText = url.path; promptGoTo = true } label: { Label("Go to Path…", systemImage: "arrow.right.circle") }
                    Button { UIPasteboard.general.string = url.path } label: { Label("Copy Current Path", systemImage: "link") }
                }
                Section("Sort by") {
                    Picker("Sort", selection: $sortKey) {
                        ForEach(SortKey.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Ascending", isOn: $ascending)
                }
                Toggle("Show Hidden Files", isOn: $vm.showHidden)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }
}

struct FileRow: View {
    let item: FileItem
    var body: some View {
        let ic = icon(for: item)
        HStack(spacing: 12) {
            Image(systemName: ic.name)
                .font(.title3)
                .foregroundStyle(ic.color)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(item.isHidden ? .secondary : .primary)
                HStack(spacing: 6) {
                    Text(item.isDirectory ? "Folder" : formatBytes(item.size))
                    if let d = item.modified {
                        Text("•")
                        Text(d.formatted(date: .abbreviated, time: .shortened))
                    }
                    if item.isSymlink { Image(systemName: "arrow.turn.up.right") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Quick Look (read-only preview)

struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        return UINavigationController(rootViewController: ql)
    }

    func updateUIViewController(_ vc: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - Info sheet

struct InfoSheet: View {
    let item: FileItem
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [(String, String)] = []
    @State private var sizeText = "Calculating…"

    var body: some View {
        NavigationStack {
            List {
                Section("Size") {
                    Text(sizeText).textSelection(.enabled)
                }
                Section("Details") {
                    ForEach(rows, id: \.0) { r in
                        HStack(alignment: .firstTextBaseline) {
                            Text(r.0).foregroundStyle(.secondary)
                            Spacer(minLength: 16)
                            Text(r.1).multilineTextAlignment(.trailing).textSelection(.enabled)
                        }
                        .font(.subheadline)
                    }
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .task { await load() }
        }
        .presentationDetents([.medium, .large])
    }

    private func load() async {
        let fm = FileManager.default
        let url = item.url
        let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .medium

        var r: [(String, String)] = []
        r.append(("Name", item.name))
        r.append(("Path", url.path))
        r.append(("Kind", item.isDirectory ? "Folder" : (UTType(filenameExtension: item.ext)?.localizedDescription ?? "File")))
        if item.isSymlink, let dest = try? fm.destinationOfSymbolicLink(atPath: url.path) {
            r.append(("Link target", dest))
        }
        if let d = attrs[.creationDate] as? Date { r.append(("Created", df.string(from: d))) }
        if let d = attrs[.modificationDate] as? Date { r.append(("Modified", df.string(from: d))) }
        if let p = attrs[.posixPermissions] as? NSNumber { r.append(("Permissions", String(p.intValue, radix: 8))) }
        if let o = attrs[.ownerAccountName] as? String { r.append(("Owner", o)) }
        if let g = attrs[.groupOwnerAccountName] as? String { r.append(("Group", g)) }
        if let n = attrs[.systemFileNumber] as? NSNumber { r.append(("Inode", n.stringValue)) }
        r.append(("Readable", fm.isReadableFile(atPath: url.path) ? "Yes" : "No"))
        rows = r

        if item.isDirectory {
            let s = await Task.detached { FS.directorySize(url) }.value
            sizeText = "\(formatBytes(s.size)) • \(s.files) files, \(s.folders) folders"
        } else {
            sizeText = "\(formatBytes(item.size)) (\(item.size) bytes)"
        }
    }
}
