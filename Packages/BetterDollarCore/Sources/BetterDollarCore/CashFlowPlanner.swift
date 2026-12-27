import Foundation
import SwiftData

/// Builds the cash flow forecast from the store: checking balances, paychecks and bills found in
/// checking history, card payments, and the budget's due dates. Budget lines without a date never move checking.
@MainActor public enum CashFlowPlanner {
    /// A credit card as cash flow sees it.
    public struct Card: Identifiable, Sendable {
        public var id: UUID
        public var name: String
        public var balanceCents: Int
        /// The due day that was set; 0 when it wasn't.
        public var dueDay: Int
        public var mode: CardPaymentMode
        /// When and how much checking has paid it before.
        public var habit: CardHabit?
        /// What paying the statement would send on the next due date, once the day is known.
        public var statementCents: Int?
        /// The budget item its payments pay for, chosen or matched by name.
        public var coversSeriesID: UUID?
        /// Budget items whose spending has mostly been charged to this card, so it's counted on the card.
        public var chargedItemNames: [String] = []
        /// Budget items nothing has been charged to yet, counted here because most everyday items are charged to this card.
        public var assumedItemNames: [String] = []
        public var estimatedMinimumCents: Int
        /// Its payments in the forecast.
        public var payments: [CashFlowEvent]

        /// No day was set, so it's paid on the day it usually is.
        public var usesUsualDay: Bool { dueDay == 0 && habit != nil && mode != .elsewhere }
    }

    /// A budget income line the forecast doesn't see.
    public struct MissingIncome: Sendable, Hashable {
        public var name: String
        public var cents: Int
    }

    /// A paycheck or bill the budget plans that the forecast hasn't put on a date: nothing found in history matches it
    /// and nobody has added it. Offered for the person to check and add; never added on its own.
    public struct Proposal: Sendable, Hashable, Identifiable {
        /// Where the date comes from.
        public enum Basis: Sendable, Hashable {
            /// The last time it came in or was paid.
            case lastSeen(Date)
            /// The due day set on the budget item.
            case dueDay(Int)
            /// Nothing to go on: paydays spread across the month for the person to correct.
            case guess
        }

        public var id: UUID { seriesID }
        /// The budget item it comes from.
        public var seriesID: UUID
        public var name: String
        public var isIncome: Bool
        public var amountCents: Int
        public var cadence: Cadence
        public var nextDate: Date
        public var basis: Basis
        /// Its amount is what the budget plans, and keeps following the plan after it's added.
        public var followsBudget: Bool
    }

    /// Everything the cash flow screens show.
    public struct Snapshot: Sendable {
        public var forecast: CashFlowForecast
        /// Paychecks and bills found in history, including ignored ones.
        public var patterns: [RecurringPattern]
        /// Detected ones nobody has looked at yet.
        public var unreviewedCount: Int
        public var checkingNames: [String]
        /// No checking account is connected, so the starting balance was entered by hand.
        public var usesManualBalance: Bool
        public var balanceAsOf: Date?
        public var cards: [Card]
        public var savingsCents: Int
        /// Income the budget plans that no paycheck in the forecast matches, so it isn't counted.
        public var missingIncome: [MissingIncome] = []
        /// Paychecks and bills the budget plans that could be added to the forecast.
        public var proposals: [Proposal] = []
        /// Budget items with a due day, which already count as bills on that day.
        public var datedBudgetItems: [String] = []

        public var hasPaydays: Bool { forecast.events.contains { $0.kind == .payday } }
        /// Cards with a balance the forecast can't place: no day set and none found in history.
        public var cardsWithoutDueDay: [Card] { cards.filter { $0.dueDay == 0 && $0.habit == nil && $0.mode != .elsewhere && $0.balanceCents > 0 } }
        /// Cards with a balance placed on the day they're usually paid, until someone confirms it.
        public var cardsOnUsualDay: [Card] { cards.filter { $0.usesUsualDay && $0.balanceCents > 0 } }
    }

    /// Plaid categories that move money rather than spend it.
    static let movementCategories: Set<String> = ["TRANSFER_IN", "TRANSFER_OUT", "LOAN_PAYMENTS"]

    /// Checking accounts the forecast follows.
    public static func checkingAccounts(_ accounts: [BankAccount]) -> [BankAccount] {
        let visible = accounts.filter { !$0.isHidden && $0.type == "depository" }
        let checking = visible.filter { $0.subtype == "checking" }
        return checking.isEmpty ? visible.filter { !["savings", "money market", "cd"].contains($0.subtype) } : checking
    }

    public static func snapshot(in context: ModelContext, today: Date = Date(), horizonDays: Int = 60, cushionCents: Int = 0,
                                manualBalanceCents: Int = 0, calendar: Calendar = .current) -> Snapshot {
        let today = calendar.startOfDay(for: today)
        let end = calendar.date(byAdding: .day, value: max(1, horizonDays) - 1, to: today) ?? today
        let accounts = ((try? context.fetch(FetchDescriptor<BankAccount>())) ?? []).filter { !$0.isHidden }
        let checking = checkingAccounts(accounts)
        let checkingIDs = Set(checking.map(\.persistentModelID))
        let cards = accounts.filter { $0.type == "credit" }
        let cardIDs = Set(cards.map(\.persistentModelID))
        let savings = accounts.filter { $0.type == "depository" && !checkingIDs.contains($0.persistentModelID) }
        func balance(_ account: BankAccount) -> Int { account.availableBalanceCents ?? account.currentBalanceCents ?? 0 }

        // History: checking (or, with nothing connected, transactions without an account) and cards.
        let since = calendar.date(byAdding: .day, value: -RecurringDetector.lookbackDays, to: today) ?? today
        let deleted = TransactionStatus.deleted.rawValue
        let transactions = (try? context.fetch(FetchDescriptor<LedgerTransaction>(predicate: #Predicate { $0.date >= since && $0.statusRaw != deleted }))) ?? []
        func entry(_ transaction: LedgerTransaction) -> CashFlowHistoryEntry {
            CashFlowHistoryEntry(date: transaction.date, amountCents: transaction.amountCents, isIncome: transaction.isIncome,
                                 merchant: transaction.merchant, category: transaction.bankCategory,
                                 seriesIDs: (transaction.allocations ?? []).compactMap { $0.item?.seriesID })
        }
        var cash = transactions.filter { transaction in
            transaction.account.map { checkingIDs.contains($0.persistentModelID) } ?? checking.isEmpty
        }.map(entry)
        var historyByCard: [PersistentIdentifier: [CashFlowHistoryEntry]] = [:]
        for transaction in transactions {
            guard let account = transaction.account, cardIDs.contains(account.persistentModelID) else { continue }
            historyByCard[account.persistentModelID, default: []].append(entry(transaction))
        }
        let cardHistory = historyByCard.values.flatMap { $0 }
        RecurringDetector.markCardPayments(&cash, cardHistory: cardHistory, calendar: calendar)
        var patterns = RecurringDetector.detect(cash, today: today, calendar: calendar)

        // Paychecks and bills: detected ones as the person left them, plus ones added by hand.
        let flows = (try? context.fetch(FetchDescriptor<RecurringFlow>())) ?? []
        let decisions = Dictionary(flows.filter { !$0.isManual }.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let current = MonthKey(date: today, calendar: calendar)
        // Keep these reads local to this snapshot so the next forecast picks up edits.
        let months = BudgetPlanner.allMonths(in: context)
        let plan = currentPlan(in: months, current: current)
        let expenses = (plan?.expenseGroups ?? []).flatMap(\.sortedItems)
        var planItems = expenses.filter { !$0.isFund && $0.plannedCents > 0 }
        linkByAmount(&patterns, items: &planItems, decisions: decisions)
        var schedules: [CashFlowSchedule] = []
        for pattern in patterns {
            let decision = decisions[pattern.id]
            guard decision?.isIgnored != true else { continue }
            let customAmount = decision.map { $0.amountCents > 0 } ?? false
            schedules.append(CashFlowSchedule(
                id: pattern.id, name: decision.map { $0.name.isEmpty ? pattern.name : $0.name } ?? pattern.name,
                isIncome: pattern.isIncome, amountCents: customAmount ? decision?.amountCents ?? 0 : pattern.amountCents,
                cadence: pattern.cadence, nextDate: pattern.nextDate(calendar: calendar), monthDays: pattern.monthDays,
                isEstimate: pattern.isVariable && !customAmount, coversSeriesID: covers(decision, pattern)))
        }
        let planned = plannedBySeries(in: plan)
        for flow in flows where flow.isManual && !flow.isIgnored {
            if let schedule = schedule(for: flow, planned: planned, today: today, calendar: calendar) { schedules.append(schedule) }
        }

        // Cards: paid on the day that was set, or the day checking usually pays them.
        var cardPayments: [CardPayment] = []
        var cardInfo: [Card] = []
        for card in cards {
            let history = historyByCard[card.persistentModelID] ?? []
            let habit = RecurringDetector.cardHabit(RecurringDetector.payments(to: history, from: cash), today: today, calendar: calendar)
            let owed = max(0, card.currentBalanceCents ?? 0)
            let mode = card.paymentMode
            let dueDay = card.paymentDueDay > 0 ? card.paymentDueDay : habit?.day ?? 0
            let statement = dueDay > 0 ? CardPayment.statementRemaining(owedCents: owed, cardHistory: history, dueDay: dueDay,
                                                                         closeDay: card.statementCloseDay, today: today, calendar: calendar) : nil
            let fixed = card.paymentFixedCents
            let minimum = CardPayment.estimatedMinimum(owedCents: owed)
            let chosen = card.paymentCoversSeriesID.map { $0 == RecurringFlow.notInBudget ? nil : $0 }
            cardInfo.append(Card(id: card.uuid, name: card.displayName, balanceCents: owed, dueDay: card.paymentDueDay, mode: mode,
                                 habit: habit, statementCents: statement, coversSeriesID: chosen ?? nil, estimatedMinimumCents: minimum, payments: []))
            guard mode != .elsewhere, dueDay > 0 else { continue }
            let plan: CardPayment.Plan = switch mode {
            case .balance: .balance
            case .minimum: .monthly(fixed > 0 ? fixed : minimum)
            case .usual: habit.map { .monthly($0.monthlyCents) } ?? .statement(remainingCents: statement ?? owed)
            case .fixed where fixed > 0: .exactly(fixed)
            default: .statement(remainingCents: statement ?? owed)
            }
            let guessesAmount = mode == .minimum && fixed == 0
            let note: String? = switch (guessesAmount, card.paymentDueDay == 0) {
            case (true, true): "Estimated minimum, on your usual payment day"
            case (true, false): "Estimated minimum"
            case (false, true): "On your usual payment day"
            case (false, false): nil
            }
            cardPayments.append(CardPayment(id: "card:\(card.uuid)", name: card.displayName, dueDay: dueDay, owedCents: owed, plan: plan,
                                            splitsWithPay: card.paymentSplitsWithPay, isEstimate: guessesAmount || card.paymentDueDay == 0,
                                            note: note, closeDay: card.statementCloseDay))
        }

        // A card nobody linked pays for the one budget item named like a card payment, if there's just one of each.
        let paid = Set(cardPayments.map(\.id))
        let unlinked = cardInfo.indices.filter { index in
            paid.contains("card:\(cardInfo[index].id)") && cards[index].paymentCoversSeriesID == nil
        }
        let named = planItems.filter { $0.name.lowercased().contains("card") }
        if unlinked.count == 1, named.count == 1, let index = unlinked.first {
            cardInfo[index].coversSeriesID = named[0].seriesID
        }

        // Spending is counted on a card, not from checking day by day, for the budget groups chosen for it, for
        // items mostly charged to it before and, when most everyday items are charged to it, for items nothing has
        // been charged to yet. A card paid from another account takes that spending out of the forecast; one without
        // a payment day leaves it in checking.
        let covered = Set(schedules.compactMap(\.coversSeriesID) + cardInfo.filter { paid.contains("card:\($0.id)") }.compactMap(\.coversSeriesID))
        var spentOn: [String: String] = [:]
        let counted = cards.filter { paid.contains("card:\($0.uuid)") || $0.paymentMode == .elsewhere }
        for card in counted {
            for name in card.cardGroupNames where spentOn[name] == nil { spentOn[name] = "card:\(card.uuid)" }
        }
        let poolOfCard = Dictionary(cards.map { ($0.persistentModelID, "card:\($0.uuid)") }, uniquingKeysWith: { first, _ in first })
        let countedIDs = Set(counted.map(\.persistentModelID))
        var chargedTo: [UUID: [PersistentIdentifier: Int]] = [:]
        for transaction in transactions where !transaction.isIncome {
            guard let account = transaction.account else { continue }
            for allocation in transaction.allocations ?? [] {
                guard let seriesID = allocation.item?.seriesID else { continue }
                chargedTo[seriesID, default: [:]][account.persistentModelID, default: 0] += allocation.amountCents
            }
        }
        let homes = chargedTo.compactMapValues { accounts in accounts.max { $0.value < $1.value }?.key }
        var itemCards = homes.compactMapValues { countedIDs.contains($0) ? poolOfCard[$0] : nil }
        let everydayItems = expenses.filter { !$0.isFund && $0.dueDay == 0 && !covered.contains($0.seriesID) }
        let homeCounts = Dictionary(grouping: everydayItems.compactMap { homes[$0.seriesID] }) { $0 }.mapValues(\.count)
        var assumed: Set<UUID> = []
        if let top = homeCounts.max(by: { $0.value < $1.value }), top.value * 2 > homeCounts.values.reduce(0, +),
           countedIDs.contains(top.key), let pool = poolOfCard[top.key] {
            for item in everydayItems where homes[item.seriesID] == nil {
                itemCards[item.seriesID] = pool
                assumed.insert(item.seriesID)
            }
        }
        let groupCards = Set(spentOn.values).union(itemCards.values)
        let planNames = Dictionary(expenses.map { ($0.seriesID, $0.name) }, uniquingKeysWith: { first, _ in first })
        for index in cardInfo.indices {
            let mine = itemCards.filter { $0.value == "card:\(cardInfo[index].id)" }
            cardInfo[index].chargedItemNames = mine.keys.filter { !assumed.contains($0) }.compactMap { planNames[$0] }.sorted()
            cardInfo[index].assumedItemNames = mine.keys.filter { assumed.contains($0) }.compactMap { planNames[$0] }.sorted()
        }

        // Card spending this month that hasn't been assigned yet still uses up the budget counted on that card.
        let billMerchants = Set(patterns.filter { !$0.isIncome }.map { merchantKey(of: $0.id) })
        func unassigned(_ entries: [CashFlowHistoryEntry]) -> Int {
            entries.filter { entry in
                !entry.isIncome && !entry.isCardPayment && entry.seriesIDs.isEmpty && current.contains(entry.date, calendar: calendar)
                    && !movementCategories.contains(entry.category ?? "")
                    && !billMerchants.contains(Ledger.normalizedMerchant(RecurringDetector.displayName(entry.merchant)))
            }.reduce(0) { $0 + $1.amountCents }
        }
        var unassignedCents: [String: Int] = [:]
        for (id, history) in historyByCard {
            guard let pool = poolOfCard[id], groupCards.contains(pool) else { continue }
            unassignedCents[pool, default: 0] += unassigned(history)
        }

        let (bills, spending) = budget(in: months, today: today, end: end, current: current, covered: covered, spentOn: spentOn,
                                       itemCards: itemCards, unassignedCents: unassignedCents, calendar: calendar)
        for index in cardPayments.indices {
            cardPayments[index].spending = spending[cardPayments[index].id] ?? []
        }
        let inputs = CashFlowInputs(today: today, horizonDays: horizonDays,
                                    startingCents: checking.isEmpty ? manualBalanceCents : checking.reduce(0) { $0 + balance($1) },
                                    cushionCents: cushionCents, schedules: schedules, cards: cardPayments, budgetBills: bills,
                                    savingsCents: savings.reduce(0) { $0 + max(0, balance($1)) })
        let forecast = CashFlowForecast.make(inputs, calendar: calendar)
        let paychecks = schedules.filter(\.isIncome)
        let unseenIncome = (plan?.sortedGroups ?? []).filter(\.isIncome).flatMap(\.sortedItems).filter { item in
            item.plannedCents > 0 && !paychecks.contains { paycheck in
                paycheck.coversSeriesID == item.seriesID
                    || abs(paycheck.amountCents - item.plannedCents) * 100 <= item.plannedCents
                    || !significantWords(paycheck.name).isDisjoint(with: significantWords(item.name))
            }
        }
        let missingIncome = unseenIncome.map { MissingIncome(name: $0.name, cents: $0.plannedCents) }
        // Lines someone already added and then turned off aren't offered again.
        let claimed = Set(flows.filter(\.isManual).compactMap(\.coversSeriesID))
        let undatedBills = (plan?.expenseGroups ?? []).flatMap { group in
            group.sortedItems.filter { item in
                !item.isFund && item.plannedCents > 0 && item.dueDay == 0 && !covered.contains(item.seriesID)
                    && spentOn[group.name] == nil && itemCards[item.seriesID] == nil
            }
        }
        let proposals = proposals(income: unseenIncome.filter { !claimed.contains($0.seriesID) },
                                  bills: undatedBills.filter { !claimed.contains($0.seriesID) },
                                  cash: cash, today: today, calendar: calendar)
        let datedBudgetItems = expenses
            .filter { !$0.isFund && $0.plannedCents > 0 && $0.dueDay > 0 && !covered.contains($0.seriesID) }.map(\.name)
        for index in cardInfo.indices {
            cardInfo[index].payments = forecast.events.filter { $0.id.hasPrefix("card:\(cardInfo[index].id)") }
        }
        return Snapshot(
            forecast: forecast,
            patterns: patterns,
            unreviewedCount: patterns.filter { decisions[$0.id] == nil }.count,
            checkingNames: checking.map(\.displayName),
            usesManualBalance: checking.isEmpty,
            balanceAsOf: checking.compactMap { $0.link?.lastSyncedAt }.min(),
            cards: cardInfo,
            savingsCents: inputs.savingsCents,
            missingIncome: missingIncome,
            proposals: proposals,
            datedBudgetItems: datedBudgetItems)
    }

    /// Budget lines as paychecks and bills. A paycheck gets its date from the last time it was received, else the line's
    /// due day, else a guess. An expense line is a bill only on evidence: checking paid most of it in a single payment
    /// in every month it was paid, which sets it apart from spending that comes in many small charges.
    static func proposals(income: [BudgetItem], bills: [BudgetItem], cash: [CashFlowHistoryEntry], today: Date,
                          calendar: Calendar) -> [Proposal] {
        func days(_ entries: [CashFlowHistoryEntry]) -> [Date] {
            Array(Set(entries.map { calendar.startOfDay(for: $0.date) })).sorted()
        }
        func monthly(after last: Date) -> Date {
            let earliest = calendar.date(byAdding: .day, value: 20, to: last) ?? last
            return CashFlowSchedule.first(onOrAfter: earliest, monthDays: [calendar.component(.day, from: last)], calendar: calendar)
        }
        var result: [Proposal] = []
        let unknown = income.filter { item in item.dueDay == 0 && !cash.contains { $0.isIncome && $0.seriesIDs.contains(item.seriesID) } }
        for item in income {
            let received = cash.filter { $0.isIncome && $0.seriesIDs.contains(item.seriesID) }.sorted { $0.date < $1.date }
            let seen = days(received)
            var proposal = Proposal(seriesID: item.seriesID, name: item.name, isIncome: true, amountCents: item.plannedCents,
                                    cadence: .monthly, nextDate: today, basis: .guess, followsBudget: true)
            if seen.count >= 3, let (cadence, monthDays) = RecurringDetector.classify(seen, calendar: calendar), cadence != .monthly {
                // Paid more than once a month: each paycheck is its own amount, not the month's plan.
                let pattern = RecurringPattern(id: "", name: item.name, isIncome: true, cadence: cadence, amountCents: 0,
                                               isVariable: false, dates: seen, monthDays: monthDays)
                proposal.cadence = cadence
                proposal.nextDate = pattern.nextDate(calendar: calendar)
                proposal.amountCents = RecurringDetector.middle(Array(received.map(\.amountCents).suffix(3)), roundingUp: false)
                proposal.basis = .lastSeen(seen[seen.count - 1])
                proposal.followsBudget = false
            } else if let last = seen.last {
                proposal.nextDate = monthly(after: last)
                proposal.basis = .lastSeen(last)
            } else if item.dueDay > 0 {
                proposal.nextDate = CashFlowSchedule.first(onOrAfter: today, monthDays: [item.dueDay], calendar: calendar)
                proposal.basis = .dueDay(item.dueDay)
            } else {
                // One payday on the 1st, two on the 1st and 16th, and so on.
                let index = unknown.firstIndex { $0.seriesID == item.seriesID } ?? 0
                proposal.nextDate = CashFlowSchedule.first(onOrAfter: today, monthDays: [1 + index * 30 / max(1, unknown.count)], calendar: calendar)
            }
            result.append(proposal)
        }
        for item in bills {
            let paid = cash.filter { !$0.isIncome && !$0.isCardPayment && $0.seriesIDs.contains(item.seriesID) }.sorted { $0.date < $1.date }
            guard let last = paid.last, last.amountCents * 10 >= item.plannedCents * 8 else { continue }
            let perMonth = Dictionary(grouping: paid) { MonthKey(date: $0.date, calendar: calendar) }
            guard perMonth.values.allSatisfy({ $0.count == 1 }) else { continue }
            let day = calendar.startOfDay(for: last.date)
            result.append(Proposal(seriesID: item.seriesID, name: item.name, isIncome: false, amountCents: item.plannedCents,
                                   cadence: .monthly, nextDate: monthly(after: day), basis: .lastSeen(day), followsBudget: true))
        }
        return result
    }

    /// Adds proposals to the forecast as paychecks and bills, linked to their budget lines. The person chooses which.
    @discardableResult public static func add(_ proposals: [Proposal], in context: ModelContext) -> [RecurringFlow] {
        let existing = Set(((try? context.fetch(FetchDescriptor<RecurringFlow>())) ?? []).filter(\.isManual).compactMap(\.coversSeriesID))
        var added: [RecurringFlow] = []
        for proposal in proposals where !existing.contains(proposal.seriesID) {
            let flow = RecurringFlow(name: proposal.name, isIncome: proposal.isIncome)
            // Zero follows what the budget plans for the line.
            flow.amountCents = proposal.followsBudget ? 0 : proposal.amountCents
            flow.cadence = proposal.cadence
            flow.nextDate = proposal.nextDate
            flow.coversSeriesID = proposal.seriesID
            context.insert(flow)
            added.append(flow)
        }
        try? context.save()
        return added
    }

    /// What this month's plan (or the latest before it) plans for each budget line, income included.
    public static func plannedBySeries(in context: ModelContext, current: MonthKey = .current()) -> [UUID: Int] {
        plannedBySeries(in: currentPlan(in: context, current: current))
    }

    private static func plannedBySeries(in plan: BudgetMonth?) -> [UUID: Int] {
        let items = plan?.allItems ?? []
        return Dictionary(items.map { ($0.seriesID, $0.plannedCents) }, uniquingKeysWith: { first, _ in first })
    }

    /// Budget items with due days become dated bills. Lines without one leave checking on no particular day, so the
    /// forecast leaves them out, unless they're spent on a card: groups in `spentOn` and items in `itemCards` build up
    /// on that card, keyed by its payment's ID, and leave checking with its payment.
    /// Months without a plan borrow the latest earlier one. Funds stay in checking until spent, so they're left out.
    static func budget(in months: [BudgetMonth], today: Date, end: Date, current: MonthKey, covered: Set<UUID>, spentOn: [String: String] = [:],
                       itemCards: [UUID: String] = [:], unassignedCents: [String: Int], calendar: Calendar) -> ([BudgetBill], [String: [EverydaySpending]]) {
        var bills: [BudgetBill] = []
        var spending: [String: [EverydaySpending]] = [:]
        var key = current
        let last = MonthKey(date: end, calendar: calendar)
        while key <= last {
            defer { key = key.next }
            let exact = months.first { $0.key == key.id }
            guard let plan = exact ?? months.last(where: { $0.monthKey < key }) else { continue }
            let isThisMonth = key == current && exact != nil
            let start = key == current ? today : key.firstDay(calendar: calendar)
            var pools: [String: Int] = [:]
            var plannedPools: [String: Int] = [:]
            for group in plan.expenseGroups {
                for item in group.sortedItems where !item.isFund && !covered.contains(item.seriesID) {
                    let pool = spentOn[group.name] ?? itemCards[item.seriesID] ?? ""
                    if item.dueDay == 0 { plannedPools[pool, default: 0] += item.plannedCents }
                    let left = isThisMonth ? max(0, item.plannedCents - BudgetMath.activity(of: item)) : item.plannedCents
                    guard left > 0 else { continue }
                    if item.dueDay > 0 {
                        let date = key.day(item.dueDay, calendar: calendar)
                        guard date >= today else { continue }
                        if pool.isEmpty {
                            bills.append(BudgetBill(seriesID: item.seriesID, name: item.name, date: date, amountCents: left, isEstimate: exact == nil))
                        } else {
                            // Charged to the card on its day.
                            spending[pool, default: []].append(EverydaySpending(start: date, end: date, amountCents: left))
                        }
                    } else {
                        pools[pool, default: 0] += left
                    }
                }
            }
            for pool in pools.keys where !pool.isEmpty {
                var amount = pools[pool] ?? 0
                if key == current {
                    // What's left this month, but never faster than the plan's usual pace: budget left over on
                    // the last few days is more likely saved than spent all at once.
                    let daysInMonth = calendar.range(of: .day, in: .month, for: today)?.count ?? 30
                    let daysLeft = (calendar.dateComponents([.day], from: today, to: key.lastDay(calendar: calendar)).day ?? 0) + 1
                    amount = min(max(0, amount - (unassignedCents[pool] ?? 0)), (plannedPools[pool] ?? 0) * daysLeft / daysInMonth)
                }
                spending[pool, default: []].append(EverydaySpending(start: start, end: key.lastDay(calendar: calendar), amountCents: amount))
            }
        }
        return (bills, spending)
    }

    /// This month's plan, or the latest one before it.
    public static func currentPlan(in context: ModelContext, current: MonthKey = .current()) -> BudgetMonth? {
        currentPlan(in: BudgetPlanner.allMonths(in: context), current: current)
    }

    private static func currentPlan(in months: [BudgetMonth], current: MonthKey) -> BudgetMonth? {
        months.last { $0.monthKey <= current } ?? months.first
    }

    public static func currentPlanItems(in context: ModelContext, current: MonthKey = .current()) -> [BudgetItem] {
        (currentPlan(in: context, current: current)?.expenseGroups ?? []).flatMap(\.sortedItems)
    }

    /// A bill nobody has linked pays for a budget item: first one planned at exactly its amount, or at exactly what one
    /// company's payments add up to (a loan and its escrow); then one named in the bill's name ("Water" in "County
    /// Department of Water"); then the closest within 10% of its amount. Each item is matched once and leaves `items`.
    static func linkByAmount(_ patterns: inout [RecurringPattern], items: inout [BudgetItem], decisions: [String: RecurringFlow]) {
        let linked = Set(patterns.compactMap { covers(decisions[$0.id], $0) })
        items.removeAll { linked.contains($0.seriesID) }
        func amount(_ pattern: RecurringPattern) -> Int {
            decisions[pattern.id].flatMap { $0.amountCents > 0 ? $0.amountCents : nil } ?? pattern.amountCents
        }
        func take(where matches: (BudgetItem) -> Bool, onlyOne: Bool = false) -> UUID? {
            let found = items.indices.filter { matches(items[$0]) }
            guard let index = found.first, !onlyOne || found.count == 1 else { return nil }
            return items.remove(at: index).seriesID
        }
        var open: [Int] {
            patterns.indices.filter { !patterns[$0].isIncome && covers(decisions[patterns[$0].id], patterns[$0]) == nil
                && decisions[patterns[$0].id]?.coversSeriesID == nil }
        }
        for index in open {
            patterns[index].seriesID = take { $0.plannedCents == amount(patterns[index]) }
        }
        let byCompany = Dictionary(grouping: open) { merchantKey(of: patterns[$0].id) }
        for indices in byCompany.values where indices.count > 1 {
            let total = indices.reduce(0) { $0 + amount(patterns[$1]) }
            guard let seriesID = take(where: { $0.plannedCents == total }) else { continue }
            for index in indices { patterns[index].seriesID = seriesID }
        }
        for index in open {
            let words = significantWords(patterns[index].name)
            patterns[index].seriesID = take(where: { !significantWords($0.name).isDisjoint(with: words) }, onlyOne: true)
        }
        for index in open {
            let cents = amount(patterns[index])
            let close = items.filter { abs($0.plannedCents - cents) * 10 <= cents }.map { abs($0.plannedCents - cents) }.sorted()
            guard let nearest = close.first, close.dropFirst().first != nearest else { continue }
            patterns[index].seriesID = take(where: { abs($0.plannedCents - cents) == nearest })
        }
    }

    /// Words that say what a bill or budget item is, without the ones every bill shares.
    static func significantWords(_ name: String) -> Set<String> {
        let common: Set<String> = ["payment", "payments", "bill", "bills", "bank", "card", "credit", "loan", "loans", "monthly",
                                   "service", "services", "company", "department", "county", "city",
                                   "paycheck", "income", "salary", "direct", "deposit", "payroll"]
        return Set(name.lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count >= 4 && !common.contains($0) })
    }

    /// An added paycheck or bill without an amount of its own uses what the budget plans for the line it's linked to.
    static func schedule(for flow: RecurringFlow, planned: [UUID: Int] = [:], today: Date, calendar: Calendar) -> CashFlowSchedule? {
        let amount = flow.amountCents > 0 ? flow.amountCents : flow.coversSeriesID.flatMap { planned[$0] } ?? 0
        guard let next = flow.nextDate, amount > 0 else { return nil }
        let day = calendar.component(.day, from: next)
        let monthDays: [Int] = switch flow.cadence {
        case .monthly: [day]
        case .semimonthly: [day, day > 15 ? day - 15 : day + 15].sorted()
        case .once, .weekly, .biweekly: []
        }
        // An added bill keeps going after its first date passes; a one-time one is over once it's past the grace days.
        var date = calendar.startOfDay(for: next)
        let cutoff = calendar.date(byAdding: .day, value: -CashFlowForecast.graceDays, to: today) ?? today
        while date < cutoff {
            date = CashFlowSchedule.following(date, cadence: flow.cadence, monthDays: monthDays, calendar: calendar)
        }
        guard date != .distantFuture else { return nil }
        return CashFlowSchedule(id: "manual:\(flow.uuid)", name: flow.name.isEmpty ? (flow.isIncome ? "Paycheck" : "Bill") : flow.name,
                                isIncome: flow.isIncome, amountCents: amount, cadence: flow.cadence, nextDate: date,
                                monthDays: monthDays, coversSeriesID: flow.coversSeriesID)
    }

    /// The budget item a detected bill pays: the person's choice, else the item its charges were assigned to.
    public static func covers(_ decision: RecurringFlow?, _ pattern: RecurringPattern) -> UUID? {
        guard let chosen = decision?.coversSeriesID else { return pattern.seriesID }
        return chosen == RecurringFlow.notInBudget ? nil : chosen
    }

    /// "out:harbor home loans#2" → "harbor home loans"
    static func merchantKey(of patternID: String) -> String {
        let withoutDirection = patternID.split(separator: ":", maxSplits: 1).last.map(String.init) ?? patternID
        return withoutDirection.split(separator: "#").first.map(String.init) ?? withoutDirection
    }

    // MARK: Choices

    /// The saved choice for a detected paycheck or bill, created the first time it's needed.
    public static func decision(for pattern: RecurringPattern, in context: ModelContext) -> RecurringFlow {
        let key = pattern.id
        if let existing = try? context.fetch(FetchDescriptor<RecurringFlow>(predicate: #Predicate { $0.key == key })).first {
            return existing
        }
        let flow = RecurringFlow(key: key, isIncome: pattern.isIncome)
        flow.cadence = pattern.cadence
        context.insert(flow)
        return flow
    }

    /// Records that the person has seen every detected paycheck and bill, keeping earlier choices.
    public static func markReviewed(_ patterns: [RecurringPattern], in context: ModelContext) {
        for pattern in patterns { _ = decision(for: pattern, in: context) }
        try? context.save()
    }
}
