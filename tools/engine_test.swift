import Foundation
let m = ChessMaster.shared
for (f, d, n) in [("rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1", 5, 4865609), ("r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1", 4, 4085603),
                  ("8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1", 5, 674624), ("r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1", 4, 422333), ("rnbq1k1r/pp1Pbppp/2p5/8/2B5/8/PPP1NnPP/RNBQK2R w KQ - 1 8", 4, 2103487)] {
    let x = m.perft(f, d); print(x, x == n ? "ok" : "WRONG \(n)")
}
for f in ["rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1", "r1bqkb1r/pppp1ppp/2n2n2/4p2Q/2B1P3/8/PPPP1PPP/RNB1K1NR w KQkq - 4 4"] { let t = Date(); print(m.best(f, past: [], seconds: 3) ?? "-", "depth", m.depthDone, "nodes", m.nodes, "seconds", -t.timeIntervalSinceNow) }
var win = [0, 0, 0]
for g in 0..<4 {
    let p = Position.fromFen("rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"), me: Character = g % 2 == 0 ? "w" : "b"
    var fens = [p.fen()], keys = [ChessRules.key(p)], res = 0
    for u in g < 2 ? ["d2d4", "d7d5"] : ["e2e4", "e7e5"] { var x = p.moveFromUci(u)!; p.apply(&x); fens.append(p.fen()); keys.append(ChessRules.key(p)) }
    while fens.count < 240 {
        if p.legalMoves().isEmpty { res = p.inCheck() ? (p.turn == me ? -1 : 1) : 0; break }
        if p.half >= 100 || keys.filter({ $0 == keys.last! }).count >= 3 { break }
        var x = p.turn == me ? p.moveFromUci(m.best(p.fen(), past: fens, seconds: 0.5)!)! : ChessBot.bestMove(p, level: 5, history: keys)!
        p.apply(&x); fens.append(p.fen()); keys.append(ChessRules.key(p))
    }
    win[res > 0 ? 0 : res == 0 ? 1 : 2] += 1
}
print("0.5 s per move against Grandmaster: won/draw/lost", win)
