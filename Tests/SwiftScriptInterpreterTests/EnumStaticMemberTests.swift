import Testing
@testable import SwiftScriptInterpreter

/// Regression coverage for issue #27: stored static properties in an
/// enum body are evaluated instead of being silently dropped.
@Suite("Stored static enum members (issue #27)")
struct EnumStaticMemberTests {
    private func eval(_ source: String) async throws -> Value {
        try await Interpreter().eval(source)
    }

    @Test(arguments: ["let", "var"])
    func storedStaticInCaselessEnum(keyword: String) async throws {
        let r = try await eval("""
            enum E { static \(keyword) x = 1, y = 2 }
            E.x + E.y
            """)
        #expect(r == .int(3))
    }

    @Test func annotationCoercesValue() async throws {
        let r = try await eval("""
            enum E { static let x: Double = 1 }
            E.x
            """)
        #expect(r == .double(1))
    }

    @Test(arguments: ["Level.high", ".high"])
    func initializerReferencesOwnCase(initializer: String) async throws {
        let r = try await eval("""
            enum Level {
                static let fallback: Level = \(initializer)
                case low, high
            }
            Level.fallback
            """)
        #expect(r == .enumValue(typeName: "Level", caseName: "high", associatedValues: []))
    }

    @Test(arguments: ["E.x", "x"])
    func initializerReferencesEarlierStatic(reference: String) async throws {
        let r = try await eval("""
            enum E {
                static let x = 1
                static let y = \(reference) + 1
            }
            E.y
            """)
        #expect(r == .int(2))
    }

    @Test func staticFuncReadsAndWritesStoredStatic() async throws {
        let r = try await eval("""
            enum Counter {
                static let step = 2
                static var total = 0
                static func bump() { total += step }
                static func set(_ n: Int) { total = n }
            }
            Counter.set(5)
            Counter.bump()
            Counter.total
            """)
        #expect(r == .int(7))
    }

    @Test func optionalWithoutInitializerIsNil() async throws {
        let r = try await eval("""
            enum E { static var cache: Int? }
            E.cache
            """)
        #expect(r == .optional(nil))
    }

    @Test func missingInitializerIsRejected() async throws {
        await #expect(throws: RuntimeError.self) {
            _ = try await eval("enum E { static var x: Int }")
        }
    }

    @Test func failingInitializerReportsItsPosition() async throws {
        let source = "enum E { static let x = missing }"
        let error = try await #require(throws: RuntimeError.self) {
            _ = try await eval(source)
        }
        guard case .unknownIdentifier(let name, let offset) = error else {
            Issue.record("expected .unknownIdentifier, got \(error)")
            return
        }
        #expect(name == "missing")
        #expect(offset == 24)
    }

    @Test func tuplePatternIsRejected() async throws {
        let error = try await #require(throws: RuntimeError.self) {
            _ = try await eval("enum E { static let (a, b) = (1, 2) }")
        }
        guard case .unsupported(let text, let offset) = error else {
            Issue.record("expected .unsupported, got \(error)")
            return
        }
        #expect(text.contains("non-identifier enum property pattern"))
        #expect(offset == 20)
    }
}
