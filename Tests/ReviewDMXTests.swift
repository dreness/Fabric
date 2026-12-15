import Testing
import Foundation
import Metal
import Darwin
import Satin
@testable import Fabric

/// Review probes for the DMX nodes. Each prints a tagged `REVIEW <NAME> ...` line.
/// Network probes use loopback only.
@Suite("Review DMX", .serialized)
struct ReviewDMXTests
{
    private final class ChannelConsumer: Node
    {
        override class var name: String { "Channel Consumer" }
        override class var nodeType: Node.NodeType { .Debug }
        override class var nodeExecutionMode: Node.ExecutionMode { .Consumer }
        override class var nodeTimeMode: Node.TimeMode { .None }
        override class var nodeDescription: String { "Consumes channels for tests" }
        override class func registerPorts() -> [(name: String, port: Fabric.Port)]
        {
            super.registerPorts() + [("input", NodePort<ContiguousArray<Float>>(name: "Channels", kind: .Inlet))]
        }
        var input: NodePort<ContiguousArray<Float>> { port(named: "input") }
        var latest: ContiguousArray<Float>? = nil
        override func execute(renderer: GraphRenderer, executionInfo: GraphExecutionInfo,
                              renderPassDescriptor: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) throws
        {
            latest = input.value
        }
    }

    // MARK: - Helpers

    private func solidImage(_ harness: GraphExecutionTestHarness, red: UInt8, green: UInt8, blue: UInt8,
                            width: Int = 64, height: Int = 64) throws -> FabricImage
    {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try #require(harness.context.device.makeTexture(descriptor: descriptor))
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height)
        {
            pixels[index * 4] = red
            pixels[index * 4 + 1] = green
            pixels[index * 4 + 2] = blue
        }
        pixels.withUnsafeBytes { bytes in
            if let address = bytes.baseAddress
            {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: address, bytesPerRow: width * 4)
            }
        }
        return .unmanaged(texture: texture)
    }

    private func pixelMap(_ harness: GraphExecutionTestHarness, policy: Node.ExecutionPolicy, preview: Bool = false)
        -> (node: PixelMapNode, consumer: ChannelConsumer, graph: Graph, renderer: GraphRenderer)
    {
        let node = PixelMapNode(context: harness.context)
        node.executionPolicy = policy
        node.inputPreview.value = preview
        node.inputGamma.value = 1
        node.inputPixelCount.value = 4
        node.inputSampleSize.value = 0
        let consumer = ChannelConsumer(context: harness.context)
        let graph = Graph(context: harness.context)
        graph.addNode(node)
        graph.addNode(consumer)
        graph.connect(node.outputChannels, to: consumer.input)
        return (node, consumer, graph, harness.graphRenderer(for: graph))
    }

    /// Encodes one frame; the caller commits.
    private func encode(_ renderer: GraphRenderer, _ graph: Graph, _ harness: GraphExecutionTestHarness, frame: Int) throws -> MTLCommandBuffer
    {
        let commands = try #require(renderer.makeCommandBuffer())
        try renderer.execute(graph: graph, executionInfo: harness.makeExecutionInfo(frameNumber: frame),
                             renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
        return commands
    }

    private func runFrame(_ renderer: GraphRenderer, _ graph: Graph, _ harness: GraphExecutionTestHarness, frame: Int) throws
    {
        let commands = try encode(renderer, graph, harness, frame: frame)
        commands.commit()
        commands.waitUntilCompleted()
    }

    private func firstPixel(_ channels: ContiguousArray<Float>?) -> [Int]
    {
        (channels ?? []).prefix(3).map { Int(($0 * 255).rounded()) }
    }

    private func executeDirectly(_ node: Node, _ harness: GraphExecutionTestHarness, frame: Int, systemTime: TimeInterval) throws
    {
        let commands = try #require(harness.renderer.commandQueue.makeCommandBuffer())
        try node.execute(renderer: harness.renderer,
                         executionInfo: harness.makeExecutionContext(time: systemTime, deltaTime: 0, systemTime: systemTime, frameNumber: frame),
                         renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
    }

    private func sendToLoopback(_ packet: [UInt8], port: UInt16) throws
    {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = port.bigEndian
        destination.sin_addr.s_addr = inet_addr("127.0.0.1")
        let sent = packet.withUnsafeBytes { bytes in
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        try #require(sent == packet.count)
    }

    private func median(_ values: [Double]) -> Double
    {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }

    // MARK: - Pixel Map

    /// First in the suite: nothing has compiled PixelMap.metal yet.
    @Test("Pixel Map compiles its Metal library inside its first execute")
    func pixelMapCompilesInExecute() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let (node, _, graph, renderer) = pixelMap(harness, policy: .synchronous)
        let red = try solidImage(harness, red: 255, green: 0, blue: 0)
        let green = try solidImage(harness, red: 0, green: 255, blue: 0)
        try renderer.startExecution()
        defer { try? renderer.stopExecution() }

        var milliseconds: [Double] = []
        for frame in 0..<6
        {
            node.inputImage.value = frame % 2 == 0 ? red : green
            let start = ContinuousClock.now
            try runFrame(renderer, graph, harness, frame: frame)
            let elapsed = ContinuousClock.now - start
            milliseconds.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
        }
        let steady = median(Array(milliseconds.dropFirst()))
        let verdict = milliseconds[0] > 5 * steady ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW PIXELMAP_COMPILE_IN_EXECUTE \(verdict) first_execute_ms=\(milliseconds[0]) steady_median_ms=\(steady)")
    }

    @Test("Asynchronous Pixel Map: a change that lands while a readback is in flight is never sampled")
    func pixelMapAsyncDropsChange() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let red = try solidImage(harness, red: 255, green: 0, blue: 0)
        let green = try solidImage(harness, red: 0, green: 255, blue: 0)

        func run(policy: Node.ExecutionPolicy, overlap: Bool) throws -> [Int]
        {
            let (node, consumer, graph, renderer) = pixelMap(harness, policy: policy)
            try renderer.startExecution()
            defer { try? renderer.stopExecution() }

            node.inputImage.value = red
            let first = try encode(renderer, graph, harness, frame: 0)
            first.commit()
            if !overlap
            {
                first.waitUntilCompleted()
                Thread.sleep(forTimeInterval: 0.2)
            }
            // The image changes once, to green, and then holds.
            node.inputImage.value = green
            let second = try encode(renderer, graph, harness, frame: 1)
            second.commit()
            first.waitUntilCompleted()
            second.waitUntilCompleted()
            for frame in 2..<12
            {
                Thread.sleep(forTimeInterval: 0.05)
                try runFrame(renderer, graph, harness, frame: frame)
            }
            return firstPixel(consumer.latest)
        }

        let synchronous = try run(policy: .synchronous, overlap: true)
        let settled = try run(policy: .asynchronous, overlap: false)
        let overlapped = try run(policy: .asynchronous, overlap: true)
        let verdict = overlapped == [255, 0, 0] ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW PIXELMAP_ASYNC_STALE \(verdict) input=green synchronous=\(synchronous) async_settled=\(settled) async_overlapped=\(overlapped)")
        #expect(synchronous == [0, 255, 0])
    }

    @Test("Pixel Map keeps its last channels when the image goes away")
    func pixelMapKeepsChannelsWithoutImage() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let (node, consumer, graph, renderer) = pixelMap(harness, policy: .synchronous)
        try renderer.startExecution()
        defer { try? renderer.stopExecution() }

        node.inputImage.value = try solidImage(harness, red: 255, green: 0, blue: 0)
        try runFrame(renderer, graph, harness, frame: 0)
        let lit = firstPixel(consumer.latest)
        node.inputImage.value = nil
        try runFrame(renderer, graph, harness, frame: 1)
        try runFrame(renderer, graph, harness, frame: 2)
        let afterRemoval = firstPixel(consumer.latest)
        let verdict = afterRemoval == lit && lit == [255, 0, 0] ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW PIXELMAP_NIL_IMAGE_HOLDS \(verdict) with_image=\(lit) after_image_removed=\(afterRemoval)")
    }

    @Test("Pixel Map: cost of the Preview output per frame")
    func pixelMapPreviewCost() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let red = try solidImage(harness, red: 255, green: 0, blue: 0, width: 1920, height: 1080)
        let green = try solidImage(harness, red: 0, green: 255, blue: 0, width: 1920, height: 1080)

        func run(preview: Bool) throws -> Double
        {
            let (node, _, graph, renderer) = pixelMap(harness, policy: .synchronous, preview: preview)
            node.inputPixelCount.value = 170
            try renderer.startExecution()
            defer { try? renderer.stopExecution() }
            var milliseconds: [Double] = []
            for frame in 0..<40
            {
                node.inputImage.value = frame % 2 == 0 ? red : green
                let start = ContinuousClock.now
                try runFrame(renderer, graph, harness, frame: frame)
                let elapsed = ContinuousClock.now - start
                if frame >= 5 { milliseconds.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000) }
            }
            return median(milliseconds)
        }

        let off = try run(preview: false)
        let on = try run(preview: true)
        print("REVIEW PIXELMAP_PREVIEW_COST image=1920x1080 lights=170 preview_off_median_ms=\(off) preview_on_median_ms=\(on) ratio=\(on / max(off, 0.0001))")
    }

    // MARK: - DMX Output

    @Test("DMX Output drops channels past its limits without a status")
    func dmxOutputTruncatesSilently() throws
    {
        let harness = try #require(GraphExecutionTestHarness())

        let node = DMXOutputNode(context: harness.context)
        node.inputDestination.value = "127.0.0.1"
        let requested = 64 * 512 + 100
        node.inputChannels.value = ContiguousArray(repeating: 0.5, count: requested)
        try executeDirectly(node, harness, frame: 0, systemTime: 10)
        let universes = node.outputUniverses.value ?? -1
        let statuses = node.deriveStatuses().map(\.message)
        let verdict = universes * 512 < requested && statuses.isEmpty ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW DMXOUT_TRUNCATION \(verdict) channels_in=\(requested) universes=\(universes) channels_sent=\(universes * 512) statuses=\(statuses) status_port=\(node.outputStatus.value ?? "nil")")

        // Art-Net's last Port-Address: the second universe has nowhere to go.
        let last = DMXOutputNode(context: harness.context)
        last.inputDestination.value = "127.0.0.1"
        last.inputNet.value = 127
        last.inputSubNet.value = 15
        last.inputUniverse.value = 15
        last.inputChannels.value = ContiguousArray(repeating: 0.5, count: 1024)
        try executeDirectly(last, harness, frame: 0, systemTime: 10)
        let lastStatuses = last.deriveStatuses().map(\.message)
        let lastVerdict = (last.outputUniverses.value ?? 0) == 2 && lastStatuses.isEmpty ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW DMXOUT_PAST_LAST_UNIVERSE \(lastVerdict) universes_reported=\(last.outputUniverses.value ?? -1) statuses=\(lastStatuses) status_port=\(last.outputStatus.value ?? "nil")")
        Thread.sleep(forTimeInterval: 0.3)
    }

    // MARK: - Loopback

    @Test("DMX Output to DMX Input on loopback, Art-Net and sACN")
    func loopbackRoundTrip() throws
    {
        let harness = try #require(GraphExecutionTestHarness())

        func roundTrip(_ dmxProtocol: DMXProtocol, universe: Int) throws -> [Int]
        {
            let output = DMXOutputNode(context: harness.context)
            output.inputProtocol.value = dmxProtocol.rawValue
            output.inputDestination.value = "127.0.0.1"
            output.inputUniverse.value = universe
            output.inputChannels.value = [1.0, 0.5, 0.25, 0.0]
            let input = DMXInputNode(context: harness.context)
            input.inputProtocol.value = dmxProtocol.rawValue
            input.inputUniverse.value = universe
            input.inputChannelCount.value = 4
            input.inputAnswerPolls.value = false

            for frame in 0..<40
            {
                try executeDirectly(input, harness, frame: frame, systemTime: 100 + Double(frame))
                try executeDirectly(output, harness, frame: frame, systemTime: 100 + Double(frame))
                Thread.sleep(forTimeInterval: 0.05)
                if input.outputChannels.value != nil { break }
            }
            try executeDirectly(input, harness, frame: 99, systemTime: 200)
            print("REVIEW LOOPBACK_STATUS protocol=\(dmxProtocol.rawValue) output='\(output.outputStatus.value ?? "nil")' input='\(input.outputStatus.value ?? "nil")' receiving=\(String(describing: input.outputReceiving.value))")
            return (input.outputChannels.value ?? []).map { Int(($0 * 255).rounded()) }
        }

        let artNet = try roundTrip(.artNet, universe: 5)
        let sACN = try roundTrip(.sACN, universe: 7)
        print("REVIEW LOOPBACK_ROUNDTRIP sent=[255, 128, 64, 0] artnet=\(artNet) sacn=\(sACN)")

        // A universe no DMX Input reads is stored all the same.
        let stray = DMXOutputNode(context: harness.context)
        stray.inputDestination.value = "127.0.0.1"
        stray.inputUniverse.value = 9
        stray.inputChannels.value = [1.0]
        try executeDirectly(stray, harness, frame: 0, systemTime: 300)
        Thread.sleep(forTimeInterval: 0.3)
        let stored = DMXReceiver.artNet.data(universe: 9) != nil
        print("REVIEW DMXIN_STORES_UNREAD_UNIVERSES \(stored ? "REPRODUCED" : "NOT_REPRODUCED") universe_9_stored_with_no_reader=\(stored)")
    }

    // MARK: - DMX Input

    @Test("A DMX Input that is switched off clears another DMX Input's Art-Net advertisement")
    func advertisementIsShared() throws
    {
        let harness = try #require(GraphExecutionTestHarness())
        let poll: [UInt8] = Array("Art-Net".utf8) + [0, 0x00, 0x20, 0x00, 14, 0x00, 0x00]

        func repliesToOnePoll(after executeFrame: () throws -> Void) throws -> Int
        {
            try executeFrame()
            Thread.sleep(forTimeInterval: 0.3)   // the socket opens on the receiver's queue
            try executeFrame()
            let before = DMXReceiver.artNet.pollReplies
            try sendToLoopback(poll, port: 6454)
            Thread.sleep(forTimeInterval: 0.4)
            return DMXReceiver.artNet.pollReplies - before
        }

        let listening = DMXInputNode(context: harness.context)
        listening.inputNodeName.value = "Stage Left"
        listening.inputUniverse.value = 1
        let switchedOff = DMXInputNode(context: harness.context)
        switchedOff.inputEnabled.value = false
        switchedOff.inputUniverse.value = 2

        let alone = try repliesToOnePoll {
            try executeDirectly(listening, harness, frame: 0, systemTime: 0)
        }
        let withOffNodeAfter = try repliesToOnePoll {
            try executeDirectly(listening, harness, frame: 0, systemTime: 0)
            try executeDirectly(switchedOff, harness, frame: 0, systemTime: 0)
        }
        let withOffNodeBefore = try repliesToOnePoll {
            try executeDirectly(switchedOff, harness, frame: 0, systemTime: 0)
            try executeDirectly(listening, harness, frame: 0, systemTime: 0)
        }
        try switchedOff.stopExecution(renderer: harness.renderer)
        let verdict = alone == 1 && withOffNodeAfter == 0 ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW DMXIN_SHARED_ADVERTISEMENT \(verdict) replies_alone=\(alone) replies_with_off_node_executing_after=\(withOffNodeAfter) replies_with_off_node_executing_before=\(withOffNodeBefore) receiver_error=\(DMXReceiver.artNet.lastError ?? "nil")")
        DMXReceiver.artNet.advertise(nil)
    }

    // MARK: - Shared sender error

    @Test("One DMX Output's send error shows on another DMX Output")
    func senderErrorIsShared() throws
    {
        let harness = try #require(GraphExecutionTestHarness())

        // Find a destination this machine can't send to.
        var failing: String? = nil
        for candidate in ["255.255.255.255", "240.0.0.1", "0.0.0.0", "224.0.0.0"]
        {
            guard let address = DMXSender.address(candidate) else { continue }
            DMXSender.shared.send([0], to: address, port: 6454)
            Thread.sleep(forTimeInterval: 0.15)
            let error = DMXSender.shared.lastError
            print("REVIEW SENDER_CANDIDATE destination=\(candidate) error=\(error ?? "nil")")
            if error != nil && failing == nil { failing = candidate }
        }
        guard let failing else
        {
            print("REVIEW DMXOUT_SHARED_ERROR NOT_REPRODUCED no destination failed to send in this VM")
            return
        }

        let broken = DMXOutputNode(context: harness.context)
        broken.inputDestination.value = failing
        let healthy = DMXOutputNode(context: harness.context)
        healthy.inputDestination.value = "127.0.0.1"
        healthy.inputUniverse.value = 20

        var healthyWarned = 0
        var brokenClean = 0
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
            if frame > 0 && broken.deriveStatuses().isEmpty { brokenClean += 1 }
        }
        let verdict = healthyWarned > 0 ? "REPRODUCED" : "NOT_REPRODUCED"
        print("REVIEW DMXOUT_SHARED_ERROR \(verdict) failing_destination=\(failing) frames=\(frames) healthy_node_showed_warning=\(healthyWarned) broken_node_showed_none=\(brokenClean) healthy_status='\(healthy.outputStatus.value ?? "nil")'")
    }
}
