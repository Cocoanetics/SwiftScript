import SwiftSyntax

extension Interpreter {
    /// Run a bridge closure, re-surfacing whatever it raises as a
    /// value a script `do`/`catch` (and `try?`) can handle — issue #12.
    ///
    /// A `RuntimeError` or raw host `Error` thrown from a
    /// `.method` / `.computed` / `.subscriptGet` / … body becomes a
    /// ``UserThrowSignal`` carrying an opaque `Error`, so a bridge that
    /// signals a recoverable failure (an element that isn't there, an
    /// I/O error worth retrying) is catchable like any other thrown
    /// value. A script throw (already a ``UserThrowSignal``) passes
    /// through unchanged.
    ///
    /// The control-flow signals pass through untouched so a
    /// `return` / `break` / `continue` / `exit` that unwinds through a
    /// bridge which invoked a script closure keeps its meaning. And,
    /// crucially, this only wraps errors that originate *inside a
    /// bridge body*: the interpreter's own diagnostics — undefined
    /// identifier, no-such-member, and the uncatchable
    /// `fatalError` / `precondition` / division-by-zero traps — are
    /// raised outside any bridge closure and so keep terminating the
    /// script, exactly as stock Swift traps.
    ///
    /// On the way out, every wrapped error is stamped with the source
    /// offset of the expression that invoked the bridge (issue #15),
    /// read from the task-local ``Interpreter/evaluationOffset`` — the
    /// bridge body itself has no idea where it was called from, but the
    /// evaluator binding is still in scope here. An error that already
    /// carries a position (a script `throw` unwinding through the
    /// bridge, a pre-positioned RuntimeError) keeps its own.
    ///
    /// Host cancellation is never boxed: see ``hostCancellation(behind:)``.
    func callingBridge<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let signal as UserThrowSignal {
            if let cancellation = Self.hostCancellation(behind: signal) { throw cancellation }
            throw signal.positioned(at: Interpreter.evaluationOffset)
        } catch let control as ReturnSignal {
            throw control
        } catch let control as BreakSignal {
            throw control
        } catch let control as ContinueSignal {
            throw control
        } catch let control as FallthroughSignal {
            throw control
        } catch let exit as ScriptExit {
            throw exit
        } catch let sentinel as any ScriptUncatchableError {
            // Host control-flow (skip, deadline, quota, …) — must reach
            // the host, so it is never boxed into a catchable value.
            throw sentinel
        } catch let runtime as RuntimeError {
            if let cancellation = Self.hostCancellation(behind: runtime) { throw cancellation }
            // Position the error itself as well as the signal, so a host
            // that digs the RuntimeError back out of the opaque payload
            // can still ask it where it happened.
            let positioned = runtime.positioned(at: Interpreter.evaluationOffset)
            throw UserThrowSignal(
                value: .opaque(typeName: "Error", value: positioned),
                offset: positioned.offset
            )
        } catch {
            if let cancellation = Self.hostCancellation(behind: error) { throw cancellation }
            throw UserThrowSignal(
                value: .opaque(typeName: "Error", value: error),
                offset: Interpreter.evaluationOffset
            )
        }
    }

    /// Run a host-registered builtin (`registerGlobal` / `registerBuiltin`
    /// closures, and bridge static methods packaged as `.builtin`
    /// Functions). Same contract as ``callingBridge(_:)`` for an
    /// arbitrary host error — it becomes a catchable `ScriptError`
    /// stamped with the invoking call's offset — but a `RuntimeError`
    /// passes through raw: the diagnostic builtins (`fatalError`,
    /// `precondition`, `assert`) signal traps that way, and traps must
    /// keep terminating the script the way stock Swift's do. (The
    /// expression dispatcher still stamps the raw `RuntimeError` with
    /// its position on the way out.) `ScriptUncatchableError`s pass
    /// through raw as well — host control flow, not script-visible —
    /// and so does host cancellation.
    func callingBuiltin<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let runtime as RuntimeError {
            throw runtime
        } catch let signal as UserThrowSignal {
            if let cancellation = Self.hostCancellation(behind: signal) { throw cancellation }
            throw signal.positioned(at: Interpreter.evaluationOffset)
        } catch let control as ReturnSignal {
            throw control
        } catch let control as BreakSignal {
            throw control
        } catch let control as ContinueSignal {
            throw control
        } catch let control as FallthroughSignal {
            throw control
        } catch let exit as ScriptExit {
            throw exit
        } catch let sentinel as any ScriptUncatchableError {
            throw sentinel
        } catch {
            if let cancellation = Self.hostCancellation(behind: error) { throw cancellation }
            throw UserThrowSignal(
                value: .opaque(typeName: "Error", value: error),
                offset: Interpreter.evaluationOffset
            )
        }
    }

    /// The `CancellationError` to raise in place of `error` when the host
    /// has cancelled the task running the script, or nil when `error` is
    /// an ordinary failure — issue #20.
    ///
    /// Cancellation is the embedder's kill switch, so like ``ScriptExit``
    /// it must not become a value script `catch` / `try?` can absorb. It
    /// arrives in three shapes: a raw `CancellationError`, one already
    /// boxed by a bridge's own `do`/`catch`, or — once the task is
    /// cancelled — whatever the interrupted API throws instead, such as
    /// URLSession's `URLError.cancelled`.
    static func hostCancellation(behind error: Error) -> CancellationError? {
        if Task.isCancelled { return CancellationError() }
        if let cancellation = error as? CancellationError { return cancellation }
        if let signal = error as? UserThrowSignal,
           case .opaque(_, let payload) = signal.value
        {
            return payload as? CancellationError
        }
        return nil
    }

    /// `throw expr` — evaluate the expression and raise it as a user
    /// error, stamped with the `throw` statement's own position so an
    /// uncaught script throw can name its line.
    func execute(throw throwStmt: ThrowStmtSyntax, in scope: Scope) async throws -> Value {
        let value = try await evaluate(throwStmt.expression, in: scope)
        throw UserThrowSignal(
            value: value,
            offset: throwStmt.positionAfterSkippingLeadingTrivia.utf8Offset
        )
    }

    /// `do { … } catch <pattern> { … } …` — run the body, dispatch any
    /// thrown user error to the first matching catch clause.
    func execute(do doStmt: DoStmtSyntax, in scope: Scope) async throws -> Value {
        do {
            return try await executeBlock(doStmt.body, in: scope)
        } catch let signal as UserThrowSignal {
            // Try each catch clause in order.
            for catchClause in doStmt.catchClauses {
                if let bindScope = try await matchCatchClause(
                    catchClause, value: signal.value, in: scope
                ) {
                    return try await executeBlock(catchClause.body, in: bindScope)
                }
            }
            // No matching catch — re-raise.
            throw signal
        }
    }

    /// Evaluate a `try`/`try?`/`try!` expression. The inner expression is
    /// evaluated; the modifier decides how thrown errors are surfaced.
    func evaluate(try tryExpr: TryExprSyntax, in scope: Scope) async throws -> Value {
        let mark = tryExpr.questionOrExclamationMark?.text
        do {
            return try await evaluate(tryExpr.expression, in: scope)
        } catch let signal as UserThrowSignal {
            switch mark {
            case "?":
                return .optional(nil)
            case "!":
                throw RuntimeError.invalid(
                    "'try!' expression unexpectedly raised an error: \(signal.value.description)"
                )
            default:
                throw signal
            }
        }
    }

    /// Try a catch clause against a thrown value. Returns a Scope with any
    /// bindings if the clause matches, nil if it doesn't.
    private func matchCatchClause(
        _ clause: CatchClauseSyntax,
        value: Value,
        in scope: Scope
    ) async throws -> Scope? {
        let items = Array(clause.catchItems)
        if items.isEmpty {
            // Default catch: implicit `error` binding to the thrown value.
            let bindScope = Scope(parent: scope)
            bindScope.bind("error", value: value, mutable: false)
            return bindScope
        }
        for item in items {
            // A catch item can have a pattern, a where-clause, or both.
            // We just match the pattern; where-clauses are evaluated in
            // the resulting bindScope.
            guard let pattern = item.pattern else {
                let bindScope = Scope(parent: scope)
                bindScope.bind("error", value: value, mutable: false)
                return bindScope
            }
            if let bindScope = try await matchCatchPattern(pattern, against: value, in: scope) {
                if let whereClause = item.whereClause {
                    let cond = try await evaluate(whereClause.condition, in: bindScope)
                    guard case .bool(let pass) = cond else {
                        throw RuntimeError.invalid(
                            "catch where: condition must be Bool, got \(typeName(cond))"
                        )
                    }
                    if !pass { continue }
                }
                return bindScope
            }
        }
        return nil
    }

    /// Catch patterns are like switch patterns but the implicit subject
    /// type is the thrown value. Full-path enum cases (`E.bad`) and
    /// payload patterns (`E.parse(let m)`) must work.
    private func matchCatchPattern(
        _ pattern: PatternSyntax,
        against value: Value,
        in scope: Scope
    ) async throws -> Scope? {
        if pattern.is(WildcardPatternSyntax.self) {
            return Scope(parent: scope)
        }
        if let exprPattern = pattern.as(ExpressionPatternSyntax.self) {
            // Enum-shaped pattern (full path or implicit member).
            if case .enumValue(_, let valueCase, let valueArgs) = value {
                if let bindScope = try await matchEnumPatternForCatch(
                    exprPattern.expression,
                    subjectCase: valueCase,
                    subjectValues: valueArgs,
                    in: scope
                ) {
                    return bindScope
                }
            }
            // Otherwise compare for equality.
            let patternValue = try await evaluate(exprPattern.expression, in: scope)
            return patternValue == value ? Scope(parent: scope) : nil
        }
        if let valueBinding = pattern.as(ValueBindingPatternSyntax.self),
           let ident = valueBinding.pattern.as(IdentifierPatternSyntax.self)
        {
            let bindScope = Scope(parent: scope)
            bindScope.bind(ident.identifier.text, value: value, mutable: false)
            return bindScope
        }
        return nil
    }

    /// Like `matchEnumPattern` for switch but accepts both implicit
    /// (`.bad`) and full-path (`E.bad`) forms.
    private func matchEnumPatternForCatch(
        _ expr: ExprSyntax,
        subjectCase: String,
        subjectValues: [Value],
        in scope: Scope
    ) async throws -> Scope? {
        // Bare or full-path: `.bad`, `E.bad`.
        if let memberAccess = expr.as(MemberAccessExprSyntax.self) {
            let patternCase = memberAccess.declName.baseName.text
            return subjectCase == patternCase ? Scope(parent: scope) : nil
        }
        // Payload form: `.bad(let m)`, `E.bad(let m)`.
        if let call = expr.as(FunctionCallExprSyntax.self),
           let memberAccess = call.calledExpression.as(MemberAccessExprSyntax.self)
        {
            let patternCase = memberAccess.declName.baseName.text
            guard subjectCase == patternCase else { return nil }
            let argList = Array(call.arguments)
            guard argList.count == subjectValues.count else { return nil }
            let bindScope = Scope(parent: scope)
            for (argSyntax, subjectValue) in zip(argList, subjectValues) {
                if let patExpr = argSyntax.expression.as(PatternExprSyntax.self) {
                    if let inner = try await matchCatchPattern(
                        patExpr.pattern, against: subjectValue, in: bindScope
                    ) {
                        inner.copyBindings(into: bindScope)
                        continue
                    }
                    return nil
                }
                let patternValue = try await evaluate(argSyntax.expression, in: scope)
                if patternValue != subjectValue { return nil }
            }
            return bindScope
        }
        return nil
    }
}
