import Testing
import Foundation
import Metal
import Darwin
import Satin
@testable import Fabric

/// Review probes for DMX Output and DMX Input, round 2. Each prints a tagged
/// `REVIEW <NAME> ...` line. Network probes use this machine only.
@Suite("Review DMX", .serialized)
struct ReviewDMXTests
{
    // MARK: - Helpers

    private func executeDirectly(_ node: Node, _ harness: GraphExecutionTestHarness, frame: Int, systemTime: TimeInterval) throws
    {
        let commands = try #require(harness.renderer.commandQueue.makeCommandBuffer())
        try node.execute(renderer: harness.renderer,
                         executionInfo: harness.makeExecutionContext(time: systemTime, deltaTime: 0, systemTime: systemTime, frameNumber: frame),
                         renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
    }

    private func bytes(_ channels: ContiguousArray<Float>?) -> [Int]
    {
        (channels ?? []).map { Int(($0 * 255).rounded()) }
    }

    private func output(_ harness: GraphExecutionTestHarness, _ dmxProtocol: DMXProtocol, universe: Int,
                        destination: String = "127.0.0.1") -> DMXOutputNode
    {
        let node = DMXOutputNode(context: harness.context)
        node.port(named: "inputProtocol", as: ParameterPort<String>.self).value = dmxProtocol.rawValue
        node.port(named: "inputUniverse", as: ParameterPort<Int>.self).value = universe
        node.inputDestination.value = destination
        return node
    }

    private func input(_ harness: GraphExecutionTestHarness, _ dmxProtocol: DMXProtocol, universe: Int,
                       name: String? = nil) -> DMXInputNode
    {
        let node = DMXInputNode(context: harness.context)
        node.port(named: "inputProtocol", as: ParameterPort<String>.self).value = dmxProtocol.rawValue
        node.port(named: "inputUniverse", as: ParameterPort<Int>.self).value = universe
        node.inputChannelCount.value = 4
        node.inputAnswerPolls.value = name != nil
        if let name { node.inputNodeName.value = name }
        return node
    }

    /// Runs both nodes until the input shows `expected`, or gives up.
    private func pump(_ output: DMXOutputNode?, _ input: DMXInputNode, _ harness: GraphExecutionTestHarness,
                      from time: TimeInterval, until expected: [Int]?) throws -> TimeInterval
    {
        var now = time
        for frame in 0..<40
        {
            try executeDirectly(input, harness, frame: frame, systemTime: now)
            if let output { try executeDirectly(output, harness, frame: frame, systemTime: now) }
            Thread.sleep(forTimeInterval: 0.05)
            now += 0.1
            if let expected, bytes(input.outputChannels.value) == expected { break }
        }
        try executeDirectly(input, harness, frame: 99, systemTime: now)
        return now
    }

    // MARK: - DMX Output

    @Test("A fresh DMX Output is quiet")
    func freshOutputIsQuiet() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let node = DMXOutputNode(context: harness.context)
        try executeDirectly(node, harness, frame: 0, systemTime: 10)
        Thread.sleep(forTimeInterval: 0.2)
        try executeDirectly(node, harness, frame: 1, systemTime: 11)
        let statuses = node.deriveStatuses().map(\.message)
        print("REVIEW DMXOUT_FRESH_NODE \(statuses.isEmpty ? "QUIET" : "WARNS") statuses=\(statuses) subtitle=\(node.deriveSubtitle() ?? "nil")")
        try node.stopExecution(renderer: harness.renderer)
    }

    @Test("DMX Output reports channels it drops")
    func outputReportsDroppedChannels() throws
    {
        let harness = try #require(GraphExecutionTestHarness())

        let node = output(harness, .artNet, universe: 0)
        let requested = 64 * 512 + 100
        node.inputChannels.value = ContiguousArray(repeating: 0.5, count: requested)
        try executeDirectly(node, harness, frame: 0, systemTime: 10)
        let universes = node.outputUniverses.value ?? -1
        let statuses = node.deriveStatuses().map(\.message)
        print("REVIEW DMXOUT_TRUNCATION \(statuses.isEmpty ? "STILL_SILENT" : "FIXED") channels_in=\(requested) universes=\(universes) statuses=\(statuses)")

        let last = output(harness, .artNet, universe: 15)
        last.port(named: "inputNet", as: ParameterPort<Int>.self).value = 127
        last.port(named: "inputSubNet", as: ParameterPort<Int>.self).value = 15
        last.inputChannels.value = ContiguousArray(repeating: 0.5, count: 1024)
        try executeDirectly(last, harness, frame: 0, systemTime: 10)
        let lastStatuses = last.deriveStatuses().map(\.message)
        let fixed = (last.outputUniverses.value ?? 0) == 1 && !lastStatuses.isEmpty
        print("REVIEW DMXOUT_PAST_LAST_UNIVERSE \(fixed ? "FIXED" : "STILL_OPEN") universes_reported=\(last.outputUniverses.value ?? -1) subtitle=\(last.deriveSubtitle() ?? "nil") statuses=\(lastStatuses)")
        Thread.sleep(forTimeInterval: 0.3)
        try node.stopExecution(renderer: harness.renderer)
        try last.stopExecution(renderer: harness.renderer)
    }

    @Test("One DMX Output's send error stays on that node")
    func senderErrorIsPerNode() throws
    {
        let harness = try #require(GraphExecutionTestHarness())

        // Find a destination this machine can't send to.
        var failing: String? = nil
        for candidate in ["255.255.255.255", "240.0.0.1", "0.0.0.0", "224.0.0.0"]
        {
            guard let address = DMXNetworkInterface.address(candidate) else { continue }
            let sender = DMXSender()
            sender.open(boundInterface: nil, multicastInterface: nil)
            sender.send([0], to: address, port: 6454)
            Thread.sleep(forTimeInterval: 0.15)
            let error = sender.lastError
            sender.close()
            print("REVIEW SENDER_CANDIDATE destination=\(candidate) error=\(error ?? "nil")")
            if error != nil && failing == nil { failing = candidate }
        }
        guard let failing else
        {
            print("REVIEW DMXOUT_SHARED_ERROR NOT_TESTABLE no destination failed to send in this VM")
            return
        }

        let broken = output(harness, .artNet, universe: 21, destination: failing)
        let healthy = output(harness, .artNet, universe: 20)

        var healthyWarned = 0
        var brokenWarned = 0
        let frames = 20
        for frame in 0..<frames
        {
            let level = Float(frame % 2)
            broken.inputChannels.value = [level]
            healthy.inputChannels.value = [level]
            try executeDirectly(broken, harness, frame: frame, systemTime: 500 + Double(frame))
            Thread.sleep(forTimeInterval: 0.02)
            try executeDirectly(healthy, harness, frame: frame, systemTime: 500 + Double(frame))
            if !healthy.deriveStatuses().isEmpty { healthyWarned += 1 }
            Thread.sleep(forTimeInterval: 0.02)
            if frame > 0 && !broken.deriveStatuses().isEmpty { brokenWarned += 1 }
        }
        let verdict = healthyWarned == 0 && brokenWarned > 0 ? "FIXED" : "STILL_OPEN"
        print("REVIEW DMXOUT_SHARED_ERROR \(verdict) failing_destination=\(failing) frames=\(frames) healthy_node_showed_warning=\(healthyWarned) broken_node_showed_warning=\(brokenWarned) broken_status=\(broken.deriveStatuses().map(\.message))")
        try broken.stopExecution(renderer: harness.renderer)
        try healthy.stopExecution(renderer: harness.renderer)
    }

    @Test("DMX Output with an Interface this machine doesn't have")
    func outputWithMissingInterface() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let available = DMXNetworkInterface.available()
        print("REVIEW INTERFACES available=\(available.map { "\($0.label) broadcast=\($0.broadcast.map(DMXNetworkInterface.text) ?? "nil")" })")

        let receiver = input(harness, .artNet, universe: 30)
        let node = output(harness, .artNet, universe: 30)
        node.inputInterface.value = "en9 · 10.9.9.9"   // saved on another machine
        node.inputChannels.value = [1.0, 0.5, 0.25, 0.0]
        _ = try pump(node, receiver, harness, from: 700, until: [255, 128, 64, 0])
        let statuses = node.deriveStatuses().map(\.message)
        let received = bytes(receiver.outputChannels.value)
        let verdict = statuses.isEmpty ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW DMXOUT_MISSING_INTERFACE_SILENT \(verdict) interface='en9 · 10.9.9.9' statuses=\(statuses) subtitle=\(node.deriveSubtitle() ?? "nil") received_on_loopback=\(received)")
        try node.stopExecution(renderer: harness.renderer)
        try receiver.stopExecution(renderer: harness.renderer)
    }

    // MARK: - Loopback

    @Test("DMX Output to DMX Input on loopback: round trip, blackout, Enabled off, moved universe")
    func loopback() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let sent = [255, 128, 64, 0]

        func roundTrip(_ dmxProtocol: DMXProtocol, universe: Int) throws -> (roundTrip: [Int], afterOff: [Int], afterStopHold: [Int])
        {
            let sender = output(harness, dmxProtocol, universe: universe)
            sender.inputChannels.value = [1.0, 0.5, 0.25, 0.0]
            let receiver = input(harness, dmxProtocol, universe: universe)
            var now = try pump(sender, receiver, harness, from: 100, until: sent)
            let first = bytes(receiver.outputChannels.value)

            // Enabled off: Blackout is the default.
            sender.inputEnabled.value = false
            now = try pump(sender, receiver, harness, from: now + 2, until: [0, 0, 0, 0])
            let afterOff = bytes(receiver.outputChannels.value)

            // Hold: back on, then stop.
            sender.inputEnabled.value = true
            sender.inputWhenOff.value = "Hold"
            now = try pump(sender, receiver, harness, from: now + 2, until: sent)
            try sender.stopExecution(renderer: harness.renderer)
            now = try pump(nil, receiver, harness, from: now + 0.5, until: nil)
            let afterStopHold = bytes(receiver.outputChannels.value)
            try receiver.stopExecution(renderer: harness.renderer)
            return (first, afterOff, afterStopHold)
        }

        let artNet = try roundTrip(.artNet, universe: 5)
        let sACN = try roundTrip(.sACN, universe: 7)
        print("REVIEW LOOPBACK_ROUNDTRIP sent=\(sent) artnet=\(artNet.roundTrip) sacn=\(sACN.roundTrip)")
        let blackout = artNet.afterOff == [0, 0, 0, 0] && sACN.afterOff == [0, 0, 0, 0]
        print("REVIEW DMXOUT_BLACKOUT_ON_OFF \(blackout ? "FIXED" : "STILL_OPEN") artnet_after_off=\(artNet.afterOff) sacn_after_off=\(sACN.afterOff)")
        print("REVIEW DMXOUT_HOLD_ON_STOP artnet_after_stop=\(artNet.afterStopHold) sacn_after_stop=\(sACN.afterStopHold)")

        // Unsubscribed universes are not kept.
        let reader = input(harness, .artNet, universe: 5)
        let stray = output(harness, .artNet, universe: 9)
        stray.inputChannels.value = [1.0]
        _ = try pump(stray, reader, harness, from: 300, until: nil)
        let stored = DMXReceiver.artNet.data(universe: 9) != nil
        print("REVIEW DMXIN_STORES_UNREAD_UNIVERSES \(stored ? "STILL_OPEN" : "FIXED") universe_9_stored_with_no_reader=\(stored)")
        try stray.stopExecution(renderer: harness.renderer)
        try reader.stopExecution(renderer: harness.renderer)

        // The first universe moves while sending: what does the old one hold?
        let mover = output(harness, .artNet, universe: 11)
        mover.inputChannels.value = [1.0, 0.5, 0.25, 0.0]
        let watcher = input(harness, .artNet, universe: 11)
        var now = try pump(mover, watcher, harness, from: 400, until: sent)
        mover.port(named: "inputUniverse", as: ParameterPort<Int>.self).value = 12
        now = try pump(mover, watcher, harness, from: now + 2, until: [0, 0, 0, 0])
        let old = bytes(watcher.outputChannels.value)
        print("REVIEW DMXOUT_MOVED_UNIVERSE_HOLDS \(old == sent ? "REPRODUCED" : "NOT_REPRODUCED") universe_11_after_move_to_12=\(old) when_off=Blackout")
        try mover.stopExecution(renderer: harness.renderer)
        try watcher.stopExecution(renderer: harness.renderer)
    }

    // MARK: - DMX Input

    @Test("DMX Input switched off still reports Receiving")
    func inputOffKeepsReceiving() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let sender = output(harness, .artNet, universe: 40)
        sender.inputChannels.value = [1.0, 0.5, 0.25, 0.0]
        let receiver = input(harness, .artNet, universe: 40)
        var now = try pump(sender, receiver, harness, from: 800, until: [255, 128, 64, 0])
        let before = receiver.outputReceiving.value
        receiver.inputEnabled.value = false
        now = try pump(sender, receiver, harness, from: now + 10, until: nil)
        let after = receiver.outputReceiving.value
        let verdict = before == true && after == true ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW DMXIN_OFF_KEEPS_RECEIVING \(verdict) receiving_while_on=\(String(describing: before)) receiving_10s_after_off=\(String(describing: after)) channels_after_off=\(bytes(receiver.outputChannels.value)) subtitle=\(receiver.deriveSubtitle() ?? "nil")")
        try sender.stopExecution(renderer: harness.renderer)
        try receiver.stopExecution(renderer: harness.renderer)
    }

    @Test("Each DMX Input answers Art-Net polls for itself")
    func pollRepliesPerNode() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        guard let own = DMXNetworkInterface.available().first else
        {
            print("REVIEW DMXIN_ADVERTISEMENT NOT_TESTABLE no network interface")
            return
        }

        // A poller bound to this machine's address on 6454: the receiver
        // (bound to any address) gets the poll sent to 127.0.0.1, and its
        // replies come back here.
        let poller = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        try #require(poller >= 0)
        defer { close(poller) }
        var enabled: Int32 = 1
        setsockopt(poller, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(poller, SOL_SOCKET, SO_REUSEPORT, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(poller, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = UInt16(6454).bigEndian
        local.sin_addr = own.address
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(poller, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else
        {
            print("REVIEW DMXIN_ADVERTISEMENT NOT_TESTABLE poller bind failed: \(String(cString: strerror(errno)))")
            return
        }

        let poll: [UInt8] = Array("Art-Net".utf8) + [0, 0x00, 0x20, 0x00, 14, 0x00, 0x00]
        func replyNames() -> [String]
        {
            var destination = sockaddr_in()
            destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_port = UInt16(6454).bigEndian
            destination.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = poll.withUnsafeBytes { bytes in
                withUnsafePointer(to: &destination) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(poller, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            var names: [String] = []
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true
            {
                let count = buffer.withUnsafeMutableBytes { recv(poller, $0.baseAddress, $0.count, 0) }
                guard count > 0 else { break }
                guard count >= 44, buffer[8] == 0x00, buffer[9] == 0x21 else { continue }
                names.append(String(decoding: buffer[26..<44].prefix { $0 != 0 }, as: UTF8.self) + "@\(buffer[190])")
            }
            return names.sorted()
        }

        func settle(_ nodes: [DMXInputNode]) throws
        {
            for pass in 0..<3
            {
                for node in nodes { try executeDirectly(node, harness, frame: pass, systemTime: 900) }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }

        let stageLeft = input(harness, .artNet, universe: 1, name: "Stage Left")
        let stageRight = input(harness, .artNet, universe: 2, name: "Stage Right")
        let switchedOff = input(harness, .artNet, universe: 3, name: "Off Node")
        switchedOff.inputEnabled.value = false

        try settle([stageLeft])
        let alone = replyNames()
        try settle([stageLeft, switchedOff])
        let withOffNode = replyNames()
        try settle([stageLeft, stageRight, switchedOff])
        let two = replyNames()
        try stageRight.stopExecution(renderer: harness.renderer)
        try settle([stageLeft])
        let afterStop = replyNames()
        try stageLeft.stopExecution(renderer: harness.renderer)
        try switchedOff.stopExecution(renderer: harness.renderer)

        let verdict: String
        if alone.isEmpty { verdict = "NOT_MEASURED (no reply reached the poller)" }
        else if alone.count == 1 && withOffNode == alone && two.count == 2 && afterStop == alone { verdict = "FIXED" }
        else { verdict = "STILL_OPEN" }
        print("REVIEW DMXIN_ADVERTISEMENT \(verdict) alone=\(alone) with_off_node=\(withOffNode) two_nodes=\(two) after_one_stops=\(afterStop) receiver_error=\(DMXReceiver.artNet.lastError ?? "nil")")
    }
}
