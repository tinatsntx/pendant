import Foundation

/// Small files the ledger and activity log persist to. The app uses `Assistant Library`.
public protocol UsageStorage: Sendable {
    func load(_ name: String) throws -> Data?
    func save(_ data: Data, name: String) throws
}

public final class InMemoryUsageStorage: UsageStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    public init() {}
    public func load(_ name: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return files[name] }
    public func save(_ data: Data, name: String) throws { lock.lock(); defer { lock.unlock() }; files[name] = data }
}

/// Monthly spending per provider, with worst-case reservations for requests still running (§4.6).
///
/// Before a request starts, `reserve` adds its worst-case cost to the provider's open reservations
/// in one step of this actor, after checking that settled spending plus every open reservation plus
/// this one fits the budget. Two requests started together therefore cannot both spend the last
/// dollar. When the response reports usage, `settle` replaces the reservation with the actual cost.
/// A request that fails or is cancelled is `release`d, keeping any usage the provider reported.
///
/// Reservations are written to disk before the request may start: a reservation that cannot be
/// saved refuses the request (fail closed). If Keeper stops while one is open, the next launch counts
/// it as spent at its worst case, since the provider may have charged for it. When a settle or
/// release cannot be saved, the change is kept in memory and `hasUnsavedChanges` is set; every later
/// write retries it, and the next reservation is refused until it succeeds. The file on disk then
/// still holds the reservation at its worst case, so no spending is lost.
///
/// Settling or releasing is keyed by the reservation's id and happens once: a second call for the
/// same reservation changes nothing and returns zero.
public actor UsageLedger {
    public struct Reservation: Sendable, Equatable {
        public let id: UUID
        public let provider: String
        public let month: String
        /// The most this request can cost. Zero for free models.
        public let worstCaseUSD: Double
        public let price: ModelPrice?
    }

    struct OpenEntry: Codable, Equatable {
        var id: UUID
        var provider: String
        var month: String
        var amount: Double
    }

    struct File: Codable {
        var schema: Int
        /// Settled spending: month ("2026-12") → provider → US dollars.
        var settled: [String: [String: Double]]
        var open: [OpenEntry]
    }

    public static let fileName = "usage-ledger.json"
    static let schema = 1

    private let storage: any UsageStorage
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private var file: File
    /// Set when the ledger file could not be read. Paid requests are refused until it can be read,
    /// since spending already made could not be counted. `retrySave` and every paid reservation try
    /// the file again, so a passing read failure clears without a relaunch.
    public private(set) var loadProblem: String?
    /// Set when a change could not be written. Cleared by the next successful write.
    public private(set) var hasUnsavedChanges = false

    static let unreadable = "The usage ledger could not be read, so paid models are paused until the file is fixed or removed."

    public init(storage: any UsageStorage, calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }) {
        self.storage = storage
        self.calendar = calendar
        self.now = now
        switch Self.load(storage) {
        case .some(let loaded):
            file = loaded
            loadProblem = nil
            do {
                try storage.save(Self.encode(loaded), name: Self.fileName)
            } catch {
                // The file still holds the open entries, which the next launch counts the same way.
                hasUnsavedChanges = true
                AILog.notice(.ledger, "ledger not saved")
            }
        case .none:
            file = File(schema: Self.schema, settled: [:], open: [])
            loadProblem = Self.unreadable
        }
    }

    /// The file on disk, with reservations an earlier run left open counted as spent at their worst
    /// case. A missing file is an empty ledger. Nil when the file cannot be read or decoded.
    private static func load(_ storage: any UsageStorage) -> File? {
        var file = File(schema: Self.schema, settled: [:], open: [])
        do {
            if let data = try storage.load(Self.fileName) {
                // Checked before decoding (`SafeJSON`): a damaged file pauses paid models, never a crash.
                let decoded = try SafeJSON.decode(File.self, from: data)
                guard decoded.schema == Self.schema else { throw CocoaError(.fileReadCorruptFile) }
                file = decoded
            }
        } catch {
            AILog.notice(.ledger, "ledger unreadable")
            return nil
        }
        for entry in file.open {
            file.settled[entry.month, default: [:]][entry.provider, default: 0] += entry.amount
        }
        file.open = []
        return file
    }

    /// After a failed read, tries the file again. When it can be read now, its spending replaces the
    /// empty ledger kept meanwhile (which allowed no paid request, so it holds no paid spending) and
    /// is written back. True when the ledger is readable and saved.
    private func recoverFromLoadProblem() -> Bool {
        guard loadProblem != nil else { return true }
        guard var loaded = Self.load(storage) else { return false }
        // Keep anything recorded in memory meanwhile; nothing paid can be, but nothing is dropped.
        for (month, providers) in file.settled {
            for (provider, amount) in providers { loaded.settled[month, default: [:]][provider, default: 0] += amount }
        }
        loaded.open = file.open
        file = loaded
        loadProblem = nil
        AILog.notice(.ledger, "ledger readable again")
        return persist()
    }

    public func monthKey(_ date: Date? = nil) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date ?? now())
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    /// Settled spending plus open reservations this month.
    public func spending(provider: String) -> Double {
        let month = monthKey()
        let open = file.open.filter { $0.provider == provider && $0.month == month }.reduce(0) { $0 + $1.amount }
        return (file.settled[month]?[provider] ?? 0) + open
    }

    /// Spending this month for every provider, for `RoutingState.monthlySpendUSD`.
    public func monthlySpend() -> [String: Double] {
        let month = monthKey()
        var totals = file.settled[month] ?? [:]
        for entry in file.open where entry.month == month { totals[entry.provider, default: 0] += entry.amount }
        return totals
    }

    public var openReservationCount: Int { file.open.count }

    /// The worst-case cost of a request: every input token the request could hold and its full
    /// output cap, at the highest rates of any tier that could apply. The real input may be smaller
    /// than the ceiling and land in a lower tier, so each rate is the highest of the base rate and
    /// every tier the ceiling reaches. (Config loading also refuses tiers that get cheaper.)
    public static func worstCase(price: ModelPrice, inputTokens: Int, maxOutputTokens: Int) -> Double {
        var inputRate = price.input, outputRate = price.output
        for tier in price.tiers ?? [] where inputTokens > tier.aboveInputTokens {
            inputRate = max(inputRate, tier.input)
            outputRate = max(outputRate, tier.output)
        }
        return (Double(inputTokens) * inputRate + Double(maxOutputTokens) * outputRate) / 1_000_000
    }

    /// Reserves a request's worst-case cost, or throws `overBudget`, or `blocked(.priceUnknown)` for an
    /// off-phone model with no price, or `blocked(.ledgerNotSaved)` when the reservation could not be
    /// written. `budget` nil means no cap; `overridden` is the owner's explicit override for this month.
    public func reserve(provider: String, locality: Locality, price: ModelPrice?, budget: Double?, overridden: Bool,
                        inputTokens: Int, maxOutputTokens: Int) throws -> Reservation {
        let month = monthKey()
        guard locality.leavesPhone else {
            return Reservation(id: UUID(), provider: provider, month: month, worstCaseUSD: 0, price: nil)
        }
        guard let price else { throw ModelError.blocked(.priceUnknown) }
        if price.isFree {
            return Reservation(id: UUID(), provider: provider, month: month, worstCaseUSD: 0, price: price)
        }
        // A ledger that could not be read is tried again here, so recovery needs no relaunch.
        guard recoverFromLoadProblem() else { throw ModelError.overBudget }
        let worst = Self.worstCase(price: price, inputTokens: max(0, inputTokens), maxOutputTokens: max(0, maxOutputTokens))
        if let budget, !overridden, spending(provider: provider) + worst > budget {
            AILog.notice(.ledger, "reservation refused", .count(file.open.count))
            throw ModelError.overBudget
        }
        let reservation = Reservation(id: UUID(), provider: provider, month: month, worstCaseUSD: worst, price: price)
        file.open.append(OpenEntry(id: reservation.id, provider: provider, month: month, amount: worst))
        guard persist() else {
            // Unsaved, the reservation would be lost if Keeper stopped mid-request: refuse it.
            file.open.removeAll { $0.id == reservation.id }
            AILog.notice(.ledger, "reservation not saved")
            throw ModelError.blocked(.ledgerNotSaved)
        }
        return reservation
    }

    /// Writes any change an earlier write failed to save, and reads the file again if it could not be
    /// read before. True when the ledger is readable and nothing is left unsaved.
    @discardableResult
    public func retrySave() -> Bool {
        if loadProblem != nil { return recoverFromLoadProblem() }
        return hasUnsavedChanges ? persist() : true
    }

    /// Replaces the reservation with the reported usage. With no usage reported, the worst case is
    /// kept as spent, since the real cost cannot be known. Returns the amount recorded, or zero when
    /// this reservation was already settled or released.
    @discardableResult
    public func settle(_ reservation: Reservation, usage: TokenUsage?) -> Double {
        let cost = usage.flatMap { usage in reservation.price.map { $0.estimatedCost(usage) } } ?? reservation.worstCaseUSD
        return close(reservation, charging: cost)
    }

    /// Ends a reservation for a request that failed or was cancelled, keeping any usage the provider
    /// reported. It always closes the open entry. Returns the amount recorded, or zero when this
    /// reservation was already settled or released.
    @discardableResult
    public func release(_ reservation: Reservation, reportedUsage: TokenUsage?) -> Double {
        let cost = reportedUsage.flatMap { usage in reservation.price.map { $0.estimatedCost(usage) } } ?? 0
        return close(reservation, charging: cost)
    }

    private func close(_ reservation: Reservation, charging cost: Double) -> Double {
        // Free and on-device requests never had an open entry and cost nothing. A reservation already
        // settled or released has none either: the second transition is a no-op.
        guard let index = file.open.firstIndex(where: { $0.id == reservation.id }) else { return 0 }
        file.open.remove(at: index)
        if cost > 0 { file.settled[reservation.month, default: [:]][reservation.provider, default: 0] += cost }
        // On failure the change stays in memory and is retried by the next write; the file still
        // counts this reservation at its worst case.
        persist()
        return cost
    }

    @discardableResult
    private func persist() -> Bool {
        guard loadProblem == nil else { return false }
        do {
            try storage.save(Self.encode(file), name: Self.fileName)
            hasUnsavedChanges = false
            return true
        } catch {
            hasUnsavedChanges = true
            AILog.notice(.ledger, "ledger not saved")
            return false
        }
    }

    /// Throws when the ledger cannot be encoded, such as for an amount JSON cannot hold; that is a
    /// failed write like any other, never an empty file reported as saved.
    private static func encode(_ file: File) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(file)
    }

    /// An upper bound on a request's input tokens: every UTF-8 byte of its text, plus overhead per
    /// message. A token is at least one byte in the tokenizers these providers use, so the real
    /// count is lower; the reservation is a ceiling, not an estimate of the bill.
    public static func inputTokenCeiling(_ request: ModelRequest) -> Int {
        var bytes = request.system?.utf8.count ?? 0
        for message in request.messages {
            bytes += 16
            for part in message.parts {
                switch part {
                case .text(let text): bytes += text.utf8.count
                case .toolCall(let id, let name, let arguments): bytes += id.utf8.count + name.utf8.count + arguments.utf8.count
                case .toolResult(let id, let content): bytes += id.utf8.count + content.utf8.count
                }
            }
        }
        if case .json(let schema?) = request.output, let data = try? JSONEncoder().encode(schema) { bytes += data.count }
        for tool in request.tools {
            bytes += tool.name.utf8.count + tool.description.utf8.count + ((try? JSONEncoder().encode(tool.inputSchema))?.count ?? 0)
        }
        return bytes + 1_024
    }
}
