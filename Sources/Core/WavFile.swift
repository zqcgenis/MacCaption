import Foundation

/// 只给自检和测试用：读取 16 kHz、16 位的 WAV。正式使用时不读写任何声音文件。
enum WavFile {
    static func read(_ path: String) throws -> [Float] {
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        func number(_ offset: Int, _ length: Int) -> Int {
            (0..<length).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
        }
        func tag(_ offset: Int) -> String {
            String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
        }
        guard bytes.count > 44, tag(0) == "RIFF", tag(8) == "WAVE" else {
            throw EngineError.loadFailed(path)
        }
        var offset = 12, channels = 1, rate = 0, bits = 0
        while offset + 8 <= bytes.count {
            let size = number(offset + 4, 4), body = offset + 8
            if tag(offset) == "fmt " {
                channels = number(body + 2, 2)
                rate = number(body + 4, 4)
                bits = number(body + 14, 2)
            } else if tag(offset) == "data" {
                guard rate == SpeechBuffer.rate, bits == 16, channels >= 1 else { break }
                let frames = min(size, bytes.count - body) / (2 * channels)
                return (0..<frames).map { frame in
                    let raw = number(body + frame * 2 * channels, 2)
                    return Float(Int16(truncatingIfNeeded: raw)) / 32_768
                }
            }
            offset = body + size + size % 2
        }
        throw EngineError.loadFailed(path)
    }
}
