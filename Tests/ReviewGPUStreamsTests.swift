import Testing
import Foundation
import Metal
import simd
@testable import Fabric
import Satin

/// Review probes: each prints `REVIEW <id> <verdict> <detail>` and never fails on the candidate itself.
@Suite("ReviewGPUStreams", .serialized)
struct ReviewGPUStreamsTests
{
    /// Pulls its input and records whether it changed, each frame.
    private final class Probe: Node
    {
        override class var name: String { "Review Probe" }
        override class var nodeType: Node.NodeType { .GraphUtility }
        override class var nodeExecutionMode: Node.ExecutionMode { .Consumer }
        override class var nodeTimeMode: Node.TimeMode { .None }
        override class var nodeDescription: String { "Pulls values for review tests" }
        override class func registerPorts(context: Context) -> [(name: String, port: Fabric.Port)]
        {
            super.registerPorts(context: context) + [("input", NodePort<PortValue>(name: "Value", kind: .Inlet))]
        }
        var input: NodePort<PortValue> { port(named: "input") }
        var changes: [Bool] = []
        override func execute(renderer: GraphRenderer, executionInfo: GraphExecutionInfo,
                              renderPassDescriptor: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) throws
        {
            changes.append(input.valueDidChange)
        }
    }

    // Unbuffered, so a line survives a later trap.
    private func emit(_ id: String, _ verdict: String, _ detail: String)
    {
        FileHandle.standardError.write(Data("REVIEW \(id) \(verdict) \(detail)\n".utf8))
    }

    private func stream<Element: GPUStreamElement>(_ values: ContiguousArray<Element>, _ harness: GraphExecutionTestHarness) throws -> GPUStream<Element>
    {
        try GPUStream(attribute: try Element.publishStream(values, allocator: harness.context.gpuAllocator).attribute)
    }

    private func streamPort<Element: GPUStreamElement>(_ node: Node, _ name: String, _: Element.Type) throws -> NodePort<GPUStream<Element>>
    {
        try #require(node.findPort(named: name) as NodePort<GPUStream<Element>>?)
    }

    /// Wires `outlet` through Stream to Array into a probe; the closure gives the array as last delivered.
    private func readback<Element: GPUStreamElement>(_ outlet: Fabric.Port, as _: Element.Type, type: PortType, in graph: Graph,
                                                     _ harness: GraphExecutionTestHarness,
                                                     policy: Node.ExecutionPolicy? = nil) -> () -> ContiguousArray<Element>?
    {
        let readback = StreamToArrayNode(context: harness.context, strategy: type)
        readback.executionPolicy = policy ?? .synchronous
        let probe = Probe(context: harness.context)
        graph.addNode(readback)
        graph.addNode(probe)
        graph.connect(outlet, to: readback.port(named: "inputStream"))
        graph.connect(readback.port(named: "outputArray"), to: probe.input)
        return { (readback.findPort(named: "outputArray") as NodePort<ContiguousArray<Element>>?)?.value }
    }

    private func pull(_ outlet: Fabric.Port, in graph: Graph, _ harness: GraphExecutionTestHarness) -> Probe
    {
        let probe = Probe(context: harness.context)
        graph.addNode(probe)
        graph.connect(outlet, to: probe.input)
        return probe
    }

    /// Starts `graph`'s renderer, runs `frames` frames, stops it. Returns every error thrown, reported
    /// to the error delegate, or left on a command buffer.
    @discardableResult
    private func run(_ graph: Graph, _ harness: GraphExecutionTestHarness, frames: Int = 1, firstFrame: Int = 0,
                     before: (Int) throws -> Void = { _ in }, after: (Int) throws -> Void = { _ in }) throws -> [String]
    {
        let renderer = harness.graphRenderer(for: graph)
        let delegate = RecordingErrorDelegate()
        renderer.errorDelegate = delegate
        var errors: [String] = []
        try renderer.startExecution()
        defer { try? renderer.stopExecution() }
        for frame in firstFrame ..< firstFrame + frames
        {
            try before(frame)
            let commands = try #require(renderer.makeCommandBuffer())
            do
            {
                try renderer.execute(graph: graph, executionInfo: harness.makeExecutionInfo(frameNumber: frame),
                                     renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
            }
            catch { errors.append("thrown: \(error)") }
            commands.commit()
            commands.waitUntilCompleted()
            if commands.status != .completed
            {
                errors.append("commandBuffer status \(commands.status.rawValue) error \(String(describing: commands.error))")
            }
            try after(frame)
        }
        errors += delegate.reportedErrors.map { "reported: \($0)" }
        return errors
    }

    /// `perElement` floats of each element of `attribute`, copied off the GPU.
    private func floats(_ attribute: PublishedAttribute, perElement: Int, _ harness: GraphExecutionTestHarness) throws -> [[Float]]
    {
        let device = harness.context.device
        let stride = attribute.layout.byteStride
        let offset = attribute.layout.byteOffset
        let length = min(attribute.count * stride, attribute.buffer.length - offset)
        let shared = try #require(device.makeBuffer(length: max(attribute.count * stride, 16), options: .storageModeShared))
        if length > 0
        {
            let commands = try #require(harness.renderer.commandQueue.makeCommandBuffer())
            let blit = try #require(commands.makeBlitCommandEncoder())
            blit.copy(from: attribute.buffer, sourceOffset: offset, to: shared, destinationOffset: 0, size: length)
            blit.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
        }
        return (0 ..< attribute.count).map { element in
            (0 ..< perElement).map { (shared.contents() + element * stride + $0 * 4).loadUnaligned(as: Float.self) }
        }
    }

    // MARK: 1 VM-DIAG

    private func syncRoundTrip<Element: GPUStreamElement & Equatable>(_ values: ContiguousArray<Element>, type: PortType) throws -> (ok: Bool, detail: String)
    {
        let harness = try #require(GraphExecutionTestHarness())
        let graph = Graph(context: harness.context)
        let upload = ArrayToStreamNode(context: harness.context, strategy: type)
        graph.addNode(upload)
        let result = readback(upload.port(named: "outputStream"), as: Element.self, type: type, in: graph, harness, policy: .synchronous)
        try #require(upload.findPort(named: "inputArray") as NodePort<ContiguousArray<Element>>?).value = values
        let errors = try run(graph, harness)
        let value = result()
        return (value == values && errors.isEmpty, "\(type) count \(values.count): got \(String(describing: value.map { Array($0) })) errors \(errors)")
    }

    @Test func vmDiagDeviceAndSort() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("VM-DIAG-DEVICE", "BLOCKED", "no Metal device") }
        let device = harness.context.device
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void reviewTrivial(device uint *values [[buffer(0)]], uint id [[thread_position_in_grid]]) { values[id] = id; }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let pipeline = try device.makeComputePipelineState(function: try #require(library.makeFunction(name: "reviewTrivial")))
        emit("VM-DIAG-DEVICE", "REPRODUCED", "device '\(device.name)' threadExecutionWidth \(pipeline.threadExecutionWidth) maxTotalThreadsPerThreadgroup \(pipeline.maxTotalThreadsPerThreadgroup) lowPower \(device.isLowPower)")

        do
        {
            _ = try GPURadixSort(device: device)
            emit("VM-DIAG-SORT", "NOT_REPRODUCED", "GPURadixSort(device:) succeeded")
        }
        catch { emit("VM-DIAG-SORT", "REPRODUCED", "GPURadixSort(device:) threw: \(error)") }

        // Stream Sort through a graph, as SortGatherOffsetTests does.
        let graph = Graph(context: harness.context)
        let sort = StreamSortNode(context: harness.context)
        graph.addNode(sort)
        sort.inputKeys.value = try stream(ContiguousArray<Float>([3, -1, 2, -5, 2, 0]), harness)
        let indices = readback(sort.outputIndices, as: Int.self, type: .Int, in: graph, harness)
        let errors = try run(graph, harness)
        let sorted = indices()
        emit("VM-DIAG-SORT-NODE", sorted == [3, 1, 5, 2, 4, 0] ? "NOT_REPRODUCED" : "REPRODUCED",
             "indices \(String(describing: sorted.map { Array($0) })) expected [3, 1, 5, 2, 4, 0] statuses \(sort.deriveStatuses()) errors \(errors)")

        // What the benchmark's GPU timing sees.
        let buffer = try #require(device.makeBuffer(length: 4096, options: .storageModeShared))
        let commands = try #require(harness.renderer.commandQueue.makeCommandBuffer())
        let encoder = try #require(commands.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: 1024, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let duration = commands.gpuEndTime - commands.gpuStartTime
        emit("VM-DIAG-BENCH", commands.status == .completed && duration > 0 ? "NOT_REPRODUCED" : "REPRODUCED",
             "status \(commands.status.rawValue) (4 = completed) gpuStartTime \(commands.gpuStartTime) gpuEndTime \(commands.gpuEndTime) duration \(duration) kernelStart \(commands.kernelStartTime) kernelEnd \(commands.kernelEndTime) error \(String(describing: commands.error))")
    }

    @Test func vmDiagSyncReadback() throws
    {
        var results: [(ok: Bool, detail: String)] = []
        results.append(try syncRoundTrip(ContiguousArray<Float>([1, -2.5, 3]), type: .Float))
        results.append(try syncRoundTrip(ContiguousArray<Int>([7, -8, 9]), type: .Int))
        results.append(try syncRoundTrip(ContiguousArray([simd_float2(1, 2), simd_float2(3, 4)]), type: .Vector2))
        results.append(try syncRoundTrip(ContiguousArray([simd_float3(1, 2, 3), simd_float3(4, 5, 6)]), type: .Vector3))
        results.append(try syncRoundTrip(ContiguousArray([simd_float4(1, 2, 3, 4)]), type: .Vector4))
        results.append(try syncRoundTrip(ContiguousArray<Float>(), type: .Float))
        for result in results
        {
            emit("VM-DIAG-SYNC", result.ok ? "NOT_REPRODUCED" : "REPRODUCED", result.detail)
        }
    }

    /// SortGatherOffsetTests.sorted, as written there.
    private func sortedReplica(_ keys: GPUStream<Float>) throws -> ContiguousArray<Int>?
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return nil }
        let graph = Graph(context: harness.context)
        let sort = StreamSortNode(context: harness.context)
        graph.addNode(sort)
        sort.inputKeys.value = keys
        sort.inputDescending.value = false
        let indices = readback(sort.outputIndices, as: Int.self, type: .Int, in: graph, harness)
        let renderer = harness.graphRenderer(for: graph)
        try renderer.startExecution()
        defer { try? renderer.stopExecution() }
        let commands = try #require(renderer.makeCommandBuffer())
        try renderer.execute(graph: graph, executionInfo: harness.makeExecutionInfo(frameNumber: 0),
                             renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
        commands.commit()
        commands.waitUntilCompleted()
        #expect(commands.status == .completed)
        #expect(sort.deriveStatuses().isEmpty)
        return indices()
    }

    /// The failing existing tests all have the shape `#expect(try call() == literal)`.
    @Test func vmDiagExpectTryShape() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("VM-DIAG-EXPECT-TRY", "BLOCKED", "no Metal device") }
        let keys = try stream(ContiguousArray<Float>([3, -1, 2, -5, 2, 0]), harness)
        let direct = try sortedReplica(keys)

        var inline: [String] = []
        try withKnownIssue(isIntermittent: true)
        { () throws -> Void in
            #expect(try sortedReplica(keys) == [3, 1, 5, 2, 4, 0])
        } matching: { issue in
            inline.append("\(issue)")
            return true
        }

        var hoisted: [String] = []
        let value = try sortedReplica(keys)
        withKnownIssue(isIntermittent: true)
        {
            #expect(value == [3, 1, 5, 2, 4, 0])
        } matching: { issue in
            hoisted.append("\(issue)")
            return true
        }

        emit("VM-DIAG-EXPECT-TRY", !inline.isEmpty && hoisted.isEmpty && direct == [3, 1, 5, 2, 4, 0] ? "REPRODUCED" : "NOT_REPRODUCED",
             "same call, same keys: evaluated on its own gives \(String(describing: direct.map { Array($0) })); `#expect(try call() == literal)` records \(inline.count) issue(s) \(inline); `let v = try call(); #expect(v == literal)` records \(hoisted.count) issue(s) \(hoisted)")
    }

    /// The failing existing helpers read Stream to Array's outlet after the renderer has stopped.
    @Test func vmDiagReadAfterStop() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("VM-DIAG-READ-AFTER-STOP", "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let upload = ArrayToStreamNode(context: harness.context, strategy: PortType.Float)
        let toArray = StreamToArrayNode(context: harness.context, strategy: PortType.Float)
        toArray.executionPolicy = .synchronous
        toArray.executionPolicy = Node.ExecutionPolicy.synchronous
        let probe = Probe(context: harness.context)
        for node in [upload, toArray, probe] as [Node] { graph.addNode(node) }
        graph.connect(upload.port(named: "outputStream"), to: toArray.port(named: "inputStream"))
        graph.connect(toArray.port(named: "outputArray"), to: probe.input)
        let input = try #require(upload.findPort(named: "inputArray") as NodePort<ContiguousArray<Float>>?)
        input.value = [1, -2.5, 3]
        let outlet = try #require(toArray.findPort(named: "outputArray") as NodePort<ContiguousArray<Float>>?)

        let renderer = harness.graphRenderer(for: graph)
        try renderer.startExecution()
        let commands = try #require(renderer.makeCommandBuffer())
        try renderer.execute(graph: graph, executionInfo: harness.makeExecutionInfo(frameNumber: 0),
                             renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
        commands.commit()
        commands.waitUntilCompleted()
        let beforeStop = outlet.value.map { Array($0) }
        let stateBefore = toArray.executionState
        try renderer.stopExecution()
        let afterStop = outlet.value.map { Array($0) }
        emit("VM-DIAG-READ-AFTER-STOP", beforeStop == [1, -2.5, 3] && afterStop == nil ? "REPRODUCED" : "NOT_REPRODUCED",
             "outlet value before renderer.stopExecution() \(String(describing: beforeStop)) (node state \(stateBefore)); after \(String(describing: afterStop)) (node state \(toArray.executionState))")
    }

    /// StreamNodeTests.roundTrip as written there, optionally keeping the graph alive until the read.
    private func roundTripReplica(keepingGraph: Bool) throws -> [Float]?
    {
        let harness = try #require(GraphExecutionTestHarness())
        let (graph, toArray) = try roundTripReplicaGraph(harness)
        // Two branches, so the as-written one has no use of `graph` after the frame.
        if keepingGraph
        {
            try replicaRunFrame(graph, harness)
            return withExtendedLifetime(graph)
            {
                (toArray.findPort(named: "outputArray") as NodePort<ContiguousArray<Float>>?)?.value.map { Array($0) }
            }
        }
        try replicaRunFrame(graph, harness)
        return (toArray.findPort(named: "outputArray") as NodePort<ContiguousArray<Float>>?)?.value.map { Array($0) }
    }

    private func roundTripReplicaGraph(_ harness: GraphExecutionTestHarness) throws -> (Graph, StreamToArrayNode)
    {
        let graph = Graph(context: harness.context)
        let upload = ArrayToStreamNode(context: harness.context, strategy: PortType.Float)
        let toArray = StreamToArrayNode(context: harness.context, strategy: PortType.Float)
        toArray.executionPolicy = .synchronous
        toArray.executionPolicy = Node.ExecutionPolicy.synchronous
        let probe = Probe(context: harness.context)
        graph.addNode(upload)
        graph.addNode(toArray)
        graph.addNode(probe)
        graph.connect(upload.port(named: "outputStream"), to: toArray.port(named: "inputStream"))
        graph.connect(toArray.port(named: "outputArray"), to: probe.input)
        let input = try #require(upload.findPort(named: "inputArray") as NodePort<ContiguousArray<Float>>?)
        input.value = [1, -2.5, 3]
        return (graph, toArray)
    }

    /// Whether Graph's deinit, which tears its nodes down, clears a node's outlet.
    private func outletAfterGraphRelease() throws -> (before: [Float]?, after: [Float]?)
    {
        let harness = try #require(GraphExecutionTestHarness())
        var held: Graph? = nil
        let toArray: StreamToArrayNode
        (held, toArray) = try roundTripReplicaGraph(harness)
        if let graph = held { try replicaRunFrame(graph, harness) }
        let outlet = try #require(toArray.findPort(named: "outputArray") as NodePort<ContiguousArray<Float>>?)
        let before = outlet.value.map { Array($0) }
        held = nil
        return (before, outlet.value.map { Array($0) })
    }

    private func replicaRunFrame(_ graph: Graph, _ harness: GraphExecutionTestHarness) throws
    {
        let renderer = harness.graphRenderer(for: graph)
        try renderer.startExecution()
        defer { try? renderer.stopExecution() }
        let commands = try #require(renderer.makeCommandBuffer())
        try renderer.execute(graph: graph, executionInfo: harness.makeExecutionInfo(frameNumber: 0),
                             renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
        commands.commit()
        commands.waitUntilCompleted()
    }

    /// In a release build the graph can be released before the helper reads the outlet.
    @Test func vmDiagGraphLifetime() throws
    {
        let asWritten = try roundTripReplica(keepingGraph: false)
        let kept = try roundTripReplica(keepingGraph: true)
        let released = try outletAfterGraphRelease()
        emit("VM-DIAG-GRAPH-LIFETIME", asWritten == nil && kept == [1, -2.5, 3] ? "REPRODUCED" : "NOT_REPRODUCED",
             "roundTrip as written in StreamNodeTests returns \(String(describing: asWritten)); same helper with withExtendedLifetime(graph) around the read returns \(String(describing: kept)); outlet with the graph alive \(String(describing: released.before)), after the last Graph reference is dropped \(String(describing: released.after)); built -c release")
    }

    /// The benchmark times the renderer's wrapper command buffer around a render pass.
    @Test func vmDiagBenchmarkTimes() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("VM-DIAG-BENCH-RENDER", "BLOCKED", "no Metal device") }
        let target = try harness.makeTexture()
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store

        var lines: [String] = []
        let plain = try #require(harness.renderer.commandQueue.makeCommandBuffer())
        try #require(plain.makeRenderCommandEncoder(descriptor: pass)).endEncoding()
        plain.commit()
        plain.waitUntilCompleted()
        lines.append("plain render-only buffer: status \(plain.status.rawValue) gpuStart \(plain.gpuStartTime) gpuEnd \(plain.gpuEndTime) duration \(plain.gpuEndTime - plain.gpuStartTime)")

        let graph = Graph(context: harness.context)
        addPointsMesh(to: graph, context: harness.context, offsets: [0])
        let renderer = harness.graphRenderer(for: graph)
        try renderer.startExecution()
        defer { try? renderer.stopExecution() }
        var wrapperDurations: [Double] = []
        for frame in 0 ..< 3
        {
            let wrapper = try #require(renderer.makeCommandBuffer())
            try renderer.executeAndDraw(executionInfo: harness.makeExecutionInfo(frameNumber: frame), renderPassDescriptor: pass, commandBuffer: wrapper)
            wrapper.commit()
            wrapper.waitUntilCompleted()
            wrapperDurations.append(wrapper.gpuEndTime - wrapper.gpuStartTime)
            if frame == 2
            {
                lines.append("renderer wrapper, frame 2: status \(wrapper.status.rawValue) gpuStart \(wrapper.gpuStartTime) gpuEnd \(wrapper.gpuEndTime) error \(String(describing: wrapper.error))")
            }
        }
        lines.append("renderer wrapper durations over 3 frames \(wrapperDurations)")
        let zero = wrapperDurations.contains { $0 <= 0 } || plain.gpuEndTime - plain.gpuStartTime <= 0
        emit("VM-DIAG-BENCH-RENDER", zero ? "REPRODUCED" : "NOT_REPRODUCED", lines.joined(separator: "; "))
    }

    @Test func vmDiagReduceAndScan() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("VM-DIAG-REDUCE", "BLOCKED", "no Metal device") }
        var reduceWrong: [String] = []
        var scanWrong: [String] = []
        var checked: [String] = []
        for count in [1, 255, 257, 1000, 1024, 70000]
        {
            let graph = Graph(context: harness.context)
            let reduce = StreamReduceNode(context: harness.context, strategy: PortType.Float)
            let scan = StreamScanNode(context: harness.context, strategy: PortType.Int)
            let pattern = StreamScanNode(context: harness.context, strategy: PortType.Int)
            for node in [reduce, scan, pattern] as [Node] { graph.addNode(node) }
            try streamPort(reduce, "inputStream", Float.self).value = try stream(ContiguousArray<Float>(repeating: 1, count: count), harness)
            try streamPort(scan, "inputStream", Int.self).value = try stream(ContiguousArray<Int>(repeating: 1, count: count), harness)
            let varied = ContiguousArray((0 ..< count).map { $0 % 7 })
            try streamPort(pattern, "inputStream", Int.self).value = try stream(varied, harness)
            let sum = readback(reduce.port(named: "outputStream"), as: Float.self, type: .Float, in: graph, harness)
            let running = readback(scan.port(named: "outputStream"), as: Int.self, type: .Int, in: graph, harness)
            let runningVaried = readback(pattern.port(named: "outputStream"), as: Int.self, type: .Int, in: graph, harness)
            let errors = try run(graph, harness)

            let gotSum = sum()
            if gotSum != [Float(count)] || !errors.isEmpty { reduceWrong.append("n=\(count) sum \(String(describing: gotSum.map { Array($0) })) errors \(errors)") }

            let expected = ContiguousArray(1 ... count)
            let gotScan = running()
            if gotScan != expected
            {
                let firstBad = gotScan.flatMap { got in got.indices.first { got[$0] != expected[$0] } }
                scanWrong.append("n=\(count) ones: count \(String(describing: gotScan?.count)) last \(String(describing: gotScan?.last)) firstBadIndex \(String(describing: firstBad))")
            }
            var total = 0
            let expectedVaried = ContiguousArray(varied.map { value -> Int in total += value; return total })
            let gotVaried = runningVaried()
            if gotVaried != expectedVaried
            {
                let firstBad = gotVaried.flatMap { got in got.indices.first { got[$0] != expectedVaried[$0] } }
                scanWrong.append("n=\(count) i%7: last \(String(describing: gotVaried?.last)) expected \(String(describing: expectedVaried.last)) firstBadIndex \(String(describing: firstBad))")
            }
            checked.append("n=\(count) sum \(String(describing: gotSum?.first)) scanLast \(String(describing: gotScan?.last))")
        }
        emit("VM-DIAG-REDUCE", reduceWrong.isEmpty ? "NOT_REPRODUCED" : "REPRODUCED",
             reduceWrong.isEmpty ? "all sums match CPU: \(checked)" : "\(reduceWrong)")
        emit("VM-DIAG-SCAN", scanWrong.isEmpty ? "NOT_REPRODUCED" : "REPRODUCED",
             scanWrong.isEmpty ? "all inclusive scans match CPU (ones and i%7) for 1, 255, 257, 1000, 1024, 70000" : "\(scanWrong)")
    }

    // MARK: 2 INTERLEAVE

    @Test func interleaveMixedLayouts() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("INTERLEAVE", "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let interleave = StreamInterleaveNode(context: harness.context, strategy: PortType.Vector3)
        graph.addNode(interleave)
        try streamPort(interleave, "inputA", simd_float3.self).value = try stream(ContiguousArray<simd_float3>([[1, 2, 3], [4, 5, 6]]), harness)

        // B: float16 x3 in 8-byte slots, in a buffer long enough that 12-byte reads stay inside it.
        let halves: [Float16] = [10, 11, 12, 0, 20, 21, 22, 0]
        let bBuffer = try #require(harness.context.device.makeBuffer(length: 64, options: .storageModeShared))
        memset(bBuffer.contents(), 0, 64)
        for (index, half) in halves.enumerated()
        {
            bBuffer.contents().storeBytes(of: half.bitPattern, toByteOffset: index * 2, as: UInt16.self)
        }
        let bAttribute = PublishedAttribute(adopting: bBuffer, layout: AttributeLayout(scalar: .float16, components: 3, byteOffset: 0, byteStride: 8), count: 2)
        let b: GPUStream<simd_float3>
        do { b = try GPUStream<simd_float3>(attribute: bAttribute) }
        catch { return emit("INTERLEAVE", "BLOCKED", "a float16 Vector3 stream is refused: \(error)") }
        try streamPort(interleave, "inputB", simd_float3.self).value = b

        let result = readback(interleave.port(named: "outputStream"), as: simd_float3.self, type: .Vector3, in: graph, harness)
        let errors = try run(graph, harness)
        let expected: ContiguousArray<simd_float3> = [[1, 2, 3], [10, 11, 12], [4, 5, 6], [20, 21, 22]]
        let got = result()
        let layout = try streamPort(interleave, "outputStream", simd_float3.self).value?.attribute.layout
        emit("INTERLEAVE", got == expected ? "NOT_REPRODUCED" : "REPRODUCED",
             "got \(String(describing: got.map { Array($0) })) expected \(Array(expected)) outputLayout \(String(describing: layout)) statuses \(interleave.deriveStatuses()) errors \(errors)")
    }

    // MARK: 3 COMPOSE-ORDER

    private func composed(x: ContiguousArray<Float>, y: ContiguousArray<Float>, _ harness: GraphExecutionTestHarness) throws -> (count: Int?, first: simd_float2?, last: simd_float2?, statuses: [NodeStatus], errors: [String])
    {
        let graph = Graph(context: harness.context)
        let compose = StreamVectorComposeNode(context: harness.context, strategy: PortType.Vector2)
        graph.addNode(compose)
        try streamPort(compose, "inputX", Float.self).value = try stream(x, harness)
        try streamPort(compose, "inputY", Float.self).value = try stream(y, harness)
        let result = readback(compose.port(named: "outputStream"), as: simd_float2.self, type: .Vector2, in: graph, harness)
        let errors = try run(graph, harness)
        let got = result()
        return (got?.count, got?.first, got?.last, compose.deriveStatuses(), errors)
    }

    @Test func composeOrder() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("COMPOSE-ORDER", "BLOCKED", "no Metal device") }
        let one: ContiguousArray<Float> = [5]
        let many = ContiguousArray((0 ..< 1000).map(Float.init))
        let oneFirst = try composed(x: one, y: many, harness)
        let manyFirst = try composed(x: many, y: one, harness)
        let asymmetric = (oneFirst.count != 1000 || !oneFirst.statuses.isEmpty) && manyFirst.count == 1000 && manyFirst.statuses.isEmpty
        emit("COMPOSE-ORDER", asymmetric ? "REPRODUCED" : "NOT_REPRODUCED",
             "X1+Y1000: count \(String(describing: oneFirst.count)) first \(String(describing: oneFirst.first)) last \(String(describing: oneFirst.last)) statuses \(oneFirst.statuses) errors \(oneFirst.errors) | X1000+Y1: count \(String(describing: manyFirst.count)) first \(String(describing: manyFirst.first)) last \(String(describing: manyFirst.last)) statuses \(manyFirst.statuses) errors \(manyFirst.errors)")
    }

    // MARK: 4 POINTS-TRANSFORM

    @Test func pointsTransformPreviousPosition() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("POINTS-TRANSFORM-PREV", "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let compose = ComposePointsNode(context: harness.context, settings: .positionsOnly)
        let transform = TransformPointsNode(context: harness.context)
        graph.addNode(compose)
        graph.addNode(transform)
        graph.connect(compose.outputPoints, to: transform.inputPoints)
        _ = pull(transform.outputPoints, in: graph, harness)
        var translation = matrix_identity_float4x4
        translation.columns.3 = [10, 0, 0, 1]
        transform.inputTransform.value = translation

        let first = try stream(ContiguousArray<simd_float3>([[0, 0, 0], [1, 0, 0]]), harness)
        let second = try stream(ContiguousArray<simd_float3>([[5, 0, 0], [6, 0, 0]]), harness)
        let errors = try run(graph, harness, frames: 2, before: { frame in compose.inputPositions.value = frame == 0 ? first : second })

        guard let input = compose.outputPoints.value, let output = transform.outputPoints.value else
        {
            return emit("POINTS-TRANSFORM-PREV", "BLOCKED", "no points published; statuses \(transform.deriveStatuses()) errors \(errors)")
        }
        guard let inputPrevious = input.attribute(.previousPosition), let outputPrevious = output.attribute(.previousPosition) else
        {
            return emit("POINTS-TRANSFORM-PREV", "NOT_REPRODUCED",
                        "no previousPosition: input has \(input.attributes.map(\.key)) output has \(output.attributes.map(\.key))")
        }
        let positionXs = try floats(output.position, perElement: 1, harness).map { $0[0] }
        let previousXs = try floats(outputPrevious, perElement: 1, harness).map { $0[0] }
        let shared = outputPrevious === inputPrevious
        emit("POINTS-TRANSFORM-PREV", shared || previousXs != [10, 11] ? "REPRODUCED" : "NOT_REPRODUCED",
             "translate x+10: output position xs \(positionXs) (expected [15.0, 16.0]) output previousPosition xs \(previousXs) (transformed would be [10.0, 11.0]) sameObjectAsInput \(shared) errors \(errors)")
    }

    @Test func pointsTransformSingularNormals() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("POINTS-TRANSFORM-NORMAL", "BLOCKED", "no Metal device") }
        let allocator = harness.context.gpuAllocator
        let positions: ContiguousArray<simd_float3> = [[0, 0, 0], [1, 2, 3]]
        let normals: ContiguousArray<simd_float3> = [[0, 0, 1], [0, 1, 0]]
        let input = try Satin.Points(attributes: [
            (.position, try PublishedAttribute.publishing(positions, scalar: .float32, components: 3, allocator: allocator)),
            (.normal, try PublishedAttribute.publishing(normals, scalar: .float32, components: 3, allocator: allocator)),
        ], bounds: Bounds(containing: positions))

        let node = TransformPointsNode(context: harness.context)
        node.inputPoints.value = input
        node.inputTransform.value = simd_float4x4(diagonal: [1, 1, 0, 1])
        try node.enableExecution(renderer: harness.renderer)
        let commands = try #require(harness.renderer.commandQueue.makeCommandBuffer())
        var thrown = "none"
        do
        {
            try node.execute(renderer: harness.renderer, executionInfo: harness.makeExecutionInfo(frameNumber: 0),
                             renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
        }
        catch { thrown = "\(error)" }
        commands.commit()
        commands.waitUntilCompleted()
        guard let normal = node.outputPoints.value?.attribute(.normal) else
        {
            return emit("POINTS-TRANSFORM-NORMAL", "BLOCKED", "no normals published; thrown \(thrown) statuses \(node.deriveStatuses())")
        }
        let moved = try floats(normal, perElement: 3, harness)
        let broken = moved.contains { $0.contains { $0.isNaN || $0.isInfinite } }
        emit("POINTS-TRANSFORM-NORMAL", broken ? "REPRODUCED" : "NOT_REPRODUCED",
             "scale (1,1,0), input normals [[0,0,1],[0,1,0]] -> output normals \(moved) statuses \(node.deriveStatuses()) thrown \(thrown)")
    }

    // MARK: 5 EMPTY-REPUBLISH

    @Test func emptyRepublish() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("EMPTY-REPUBLISH", "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let gather = StreamGatherNode(context: harness.context, strategy: PortType.Float)
        let split = StreamSplitNode(context: harness.context, settings: StreamSplitSettings(strategy: PortType.Float.rawValue, mode: .roundRobin, streamCount: 2))
        let field = StreamKernelField(name: "value", elementType: .Float)
        let compact = StreamCompactNode(context: harness.context, settings: StreamListSettings(streams: [field]))
        for node in [gather, split, compact] as [Node] { graph.addNode(node) }

        let gatherOut = try streamPort(gather, "outputStream", Float.self)
        let splitOut = try streamPort(split, StreamSplitNode.outputPortName(0), Float.self)
        let compactOut = try streamPort(compact, StreamCompactNode.outputPrefix + "value." + field.elementTypeName, Float.self)
        for outlet in [gatherOut, splitOut, compactOut] as [Fabric.Port] { _ = pull(outlet, in: graph, harness) }

        var gatherSeen: [PublishedAttribute?] = []
        var splitSeen: [PublishedAttribute?] = []
        var compactSeen: [PublishedAttribute?] = []
        var counts: [String] = []
        // Frames 0 to 2 get a new empty input each; frame 3 gets none.
        let errors = try run(graph, harness, frames: 4, before: { frame in
            guard frame < 3 else { return }
            try self.streamPort(gather, "inputValues", Float.self).value = try self.stream(ContiguousArray<Float>(), harness)
            gather.inputIndices.value = try self.stream(ContiguousArray<Int>(), harness)
            try self.streamPort(split, "inputStream", Float.self).value = try self.stream(ContiguousArray<Float>(), harness)
            try self.streamPort(compact, StreamCompactNode.inputPrefix + "value." + field.elementTypeName, Float.self).value = try self.stream(ContiguousArray<Float>(), harness)
            compact.inputKeep.value = try self.stream(ContiguousArray<Bool>(), harness)
        }, after: { _ in
            gatherSeen.append(gatherOut.value?.attribute)
            splitSeen.append(splitOut.value?.attribute)
            compactSeen.append(compactOut.value?.attribute)
            counts.append("\(String(describing: gatherOut.value?.count))/\(String(describing: splitOut.value?.count))/\(String(describing: compactOut.value?.count))")
        })

        func distinct(_ seen: [PublishedAttribute?]) -> String
        {
            let present = seen.compactMap { $0 }
            return "\(Set(present.map { ObjectIdentifier($0) }).count) distinct of \(present.count) non-nil over \(seen.count) frames"
        }
        let gatherChanges = Set(gatherSeen.compactMap { $0 }.map { ObjectIdentifier($0) }).count > 1
        let splitChanges = Set(splitSeen.compactMap { $0 }.map { ObjectIdentifier($0) }).count > 1
        emit("EMPTY-REPUBLISH", gatherChanges || splitChanges ? "REPRODUCED" : "NOT_REPRODUCED",
             "new empty input on frames 0-2, unchanged on 3. Gather: \(distinct(gatherSeen)); Split: \(distinct(splitSeen)); Compact (EmptyStreamCache control): \(distinct(compactSeen)); counts gather/split/compact per frame \(counts) errors \(errors)")
    }

    // MARK: 6 VEC3-PADDING

    @Test func vector3Padding() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("VEC3-PADDING", "BLOCKED", "no Metal device") }
        let elementCount = 64
        let indices = ContiguousArray((0 ..< elementCount).map { $0 % 2 })
        var fourths: [[UInt32]] = []
        var xyzRight = true
        for _ in 0 ..< 4
        {
            // A same-sized Vector4 gather first, with w = 777, then dropped: memory a later buffer may reuse.
            do
            {
                let dirtyGraph = Graph(context: harness.context)
                let dirty = StreamGatherNode(context: harness.context, strategy: PortType.Vector4)
                dirtyGraph.addNode(dirty)
                try streamPort(dirty, "inputValues", simd_float4.self).value = try stream(ContiguousArray<simd_float4>([[1, 2, 3, 777], [4, 5, 6, 777]]), harness)
                dirty.inputIndices.value = try stream(indices, harness)
                _ = pull(dirty.port(named: "outputStream"), in: dirtyGraph, harness)
                try run(dirtyGraph, harness)
            }

            let graph = Graph(context: harness.context)
            let gather = StreamGatherNode(context: harness.context, strategy: PortType.Vector3)
            graph.addNode(gather)
            try streamPort(gather, "inputValues", simd_float3.self).value = try stream(ContiguousArray<simd_float3>([[1, 2, 3], [4, 5, 6]]), harness)
            gather.inputIndices.value = try stream(indices, harness)
            let outlet = try streamPort(gather, "outputStream", simd_float3.self)
            _ = pull(outlet, in: graph, harness)
            try run(graph, harness)
            guard let attribute = outlet.value?.attribute else { return emit("VEC3-PADDING", "BLOCKED", "gather published nothing; statuses \(gather.deriveStatuses())") }
            let slots = try floats(attribute, perElement: 4, harness)
            xyzRight = xyzRight && slots.enumerated().allSatisfy { Array($1.prefix(3)) == ($0 % 2 == 0 ? [1, 2, 3] : [4, 5, 6]) }
            fourths.append(Array(Set(slots.map { $0[3].bitPattern })).sorted())
        }
        let nonZero = fourths.contains { $0.contains { $0 != 0 } }
        let described = fourths.map { $0.map { "0x" + String($0, radix: 16) + "(\(Float(bitPattern: $0)))" } }
        emit("VEC3-PADDING", nonZero ? "REPRODUCED" : "NOT_REPRODUCED",
             "distinct 4th-float bit patterns across \(elementCount) slots, per run of 4: \(described); xyz correct \(xyzRight)")
    }

    // MARK: 7 STALE-LINE

    @Test func staleLineGeometry() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("STALE-LINE", "BLOCKED", "no Metal device") }
        let line = PointsToLineGeometryNode(context: harness.context)
        line.inputTessellator.value = PointsToLineGeometryNode.tessellatorGPU
        try line.enableExecution(renderer: harness.renderer)

        func execute() throws -> String
        {
            let commands = try #require(harness.renderer.commandQueue.makeCommandBuffer())
            var thrown = "none"
            do
            {
                try line.execute(renderer: harness.renderer, executionInfo: harness.makeExecutionInfo(frameNumber: 0),
                                 renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commands)
            }
            catch { thrown = "\(error)" }
            commands.commit()
            commands.waitUntilCompleted()
            return thrown
        }

        line.inputPoints.value = try Satin.Points(positions: [[-0.8, -0.3, 0], [-0.3, 0.4, 0], [0.2, -0.4, 0], [0.8, 0.3, 0]],
                                                  allocator: harness.context.gpuAllocator)
        let validThrown = try execute()
        let validGeometry = line.outputGeometry.value
        guard validGeometry != nil else
        {
            return emit("STALE-LINE", "BLOCKED", "valid points gave no geometry: thrown \(validThrown) statuses \(line.deriveStatuses())")
        }

        let halves = try #require(harness.context.device.makeBuffer(length: 64, options: .storageModeShared))
        memset(halves.contents(), 0, 64)
        let float16Position = PublishedAttribute(adopting: halves, layout: AttributeLayout(scalar: .float16, components: 3, byteOffset: 0, byteStride: 8), count: 4)
        line.inputPoints.value = Satin.Points(position: float16Position, bounds: nil)
        let thrown = try execute()
        let after = line.outputGeometry.value
        let stale = thrown != "none" && after != nil && line.deriveStatuses().isEmpty
        emit("STALE-LINE", stale ? "REPRODUCED" : "NOT_REPRODUCED",
             "after valid geometry, float16 positions: thrown '\(thrown)' outputGeometry \(after == nil ? "nil" : (after === validGeometry ? "still the old geometry" : "a new geometry")) statuses \(line.deriveStatuses())")
    }

    // MARK: 8 IMAGE-STEP

    private func imageStep(_ step: Int, id: String) throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit(id, "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let image = ImageToStreamNode(context: harness.context)
        image.inputImage.value = try harness.makeImage(width: 4, height: 4)
        graph.addNode(image)
        _ = pull(image.outputColors, in: graph, harness)
        let errors = try run(graph, harness)
        let baseline = image.outputCount.value
        image.inputStep.value = step
        let accepted = image.inputStep.value
        guard ProcessInfo.processInfo.environment["REVIEW_CRASH"] == "1" else
        {
            return emit(id, "BLOCKED", "crash run not requested (REVIEW_CRASH unset). Step 1 count \(String(describing: baseline)); setting Step to \(step) reads back \(String(describing: accepted)) errors \(errors)")
        }
        emit(id + "-PRE", "BLOCKED", "about to execute with Step \(String(describing: accepted)); step 1 count \(String(describing: baseline)). A crash follows if the candidate is real")
        let crashErrors = try run(graph, harness, firstFrame: 1)
        emit(id, "NOT_REPRODUCED", "survived Step \(String(describing: accepted)): count \(String(describing: image.outputCount.value)) errors \(crashErrors)")
    }

    @Test func imageStepIntMaxCrash() throws
    {
        try imageStep(Int.max, id: "IMAGE-STEP-INTMAX")
    }

    @Test func imageStepUInt32Crash() throws
    {
        try imageStep(Int(UInt32.max) + 1, id: "IMAGE-STEP-UINT32")
    }

    // MARK: 9 INTERPOLATE-NIL

    @Test func interpolateUnwiredSource() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("INTERPOLATE-NIL", "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let interpolate = StreamInterpolateNode(context: harness.context, strategy: PortType.Float)
        graph.addNode(interpolate)
        try streamPort(interpolate, "inputPosition", Float.self).value = try stream(ContiguousArray<Float>([0, 0.5, 1]), harness)
        let result = readback(interpolate.port(named: "outputStream"), as: Float.self, type: .Float, in: graph, harness)
        let errors = try run(graph, harness)
        let stream = try streamPort(interpolate, "outputStream", Float.self).value
        emit("INTERPOLATE-NIL", stream != nil ? "REPRODUCED" : "NOT_REPRODUCED",
             "Source unwired, Position [0, 0.5, 1]: output stream \(stream == nil ? "nil (cleared)" : "published") values \(String(describing: result().map { Array($0) })) statuses \(interpolate.deriveStatuses()) errors \(errors)")
    }

    // MARK: 10 FEEDBACK-RESTART

    @Test func feedbackRestart() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("FEEDBACK-RESTART", "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let feedback = StreamFeedbackNode(context: harness.context, strategy: PortType.Float)
        let add = StreamMathNode(context: harness.context, strategy: PortType.Float)
        (add.findPort(named: "inputBValue") as ParameterPort<Float>?)?.value = 1
        graph.addNode(feedback)
        graph.addNode(add)
        try streamPort(feedback, "inputInitial", Float.self).value = try stream(ContiguousArray<Float>([0]), harness)
        graph.connect(feedback.port(named: "outputStream"), to: add.port(named: "inputA"))
        graph.connect(add.port(named: "outputStream"), to: feedback.port(named: "inputStream"))
        let result = readback(add.port(named: "outputStream"), as: Float.self, type: .Float, in: graph, harness)

        var firstRun: [[Float]?] = []
        var secondRun: [[Float]?] = []
        var errors = try run(graph, harness, frames: 3, after: { _ in firstRun.append(result().map { Array($0) }) })
        errors += try run(graph, harness, frames: 2, firstFrame: 3, after: { _ in secondRun.append(result().map { Array($0) }) })
        let resumed = secondRun.first.flatMap { $0 } != firstRun.first.flatMap { $0 }
        emit("FEEDBACK-RESTART", resumed ? "REPRODUCED" : "NOT_REPRODUCED",
             "Initial [0], +1 per frame. First run (3 frames): \(firstRun); after stop and start (2 frames): \(secondRun); a restart from Initial would repeat \(String(describing: firstRun.first)) errors \(errors)")
    }

    // MARK: 11 POG-FORCE-NIL

    @Test func pointsOnGeometryCountZero() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("POG-FORCE-NIL", "BLOCKED", "no Metal device") }
        func changes(count: Int) throws -> (changes: [Bool], hasPoints: Bool, statuses: [NodeStatus], errors: [String])
        {
            let graph = Graph(context: harness.context)
            let scatter = PointsOnGeometryNode(context: harness.context)
            scatter.inputGeometry.value = BoxGeometry(context: harness.context, size: 2)
            scatter.inputCount.value = count
            graph.addNode(scatter)
            let probe = pull(scatter.outputPoints, in: graph, harness)
            let errors = try run(graph, harness, frames: 5)
            return (probe.changes, scatter.outputPoints.value != nil, scatter.deriveStatuses(), errors)
        }
        let zero = try changes(count: 0)
        let some = try changes(count: 16)
        let everyFrame = zero.changes.count > 1 && zero.changes.dropFirst().allSatisfy { $0 }
        emit("POG-FORCE-NIL", everyFrame ? "REPRODUCED" : "NOT_REPRODUCED",
             "downstream inlet valueDidChange per frame, Count 0: \(zero.changes) (points published \(zero.hasPoints), statuses \(zero.statuses), errors \(zero.errors)); Count 16 control: \(some.changes) (points published \(some.hasPoints), errors \(some.errors))")
    }

    // MARK: 13 INT-FIELD-LOAD-CLAMP

    @Test func intFieldValueAboveRangeAfterLoad() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("INT-FIELD-LOAD-CLAMP", "BLOCKED", "no Metal device") }
        let node = RepeatValueNode<Float>(context: harness.context)
        node.inputCount.value = 5000
        let saved = node.inputCount.value
        let decoder = JSONDecoder()
        decoder.context = DecoderContext(documentContext: harness.context)
        let loaded = try decoder.decode(RepeatValueNode<Float>.self, from: try JSONEncoder().encode(node))
        emit("INT-FIELD-LOAD-CLAMP", loaded.inputCount.value == saved ? "NOT_REPRODUCED" : "REPRODUCED",
             "Repeat Value Count (declared 0...1024, .inputfield): set 5000, saved \(String(describing: saved)), after save and load \(String(describing: loaded.inputCount.value))")
    }

    // MARK: 14 UNREGISTERED-NODES

    /// Node classes main registers that this branch leaves out of the registry: a document holding one loses it on open.
    @Test func unregisteredNodesAreDroppedOnLoad() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("UNREGISTERED-NODES", "BLOCKED", "no Metal device") }
        let candidates: [Node] = [
            LinePointsNode(context: harness.context),
            RingPointsNode(context: harness.context),
            GridPointsNode(context: harness.context),
            PolyLineSimplifyNode(context: harness.context),
            PixelArrayToGeometryNode(context: harness.context),
            GeometryToTransformArrayNode(context: harness.context),
        ]
        // Encoding needs a registry entry too, so each class is tried alone.
        // The load side is covered by FabricSampleTests on Genuary 12.
        var unregistered: [String] = []
        for node in candidates
        {
            let graph = Graph(context: harness.context)
            graph.addNode(node)
            do { _ = try JSONEncoder().encode(graph) }
            catch { unregistered.append(String(describing: type(of: node))) }
        }
        emit("UNREGISTERED-NODES", unregistered.isEmpty ? "NOT_REPRODUCED" : "REPRODUCED",
             "\(unregistered.count) of \(candidates.count) classes have no registry entry (cannot be saved, dropped on load): \(unregistered)")
    }

    // MARK: 12 DISTMATRIX-CAPACITY

    @Test func distanceMatrixCapacity() throws
    {
        guard let harness = GraphExecutionTestHarness(renderWidth: 16, renderHeight: 16) else { return emit("DISTMATRIX-CAPACITY", "BLOCKED", "no Metal device") }
        let graph = Graph(context: harness.context)
        let matrix = StreamDistanceMatrixNode(context: harness.context, strategy: PortType.Float)
        graph.addNode(matrix)
        let capacity = 1000
        let arguments = try #require(harness.context.device.makeBuffer(length: DrawArguments.recordLength, options: .storageModeShared))
        memset(arguments.contents(), 0, DrawArguments.recordLength)
        arguments.contents().storeBytes(of: UInt32(3), as: UInt32.self)
        let values = try Float.publishStream(ContiguousArray((0 ..< capacity).map(Float.init)), allocator: harness.context.gpuAllocator).attribute
        try streamPort(matrix, "inputStream", Float.self).value =
            try GPUStream(attribute: values, count: .gpu(try DrawArguments(buffer: arguments, offset: 0), capacity: capacity))
        let distances = readback(matrix.outputDistances, as: Float.self, type: .Float, in: graph, harness)
        let errors = try run(graph, harness)
        guard let output = matrix.outputDistances.value else
        {
            return emit("DISTMATRIX-CAPACITY", "BLOCKED", "no distances published; statuses \(matrix.deriveStatuses()) errors \(errors)")
        }
        let livePairBytes = 3 * 4
        emit("DISTMATRIX-CAPACITY", output.attribute.buffer.length > livePairBytes * 4 ? "REPRODUCED" : "NOT_REPRODUCED",
             "GPU count 3 of capacity \(capacity): distances buffer \(output.attribute.buffer.length) bytes (x3 buffers; 3 live pairs need \(livePairBytes)), output count \(output.count), read back \(String(describing: distances().map { Array($0) })) statuses \(matrix.deriveStatuses()) errors \(errors)")
    }
}
