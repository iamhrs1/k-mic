import Foundation
import SwiftUI

/// A short log of what happened to the microphone and the connection: times, states and error codes. No sound, no addresses.
/// It stays on the iPhone unless it is shared by hand.
enum Diary {
    private static let queue = DispatchQueue(label: "log", qos: .utility)       // everything below belongs to it
    private static let most = 300
    private static let file = URL.applicationSupportDirectory.appendingPathComponent("log.txt")
    private static var lines: [String] = {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }()
    private static var latest = "", repeated = false
    private static let clock: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "MM-dd HH:mm:ss.S"
        return format
    }()

    static func note(_ what: String) {
        let now = Date()
        queue.async {
            let line = clock.string(from: now) + "  " + what
            // The same thing over and over takes only two lines: the first time and the latest.
            if latest == what, repeated { lines.removeLast() }
            repeated = latest == what
            latest = what
            lines.append(line)
            if lines.count > most { lines.removeFirst(lines.count - most) }
            save()
        }
    }

    static var text: String { queue.sync { lines.joined(separator: "\n") } }

    static func clear() { queue.sync { lines = []; latest = ""; repeated = false; save() } }

    private static func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(lines.joined(separator: "\n").utf8).write(to: file, options: .atomic)
    }

    /// Apple's error codes are mostly four letters, such as !rec.
    static func name(_ code: Int) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        guard code > 0, bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return String(code) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct LogView: View {
    @EnvironmentObject private var model: Model
    @State private var text = Diary.text

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let details = model.details { Text(details).font(.footnote.monospacedDigit()).foregroundStyle(.secondary) }
                }
                Text(text.isEmpty ? "Nothing has been logged yet." : text)
                    .font(.caption.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding()
        }
        .defaultScrollAnchor(.bottom)
        .background(.black)
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { text = Diary.text }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Clear Log", systemImage: "trash") { Diary.clear(); text = "" }.disabled(text.isEmpty)
                ShareLink(item: text).disabled(text.isEmpty)
            }
        }
    }
}
