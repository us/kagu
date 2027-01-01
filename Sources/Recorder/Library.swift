import AppKit
import AVFoundation
import Foundation

struct RecordingItem: Identifiable, Hashable, Sendable {
    let url: URL
    let date: Date
    let duration: Double
    let transcript: URL?
    let transcriptText: String
    let tags: [String]  // the Finder tags of the file
    var colors: [String: Int] = [:]  // a tag's Finder color number, for the tags that have one
    var accession: String?  // "2026.43": its entry in the register, see `Register`
    var folder: String?  // the subfolder of the Recordings folder it lives in; nil for the top
    var preview = ""  // the first words of the transcript, read once in the scan (not on every redraw)
    var spoken = ""  // what was said, without the transcript's header and speaker lines: what the search looks in

    var id: URL { url }
    var stem: String { url.deletingPathExtension().lastPathComponent }
    var sidecar: URL { Library.sidecarURL(for: url) }

    /// "Recording 2026-10-21 17.07.14" is shown as "Oct 21 at 5:07 PM"; a name the user chose is shown as it is.
    var hasDefaultName: Bool { stem.wholeMatch(of: /Recording \d{4}-\d{2}-\d{2} \d{2}\.\d{2}\.\d{2}( \d+)?/) != nil }  // " 2": a second take in the same second
    var displayTitle: String { hasDefaultName ? date.formatted(.dateTime.month(.abbreviated).day().hour().minute()) : stem }
    var title: String { displayTitle }

    /// The same recording after its files moved to `url` (a rename or a move), until the next scan reads it again.
    func moved(to url: URL, folder: String?) -> RecordingItem {
        let stem = url.deletingPathExtension().lastPathComponent
        let transcript = transcript.map { url.deletingLastPathComponent().appending(path: stem + $0.lastPathComponent.dropFirst(self.stem.count)) }
        return RecordingItem(url: url, date: date, duration: duration, transcript: transcript, transcriptText: transcriptText, tags: tags, colors: colors, accession: accession, folder: folder, preview: preview, spoken: spoken)
    }
}

/// The recordings in the Recordings folder (every visible `.m4a`) with their transcripts,
/// newest first. It reloads by itself when the folder changes.
@MainActor @Observable
final class Library {
    private(set) var items: [RecordingItem] = []
    /// False until the folder has been read once, so an empty list is not mistaken for an empty library.
    private(set) var loaded = false
    var allTags: [String] { Set(items.flatMap(\.tags)).sorted() }
    /// Each tag's color, from any recording that has it.
    var tagColors: [String: Int] { items.reduce(into: [:]) { all, item in all.merge(item.colors) { first, _ in first } } }
    /// The subfolders of the Recordings folder, by name (a folder shows even while it is empty).
    private(set) var folders: [String] = []
    /// Every tag with the number of recordings that carry it, by name.
    var tagCounts: [(tag: String, count: Int)] { allTags.map { tag in (tag, items.filter { $0.tags.contains(tag) }.count) } }
    private(set) var register: Register

    /// `~/Music/Recordings`, or the folder after `--library` (a test aid, so screenshots never touch real recordings).
    /// `--selftest` gets an empty folder of its own: a check must not number, recover or transcribe real recordings.
    static let defaultFolder: URL = {
        if CommandLine.arguments.contains("--selftest") { return FileManager.default.temporaryDirectory.appending(path: "recorder-selftest-library") }
        if let i = CommandLine.arguments.firstIndex(of: "--library"), i + 1 < CommandLine.arguments.count {
            return URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Music/Recordings")
    }()

    /// Hidden next to the recording: ".<name>.tracks.m4a".
    nonisolated static func sidecarURL(for m4a: URL) -> URL {
        m4a.deletingLastPathComponent().appending(path: "." + m4a.deletingPathExtension().lastPathComponent + ".tracks.m4a")
    }

    let folder: URL
    private var stream: FSEventStreamRef?
    private var debounce: Task<Void, Never>?
    private var loading = false
    private var again = false
    private var known: [URL: (modified: Date, duration: Double)] = [:]

    init(folder: URL) {
        self.folder = folder
        register = Register(folder: folder)
        reload()
        watch()
    }

    /// The stream holds an unretained pointer to this library: it must stop before the library goes.
    isolated deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    func reload() {
        guard !loading else { again = true; return }
        loading = true
        let folder = folder
        let known = known
        Task {
            let scan = await Task.detached { Self.scan(folder, known: known) }.value
            items = register.number(scan.items)
            folders = scan.folders
            loaded = true
            self.known = scan.durations
            loading = false
            if again {
                again = false
                reload()
            }
        }
    }

    /// Reads the folder off the main thread. Durations come from the file header and are cached per modification date.
    nonisolated static func scan(_ folder: URL, known: [URL: (modified: Date, duration: Double)]) -> (items: [RecordingItem], durations: [URL: (modified: Date, duration: Double)], folders: [String]) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .tagNamesKey, .isRegularFileKey]
        let subfolders = Self.subfolders(of: folder)
        let places: [(url: URL, name: String?)] = [(folder, nil)] + subfolders.map { (folder.appending(path: $0, directoryHint: .isDirectory), $0) }
        var durations: [URL: (modified: Date, duration: Double)] = [:]
        var items: [RecordingItem] = []
        for place in places {
        let files = (try? FileManager.default.contentsOfDirectory(at: place.url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        // Regular files only: a folder named "x.m4a" is not a recording.
        for url in files where url.pathExtension == "m4a" && !url.lastPathComponent.hasSuffix(".partial.m4a") && ((try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false) {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let modified = values?.contentModificationDate ?? .distantPast
            var duration = 0.0
            if let cached = known[url], cached.modified == modified {
                duration = cached.duration
            } else if let file = try? AVAudioFile(forReading: url) {
                duration = Double(file.length) / file.fileFormat.sampleRate
            }
            durations[url] = (modified, duration)

            let stem = url.deletingPathExtension()
            let transcript = [stem.appendingPathExtension("md"), stem.appendingPathExtension("transcript.md")]
                .first { Self.isFile($0) }
            let text = transcript.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            // A default name holds the moment the recording started; the file date is when it was saved (later, for a recovered one).
            let started = DateFormatter.recordingStamp.date(from: String(stem.lastPathComponent.dropFirst("Recording ".count).prefix(19)))
            let blocks = Transcript.parse(text)
            let preview = blocks.first.map { String($0.text.prefix(160)) } ?? (transcript != nil ? "No speech found" : "No transcript")
            items.append(RecordingItem(url: url, date: stem.lastPathComponent.hasPrefix("Recording ") ? started ?? values?.creationDate ?? modified : values?.creationDate ?? modified, duration: duration, transcript: transcript, transcriptText: text, tags: values?.tagNames ?? [], colors: tagColors(of: url), accession: Register.read(url), folder: place.name, preview: preview, spoken: blocks.map(\.text).joined(separator: "\n")))
        }
        }
        return (items.sorted { $0.date > $1.date }, durations, subfolders)
    }

    /// Visible, real subfolders on the same disk, by name. A link or a mounted volume is skipped, so a move or
    /// a folder delete can never reach outside the library.
    nonisolated static func subfolders(of folder: URL) -> [String] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .volumeIdentifierKey, .isPackageKey]
        let home = (try? folder.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        return entries.compactMap { url -> String? in
            guard let v = try? url.resourceValues(forKeys: keys), v.isDirectory == true, v.isSymbolicLink != true, v.isPackage != true,
                  (v.volumeIdentifier as? NSObject) == home, Self.isFolderName(url.lastPathComponent) else { return nil }
            return url.lastPathComponent
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    nonisolated static func isFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
    }

    /// The endings a recording's own files use. A folder or a recording name must not end like one,
    /// or it would be taken for a part of another recording.
    nonisolated static let reservedEndings = [".m4a", ".md", ".caf", ".partial", ".transcript", ".tracks", ".raw", ".mic-clean"]

    /// The top folder is shown as "Recordings", so a subfolder of that name would be a second one.
    nonisolated static func isFolderName(_ name: String) -> Bool {
        !reservedEndings.contains { name.lowercased().hasSuffix($0) } && name.lowercased() != "recordings"
    }

    /// Every file that belongs to a recording, by the name it has next to the audio.
    nonisolated static func parts(of m4a: URL) -> [URL] {
        let stem = m4a.deletingPathExtension()
        return [m4a, stem.appendingPathExtension("md"), stem.appendingPathExtension("transcript.md"),
                stem.appendingPathExtension("raw.caf"), stem.appendingPathExtension("mic-clean.caf"), sidecarURL(for: m4a)]
    }

    /// Brings an audio file (a phone recording) into `directory` as an m4a, keeping its name and date; another
    /// format is converted. It is then a recording like any other, with one track (no You and Them).
    nonisolated static func importAudio(_ source: URL, into directory: URL) async throws -> URL {
        let stem = cleanName(source.deletingPathExtension().lastPathComponent)
        var target = directory.appending(path: stem.isEmpty ? "Imported" : stem).appendingPathExtension("m4a")
        var n = 2
        while parts(of: target).contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            target = directory.appending(path: "\(stem.isEmpty ? "Imported" : stem) \(n)").appendingPathExtension("m4a")
            n += 1
        }
        let created = try? source.resourceValues(forKeys: [.creationDateKey]).creationDate
        // Written under a hidden name and moved into place whole, so the list never shows half a file.
        let temporary = directory.appending(path: ".import-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: temporary) }
        if source.pathExtension.lowercased() == "m4a" {
            try FileManager.default.copyItem(at: source, to: temporary)
            Register.clear(temporary)  // a number from another Kagu library is not one of this register's
            guard ((try? AVAudioFile(forReading: temporary).length) ?? 0) > 0 else { throw RecorderError("\(source.lastPathComponent) has no audio.") }
        } else {
            guard let export = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetAppleM4A) else {
                throw RecorderError("Kagu cannot read \(source.lastPathComponent).")
            }
            try await export.export(to: temporary, as: .m4a)
        }
        // The day it was recorded, not the day it was brought in: the list sorts by it.
        if let created { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: temporary.path) }
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }

    /// Whether the list already shows this file as a recording. An mp3, or a file two folders down, is inside the
    /// Recordings folder but not in the list.
    nonisolated static func lists(_ url: URL, in folder: URL) -> Bool {
        let places = [folder] + subfolders(of: folder).map { folder.appending(path: $0, directoryHint: .isDirectory) }
        let parent = url.standardizedFileURL.deletingLastPathComponent().path
        return url.pathExtension == "m4a" && places.contains { $0.standardizedFileURL.path == parent }
    }

    /// A name for a file or a folder: no slash or colon, no leading dot, no ending of a recording's parts.
    nonisolated static func cleanName(_ name: String) -> String {
        var clean = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = clean.first, first == "." || first.isWhitespace { clean.removeFirst() }  // a leading dot would hide it
        // Room for the longest part ending (".transcript.md", the sidecar's dot and ".tracks.m4a") and a " 99".
        // Cut before the endings are checked, so the cut cannot leave one behind.
        while clean.utf8.count > 200 { clean.removeLast() }
        clean = clean.trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            for ending in reservedEndings where clean.lowercased().hasSuffix(ending) {
                clean = String(clean.dropLast(ending.count)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
        }
        return clean.trimmingCharacters(in: .whitespaces)
    }

    /// Moves every part of a recording to `stem` in `directory`, adding " 2", " 3" when the name is taken.
    /// All or nothing: a failure puts back what already moved. Returns the new audio file.
    private func moveParts(of item: RecordingItem, to directory: URL, stem: String) -> URL? {
        let from = Self.parts(of: item.url)
        func targets(_ name: String) -> [URL] { Self.parts(of: directory.appending(path: name).appendingPathExtension("m4a")) }
        var name = stem
        var n = 2
        // A target that is the source itself (only the case of a letter changes, on a case-insensitive disk) is free.
        while zip(from, targets(name)).contains(where: { $0 != $1 && FileManager.default.fileExists(atPath: $1.path) && !Self.sameFile($0, $1) }) {
            name = "\(stem) \(n)"
            n += 1
        }
        var done: [(URL, URL)] = []
        for (source, target) in zip(from, targets(name)) where source != target && Self.isFile(source) {
            do {
                try FileManager.default.moveItem(at: source, to: target)
                done.append((source, target))
            } catch {
                log("move failed: \(error)")
                var stuck: [URL] = []
                for (source, target) in done.reversed() {
                    do { try FileManager.default.moveItem(at: target, to: source) } catch { stuck.append(target) }
                }
                if !stuck.isEmpty {
                    moveProblem = "\(item.displayTitle) is split: \(stuck.map(\.lastPathComponent).joined(separator: ", ")) stayed in \(directory.lastPathComponent), the rest is in \(item.url.deletingLastPathComponent().lastPathComponent). Move them together in Finder."
                    log("move rollback incomplete: \(stuck.map(\.path))")
                }
                return nil
            }
        }
        guard !done.isEmpty else { return nil }
        let url = targets(name)[0]
        // At once, not at the next scan: the selection follows the new place without the detail going blank.
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            items[i] = item.moved(to: url, folder: directory.standardizedFileURL == folder.standardizedFileURL ? nil : directory.lastPathComponent)
        }
        onMove?(item.url, url)
        return url
    }

    /// Told about every rename and move, so a transcript in progress follows its recording.
    @ObservationIgnored var onMove: ((_ old: URL, _ new: URL) -> Void)?
    /// Set when a failed move could not be put back completely; the view shows it once and clears it.
    var moveProblem: String?
    /// Recordings on their way to the Trash (it is asynchronous): a title edit left open must not rename them meanwhile.
    private(set) var trashing: Set<URL> = []

    nonisolated static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let key = URLResourceKey.fileResourceIdentifierKey
        guard let x = try? a.resourceValues(forKeys: [key]).fileResourceIdentifier as? NSObject,
              let y = try? b.resourceValues(forKeys: [key]).fileResourceIdentifier as? NSObject else { return false }
        return x.isEqual(y)
    }

    /// The folder on disk for a sidebar folder (nil is the Recordings folder itself).
    func directory(_ name: String?) -> URL {
        name.map { folder.appending(path: $0, directoryHint: .isDirectory) } ?? folder
    }

    /// Moves a recording and all its parts into another folder. Returns the new location.
    func move(_ item: RecordingItem, to name: String?) -> URL? {
        guard item.folder != name else { return nil }
        let url = moveParts(of: item, to: directory(name), stem: item.stem)
        reload()
        return url
    }

    /// Makes "New Folder" (or " 2" and on) and returns its name.
    func createFolder(_ wanted: String = "New Folder") -> String? {
        let base = Self.cleanName(wanted).isEmpty || !Self.isFolderName(Self.cleanName(wanted)) ? "New Folder" : Self.cleanName(wanted)
        var name = base
        var n = 2
        while FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
            name = "\(base) \(n)"
            n += 1
        }
        do {
            try FileManager.default.createDirectory(at: folder.appending(path: name, directoryHint: .isDirectory), withIntermediateDirectories: false)
        } catch {
            log("new folder failed: \(error)")
            return nil
        }
        reload()
        return name
    }

    /// Renames a folder; nothing inside it changes. Returns the new name.
    func renameFolder(_ name: String, to wanted: String) -> String? {
        let clean = Self.cleanName(wanted)
        let onlyCase = clean.lowercased() == name.lowercased()
        guard !clean.isEmpty, clean != name, Self.isFolderName(clean), Self.subfolders(of: folder).contains(name),
              onlyCase || !FileManager.default.fileExists(atPath: folder.appending(path: clean).path) else { return nil }
        do {
            try FileManager.default.moveItem(at: directory(name), to: directory(clean))
        } catch {
            log("rename folder failed: \(error)")
            return nil
        }
        let to = directory(clean)
        for (i, item) in items.enumerated() where item.folder == name {
            let url = to.appending(path: item.url.lastPathComponent)
            items[i] = item.moved(to: url, folder: clean)
            onMove?(item.url, url)
        }
        reload()
        return clean
    }

    /// Puts the folder's recordings back in the Recordings folder, then moves the folder to the Trash only when
    /// nothing else is left in it. Returns a sentence for the user when something stayed.
    /// `moved` maps each recording's old place to its new one (a taken name gets " 2").
    func deleteFolder(_ name: String) -> (note: String?, moved: [URL: URL]) {
        guard Self.subfolders(of: folder).contains(name) else { return (nil, [:]) }
        moveProblem = nil
        var moved: [URL: URL] = [:]
        // Read from disk, not from the last reload: the folder may have changed a moment ago.
        for item in Self.scan(folder, known: known).items where item.folder == name {
            guard let url = moveParts(of: item, to: folder, stem: item.stem) else {
                reload()
                return (moveProblem ?? "Could not move \(item.displayTitle) out of \(name), so the folder was kept.", moved)
            }
            moved[item.url] = url
        }
        let place = directory(name)
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? []).filter { $0 != ".DS_Store" }
        if left.isEmpty {
            NSWorkspace.shared.recycle([place]) { [weak self] _, _ in Task { @MainActor in self?.reload() } }
            return (nil, moved)
        }
        reload()
        return ("The recordings of \(name) are back in Recordings. The folder still holds \(left.count) other file\(left.count == 1 ? "" : "s"), so it was kept.", moved)
    }

    /// Renames a recording and everything that belongs to it. Returns the new location, or nil when nothing changed.
    /// Either every file moves or none does.
    func rename(_ item: RecordingItem, to name: String) -> URL? {
        // A text field turns the non-breaking space in a date title into a plain space: that is not a new name.
        guard name.trimmingCharacters(in: .whitespacesAndNewlines).normalizedSpaces != item.displayTitle.normalizedSpaces else { return nil }
        let clean = Self.cleanName(name).replacingOccurrences(of: ".partial", with: "")
        guard !clean.isEmpty, clean != item.stem else { return nil }
        // It stays in its own folder.
        moveProblem = nil
        let url = moveParts(of: item, to: item.url.deletingLastPathComponent(), stem: clean)
        reload()
        return url
    }

    /// Told after a recording was renamed by Kagu itself (a title from its summary, and the undo of it): the list moves its selection.
    @ObservationIgnored var onRetitle: ((_ old: URL, _ new: URL) -> Void)?

    /// Gives a recording that still has its default name a title of Kagu's making. It is looked up by where it is now:
    /// nil, and nothing renamed, when it is not in the library, has a name somebody chose, or is on its way to the Trash.
    func retitle(_ url: URL, to title: String) -> URL? {
        guard let item = items.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }), item.hasDefaultName else { return nil }
        return renameWithUndo(item, to: title)
    }

    /// A rename with one undo step, "Rename", that puts the old name back while the recording is still at the new one and the old name is free.
    private func renameWithUndo(_ item: RecordingItem, to name: String) -> URL? {
        guard !trashing.contains(item.url) else { return nil }
        guard let new = rename(item, to: name) else { return nil }
        onRetitle?(item.url, new)
        guard let undoManager else { return new }
        let old = item.url
        // Its own group, so the menu reads "Undo Rename"; inside an undo or a redo the step is the other direction of it.
        let grouped = !undoManager.isUndoing && !undoManager.isRedoing
        if grouped { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { library in
            guard let current = library.items.first(where: { $0.url == new }), !Self.parts(of: old).contains(where: Self.isFile) else { return }
            _ = library.renameWithUndo(current, to: item.stem)
        }
        undoManager.setActionName("Rename")
        if grouped { undoManager.endUndoGrouping() }
        return new
    }

    /// The window's undo manager: a trash is registered there, so Edit > Undo puts the recording back.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// Told after Undo Move to Trash: the recording when its audio is back, and why a part could not come back.
    @ObservationIgnored var onPutBack: ((_ item: RecordingItem?, _ problem: String?) -> Void)?

    /// Told before a recording goes to the Trash, from any place that trashes it: the list moves its selection on.
    @ObservationIgnored var willTrash: ((RecordingItem) -> Void)?

    /// Moves a recording, its transcript and its sidecar to the Trash (they can be put back from there).
    func trash(_ item: RecordingItem) {
        willTrash?(item)
        let files = Self.parts(of: item.url).filter { Self.isFile($0) }
        trashing.insert(item.url)
        NSWorkspace.shared.recycle(files) { [weak self] trashed, _ in
            Task { @MainActor in
                guard let self else { return }
                self.trashing.remove(item.url)
                self.reload()
                        guard !trashed.isEmpty, let undoManager = self.undoManager else { return }
                undoManager.beginUndoGrouping()  // its own group, so the menu reads "Undo Move to Trash"
                undoManager.registerUndo(withTarget: self) { $0.putBack(trashed, of: item) }
                undoManager.setActionName("Move to Trash")
                undoManager.endUndoGrouping()
            }
        }
    }

    /// Undo of `trash`, as Finder's Put Back: every part from the Trash to where it was. The audio goes first;
    /// when it cannot come back, nothing else does, so no transcript is left without its recording.
    private func putBack(_ trashed: [URL: URL], of item: RecordingItem) {
        var failed: [String] = []
        var back = trashed[item.url] == nil  // its own audio, not a file that took its name since
        for (place, inTrash) in trashed.sorted(by: { $0.key == item.url && $1.key != item.url }) {
            let name = place == item.url ? "the audio" : String(place.lastPathComponent.drop { $0 == "." })
            if FileManager.default.fileExists(atPath: place.path) {
                failed.append("\(name) has a file of the same name in its place")
            } else {
                do {
                    // Finder recreates a folder that is gone (a folder deleted since); so does this.
                    try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: inTrash, to: place)
                    if place == item.url { back = true }
                    continue
                } catch {
                    log("put back failed: \(error)")
                    failed.append(FileManager.default.fileExists(atPath: inTrash.path) ? "\(name) could not be moved (\(error.localizedDescription))" : "\(name) is no longer in the Trash")
                }
            }
            if place == item.url { break }
        }
        reload()
        let problem = failed.isEmpty ? nil
            : back ? "\(item.displayTitle) is back, but \(failed.formatted(.list(type: .and)))."
            : "Could not put \(item.displayTitle) back: \(failed.formatted(.list(type: .and)))."
        onPutBack?(back ? item : nil, problem)
    }

    /// Finder keeps a tag's color next to its name ("Red\n6") in this attribute; `tagNamesKey` gives only the names.
    nonisolated static func tagColors(of url: URL) -> [String: Int] {
        let name = "com.apple.metadata:_kMDItemUserTags"
        let size = getxattr(url.path, name, nil, 0, 0, 0)
        guard size > 0 else { return [:] }
        var data = Data(count: size)
        guard data.withUnsafeMutableBytes({ getxattr(url.path, name, $0.baseAddress, size, 0, 0) }) == size,
              let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] else { return [:] }
        let pairs = entries.compactMap { entry -> (String, Int)? in
            let parts = entry.split(separator: "\n")
            guard parts.count == 2, let number = Int(parts[1]), number > 0 else { return nil }
            return (String(parts[0]), number)
        }
        return Dictionary(pairs) { first, _ in first }
    }

    /// The color tags as Finder names them in this language ("Red"); a tag of that name gets its color from the system.
    static func colorTagName(_ number: Int) -> String? {
        let labels = NSWorkspace.shared.fileLabels
        return labels.indices.contains(number) ? labels[number] : nil
    }

    /// Tags are Finder tags, so they show up in Finder and Spotlight too. Changing one does not touch the
    /// folder, so there is no file event: reload by hand.
    /// Adds or removes one tag, on the tags the file has now: one set in Finder since the last scan stays.
    func setTag(_ tag: String, _ on: Bool, for url: URL) {
        let current = ((try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []).filter { $0 != tag }
        setTags(on ? current + [tag] : current, for: url)
    }

    func setTags(_ tags: [String], for url: URL) {
        try? (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
        reload()
    }

    /// One FSEvents stream over the Recordings folder and its subfolders. The library lives as long as the app.
    private func watch() {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            // A recording being written changes its hidden CAF all the time; the scan never shows hidden files.
            guard let info, let names = unsafeBitCast(paths, to: NSArray.self) as? [String],
                  names.contains(where: { !URL(fileURLWithPath: $0).lastPathComponent.hasPrefix(".") }) else { return }
            let library = Unmanaged<Library>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { library.scheduleReload() }  // the stream runs on the main queue
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    /// At most one reload every 0.6 s: a recording being written touches the folder all the time, and a
    /// debounce would put every reload off until it stops.
    private func scheduleReload() {
        guard debounce == nil else { return }
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(600))
            debounce = nil
            reload()
        }
    }
}

/// The accession register: every recording gets "<year>.<n>", n counting per year, and a number is never
/// given twice, so a deleted recording leaves a gap that is counted as withdrawn. The number lives on the
/// file (an extended attribute, which a rename keeps); the counts issued live in the app's defaults, per folder.
struct Register {
    static let attribute = "local.recorder.accession"
    let key: String
    private(set) var issued: [String: Int]  // year: the last number given that year

    init(folder: URL) {
        key = "accession \(folder.standardizedFileURL.path)"
        issued = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
    }

    var total: Int { issued.values.reduce(0, +) }

    func next(for date: Date) -> String {
        let year = String(Calendar.current.component(.year, from: date))
        return "\(year).\(issued[year, default: 0] + 1)"
    }

    /// Gives every item without a number the next one, oldest first, and writes it onto the file.
    // ponytail: a Finder duplicate copies the attribute, so two files can share a number; renumber the copy if that ever matters.
    mutating func number(_ items: [RecordingItem]) -> [RecordingItem] {
        var items = items
        // The highest count wins: another copy of the app may have numbered since this one started, and a
        // number on disk above the count (files from elsewhere) moves it up. Both before anything is given.
        let stored = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        issued.merge(stored, uniquingKeysWith: max)
        for case let number? in items.map(\.accession) {
            let parts = number.split(separator: ".")
            if parts.count == 2, let n = Int(parts[1]), n > issued[String(parts[0]), default: 0] { issued[String(parts[0])] = n }
        }
        for i in items.indices.sorted(by: { items[$0].date < items[$1].date }) where items[i].accession == nil {
            let number = next(for: items[i].date)
            guard Self.write(number, to: items[i].url) else { continue }
            issued[String(number.prefix { $0 != "." }), default: 0] += 1
            items[i].accession = number
        }
        UserDefaults.standard.set(issued, forKey: key)
        return items
    }

    /// A copy made by the app (Export) is not a second entry: it leaves the register's number behind.
    static func clear(_ url: URL) { removexattr(url.path, attribute, 0) }

    static func read(_ url: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: 32)
        let length = getxattr(url.path, attribute, &buffer, buffer.count, 0, 0)
        guard length > 0 else { return nil }
        return String(decoding: buffer[..<length], as: UTF8.self)
    }

    static func write(_ number: String, to url: URL) -> Bool {
        let bytes = Array(number.utf8)
        return setxattr(url.path, attribute, bytes, bytes.count, 0, 0) == 0
    }
}

extension DateFormatter {
    /// "2026-10-21 17.07.14", the date text in a default recording name.
    nonisolated(unsafe) static let recordingStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()
}

extension String {
    /// Narrow and no-break spaces (the date formatter puts one before AM and PM) as plain spaces.
    var normalizedSpaces: String { replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ") }
}
