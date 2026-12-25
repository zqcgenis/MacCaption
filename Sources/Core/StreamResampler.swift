import Foundation

/// 把任意采样率的单声道声音连续转换成 16 kHz。分块送入与一次送入的结果完全相同。
/// 用加窗 sinc 滤波，先滤掉 8 kHz 以上的声音，避免混叠成杂音。
struct StreamResampler {
    private let step: Int  // 每输出一个采样，输入前进 step / phases 个采样
    private let phases: Int
    private let half: Int
    private let kernels: [[Float]]  // 每个小数位置一组系数
    private var history: [Float]
    private var position = 0  // 下一个输出采样的位置，单位是 1 / phases 个输入采样

    init(inputRate: Int, outputRate: Int = SpeechBuffer.rate) {
        func divisor(_ a: Int, _ b: Int) -> Int { b == 0 ? a : divisor(b, a % b) }
        let common = divisor(inputRate, outputRate)
        let ratio = max(1, Double(inputRate) / Double(outputRate))
        let cutoff = 0.94 / ratio
        let half = Int((24 * ratio).rounded(.up)), phases = outputRate / common
        var table: [[Float]] = []
        for phase in 0..<phases {
            let fraction = Double(phase) / Double(phases)
            var weights = (0..<2 * half).map { index -> Double in
                let distance = Double(index - half + 1) - fraction
                let x = distance * cutoff * .pi
                let sinc = abs(x) < 1e-9 ? 1 : sin(x) / x
                let edge = distance / Double(half)
                let window =
                    abs(edge) >= 1 ? 0 : 0.42 + 0.5 * cos(.pi * edge) + 0.08 * cos(2 * .pi * edge)
                return sinc * window
            }
            let total = weights.reduce(0, +)
            weights = weights.map { $0 / total }
            table.append(weights.map(Float.init))
        }
        step = inputRate / common
        self.phases = phases
        self.half = half
        kernels = table
        history = [Float](repeating: 0, count: half - 1)
    }

    mutating func process(_ input: [Float]) -> [Float] {
        if step == phases { return input }
        history.append(contentsOf: input)
        var output: [Float] = []
        output.reserveCapacity(input.count * phases / step + 1)
        while true {
            let start = position / phases
            guard start + 2 * half <= history.count else { break }
            let kernel = kernels[position % phases]
            var sum: Float = 0
            history.withUnsafeBufferPointer { samples in
                kernel.withUnsafeBufferPointer { weights in
                    for index in 0..<2 * half { sum += samples[start + index] * weights[index] }
                }
            }
            output.append(sum)
            position += step
        }
        let used = min(position / phases, history.count)
        history.removeFirst(used)
        position -= used * phases
        return output
    }
}
