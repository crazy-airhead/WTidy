import Testing
@testable import WTidy

// 聚焦窗口查询的「单飞」规则：查询放后台、结果回主线程；在途期间的新请求合并成一次补查
@Suite(.serialized)
@MainActor
struct SingleFlightQueryTests {
    /// 假的后台队列和主线程回跳：任务先记下，由测试决定何时执行
    private final class FakeQueues {
        var background: [() -> Void] = []
        var main: [() -> Void] = []
        var queries: [Int] = []        // 实际执行过的查询入参，按先后
    }

    private func makeQuery(_ log: FakeQueues) -> SingleFlightQuery<Int, String> {
        SingleFlightQuery<Int, String>(
            offload: { log.background.append($0) },
            onMain: { log.main.append($0) })
    }

    // 队列空了要报失败而不是 removeFirst 崩溃：崩溃会把整个测试进程带走，其它用例的结果也跟着没了
    private func runBackground(_ log: FakeQueues) {
        guard !log.background.isEmpty else { Issue.record("后台队列里没有任务可执行"); return }
        log.background.removeFirst()()
    }

    private func runMain(_ log: FakeQueues) {
        guard !log.main.isEmpty else { Issue.record("主线程队列里没有任务可执行"); return }
        log.main.removeFirst()()
    }

    /// 从发起到送达的完整一轮
    private func roundTrip(_ log: FakeQueues, query: SingleFlightQuery<Int, String>) {
        runBackground(log)
        runMain(log)
    }

    @Test func queryRunsOffThreadAndResultIsDeliveredOnMain() {
        let log = FakeQueues()
        let query = makeQuery(log)
        var delivered: [String] = []
        query.start(1, query: { log.queries.append($0); return "win-\($0)" }, isStale: { false }) { delivered.append($0) }
        #expect(delivered.isEmpty)                       // 发起时什么都没发生
        #expect(log.queries.isEmpty)                     // 查询还没执行：它在后台队列里等着
        roundTrip(log, query: query)
        #expect(log.queries == [1])
        #expect(delivered == ["win-1"])
    }

    @Test func requestsDuringFlightBecomeOneFollowUpWithTheLatestInput() {
        // 查询在途时又来了两次请求（聚焦窗口又变了）：第一次的结果是过时的，不能采用；
        // 按最后一次的入参补查一次，而不是排队查两次
        let log = FakeQueues()
        let query = makeQuery(log)
        var delivered: [(input: Int, output: String)] = []
        func start(_ input: Int) {
            query.start(input, query: { log.queries.append($0); return "win-\($0)" }, isStale: { false }) {
                delivered.append((input, $0))
            }
        }
        start(1)
        runBackground(log)                               // 第一次查完，结果还在回主线程的路上
        start(2)
        start(3)
        #expect(log.background.isEmpty)                  // 在途期间不再发起
        runMain(log)                                     // 过时的结果到达：不采用，补查（排在后台队列里）
        #expect(delivered.isEmpty)
        #expect(log.background.count == 1)
        roundTrip(log, query: query)
        #expect(log.queries == [1, 3])
        #expect(delivered.map(\.input) == [3])
        #expect(log.background.isEmpty && log.main.isEmpty)
    }

    @Test func resultOfADisposedOwnerIsDropped() {
        // 查询期间监听链被拆了（没重建）：结果不许挂到别人身上
        let log = FakeQueues()
        let query = makeQuery(log)
        var stale = false
        var delivered: [String] = []
        query.start(1, query: { _ in "win" }, isStale: { stale }) { delivered.append($0) }
        runBackground(log)
        stale = true
        runMain(log)
        #expect(delivered.isEmpty)
        #expect(log.background.isEmpty)                  // 没有更新的请求，也就不补查
    }

    @Test func followUpRunsEvenWhenTheOldChainWentStale() {
        // 查询期间链被拆了又重建，新链也发起了请求：补查的是新链的那一次
        let log = FakeQueues()
        let query = makeQuery(log)
        var stale = false
        var delivered: [String] = []
        query.start(1, query: { _ in "old" }, isStale: { stale }) { delivered.append($0) }
        runBackground(log)
        stale = true                                     // 旧链作废
        query.start(2, query: { _ in "new" }, isStale: { false }) { delivered.append($0) }
        runMain(log)
        #expect(delivered.isEmpty)
        roundTrip(log, query: query)
        #expect(delivered == ["new"])
    }

    @Test func serviceIsUsableAgainAfterEachRound() {
        let log = FakeQueues()
        let query = makeQuery(log)
        var delivered: [String] = []
        for i in 1...3 {
            query.start(i, query: { "win-\($0)" }, isStale: { false }) { delivered.append($0) }
            roundTrip(log, query: query)
        }
        #expect(delivered == ["win-1", "win-2", "win-3"])
    }
}
