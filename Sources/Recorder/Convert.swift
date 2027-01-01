import AVFoundation
import Foundation

/// Linear up to 0.8, then a gentle curve that never passes 1: a boosted voice on top of loud audio must not clip.
private func softClip(_ x: Float) -> Float {
    let a = abs(x)
    if a <= 0.8 { return x }
    return (x < 0 ? -1 : 1) * (0.8 + 0.2 * tanhf((a - 0.8) / 0.2))
}

enum Convert {
    /// Mixes the 3 channel CAF (mic, system L, system R) into a mono AAC m4a, the format Whisper reads: the mic,
    /// with the speaker echo removed, over the system audio, and one gain for the whole file keeps the loudest
    /// moment under full scale. The m4a is written under a temporary name and moved into place only
    /// when it reads back with the full length; then the CAF is deleted. The same pass also writes the
    /// cleaned mic and the system audio as two 16 kHz mono WAVs into `tracksFolder` (returned; it is
    /// removed again if the conversion fails) and a small hidden sidecar next to the m4a, so a transcript
    /// can be made later with the two sides apart. The caller deletes `tracksFolder` unless it transcribes now.
    /// `needsSidecar`: when the sidecar cannot be written nothing is saved and the CAF stays, for another try. When false the m4a
    /// is saved without it, unless the disk is nearly full: then another try with more room can still keep the two sides.
    @discardableResult
    static func run(caf: URL, to m4a: URL, keepRaw: Bool, cancelEcho: Bool = true, needsSidecar: Bool = true, tracksFolder: URL) throws -> URL {
        let input = try AVAudioFile(forReading: caf, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = input.processingFormat.sampleRate
        guard input.processingFormat.channelCount == 3 else { throw RecorderError("\(caf.lastPathComponent) is not a Kagu file.") }
        let frame = EchoCanceller.frameSize(sampleRate: rate)
        let chunk = frame * 128  // a whole number of canceller frames
        let inBuffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(chunk))!
        let mic = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
        let reference = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
        defer { mic.deallocate(); reference.deallocate() }

        /// Reads the whole file, handing each chunk's cleaned mic and the system channels to `body`.
        /// A fresh canceller each time, so every pass sees the same cleaned mic (Speex is deterministic).
        func pass(cancelEcho: Bool, _ body: (_ mic: UnsafePointer<Float>, _ rawMic: UnsafePointer<Float>, _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ count: Int) throws -> Void) throws -> EchoCanceller? {
            input.framePosition = 0
            let canceller = cancelEcho ? EchoCanceller(sampleRate: rate) : nil
            while input.framePosition < input.length {
                try input.read(into: inBuffer, frameCount: AVAudioFrameCount(chunk))
                if inBuffer.frameLength == 0 { break }  // a file shorter than its header says; the length check below catches it
                let c = inBuffer.floatChannelData!
                let n = Int(inBuffer.frameLength)
                mic.update(from: c[0], count: n)
                if let canceller {
                    let padded = (n + frame - 1) / frame * frame  // the last partial frame is zero padded
                    for i in 0..<padded {
                        reference[i] = i < n ? (c[1][i] + c[2][i]) / 2 : 0
                        if i >= n { mic[i] = 0 }
                    }
                    for start in stride(from: 0, to: padded, by: frame) {
                        canceller.process(mic: mic + start, reference: reference + start)
                    }
                }
                try body(mic, c[0], c[1], c[2], n)
            }
            return canceller
        }

        // Pass 1 finds the peak for both outcomes and whether there is any echo to remove at all. The peak depends on
        // the mic boost, which is only known after this pass, so it is kept for each boost the mic can get.
        let boosts: [Float] = [1, 1.5, 2, 3, 4, 5, 6]
        var cleanPeaks = [Float](repeating: 0, count: boosts.count), rawPeaks = cleanPeaks
        // Loudness of the voice parts only (samples above about -42 dBFS), for the mic and for the Mac audio.
        var micSquares = 0.0, micCount = 0.0, sysSquares = 0.0, sysCount = 0.0
        let floor: Float = 0.008
        let probe = try pass(cancelEcho: cancelEcho) { m, raw, l, r, n in
            for i in 0..<n {
                for (k, b) in boosts.enumerated() {
                    cleanPeaks[k] = max(cleanPeaks[k], abs(l[i] + m[i] * b), abs(r[i] + m[i] * b))
                    rawPeaks[k] = max(rawPeaks[k], abs(l[i] + raw[i] * b), abs(r[i] + raw[i] * b))
                }
                if abs(m[i]) > floor { micSquares += Double(m[i] * m[i]); micCount += 1 }
                let system = (l[i] + r[i]) / 2
                if abs(system) > floor { sysSquares += Double(system * system); sysCount += 1 }
            }
        }
        // A quiet mic (the input volume of the Mac is often low) is brought up to the level of the other
        // side, or to a normal speech level when nobody else talks. Never turned down, at most 6 times up.
        let minimum = rate  // one second of voice, else there is nothing to measure
        let micRMS = micCount > minimum ? Float((micSquares / micCount).squareRoot()) : 0
        let sysRMS = sysCount > minimum ? Float((sysSquares / sysCount).squareRoot()) : 0
        let wanted: Float = micRMS > 0 ? min(6, max(1, max(sysRMS, 0.07) / micRMS)) : 1
        let step = boosts.lastIndex { $0 <= wanted } ?? 0  // the boost is rounded down to one whose peak is known
        let micGain = boosts[step]
        let reduction = probe?.echoReductionDB ?? 0
        let removeEcho = reduction >= 2  // headphones measure about 0.4 dB: then the mic stays exactly as recorded
        let peak = removeEcho ? cleanPeaks[step] : rawPeaks[step]
        let gain = peak > 0.9 ? 0.9 / peak : 1  // AAC overshoots peaks a little, keep 1 dB of room

        let partial = m4a.deletingPathExtension().appendingPathExtension("partial.m4a")
        try? FileManager.default.removeItem(at: partial)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let output = try AVAudioFile(forWriting: partial, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var finished = false
        defer {
            if !finished {
                try? FileManager.default.removeItem(at: partial)
                try? FileManager.default.removeItem(at: tracksFolder)
            }
        }
        let sink = try TrackSink(folder: tracksFolder, sampleRate: rate)
        let outBuffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!, frameCapacity: AVAudioFrameCount(chunk))!
        // Test aid behind --keep-raw: the cleaned mic alone, so the canceller can be scored exactly.
        let cleanMic = keepRaw ? try AVAudioFile(forWriting: m4a.deletingPathExtension().appendingPathExtension("mic-clean.caf"), settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false) : nil
        let monoBuffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!, frameCapacity: AVAudioFrameCount(chunk))!
        var boosted = [Float](repeating: 0, count: chunk)
        let cleaner = try pass(cancelEcho: removeEcho) { m, _, l, r, n in
            let o = outBuffer.floatChannelData!
            for i in 0..<n {
                boosted[i] = softClip(m[i] * micGain)
                o[0][i] = softClip(((l[i] + r[i]) / 2 + m[i] * micGain) * gain)  // never louder than the left or right sum the peak was taken from
            }
            outBuffer.frameLength = AVAudioFrameCount(n)
            try output.write(from: outBuffer)
            try boosted.withUnsafeBufferPointer { try sink.feed(mic: $0.baseAddress!, left: l, right: r, count: n) }
            if let cleanMic {
                monoBuffer.floatChannelData![0].update(from: m, count: n)
                monoBuffer.frameLength = AVAudioFrameCount(n)
                try cleanMic.write(from: monoBuffer)
            }
        }
        output.close()
        cleanMic?.close()
        try sink.finish()

        let written = try AVAudioFile(forReading: partial).length
        log("convert: \(caf.lastPathComponent) \(input.length) frames, gain \(gain), mic gain \(String(format: "%.1f", micGain)) (mic \(String(format: "%.3f", micRMS)), mac \(String(format: "%.3f", sysRMS))), echo reduction \(String(format: "%.1f", reduction)) dB, removal \(cleaner.map { "on, \($0.guardedFrames) frames kept raw" } ?? "off"), m4a \(written) frames")
        guard abs(written - input.length) <= 2048 else {
            throw RecorderError("The saved recording is incomplete.")
        }
        // Before the m4a appears: once the recording is in the library it is whole, so a rename or a transcript
        // made right away has both sides.
        do { try Tracks.writeSidecar(me: sink.me.url, them: sink.them.url, to: Library.sidecarURL(for: m4a)) } catch {
            log("sidecar failed: \(error)")
            if needsSidecar || freeSpace(at: caf.deletingLastPathComponent()) ?? 1 << 50 <= 1 << 30 { throw error }
        }
        if FileManager.default.fileExists(atPath: m4a.path) {
            _ = try FileManager.default.replaceItemAt(m4a, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: m4a)
        }
        // A header that says less than the file holds (a crash at a bad moment): the rest was not read, so the raw file is kept.
        let unread = size(of: caf) - Int(input.length) * Int(input.fileFormat.streamDescription.pointee.mBytesPerFrame)
        if unread > 1 << 16 { log("convert: \(unread) bytes of \(caf.lastPathComponent) were not read, the raw file is kept") }
        if keepRaw || unread > 1 << 16 {
            let raw = rawURL(for: m4a)
            try? FileManager.default.removeItem(at: raw)
            try FileManager.default.moveItem(at: caf, to: raw)
        } else {
            try FileManager.default.removeItem(at: caf)
        }
        finished = true
        return tracksFolder
    }

    /// Where the raw file stays when it is kept: next to the recording.
    static func rawURL(for m4a: URL) -> URL { m4a.deletingPathExtension().appendingPathExtension("raw.caf") }

    private static func size(of file: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0 }

    /// Saving takes about as much room as the raw file has, and never starts with less than 1 GB.
    static func hasRoom(for caf: URL) -> Bool { freeSpace(at: caf.deletingLastPathComponent()) ?? 1 << 50 > max(1 << 30, size(of: caf)) }

    /// The m4a name for a hidden in-progress CAF (".Recording <date>.caf").
    static func finalURL(for caf: URL) -> URL {
        let name = String(caf.deletingPathExtension().lastPathComponent.dropFirst())
        return caf.deletingLastPathComponent().appending(path: name).appendingPathExtension("m4a")
    }

    /// CAFs left by a crash or a forced quit. A CAF written in the last 10 s may belong to a
    /// recording that is still running in another copy of the app, so it is left alone.
    static func leftovers(in folder: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [])) ?? []
        return files.filter {
            let modified = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return $0.lastPathComponent.hasPrefix(".Recording ") && $0.pathExtension == "caf" && modified < Date(timeIntervalSinceNow: -10)
        }
    }

    /// Self check: a made-up recording (you in the first half, the Mac in the second) through the real save.
    static func selfTest(in root: URL) -> [String] {
        var failures: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
        let fm = FileManager.default
        let folder = root.appending(path: "Convert")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
        let frames = 320_000  // 20 s
        /// Writes the made-up recording and hands back the file, still open as during a recording.
        func record(_ url: URL) throws -> AVAudioFile {
            let file = try Capture.rawFile(at: url)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))!
            buffer.frameLength = AVAudioFrameCount(frames)
            let data = buffer.floatChannelData![0]  // interleaved
            for i in 0..<frames {
                let you = i < frames / 2
                data[i * 3] = you ? 0.4 * sinf(Float(i) * 0.15) : 0
                data[i * 3 + 1] = you ? 0 : 0.4 * sinf(Float(i) * 0.1)
                data[i * 3 + 2] = data[i * 3 + 1]
            }
            try file.write(from: buffer)
            return file
        }
        func save(_ caf: URL, to m4a: URL, needsSidecar: Bool = true) -> Error? {
            do { try run(caf: caf, to: m4a, keepRaw: false, needsSidecar: needsSidecar, tracksFolder: folder.appending(path: "tracks-\(UUID().uuidString)")) } catch { return error }
            return nil
        }
        func length(_ m4a: URL) -> Int { (try? AVAudioFile(forReading: m4a)).map { Int($0.length) } ?? -1 }

        do {
            let caf = folder.appending(path: ".Recording good.caf"), m4a = finalURL(for: caf)
            try record(caf).close()
            let error = save(caf, to: m4a)
            expect(error == nil && abs(length(m4a) - frames) <= 2048, "a save keeps the whole length: \(length(m4a)) of \(frames), \(error.map { "\($0)" } ?? "no error")")
            expect(!exists(caf), "the raw file goes once the recording is saved")
            let back = folder.appending(path: "back")
            try Tracks.splitSidecar(Library.sidecarURL(for: m4a), into: back)
            let you = Waveform.peaks(in: try AVAudioFile(forReading: back.appending(path: "me.wav")), count: 4)
            let them = Waveform.peaks(in: try AVAudioFile(forReading: back.appending(path: "them.wav")), count: 4)
            expect(you[0] > 0.3 && you[3] < 0.1 && them[3] > 0.3 && them[0] < 0.1, "a save keeps each side in its own track: \(you) \(them)")

            // 238 bytes: the m4a and its partial name fit in the 255 a name may have, the partial name of the sidecar does not.
            let long = folder.appending(path: String(repeating: "x", count: 238) + ".m4a")
            let source = folder.appending(path: ".Recording sidecar.caf")
            try record(source).close()
            expect(save(source, to: long) != nil && exists(source) && !exists(long), "a save that cannot keep the two sides apart keeps the raw file")
            if !exists(source) { try record(source).close() }
            expect(save(source, to: long, needsSidecar: false) == nil && !exists(source) && abs(length(long) - frames) <= 2048 && !exists(Library.sidecarURL(for: long)), "a recovery saves the recording without the two sides: \(length(long))")

            let crashed = folder.appending(path: ".Recording crashed.caf"), open = folder.appending(path: "open.caf")
            let writer = try record(open)
            try fm.copyItem(at: open, to: crashed)
            writer.close()
            let onDisk = (try fm.attributesOfItem(atPath: crashed.path)[.size] as? Int ?? 0) / 6  // the last moment may not be on the disk yet
            let problem = save(crashed, to: finalURL(for: crashed))
            let kept = length(finalURL(for: crashed))
            expect(problem == nil && onDisk > frames - 16_000 && abs(kept - onDisk) <= 4096, "a file a crash left open is saved as far as it was written: \(kept) of \(onDisk), \(problem.map { "\($0)" } ?? "no error")")

            // A chunk the reader skips, as large as what a wrong header would hide.
            let hidden = folder.appending(path: ".Recording hidden.caf"), saved = finalURL(for: hidden)
            try record(hidden).close()
            let handle = try FileHandle(forWritingTo: hidden)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("free".utf8) + withUnsafeBytes(of: Int64(200_000).bigEndian) { Data($0) } + Data(count: 200_000))
            try handle.close()
            expect(save(hidden, to: saved) == nil && abs(length(saved) - frames) <= 2048 && !exists(hidden) && exists(rawURL(for: saved)), "a raw file with more in it than was read is kept")

            let junk = folder.appending(path: ".Recording junk.caf"), stereo = folder.appending(path: ".Recording stereo.caf")
            try Data("not audio".utf8).write(to: junk)
            let two = AVAudioFormat(standardFormatWithSampleRate: Capture.fileRate, channels: 2)!
            let silence = AVAudioPCMBuffer(pcmFormat: two, frameCapacity: 1600)!
            silence.frameLength = 1600
            let other = try AVAudioFile(forWriting: stereo, settings: two.settings)
            try other.write(from: silence)
            other.close()
            for caf in [junk, stereo] { expect(save(caf, to: finalURL(for: caf)) != nil && exists(caf) && !exists(finalURL(for: caf)), "a file that is not a recording stays: \(caf.lastPathComponent)") }
        } catch {
            failures.append("save: \(error)")
        }

        let left = folder.appending(path: "left")
        try? fm.createDirectory(at: left, withIntermediateDirectories: true)
        for name in [".Recording old.caf", "Recording old.raw.caf", ".Recording old.caf.trying", ".Recording fresh.caf"] {
            fm.createFile(atPath: left.appending(path: name).path, contents: Data("x".utf8), attributes: name.contains("fresh") ? nil : [.modificationDate: Date(timeIntervalSinceNow: -60)])
        }
        let found = leftovers(in: left).map(\.lastPathComponent)
        expect(found == [".Recording old.caf"], "only a raw file nobody writes to is a leftover: \(found)")
        expect(Tracks.cache.path.hasPrefix(fm.temporaryDirectory.path), "a check never cleans the real cache")
        return failures
    }
}
