import XCTest
@testable import MidPasteCore

/// 四指轻点识别的测试。
///
/// 样本不是编的：全部来自 2026-09-24 在 macOS 27.2 / 内建触控板上的**分阶段实测**
/// （每类动作由「停手 ≥3 秒」自动分组，阶段有标注，探针见提交说明）。
/// 表里每行就是当时录到的一段接触。
///
/// 为什么要把实测样本钉进测试：阈值是从这 17 段里量出来的，
/// **样本一进测试，阈值就不再是"看着差不多"**——改阈值会让这张表说话。
final class FourFingerTapRecognizerTests: XCTestCase {
    /// (手指数, 时长秒, 帧数, magnify 事件数, 期望判定)
    private let measured: [(fingers: Int, duration: Double, frames: Int, magnify: Int, isTap: Bool)] = [
        // 四指轻点 ×5 —— 时长 0.136–0.166，涨知识的是 magnify 恒为 1
        (4, 0.166, 12, 1, true),
        (4, 0.150, 11, 1, true),
        (4, 0.166, 11, 1, true),
        (4, 0.166, 12, 1, true),
        (4, 0.136, 10, 1, true),
        // 四指轻扫 ×4 —— 时长和 magnify 两条都超
        (4, 0.227, 16, 7, false),
        (4, 0.301, 21, 10, false),
        (4, 0.241, 17, 8, false),
        (4, 0.271, 19, 10, false),
        // 四指捏合 ×5
        (4, 0.299, 21, 10, false),
        (4, 0.285, 20, 10, false),
        (4, 0.268, 18, 10, false),
        (4, 0.331, 23, 10, false),
        (4, 0.256, 18, 9, false),
        // 三指拖移 ×3 —— 光靠手指数这一条就该否掉
        (3, 0.471, 32, 0, false),
        (3, 0.480, 33, 0, false),
        (3, 0.496, 33, 0, false),
    ]

    /// 按「时长 + 帧数 + magnify 数」重放一段接触，返回判定。
    /// magnify 事件铺在这段窗口内（实测里它们就是与接触同步来的）。
    private func replay(
        fingers: Int, duration: Double, frames: Int, magnify: Int, startAt: Double = 100
    ) -> FourFingerTapRecognizer.Episode? {
        var recognizer = FourFingerTapRecognizer()
        for i in 0..<magnify {
            recognizer.magnify(at: startAt + duration * (Double(i) + 0.5) / Double(max(magnify, 1)))
        }
        for i in 0..<frames {
            let t = startAt + duration * Double(i) / Double(max(frames - 1, 1))
            _ = recognizer.touch(at: t, fingers: fingers)
        }
        return recognizer.touch(at: startAt + duration, fingers: 0)
    }

    /// 承重的一条：17 段真机样本，每一段都要判对。
    func testEveryMeasuredSampleIsClassifiedCorrectly() {
        for (i, sample) in measured.enumerated() {
            let episode = replay(
                fingers: sample.fingers, duration: sample.duration,
                frames: sample.frames, magnify: sample.magnify
            )
            guard let episode else {
                XCTFail("第 \(i + 1) 段没有产生判定（接触段没被关闭）")
                continue
            }
            XCTAssertEqual(
                episode.isTap, sample.isTap,
                """
                第 \(i + 1) 段判错了：\(sample.fingers) 指 / \(sample.duration)s / \
                \(sample.frames) 帧 / magnify \(sample.magnify) → 期望 \
                \(sample.isTap ? "轻点" : "不是轻点")
                """
            )
            // 特征要原样带出来（调用方靠它打日志、校准阈值）
            XCTAssertEqual(episode.maxFingers, sample.fingers)
            XCTAssertEqual(episode.frames, sample.frames)
            XCTAssertEqual(episode.magnifyEvents, sample.magnify)
            XCTAssertEqual(episode.duration, sample.duration, accuracy: 1e-9)
        }
    }

    /// 阈值就是实测那两个数——被改掉时这条会提醒「先回去看表」。
    func testDefaultsAreTheMeasuredValues() {
        let policy = FourFingerTapPolicy()
        XCTAssertEqual(policy.fingers, 4)
        XCTAssertEqual(policy.maxDuration, 0.20, accuracy: 1e-9)
        XCTAssertEqual(policy.maxMagnifyEvents, 2)
        XCTAssertEqual(policy.minFrames, 4)
    }

    /// 四指**按住不放**不是轻点（哪怕一个 magnify 都没有）。
    func testHoldingFourFingersIsNotATap() {
        let episode = replay(fingers: 4, duration: 2.0, frames: 120, magnify: 0)
        XCTAssertEqual(episode?.isTap, false)
    }

    /// 掌压/误触到 5 指不算——判定要求**正好** 4 指。
    func testFiveFingerPalmIsNotATap() {
        var recognizer = FourFingerTapRecognizer()
        for i in 0..<12 { _ = recognizer.touch(at: 10 + Double(i) * 0.01, fingers: 5) }
        let episode = recognizer.touch(at: 10.15, fingers: 0)
        XCTAssertEqual(episode?.isTap, false)
        XCTAssertEqual(episode?.maxFingers, 5)
    }

    /// 手指擦过（只有一两帧）不该触发粘贴。
    func testSingleFrameGlitchIsNotATap() {
        let episode = replay(fingers: 4, duration: 0.01, frames: 2, magnify: 0)
        XCTAssertEqual(episode?.isTap, false)
    }

    /// 窗口外的 magnify 不记账：否则前一次捏合会把后面一次干净的轻点毁掉。
    func testMagnifyOutsideTheWindowIsNotCounted() {
        var recognizer = FourFingerTapRecognizer()
        recognizer.magnify(at: 10.0)              // 远早于这一段
        recognizer.magnify(at: 20.0)              // 远晚于这一段
        for i in 0..<11 { _ = recognizer.touch(at: 15 + Double(i) * 0.015, fingers: 4) }
        let episode = recognizer.touch(at: 15.17, fingers: 0)
        XCTAssertEqual(episode?.magnifyEvents, 0)
        XCTAssertEqual(episode?.isTap, true)
    }

    /// 收尾帧丢失时的兜底：看门狗把挂住的段按最后一帧收掉，**并且仍然能判成轻点**。
    func testStaleEpisodeIsFlushedAndStillJudged() {
        var recognizer = FourFingerTapRecognizer()
        for i in 0..<11 { _ = recognizer.touch(at: 30 + Double(i) * 0.015, fingers: 4) }
        // 收尾的 0 帧没来
        XCTAssertNil(recognizer.flushIfStale(now: 30.3), "刚过 0.3 秒不该急着收")
        let episode = recognizer.flushIfStale(now: 31.5)
        XCTAssertEqual(episode?.isTap, true, "挂住的段收掉之后仍应判成轻点（时长按最后一帧算）")
        XCTAssertEqual(episode?.duration ?? 0, 0.15, accuracy: 1e-9)
    }

    /// 连着两次轻点都要认出来——状态必须每段都重置干净。
    func testTwoConsecutiveTapsAreBothRecognized() {
        var recognizer = FourFingerTapRecognizer()
        var taps = 0
        for round in 0..<2 {
            let base = 50.0 + Double(round) * 2.0
            for i in 0..<11 { _ = recognizer.touch(at: base + Double(i) * 0.014, fingers: 4) }
            if recognizer.touch(at: base + 0.155, fingers: 0)?.isTap == true { taps += 1 }
        }
        XCTAssertEqual(taps, 2)
    }

    /// 没有接触段时收到 0 帧，不该凭空造出一段。
    func testZeroFrameWithoutAnOpenEpisodeYieldsNothing() {
        var recognizer = FourFingerTapRecognizer()
        XCTAssertNil(recognizer.touch(at: 1.0, fingers: 0))
        XCTAssertNil(recognizer.flushIfStale(now: 99))
    }
}
