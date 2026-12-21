import Testing
@testable import Tachikoma

struct StreamObjectTests {
    /// Test struct for structured output
    struct TestPerson: Codable, Equatable {
        let name: String
        let age: Int
        let email: String?
    }

    @Test
    func `Partial object parsing completes a missing brace but never invents a required age`() {
        let person = attemptPartialParse(TestPerson.self, from: #"{"name":"Alice","age":30"#)
        #expect(person == TestPerson(name: "Alice", age: 30, email: nil))
        #expect(attemptPartialParse(TestPerson.self, from: #"{"name":"Bob","age":"#) == nil)
    }

    @Test
    func `ObjectStreamDelta types and structure`() {
        // Test the ObjectStreamDelta structure
        let startDelta = ObjectStreamDelta<TestPerson>(type: .start)
        #expect(startDelta.type == .start)
        #expect(startDelta.object == nil)

        let partialDelta = ObjectStreamDelta<TestPerson>(
            type: .partial,
            object: TestPerson(name: "Charlie", age: 25, email: nil),
            rawText: "{\"name\":\"Charlie\",\"age\":25}",
        )
        #expect(partialDelta.type == .partial)
        #expect(partialDelta.object?.name == "Charlie")
        #expect(partialDelta.rawText == "{\"name\":\"Charlie\",\"age\":25}")

        let completeDelta = ObjectStreamDelta<TestPerson>(
            type: .complete,
            object: TestPerson(name: "David", age: 30, email: "david@example.com"),
        )
        #expect(completeDelta.type == .complete)
        #expect(completeDelta.object?.email == "david@example.com")

        let doneDelta = ObjectStreamDelta<TestPerson>(type: .done)
        #expect(doneDelta.type == .done)

        let errorDelta = ObjectStreamDelta<TestPerson>(
            type: .error,
            error: TachikomaError.invalidInput("Test error"),
        )
        #expect(errorDelta.type == .error)
        #expect(errorDelta.error != nil)
    }

    @Test
    func `StreamObjectResult structure`() {
        // Test StreamObjectResult initialization
        let testStream = AsyncThrowingStream<ObjectStreamDelta<TestPerson>, Error> { continuation in
            Task {
                continuation.yield(ObjectStreamDelta(type: .start))
                continuation.yield(ObjectStreamDelta(
                    type: .partial,
                    object: TestPerson(name: "Eve", age: 28, email: nil),
                ))
                continuation.yield(ObjectStreamDelta(type: .done))
                continuation.finish()
            }
        }

        let result = StreamObjectResult(
            objectStream: testStream,
            model: .openai(.gpt55),
            settings: .default,
            schema: TestPerson.self,
        )

        #expect(result.model == .openai(.gpt55))
        #expect(result.schema == TestPerson.self)
    }

    @Test
    func `StreamObjectResult AsyncSequence iteration`() async throws {
        let testStream = AsyncThrowingStream<ObjectStreamDelta<TestPerson>, Error> { continuation in
            Task {
                continuation.yield(ObjectStreamDelta(type: .start))
                continuation.yield(ObjectStreamDelta(
                    type: .partial,
                    object: TestPerson(name: "Frank", age: 35, email: "frank@test.com"),
                ))
                continuation.yield(ObjectStreamDelta(
                    type: .complete,
                    object: TestPerson(name: "Frank", age: 35, email: "frank@test.com"),
                ))
                continuation.yield(ObjectStreamDelta(type: .done))
                continuation.finish()
            }
        }

        let result = StreamObjectResult(
            objectStream: testStream,
            model: .anthropic(.opus4),
            settings: .default,
            schema: TestPerson.self,
        )

        // Test AsyncSequence conformance
        var deltaCount = 0
        for try await delta in result {
            deltaCount += 1
            if case .complete = delta.type, let object = delta.object {
                #expect(object.name == "Frank")
                #expect(object.age == 35)
            }
        }
        #expect(deltaCount == 4) // start, partial, complete, done
    }

    @Test
    func `partialObjects filter method`() async throws {
        let testStream = AsyncThrowingStream<ObjectStreamDelta<TestPerson>, Error> { continuation in
            Task {
                continuation.yield(ObjectStreamDelta(type: .start))
                for i in 1...3 {
                    continuation.yield(ObjectStreamDelta(
                        type: .partial,
                        object: TestPerson(name: "Person \(i)", age: 20 + i, email: nil),
                    ))
                }
                continuation.yield(ObjectStreamDelta(
                    type: .complete,
                    object: TestPerson(name: "Final", age: 30, email: "final@test.com"),
                ))
                continuation.yield(ObjectStreamDelta(type: .done))
                continuation.finish()
            }
        }

        let result = StreamObjectResult(
            objectStream: testStream,
            model: .openai(.gpt55),
            settings: .default,
            schema: TestPerson.self,
        )

        var partialObjects: [TestPerson] = []
        for try await obj in result.partialObjects() {
            partialObjects.append(obj)
        }

        #expect(partialObjects.count == 3)
        #expect(partialObjects[0].name == "Person 1")
        #expect(partialObjects[1].name == "Person 2")
        #expect(partialObjects[2].name == "Person 3")
    }

    @Test
    func `finalObject method`() async throws {
        let testStream = AsyncThrowingStream<ObjectStreamDelta<TestPerson>, Error> { continuation in
            Task {
                continuation.yield(ObjectStreamDelta(type: .start))
                continuation.yield(ObjectStreamDelta(
                    type: .partial,
                    object: TestPerson(name: "Partial", age: 25, email: nil),
                ))
                continuation.yield(ObjectStreamDelta(
                    type: .complete,
                    object: TestPerson(name: "Complete", age: 40, email: "complete@test.com"),
                ))
                continuation.yield(ObjectStreamDelta(type: .done))
                continuation.finish()
            }
        }

        let result = StreamObjectResult(
            objectStream: testStream,
            model: .openai(.gpt55),
            settings: .default,
            schema: TestPerson.self,
        )

        let finalObject = try await result.finalObject()
        #expect(finalObject.name == "Complete")
        #expect(finalObject.age == 40)
        #expect(finalObject.email == "complete@test.com")
    }

    @Test
    func `finalObject throws when no complete object`() async {
        let testStream = AsyncThrowingStream<ObjectStreamDelta<TestPerson>, Error> { continuation in
            Task {
                continuation.yield(ObjectStreamDelta(type: .start))
                continuation.yield(ObjectStreamDelta(
                    type: .partial,
                    object: TestPerson(name: "Partial", age: 25, email: nil),
                ))
                // No complete object
                continuation.yield(ObjectStreamDelta(type: .done))
                continuation.finish()
            }
        }

        let result = StreamObjectResult(
            objectStream: testStream,
            model: .openai(.gpt55),
            settings: .default,
            schema: TestPerson.self,
        )

        await #expect(throws: TachikomaError.self) {
            _ = try await result.finalObject()
        }
    }
}
