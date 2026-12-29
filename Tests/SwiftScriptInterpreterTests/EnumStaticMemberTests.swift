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

    @Test func qualifiedWrites() async throws {
        let r = try await eval("""
            struct Point {
                var x: Int
                mutating func shift() { x += 10 }
            }
            func double(_ n: inout Int) { n *= 2 }
            enum E {
                static var n = 0
                static var ratio: Double = 0
                static var origin = Point(x: 0)
            }
            E.n = 1
            E.n += 2
            double(&E.n)
            E.ratio = 3
            E.origin.x = 4
            E.origin.x += 1
            E.origin.shift()
            (E.n, E.ratio, E.origin.x)
            """)
        #expect(r == .tuple([.int(6), .double(3), .int(15)], labels: [nil, nil, nil]))
    }

    @Test(arguments: ["E.x = 2", "E.x += 1", "E.set()", "E.f = 2"])
    func writingImmutableStaticFails(statement: String) async throws {
        await #expect(throws: RuntimeError.self) {
            _ = try await eval("""
                enum E {
                    static let x = 1
                    static func set() { x = 2 }
                    static func f() {}
                }
                \(statement)
                """)
        }
    }

    @Test func staticsShadowOuterBindings() async throws {
        let r = try await eval("""
            var x = 100
            enum E {
                static var x = 1
                static let y = x
                static func read() -> Int { x }
                static func write() { x = 5; x += 1 }
            }
            let before = E.read()
            E.write()
            (E.y, before, E.x, x)
            """)
        #expect(r == .tuple([.int(1), .int(1), .int(6), .int(100)], labels: [nil, nil, nil, nil]))
    }

    @Test func parametersAndLocalsShadowStatics() async throws {
        let r = try await eval("""
            enum E {
                static let x = 1
                static func param(_ x: Int) -> Int { x }
                static func local() -> Int { let x = 3; return x }
            }
            (E.param(2), E.local())
            """)
        #expect(r == .tuple([.int(2), .int(3)], labels: [nil, nil]))
    }

    /// Statics are visible lexically, not to whatever a static func calls.
    @Test func calledFreeFunctionKeepsItsOwnScope() async throws {
        let r = try await eval("""
            let x = 100
            func outer() -> Int { x }
            enum E {
                static let x = 1
                static func call() -> Int { outer() }
            }
            E.call()
            """)
        #expect(r == .int(100))
    }

    /// An operator used as a value means the generic one, even inside an
    /// enum that overloads it; enum operands still reach the overload.
    @Test func ownOperatorOverloadDoesNotCaptureOperatorValues() async throws {
        let r = try await eval("""
            enum Level: Int {
                case low = 1, high
                static func < (l: Level, r: Level) -> Bool { l.rawValue < r.rawValue }
                static func + (l: Level, r: Level) -> Level { .high }
                static let sum = [1, 2, 3].reduce(0, +)
                static func ranks(_ xs: [Int]) -> [Int] { xs.sorted(by: <) }
                static func sorted(_ xs: [Level]) -> [Level] { xs.sorted(by: <) }
            }
            (Level.ranks([3, 1, 2]), Level.sum, Level.sorted([Level.high, Level.low])[0].rawValue)
            """)
        #expect(r == .tuple(
            [.array([.int(1), .int(2), .int(3)]), .int(6), .int(1)],
            labels: [nil, nil, nil]
        ))
    }

    @Test(arguments: ["Int?", "Int!"])
    func optionalWithoutInitializerIsNil(type: String) async throws {
        let r = try await eval("""
            enum E { static var cache: \(type) }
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

/// Regression coverage for issue #31: reading a computed static property
/// of an enum runs its getter instead of returning it.
@Suite("Computed static enum members (issue #31)")
struct EnumComputedStaticTests {
    private func eval(_ source: String) async throws -> Value {
        try await Interpreter().eval(source)
    }

    @Test(arguments: ["{ 5 }", "{ return 5 }", "{ get { 5 } }"])
    func computedStaticReturnsValue(accessor: String) async throws {
        let r = try await eval("""
            enum E { static var y: Int \(accessor) }
            E.y
            """)
        #expect(r == .int(5))
    }

    @Test func getterReadsSiblings() async throws {
        let r = try await eval("""
            let x = 100
            enum E {
                static var all: Int { x + later + f() }
                static let x = 1
                static var later: Int { E.x + 1 }
                static func f() -> Int { 10 }
            }
            E.all
            """)
        #expect(r == .int(13))
    }

    @Test func staticFuncAndInitializerReadComputed() async throws {
        let r = try await eval("""
            let y = 100
            enum E {
                static let stored = y + 1
                static var y: Int { 5 }
                static func f() -> Int { y * 2 }
            }
            (E.stored, E.f())
            """)
        #expect(r == .tuple([.int(6), .int(10)], labels: [nil, nil]))
    }

    @Test func getterRunsOnEveryRead() async throws {
        let r = try await eval("""
            enum E {
                static var n = 1
                static var doubled: Int { n * 2 }
            }
            let before = E.doubled
            E.n = 5
            (before, E.doubled)
            """)
        #expect(r == .tuple([.int(2), .int(10)], labels: [nil, nil]))
    }

    @Test func getterCoercesToDeclaredType() async throws {
        let r = try await eval("""
            enum E { static var y: Double { 5 } }
            E.y
            """)
        #expect(r == .double(5))
    }

    @Test func getterReturnsOwnCase() async throws {
        let r = try await eval("""
            enum Level {
                case low, high
                static var fallback: Level { Level.high }
            }
            Level.fallback
            """)
        #expect(r == .enumValue(typeName: "Level", caseName: "high", associatedValues: []))
    }

    @Test func optionalBindingShorthandRunsGetter() async throws {
        let r = try await eval("""
            enum E {
                static var y: Int? { 5 }
                static func f() -> Int {
                    if let y { return y }
                    return 0
                }
            }
            E.f()
            """)
        #expect(r == .int(5))
    }

    @Test func computedClosureIsCallable() async throws {
        let r = try await eval("""
            enum E {
                static var twice: (Int) -> Int { { n in n * 2 } }
                static func f() -> Int { twice(4) }
            }
            (E.twice(3), E.f())
            """)
        #expect(r == .tuple([.int(6), .int(8)], labels: [nil, nil]))
    }

    @Test func declaredAllCasesReplacesSynthesized() async throws {
        let r = try await eval("""
            enum Level: CaseIterable {
                case low, high
                static var allCases: [Level] { [Level.high] }
            }
            Level.allCases.count
            """)
        #expect(r == .int(1))
    }

    @Test(arguments: ["E.y = 2", "E.y += 1", "E.set()"])
    func writingGetOnlyStaticFails(statement: String) async throws {
        await #expect(throws: RuntimeError.self) {
            _ = try await eval("""
                enum E {
                    static var y: Int { 5 }
                    static func set() { y = 2 }
                }
                \(statement)
                """)
        }
    }

    /// Writes through a computed static that returns a class instance land
    /// on the instance, and run the getter once each.
    @Test(arguments: [
        ("Registry.current.n = 5", 5),
        ("Registry.current.n += 5", 6),
        ("Registry.assign()", 5),
        ("Registry.add()", 6),
        ("Registry.current.point.x = 5", 5),
        ("Registry.current.point.shift()", 11),
        ("double(&Registry.current.n)", 2),
        ("Registry.current.data.append(5)", 5),
    ])
    func writesThroughReturnedInstance(statement: String, expected: Int) async throws {
        let r = try await eval("""
            import Foundation
            struct Point {
                var x = 1
                mutating func shift() { x += 10 }
            }
            class Counter {
                var n = 1
                var point = Point()
                var data = Data([1])
            }
            func double(_ n: inout Int) { n *= 2 }
            enum Registry {
                static let counter = Counter()
                static var reads = 0
                static var current: Counter { reads += 1; return counter }
                static func assign() { current.n = 5 }
                static func add() { current.n += 5 }
            }
            \(statement)
            let c = Registry.counter
            (max(c.n, c.point.x, Int(c.data[c.data.count - 1])), Registry.reads)
            """)
        #expect(r == .tuple([.int(expected), .int(1)], labels: [nil, nil]))
    }

    @Test(arguments: [
        "E.origin.x = 5", "E.origin.x += 5", "E.origin.shift()", "double(&E.origin.x)", "E.set()",
    ])
    func writingIntoReturnedStructFails(statement: String) async throws {
        await #expect(throws: RuntimeError.self) {
            _ = try await eval("""
                struct Point {
                    var x: Int
                    mutating func shift() { x += 10 }
                }
                func double(_ n: inout Int) { n *= 2 }
                enum E {
                    static var origin: Point { Point(x: 1) }
                    static func set() { origin.x = 5 }
                }
                \(statement)
                """)
        }
    }

    @Test func methodCallThroughGetterRunsItOnce() async throws {
        let r = try await eval("""
            class Box { var items = [3, 1, 2] }
            enum E {
                static let box = Box()
                static var reads = 0
                static var current: Box { reads += 1; return box }
            }
            let sorted = E.current.items.sorted()
            (sorted[0], E.reads)
            """)
        #expect(r == .tuple([.int(1), .int(1)], labels: [nil, nil]))
    }
}
