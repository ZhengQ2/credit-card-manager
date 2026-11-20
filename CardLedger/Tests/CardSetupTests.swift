import XCTest
@testable import CardLedger

final class CardSetupTests: XCTestCase {
    func testCatalogDecodesAuditedCoverageByMarket() {
        XCTAssertEqual(Catalog.exactProduct("capone-quicksilver")?.plaidSupport, .oauth)
        XCTAssertEqual(Catalog.exactProduct("capone-ca-platinum")?.plaidSupport, .limited)
        XCTAssertEqual(Catalog.exactProduct("amex-cobalt-ca")?.plaidSupport, .credential)
        XCTAssertNil(Catalog.exactProduct("custom-us")?.plaidSupport)

        let unsupported = Catalog.products.filter(\.suggestsStatementImport)
        XCTAssertEqual(Set(unsupported.map(\.id)), [
            "apple-card", "home-trust-preferred", "mbna-rewards-we", "mbna-true-line", "mbna-rewards-plat",
        ])
        XCTAssertEqual(Catalog.products.filter { $0.plaidSupport == .limited }.count, 18)
        XCTAssertTrue(Catalog.products.filter { $0.issuer != "Other" }.allSatisfy { $0.plaidSupport != nil })
    }

    @MainActor
    func testWatchlistNotesPersistAndEstimatesDoNotChangeWallet() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Store(databaseDirectory: directory)
        let wallet = store.rewards.cards
        let count = store.fiveTwentyFourCount

        XCTAssertThrowsError(try store.saveWatchlistEntry(productID: "custom-ca", note: "Generic"))
        try store.saveWatchlistEntry(productID: "amex-cobalt-ca", note: "Compare groceries")
        try store.saveWatchlistEntry(productID: "amex-cobalt-ca", note: " Compare groceries and dining ")
        XCTAssertEqual(store.rewards.cards, wallet)
        XCTAssertEqual(store.fiveTwentyFourCount, count)
        let reopened = Store(databaseDirectory: directory)
        XCTAssertEqual(reopened.watchlist, [WatchlistEntry(productID: "amex-cobalt-ca", note: "Compare groceries and dining")])
        XCTAssertTrue(try XCTUnwrap(reopened.repo).loadCards().isEmpty)

        let quotes = reopened.watchlistRewards.rank(category: .groceries, currency: .cad,
                                                   amount: Money(10_000, .cad), usage: [:], today: reopened.today)
        XCTAssertEqual(quotes.count, 1)
        XCTAssertEqual(quotes.first?.product.id, "amex-cobalt-ca")
        XCTAssertEqual(quotes.first?.multiplier, 5)
        XCTAssertFalse(reopened.cards.contains { $0.id == quotes.first?.card.id })

        try reopened.removeWatchlistEntry(productID: "amex-cobalt-ca")
        XCTAssertTrue(Store(databaseDirectory: directory).watchlist.isEmpty)
    }

    @MainActor
    func testManualStatementCreditPersistsAndReducesEffectiveFee() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Store(databaseDirectory: directory)
        store.addManualCard(nickname: "Test card", productID: "amex-platinum-us", mask: nil,
                            openedOn: Day.addMonths(-2, to: store.today), renewal: nil)
        let card = try XCTUnwrap(store.cards.first)
        XCTAssertEqual(card.connection, .manual)
        let period = try XCTUnwrap(store.benefits.periods.first {
            $0.card.id == card.id && $0.rule.id == "plat-entertainment" && $0.isCurrent(today: store.today)
        })
        XCTAssertTrue(period.canLogStatementCredit)
        let fee = store.effectiveFee(card)
        XCTAssertFalse(store.logUsage(periodID: period.id, amount: Money(1_200, .cad), usedOn: store.today, note: ""))
        XCTAssertFalse(store.logUsage(periodID: period.id, amount: Money(1_200, .usd), usedOn: Day.add(1, to: store.today), note: ""))
        XCTAssertFalse(store.logUsage(periodID: period.id, amount: Money(2_501, .usd), usedOn: store.today, note: ""))
        XCTAssertTrue(store.logUsage(periodID: period.id, amount: Money(1_200, .usd), usedOn: store.today, note: "Issuer statement"))
        XCTAssertEqual(store.benefits.period(period.id)?.confirmed, Money(1_200, .usd))
        XCTAssertEqual(store.effectiveFee(card), fee - Money(1_200, .usd))

        let reopened = Store(databaseDirectory: directory)
        let record = try XCTUnwrap(reopened.usage(for: period.id).first)
        XCTAssertEqual(record.usedOn, store.today)
        XCTAssertEqual(reopened.effectiveFee(card), fee - Money(1_200, .usd))
        reopened.deleteUsage(record.id)
        XCTAssertEqual(reopened.effectiveFee(card), fee)
    }

    func testMatchedIssuerCreditTakesPrecedenceOverManualLog() throws {
        let today = Day.make(2026, 11, 20)
        let start = Day.startOfMonth(today)
        let card = Card(id: "manual-card", nickname: "Test card", productID: "amex-platinum-us",
                        mask: nil, openedOn: start, renewal: nil, connection: .manual, lastSync: nil, historyStart: start)
        let initial = BenefitEngine.evaluate(cards: [card], transactions: [], decisions: [:], today: today)
        let period = try XCTUnwrap(initial.periods.first { $0.rule.id == "plat-entertainment" })
        let manual = UsageLog(id: "manual-credit", periodID: period.id, amount: Money(1_200, .usd),
                              usedOn: Day.add(2, to: start), note: "")
        let credit = Transaction(id: "issuer-credit", cardID: card.id, amount: Money(-900, .usd), posted: today,
                                 authorized: nil, merchant: "Issuer", originalDescription: "DIGITAL ENTERTAINMENT CREDIT",
                                 category: .streaming, kind: .issuerCredit, provenance: .pdf)
        let result = BenefitEngine.evaluate(cards: [card], transactions: [credit], decisions: [credit.id: .assign(periodID: period.id)],
                                            today: today, usage: [period.id: manual.amount.minor])
        XCTAssertEqual(result.period(period.id)?.confirmed, Money(900, .usd))
        XCTAssertEqual(result.period(period.id)?.canLogStatementCredit, false)
        XCTAssertEqual(BenefitEngine.creditsRedeemed(card: card, periods: result.periods, transactions: [credit],
                                                    usageLogs: [manual], since: start, today: today), Money(900, .usd))
    }

    func testOlderInAppLogKeepsItsFeeAccounting() throws {
        let start = Day.make(2026, 10, 1)
        let today = Day.make(2026, 11, 20)
        let card = Card(id: "test-card", nickname: "Test card", productID: "amex-platinum-us",
                        mask: nil, openedOn: start, renewal: nil, connection: .manual, lastSync: nil, historyStart: start)
        let result = BenefitEngine.evaluate(cards: [card], transactions: [], decisions: [:], today: today)
        let period = try XCTUnwrap(result.periods.first { $0.rule.id == "plat-uber-cash" && $0.start == start })
        let legacy = UsageLog(id: "legacy", periodID: period.id, amount: Money(500, .usd), usedOn: today, note: "")
        XCTAssertEqual(BenefitEngine.creditsRedeemed(card: card, periods: result.periods, transactions: [],
                                                    usageLogs: [legacy], since: start, today: today), Money(500, .usd))
    }

    func testDisconnectedCardAllowsManualStatementCreditsWhileActivePlaidDoesNot() throws {
        let today = Day.make(2026, 11, 20)
        let start = Day.startOfMonth(today)
        let disconnected = Card(id: "disc-card", nickname: "Old Plaid", productID: "amex-platinum-us",
                                mask: "10088", openedOn: start, renewal: nil,
                                connection: .disconnected(institution: "American Express"), lastSync: nil, historyStart: start)
        let active = Card(id: "plaid-card", nickname: "Live Plaid", productID: "amex-platinum-us",
                          mask: "20088", openedOn: start, renewal: nil,
                          connection: .plaid(institution: "American Express"), lastSync: Date(), historyStart: start)

        let result = BenefitEngine.evaluate(cards: [disconnected, active], transactions: [], decisions: [:], today: today)
        let discPeriod = try XCTUnwrap(result.periods.first { $0.card.id == disconnected.id && $0.rule.id == "plat-entertainment" })
        let livePeriod = try XCTUnwrap(result.periods.first { $0.card.id == active.id && $0.rule.id == "plat-entertainment" })
        XCTAssertTrue(discPeriod.canLogStatementCredit)
        XCTAssertFalse(livePeriod.canLogStatementCredit)
    }

    func testEvaluateUsageLogsMatchesCreditsRedeemedFilteringAndDateRangeClampsBackwardClock() throws {
        let octStart = Day.make(2026, 10, 1)
        let today = Day.make(2026, 11, 20)
        let card = Card(id: "manual-card", nickname: "Test", productID: "amex-platinum-us",
                        mask: nil, openedOn: octStart, renewal: nil, connection: .manual, lastSync: nil, historyStart: octStart)
        let base = BenefitEngine.evaluate(cards: [card], transactions: [], decisions: [:], today: today)
        let octStmt = try XCTUnwrap(base.periods.first { $0.rule.id == "plat-entertainment" && $0.start == octStart })
        let octApp = try XCTUnwrap(base.periods.first { $0.rule.id == "plat-uber-cash" && $0.start == octStart })

        let logs = [
            // Wrong currency for statement credit -> ignored.
            UsageLog(id: "wrong-ccy", periodID: octStmt.id, amount: Money(500, .cad), usedOn: Day.make(2026, 10, 10), note: ""),
            // Out-of-window date for statement credit -> ignored in both evaluate and creditsRedeemed.
            UsageLog(id: "out-of-window", periodID: octStmt.id, amount: Money(800, .usd), usedOn: today, note: ""),
            // Valid in-window statement credit -> counted.
            UsageLog(id: "valid-stmt", periodID: octStmt.id, amount: Money(600, .usd), usedOn: Day.make(2026, 10, 15), note: ""),
            // Legacy out-of-window app credit -> preserved.
            UsageLog(id: "legacy-app", periodID: octApp.id, amount: Money(500, .usd), usedOn: today, note: ""),
        ]

        let evaluated = BenefitEngine.evaluate(cards: [card], transactions: [], decisions: [:], today: today, usageLogs: logs)
        XCTAssertEqual(evaluated.period(octStmt.id)?.confirmed, Money(600, .usd))
        XCTAssertEqual(evaluated.period(octApp.id)?.confirmed, Money(500, .usd))
        XCTAssertEqual(
            BenefitEngine.creditsRedeemed(card: card, periods: evaluated.periods, transactions: [], usageLogs: logs, since: Day.make(2026, 1, 1), today: today),
            Money(1_100, .usd)
        )

        // Backward system clock before period.start must not crash ClosedRange construction.
        let backwardRange = LogUsageSheet.dateRange(for: octStmt, today: Day.add(-5, to: octStmt.start))
        XCTAssertEqual(backwardRange.lowerBound, Day.toLocal(octStmt.start))
        XCTAssertEqual(backwardRange.upperBound, Day.toLocal(octStmt.start))
    }

    func testRecommendedImportFormatsAndNewCardDraftPreservePreselectedFields() throws {
        // None of the 5 unsupported cards use Amex Canada CSV, so CSV must not be suggested for them.
        for product in Catalog.products.filter(\.suggestsStatementImport) {
            let formats = StatementFileFormat.recommended(for: product)
            XCTAssertFalse(formats.contains(.csv), "\(product.id) must not suggest unsupported CSV format")
            XCTAssertEqual(Set(formats), [.pdf, .ofx])
        }
        let cobalt = try XCTUnwrap(Catalog.exactProduct("amex-cobalt-ca"))
        XCTAssertTrue(StatementFileFormat.recommended(for: cobalt).contains(.csv))

        let homeTrust = try XCTUnwrap(Catalog.exactProduct("home-trust-preferred"))
        let parsed = ParsedPDFStatement(
            detectedIssuer: nil,
            detectedProductID: nil,
            accountMask: nil,
            currency: .usd,
            statementPeriodStart: Day.make(2026, 10, 1),
            statementPeriodEnd: Day.make(2026, 10, 31),
            statementClosingDate: Day.make(2026, 10, 31),
            paymentDueDate: nil,
            transactions: [],
            warnings: []
        )
        let customOpened = Day.make(2024, 6, 15)
        let draft = PDFImportView.resolvedNewCardDraft(
            for: parsed,
            preselectedProduct: homeTrust,
            initialNickname: "  My Home Trust  ",
            initialMask: "4321",
            initialOpenedOn: customOpened,
            today: Day.make(2026, 11, 20)
        )
        XCTAssertEqual(draft.market, .cad)
        XCTAssertEqual(draft.productID, "home-trust-preferred")
        XCTAssertEqual(draft.nickname, "My Home Trust")
        XCTAssertEqual(draft.mask, "4321")
        XCTAssertEqual(draft.openedOn, customOpened)
    }

    @MainActor
    func testProductListBankOptionsRespectExclusionsAndWatchlistDropsEmptyIDs() throws {
        let allOptions = ProductListView.bankOptions(market: nil, excludedProductIDs: [])
        let allAmexCount = try XCTUnwrap(allOptions.first(where: { $0.issuer == "American Express" })?.count)
        XCTAssertTrue(allOptions.contains(where: { $0.issuer == "Apple" && $0.count == 1 }))

        let filtered = ProductListView.bankOptions(market: nil, excludedProductIDs: ["apple-card", "amex-cobalt-ca"])
        XCTAssertFalse(filtered.contains(where: { $0.issuer == "Apple" }), "Single-card excluded bank must be omitted")
        XCTAssertEqual(filtered.first(where: { $0.issuer == "American Express" })?.count, allAmexCount - 1)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = Store(databaseDirectory: dir)
        let repo = try XCTUnwrap(store.repo)
        let raw = #"[{"productID":"","note":"corrupt"},{"productID":"   ","note":"blank"},{"productID":"amex-cobalt-ca","note":"valid"}]"#
        try repo.setSetting("card_watchlist", raw)
        store.loadWatchlist(from: repo)
        XCTAssertEqual(store.watchlist, [WatchlistEntry(productID: "amex-cobalt-ca", note: "valid")])

        let excluded = store.watchlistExcludedProductIDs
        XCTAssertTrue(excluded.contains("amex-cobalt-ca"))
        for generic in Catalog.products.filter({ $0.issuer == "Other" }) {
            XCTAssertTrue(excluded.contains(generic.id))
        }
    }
}
