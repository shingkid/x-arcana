import Darwin
import Network
import QuartzCore
import SceneKit
import UIKit
import XCTest

@testable import XArcana

/// Run alone with XARCANA_INPUT_BENCHMARK=1 and keep the Mac Catalyst window visible.
final class InputLatencyPerformanceTests: XCTestCase {
    @MainActor
    func testVisibleEncounterInputLatency() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["XARCANA_INPUT_BENCHMARK"] == "1" else {
            throw XCTSkip("Set XARCANA_INPUT_BENCHMARK=1 to run the visible input benchmark")
        }
        #if !targetEnvironment(macCatalyst)
            throw XCTSkip("The input benchmark requires a foreground Mac Catalyst test host")
        #else
            let variant = environment["XARCANA_INPUT_VARIANT"] ?? "none"
            guard ["none", "albert"].contains(variant) else {
                XCTFail("XARCANA_INPUT_VARIANT must be none or albert")
                return
            }
            let scene = try XCTUnwrap(
                UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .first { $0.activationState == .foregroundActive })
            let priorWindow = scene.windows.first { $0.isKeyWindow }
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 1280, height: 720)
            let controller = UIViewController()
            controller.view.backgroundColor = .black
            window.rootViewController = controller
            window.makeKeyAndVisible()

            let game = Encounter(startsImmediately: true, defaults: nil)
            let server = ControllerServer()
            let client = ControllerClient()
            defer {
                game.onState = nil
                server.onInput = nil
                client.onState = nil
                client.onConnection = nil
                client.stop()
                server.stop()
                game.stop()
                game.stage.removeFromSuperview()
                window.isHidden = true
                priorWindow?.makeKey()
            }
            XCTAssertNil(game.room.errorMessage)
            // Keep the normal level-one spawn schedule and prevent player melee damage.
            game.room.camera.simdPosition = SIMD3(0, game.room.environment.floorY + 3.3, 5)
            game.room.camera.simdLook(at: SIMD3(0, game.room.environment.floorY + 1, -1))
            game.display = controller.view
            game.attach()
            controller.view.layoutIfNeeded()
            game.setFrameRate(60)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                game.prepare { continuation.resume() }
            }
            let probe = InputLatencyProbe(game: game, client: client, server: server, variant: variant)
            game.onState = { [weak probe] in probe?.publish() }
            server.onInput = { [weak probe] input in probe?.receive(input) }
            client.onState = { [weak probe] state in probe?.receivedState(state) }
            server.start()
            for _ in 0..<100 where server.port == nil { try await Task.sleep(nanoseconds: 20_000_000) }
            let port = try XCTUnwrap(server.port, "The loopback server did not start")
            let connected = expectation(description: "Controller loopback handshake")
            var didConnect = false
            client.onConnection = { ready, _ in
                if ready && !didConnect {
                    didConnect = true
                    connected.fulfill()
                }
            }
            client.connect(to: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port))))
            await fulfillment(of: [connected], timeout: 5)
            guard didConnect else { return }
            game.start()
            game.setFrameRate(60)
            XCTAssertTrue(game.runSnapshot.hasStarted)
            XCTAssertEqual(game.runSnapshot.countdownRemaining, 0)

            let generated = expectation(description: "Thirty seconds of independently generated input")
            let origin = CACurrentMediaTime()
            probe.origin = origin
            let source = DispatchQueue(label: "XArcana.InputLatencySource", qos: .userInteractive)
            // Each deadline runs off the main queue, even when the game cannot process input.
            for frame in 0...1800 {
                let deadline = DispatchTime.now() + Double(frame) / 60
                source.asyncAfter(deadline: deadline) {
                    let generatedAt = CACurrentMediaTime()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            probe.send(frame: frame, generatedAt: generatedAt, scheduledAt: origin + Double(frame) / 60)
                            if frame == 1800 { generated.fulfill() }
                        }
                    }
                }
            }
            await fulfillment(of: [generated], timeout: 40)
            // Allow the last TCP packet and its state response to complete before checking losses.
            for _ in 0..<100 where probe.receivedCount < probe.sentCount {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            probe.active = false
            let report = probe.report()
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = "input-latency-\(variant).json"
            attachment.lifetime = .keepAlways
            add(attachment)
            if let path = environment["XARCANA_INPUT_REPORT"] {
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            let summary = try JSONSerialization.data(
                withJSONObject: ["variant": variant, "windows": report["windows"]!, "summons": probe.summons],
                options: [.sortedKeys])
            print("INPUT_LATENCY_REPORT " + String(decoding: summary, as: UTF8.self))
            XCTAssertEqual(probe.sentCount, 1801, "All scheduled input must reach the client")
            XCTAssertEqual(probe.sendFailures, 0, "The real controller client rejected input")
            XCTAssertEqual(
                probe.receivedGestureFrames, probe.sentGestureFrames, "Held drawing points must not be dropped")
            XCTAssertEqual(probe.begins, 4, "A drawing begin was lost")
            XCTAssertEqual(probe.ends, 1, "The casting release was lost")
            XCTAssertEqual(probe.cancels, 3, "A drawing cancellation was lost")
            XCTAssertTrue(probe.gestureFailures.isEmpty, probe.gestureFailures.joined(separator: ", "))
            XCTAssertEqual(probe.acceptedFireballs, 1, "The actual drawn rune must cast successfully")
            XCTAssertTrue(probe.phoneSawFireballFeedback, "Accepted cast feedback must return to the controller")
            XCTAssertGreaterThan(probe.hostStateCount, 30, "Actual host state publication must run")
            XCTAssertGreaterThan(probe.clientStateCount, 30, "The client must decode the host state traffic")
            XCTAssertTrue(
                probe.checkpoints.contains { ($0["stageRollingFPS"] as? Double ?? 0) > 10 },
                "The visible stage must produce actual rendered frames")
            XCTAssertFalse(game.isHolding, "The final gesture must not remain held")
            XCTAssertFalse(game.runSnapshot.isGameOver)
            XCTAssertGreaterThan(probe.maximumEnemies, 0, "The production encounter must spawn enemies")
            XCTAssertLessThanOrEqual(
                probe.maximumEnemies, Combat.maxActiveZombies, "The encounter must respect the active zombie limit")
            for name in ["early", "late"] {
                let values = probe.window(name)
                XCTAssertGreaterThan(values.count, 400, "The \(name) window has too few input samples")
                XCTAssertLessThanOrEqual(InputLatencyProbe.percentile(values, 0.95), 50, "Delayed \(name) controls")
                XCTAssertLessThanOrEqual(values.max() ?? .infinity, 100, "A \(name) control stalled")
                let durations = probe.receiveDurations(name)
                XCTAssertLessThanOrEqual(
                    InputLatencyProbe.percentile(durations, 0.95), 50, "Slow \(name) input processing")
                XCTAssertLessThanOrEqual(durations.max() ?? .infinity, 100, "A \(name) input handler stalled")
            }
            let early = InputLatencyProbe.percentile(probe.window("early"), 0.95)
            let late = InputLatencyProbe.percentile(probe.window("late"), 0.95)
            XCTAssertLessThanOrEqual(late, early * 2 + 20, "Input latency grew during the encounter")
            if variant == "albert" {
                XCTAssertEqual(probe.summons.count, 3, "Cold Albert, replacement Patronus, and warm Albert must run")
                for summon in probe.summons {
                    XCTAssertEqual(summon["accepted"] as? Bool, true, "A summon was rejected")
                    XCTAssertLessThanOrEqual(
                        summon["receiveMilliseconds"] as? Double ?? .infinity, 100,
                        "A summon blocked input for more than 100 ms")
                }
            }
        #endif
    }
}

@MainActor
private final class InputLatencyProbe {
    struct Sample {
        let frame: Int
        let generated: Double
        let scheduled: Double
        let queued: Double
        let kind: String
        var received: Double?
        var duration: Double?
    }

    let game: Encounter
    let client: ControllerClient
    let server: ControllerServer
    let variant: String
    var origin = 0.0
    var active = true
    var samples: [Double: Sample] = [:]
    var sentCount = 0
    var receivedCount = 0
    var sendFailures = 0
    var sentGestureFrames = Set<Int>()
    var receivedGestureFrames = Set<Int>()
    var begins = 0
    var ends = 0
    var cancels = 0
    var acceptedFireballs = 0
    var gestureFailures: [String] = []
    var hostStateCount = 0
    var clientStateCount = 0
    var phoneSawFireballFeedback = false
    var maximumEnemies = 0
    var checkpoints: [[String: Any]] = []
    var summons: [[String: Any]] = []

    init(game: Encounter, client: ControllerClient, server: ControllerServer, variant: String) {
        self.game = game
        self.client = client
        self.server = server
        self.variant = variant
    }

    func send(frame: Int, generatedAt: Double, scheduledAt: Double) {
        guard active else { return }
        let input = input(frame: frame, timestamp: generatedAt)
        samples[generatedAt] = Sample(
            frame: frame, generated: generatedAt, scheduled: scheduledAt, queued: CACurrentMediaTime(),
            kind: input.kind.rawValue)
        sentCount += 1
        if input.gesture > 0 { sentGestureFrames.insert(frame) }
        if !client.send(input) { sendFailures += 1 }
        if frame % 60 == 0 {
            maximumEnemies = max(maximumEnemies, game.combat.remaining)
            checkpoints.append([
                "seconds": Double(frame) / 60, "processFootprintMiB": footprintMiB(),
                "enemies": game.combat.remaining, "mana": game.runSnapshot.mana,
                "stageRollingFPS": game.stage.frameTiming.fps,
                "stageRollingP95Milliseconds": game.stage.frameTiming.p95 * 1000,
            ])
        }
    }

    private func input(frame: Int, timestamp: Double) -> WandInput {
        if variant == "albert", [720, 1500, 1560].contains(frame) {
            return WandInput(
                kind: .voice, timestamp: timestamp,
                command: frame == 1500 ? VoiceCommand.summonPatronus.rawValue : VoiceCommand.summonAlbert.rawValue)
        }
        for (index, start) in [180, 420, 1020, 1260].enumerated() {
            let phase = frame - start
            let gesture = UInt64(index + 1)
            if phase == 0 { return WandInput(kind: .begin, gesture: gesture, timestamp: timestamp, yaw: 0, pitch: 0) }
            if (1...120).contains(phase) {
                let angle = Double(phase) * 2 * .pi / 120
                return WandInput(
                    kind: .sample, gesture: gesture, timestamp: timestamp,
                    yaw: Float(0.25 * (cos(angle) - 1)), pitch: Float(0.25 * sin(angle)))
            }
            if phase == 121 {
                return WandInput(
                    kind: index == 0 ? .end : .cancel, gesture: gesture, timestamp: timestamp, yaw: 0, pitch: 0)
            }
        }
        let time = Double(frame) / 60
        return WandInput(
            kind: .sample, timestamp: timestamp, yaw: Float(0.02 * sin(time)), pitch: Float(0.01 * cos(time)))
    }

    func receive(_ input: WandInput) {
        guard active, var sample = samples[input.timestamp] else { return }
        let start = CACurrentMediaTime()
        let preview = game.castPreview
        game.receive(input)
        let duration = (CACurrentMediaTime() - start) * 1000
        sample.received = start
        sample.duration = duration
        samples[input.timestamp] = sample
        receivedCount += 1
        if input.gesture > 0 { receivedGestureFrames.insert(sample.frame) }
        switch input.kind {
        case .begin:
            begins += 1
            if !game.isHolding { gestureFailures.append("Begin \(input.gesture) did not start drawing") }
        case .end:
            ends += 1
            if game.isHolding { gestureFailures.append("Release \(input.gesture) left drawing held") }
            if preview?.hasPrefix("Fireball") != true { gestureFailures.append("The drawn circle was not recognized") }
            if game.status == SpellCatalog.fireball.acceptedFeedback { acceptedFireballs += 1 }
        case .cancel:
            cancels += 1
            if game.isHolding { gestureFailures.append("Cancel \(input.gesture) left drawing held") }
        case .voice:
            let expected =
                input.command == VoiceCommand.summonPatronus.rawValue ? SpellCatalog.patronus : SpellCatalog.albert
            summons.append([
                "label": sample.frame == 720
                    ? "cold-albert" : (sample.frame == 1500 ? "replacement-patronus" : "warm-albert"),
                "accepted": game.status == expected.acceptedFeedback,
                "feedback": game.status, "receiveMilliseconds": duration,
                "generationToHostMilliseconds": (start - sample.generated) * 1000,
            ])
        default: break
        }
        if sample.frame > 0 && sample.frame % 300 == 0 {
            let recent = samples.values.filter { (sample.frame - 299...sample.frame).contains($0.frame) }
            let latency = recent.compactMap { item in item.received.map { ($0 - item.generated) * 1000 } }
            let durations = recent.compactMap(\.duration)
            print(
                String(
                    format:
                        "INPUT_LATENCY_PROGRESS seconds=%d received=%d hostP95Ms=%.2f hostMaxMs=%.2f receiveP95Ms=%.2f receiveMaxMs=%.2f",
                    sample.frame / 60, receivedCount, Self.percentile(latency, 0.95), latency.max() ?? 0,
                    Self.percentile(durations, 0.95), durations.max() ?? 0))
        }
    }

    func publish() {
        guard active else { return }
        hostStateCount += 1
        server.broadcast(
            HostState(
                status: game.status, mode: game.fightingMode == .wand ? "wand" : "bow", isHolding: game.isHolding,
                battle: game.battleStatus, headStatus: game.room.trackingMessage,
                isSeeThrough: game.room.isSeeThrough, ready: true, run: game.runSnapshot,
                castPreview: game.castPreview, shieldReady: game.shieldReady,
                setupStep: game.runSnapshot.hasStarted ? nil : game.setupStep, canResetScores: true,
                supportsPhonePosition: true, phoneWalkingEnabled: game.phoneWalkingEnabled))
    }

    func receivedState(_ state: HostState) {
        guard active else { return }
        clientStateCount += 1
        if state.status == SpellCatalog.fireball.acceptedFeedback { phoneSawFireballFeedback = true }
    }

    func window(_ name: String) -> [Double] {
        samples.values.filter {
            let time = Double($0.frame) / 60
            return name == "early" ? (2..<10).contains(time) : (16..<24).contains(time)
        }.compactMap { sample in sample.received.map { ($0 - sample.generated) * 1000 } }
    }

    func receiveDurations(_ name: String) -> [Double] {
        let range = name == "early" ? 120..<600 : 960..<1440
        return samples.values.filter { range.contains($0.frame) }.compactMap(\.duration)
    }

    static func percentile(_ values: [Double], _ quantile: Double) -> Double {
        guard !values.isEmpty else { return .infinity }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * quantile)) - 1)]
    }

    private func summary(_ values: [Double]) -> [String: Any] {
        guard !values.isEmpty else { return ["count": 0] }
        return [
            "count": values.count, "p50Milliseconds": Self.percentile(values, 0.5),
            "p95Milliseconds": Self.percentile(values, 0.95), "maxMilliseconds": values.max()!,
        ]
    }

    func report() -> [String: Any] {
        let ordered = samples.values.sorted { $0.frame < $1.frame }
        var windows: [String: Any] = [:]
        for name in ["early", "late"] {
            let range = name == "early" ? 120..<600 : 960..<1440
            let subset = ordered.filter { range.contains($0.frame) }
            windows[name] = [
                "generationToHost": summary(window(name)),
                "generationToMain": summary(subset.map { ($0.queued - $0.generated) * 1000 }),
                "receiveDuration": summary(subset.compactMap(\.duration)),
            ]
        }
        return [
            "variant": variant, "durationSeconds": 30, "transport": "ControllerClient/ControllerServer TCP loopback",
            "workload":
                "Actual prepared Encounter, main loop, audio, HUD, host snapshots, 60 Hz idle motion, four two-second circles, one fireball release and three cancellations. Level-one enemies and a raised camera.",
            "limits":
                "Synthetic local client excludes physical Wi-Fi, iPhone sensors, speech recognition, haptics and SwiftUI rendering. Generation uses an independent background deadline. Main-queue and TCP delay remain in generation-to-host latency. Early 2-10 s and late 16-24 s exclude cold Albert at 12 s and warm summon setup at 25-26 s. All packets and summon timings are retained. Process memory includes caches. Rolling stage FPS is sampled once per second, not a whole-window GPU measurement. Run each variant in a fresh process.",
            "budget": ["p95Milliseconds": 50, "maxMilliseconds": 100, "summonReceiveMilliseconds": 100],
            "sentCount": sentCount, "receivedCount": receivedCount, "sendFailures": sendFailures,
            "sentGestureFrameCount": sentGestureFrames.count, "receivedGestureFrameCount": receivedGestureFrames.count,
            "begins": begins, "ends": ends, "cancels": cancels, "acceptedFireballs": acceptedFireballs,
            "hostStateCount": hostStateCount, "clientStateCount": clientStateCount,
            "phoneSawFireballFeedback": phoneSawFireballFeedback, "gestureFailures": gestureFailures,
            "windows": windows, "summons": summons, "checkpoints": checkpoints,
            "allGenerationToHost": summary(
                ordered.compactMap { item in item.received.map { ($0 - item.generated) * 1000 } }),
            "sourceSchedulingDelay": summary(ordered.map { ($0.generated - $0.scheduled) * 1000 }),
            "packets": ordered.map { sample -> [String: Any] in
                var row: [String: Any] = [
                    "frame": sample.frame, "seconds": sample.generated - origin, "kind": sample.kind,
                    "generationToMainMilliseconds": (sample.queued - sample.generated) * 1000,
                ]
                if let received = sample.received {
                    row["generationToHostMilliseconds"] = (received - sample.generated) * 1000
                }
                row["receiveMilliseconds"] = sample.duration
                return row
            },
        ]
    }

    private func footprintMiB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}
