// Offline test for the real-time mixer: roles route L/R correctly and delays are sample-exact.
// Run with: ./Tests/run-render-test.sh
import Foundation
import AudioToolbox

@main
struct RenderTest {
    static func main() {
        let rs = RenderState()
        rs.configure(sampleRate: 48000)
        let n = 512, ch = 2, slots = 3
        for s in 0..<slots { rs.bufferSlot[s] = Int32(s); rs.bufferChanOffset[s] = 0; rs.slotChannels[s] = 2; rs.targetGain[s] = 1 }
        rs.bufferCount = slots
        rs.roleCode[0] = SpeakerRole.left.renderCode;   rs.targetDelay[0] = 0
        rs.roleCode[1] = SpeakerRole.center.renderCode; rs.targetDelay[1] = 50
        rs.roleCode[2] = SpeakerRole.right.renderCode;  rs.targetDelay[2] = 1000
        rs.masterTarget = 1
        rs.width = 1
        var l = [Float](repeating: 0, count: 48000), r = l
        l[100] = 1; r[300] = 0.5
        rs.setFile(left: l, right: r)
        rs.source = .file
        rs.filePlaying = false   // one silent cycle so gain ramps finish

        let outABL = AudioBufferList.allocate(maximumBuffers: slots)
        let bufs = (0..<slots).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: n * ch) }
        for s in 0..<slots {
            outABL[s] = AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(n * ch * 4), mData: bufs[s])
        }
        let inABL = AudioBufferList.allocate(maximumBuffers: 1)
        inABL.count = 0
        var captured = Array(repeating: [[Float]](repeating: [], count: ch), count: slots)
        for cycle in 0..<6 {
            if cycle == 1 { rs.filePlaying = true }
            rs.render(UnsafePointer(inABL.unsafePointer), outABL.unsafeMutablePointer)
            for s in 0..<slots { for c in 0..<ch { for i in 0..<n { captured[s][c].append(bufs[s][i * ch + c]) } } }
        }
        func spikes(_ a: [Float]) -> [(Int, Float)] { a.enumerated().filter { abs($0.element) > 1e-6 }.map { ($0.offset, $0.element) } }
        let base = n
        let expect: [[[(Int, Float)]]] = [
            [[(base + 100, 1)], [(base + 100, 1)]],                 // Left: L on both channels
            [[(base + 150, 1)], [(base + 350, 0.5)]],               // Center: ch0 = L, ch1 = R, +50
            [[(base + 1300, 0.5)], [(base + 1300, 0.5)]],           // Right: R on both channels, +1000
        ]
        var ok = true
        for s in 0..<slots {
            for c in 0..<ch {
                let got = spikes(captured[s][c])
                let exp = expect[s][c]
                let pass = got.count == exp.count && zip(got, exp).allSatisfy { $0.0 == $1.0 && abs($0.1 - $1.1) < 1e-5 }
                ok = ok && pass
                print("slot \(s) ch \(c): got \(got) expected \(exp) \(pass ? "OK" : "FAIL")")
            }
        }
        print(ok ? "ALL PASSED" : "FAILURES")
        exit(ok ? 0 : 1)
    }
}
