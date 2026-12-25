import Foundation

/// The strongest computer opponent: a fast search (0x88 board, moves made and taken back in place, table of known positions,
/// null move, reductions) with values that change from the middlegame to the endgame. The same algorithm as in the Android game.
/// Pieces: 1 pawn, 2 knight, 3 bishop, 4 rook, 5 queen, 6 king; black ones are negative. Square = row * 16 + file, row 0 is rank 8.
final class ChessMaster {
    static let shared = ChessMaster()

    private static let PLY = 100, MOVES = 256, TT = 1 << 19, MATE = 100_000, INF = 1_000_000
    private typealias Ints = UnsafeMutablePointer<Int32>
    private typealias Longs = UnsafeMutablePointer<UInt64>
    private static func ints(_ n: Int) -> Ints { let p = Ints.allocate(capacity: n); p.initialize(repeating: 0, count: n); return p }
    private static func longs(_ n: Int) -> Longs { let p = Longs.allocate(capacity: n); p.initialize(repeating: 0, count: n); return p }
    private static func table(_ a: [Int32]) -> Ints { let p = ints(a.count); for (i, x) in a.enumerated() { p[i] = x }; return p }

    private let b = ints(128)
    private var side: Int32 = 1
    private var castle = 0                 // 1 K, 2 Q, 4 k, 8 q
    private var ep = -1
    private var half = 0
    private var hash: UInt64 = 0
    private var kingW = 0, kingB = 0
    private let zob = longs(13 * 128), zobCastle = longs(16), zobEp = longs(128)
    private var zobSide: UInt64 = 0
    private let mask = ints(128)

    private let mv = ints(PLY * MOVES)     // from | to << 7 | promoted << 14 | kind << 17 (1 en passant, 2 castling, 3 double step)
    private let sc = ints(PLY * MOVES), cnt = ints(PLY)
    private let uCap = ints(PLY), uCastle = ints(PLY), uEp = ints(PLY), uHalf = ints(PLY), uHash = longs(PLY)
    private let killer = ints(PLY * 2), hist = ints(2 * 16384)
    private let keys = longs(1200 + PLY)
    private var keyN = 0
    private let ttKey = longs(TT), ttMove = ints(TT)
    private let ttInfo: UnsafeMutablePointer<UInt32>
    private let KN = table([-33, -31, -18, -14, 14, 18, 31, 33]), DIR = table([-17, -15, 15, 17, -16, -1, 1, 16])
    private let PH = table([0, 0, 1, 1, 2, 4, 0]), VMG = table([0, 82, 337, 365, 477, 1025, 0]), VEG = table([0, 94, 281, 297, 512, 936, 0])
    private let PASS_M = table([0, 0, 4, 10, 25, 50, 0]), PASS_E = table([0, 6, 14, 30, 55, 90, 0])
    private let pMg = table(ChessMaster.PMG), pEg = table(ChessMaster.PEG)
    private let pf = ints(20), front = ints(20)

    private(set) var nodes = 0
    private(set) var depthDone = 0
    private var deadline: UInt64 = 0
    private var stop = false
    private let busy = NSLock()

    private init() {
        ttInfo = UnsafeMutablePointer<UInt32>.allocate(capacity: ChessMaster.TT); ttInfo.initialize(repeating: 0, count: ChessMaster.TT)
        var x: UInt64 = 0x9E3779B97F4A7C15
        func next() -> UInt64 { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x }
        for i in 0..<(13 * 128) { zob[i] = next() }
        for i in 0..<16 { zobCastle[i] = next() }
        for i in 0..<128 { zobEp[i] = next(); mask[i] = 15 }
        zobSide = next()
        mask[0x70] = 13; mask[0x77] = 14; mask[0x74] = 12; mask[0x00] = 7; mask[0x07] = 11; mask[0x04] = 3
    }

    @inline(__always) private func z(_ p: Int32, _ s: Int) -> UInt64 { zob[(Int(p) + 6) * 128 + s] }

    private func load(_ fen: String) {
        let p = fen.split(separator: " ").map(String.init)
        for i in 0..<128 { b[i] = 0 }
        hash = 0
        var r = 0, f = 0
        for ch in p[0] {
            if ch == "/" { r += 1; f = 0; continue }
            if let d = ch.wholeNumberValue { f += d; continue }
            let low = Character(ch.lowercased()), t = Int32(Array("pnbrqk").firstIndex(of: low)! + 1), v = low == ch ? -t : t, s = r * 16 + f
            f += 1
            b[s] = v; hash ^= z(v, s)
            if v == 6 { kingW = s } else if v == -6 { kingB = s }
        }
        side = p.count > 1 && p[1] == "b" ? -1 : 1
        castle = 0
        if p.count > 2 { for (i, c) in "KQkq".enumerated() where p[2].contains(c) { castle |= 1 << i } }
        ep = -1
        if p.count > 3, p[3] != "-" { let a = Array(p[3].utf8); ep = (8 - (Int(a[1]) - 48)) * 16 + Int(a[0]) - 97 }
        if ep >= 0 && !epPossible(ep) { ep = -1 }
        half = p.count > 4 ? Int(p[4]) ?? 0 : 0
        hash ^= zobCastle[castle]
        if ep >= 0 { hash ^= zobEp[ep] }
        if side < 0 { hash ^= zobSide }
    }

    /// A pawn of the side to move can really take on this square (otherwise the position is the same as without it).
    private func epPossible(_ s: Int) -> Bool { let r = s + 16 * Int(side); return ((r - 1) & 0x88 == 0 && b[r - 1] == side) || ((r + 1) & 0x88 == 0 && b[r + 1] == side) }

    private func attacked(_ s: Int, _ by: Int32) -> Bool {
        let pr = s + 16 * Int(by)
        if (pr - 1) & 0x88 == 0 && b[pr - 1] == by { return true }
        if (pr + 1) & 0x88 == 0 && b[pr + 1] == by { return true }
        for i in 0..<8 { let t = s + Int(KN[i]); if t & 0x88 == 0 && b[t] == 2 * by { return true } }
        for i in 0..<8 {
            let d = Int(DIR[i])
            var t = s + d
            if t & 0x88 != 0 { continue }
            if b[t] == 6 * by { return true }
            while t & 0x88 == 0 {
                let q = b[t]
                if q != 0 { let a = q * by; if a == 5 || a == (i < 4 ? 3 : 4) { return true }; break }
                t += d
            }
        }
        return false
    }
    private func check(_ sd: Int32) -> Bool { attacked(sd > 0 ? kingW : kingB, -sd) }

    // MARK: Moves

    private func gen(_ ply: Int, _ noisy: Bool) {
        let base = ply * ChessMaster.MOVES
        var k = base
        let me = side, m = Int(side)
        @inline(__always) func put(_ from: Int, _ to: Int, _ extra: Int = 0) { mv[k] = Int32(from | to << 7 | extra); k += 1 }
        func pawnTo(_ from: Int, _ to: Int) {
            let r = to >> 4
            if r == 0 || r == 7 { put(from, to, 5 << 14); if !noisy { put(from, to, 4 << 14); put(from, to, 3 << 14); put(from, to, 2 << 14) } }
            else { put(from, to) }
        }
        for r in 0..<8 { for f in 0..<8 {
            let s = r * 16 + f, p = b[s] * me
            if p <= 0 { continue }
            switch p {
            case 1:
                let up = -16 * m, t = s + up
                if b[t] == 0 && (!noisy || (t >> 4) == (me > 0 ? 0 : 7)) {
                    pawnTo(s, t)
                    if !noisy && r == (me > 0 ? 6 : 1) && b[t + up] == 0 { put(s, t + up, 3 << 17) }
                }
                for d in [-1, 1] { let c = t + d; if c & 0x88 == 0 { if b[c] * me < 0 { pawnTo(s, c) } else if c == ep { put(s, c, 1 << 17) } } }
            case 2:
                for i in 0..<8 { let t = s + Int(KN[i]); if t & 0x88 == 0 && b[t] * me <= 0 && (!noisy || b[t] != 0) { put(s, t) } }
            case 6:
                for i in 0..<8 { let t = s + Int(DIR[i]); if t & 0x88 == 0 && b[t] * me <= 0 && (!noisy || b[t] != 0) { put(s, t) } }
                if !noisy && s == (me > 0 ? 0x74 : 0x04) {
                    let c = me > 0 ? castle & 3 : castle >> 2
                    if c != 0 && !attacked(s, -me) {
                        if c & 1 != 0 && b[s + 1] == 0 && b[s + 2] == 0 && b[s + 3] == 4 * me && !attacked(s + 1, -me) { put(s, s + 2, 2 << 17) }
                        if c & 2 != 0 && b[s - 1] == 0 && b[s - 2] == 0 && b[s - 3] == 0 && b[s - 4] == 4 * me && !attacked(s - 1, -me) { put(s, s - 2, 2 << 17) }
                    }
                }
            default:
                for i in (p == 4 ? 4 : 0)..<(p == 3 ? 4 : 8) {
                    let d = Int(DIR[i])
                    var t = s + d
                    while t & 0x88 == 0 {
                        if b[t] == 0 { if !noisy { put(s, t) } } else { if b[t] * me < 0 { put(s, t) }; break }
                        t += d
                    }
                }
            }
        } }
        cnt[ply] = Int32(k - base)
    }

    /// Makes the move; false (and nothing changed) if it leaves the own king in check.
    private func make(_ ply: Int, _ m: Int32) -> Bool {
        let from = Int(m & 127), to = Int((m >> 7) & 127), promo = (m >> 14) & 7, kind = m >> 17
        let p = b[from], me = side
        var cap = b[to]
        uCastle[ply] = Int32(castle); uEp[ply] = Int32(ep); uHalf[ply] = Int32(half); uHash[ply] = hash
        keys[keyN] = hash; keyN += 1
        if ep >= 0 { hash ^= zobEp[ep] }
        if cap != 0 { hash ^= z(cap, to) }
        if kind == 1 { let c = to + 16 * Int(me); cap = b[c]; b[c] = 0; hash ^= z(cap, c) }
        uCap[ply] = cap
        let np = promo != 0 ? promo * me : p
        b[from] = 0; b[to] = np
        hash ^= z(p, from) ^ z(np, to)
        if p == 6 { kingW = to } else if p == -6 { kingB = to }
        if kind == 2 {
            let rf = to > from ? from + 3 : from - 4, rt = to > from ? from + 1 : from - 1
            b[rt] = b[rf]; b[rf] = 0
            hash ^= z(4 * me, rf) ^ z(4 * me, rt)
        }
        let nc = castle & Int(mask[from]) & Int(mask[to])
        if nc != castle { hash ^= zobCastle[castle] ^ zobCastle[nc]; castle = nc }
        half = p == 1 || p == -1 || cap != 0 ? 0 : half + 1
        side = -me
        hash ^= zobSide
        ep = -1
        if kind == 3 { let e = from - 16 * Int(me); if epPossible(e) { ep = e; hash ^= zobEp[e] } }
        if attacked(me > 0 ? kingW : kingB, -me) { unmake(ply, m); return false }
        return true
    }

    private func unmake(_ ply: Int, _ m: Int32) {
        side = -side
        let me = side, from = Int(m & 127), to = Int((m >> 7) & 127), kind = m >> 17
        let p = (m >> 14) & 7 != 0 ? me : b[to]
        b[from] = p
        if p == 6 { kingW = from } else if p == -6 { kingB = from }
        if kind == 1 { b[to] = 0; b[to + 16 * Int(me)] = uCap[ply] } else { b[to] = uCap[ply] }
        if kind == 2 {
            let rf = to > from ? from + 3 : from - 4, rt = to > from ? from + 1 : from - 1
            b[rf] = b[rt]; b[rt] = 0
        }
        castle = Int(uCastle[ply]); ep = Int(uEp[ply]); half = Int(uHalf[ply]); hash = uHash[ply]
        keyN -= 1
    }

    // MARK: Evaluation

    private func evaluate() -> Int {
        var mg: Int32 = 0, eg: Int32 = 0, phase: Int32 = 0, bw = 0, bb = 0
        for i in 0..<20 { pf[i] = 0; front[i] = i < 10 ? 0 : 7 }
        // front: the row of the rearmost pawn on each file, white (index 1…8) and black (11…18)
        for r in 1...6 { for f in 0...7 {
            let p = b[r * 16 + f]
            if p == 1 { pf[f + 1] += 1; front[f + 1] = Int32(r) } else if p == -1 { pf[f + 11] += 1; if front[f + 11] == 7 { front[f + 11] = Int32(r) } }
        } }
        for r in 0..<8 { for f in 0..<8 {
            let s = r * 16 + f, p = b[s]
            if p == 0 { continue }
            let sg: Int32 = p > 0 ? 1 : -1, g = Int(sg), t = Int(p * sg), i = (p > 0 ? r : 7 - r) * 8 + f
            var m = VMG[t] + pMg[t * 64 + i], e = VEG[t] + pEg[t * 64 + i]
            phase += PH[t]
            let own = p > 0 ? 1 : 11, opp = 12 - own
            switch t {
            case 1:
                if pf[own + f] > 1 { m -= 6; e -= 12 }
                if pf[own + f - 1] == 0 && pf[own + f + 1] == 0 { m -= 12; e -= 12 }
                // passed: no enemy pawn in front on this file or the neighbouring ones
                var passed = true
                for q in max(0, f - 1)...min(7, f + 1) {
                    if p > 0 { let x = front[11 + q]; if x != 7 && x < r { passed = false } } else { let x = front[1 + q]; if x != 0 && x > r { passed = false } }
                }
                if passed { let a = p > 0 ? 6 - r : r - 1; m += PASS_M[a]; e += PASS_E[a]; if b[s - 16 * g] == 0 { e += Int32(a * 3) } }
            case 2:
                var c: Int32 = 0
                for j in 0..<8 { let q = s + Int(KN[j]); if q & 0x88 == 0 && b[q] * sg <= 0 { c += 1 } }
                m += (c - 4) * 4; e += (c - 4) * 4
            case 6:
                var sh: Int32 = 0  // pawns in front of the king
                for d in -1...1 {
                    let q = s - 16 * g + d
                    if q & 0x88 != 0 { continue }
                    if b[q] == sg { sh += 2 } else { let q2 = q - 16 * g; if q2 & 0x88 == 0 && b[q2] == sg { sh += 1 } }
                }
                m += (sh - 4) * 8
                for d in -1...1 where f + d >= 0 && f + d <= 7 && pf[own + f + d] == 0 { m -= pf[opp + f + d] == 0 ? 14 : 8 }
            default:
                if t == 3 { if p > 0 { bw += 1 } else { bb += 1 } }
                var c: Int32 = 0
                for j in (t == 4 ? 4 : 0)..<(t == 3 ? 4 : 8) {
                    let d = Int(DIR[j])
                    var q = s + d
                    while q & 0x88 == 0 { let x = b[q]; if x * sg > 0 { break }; c += 1; if x != 0 { break }; q += d }
                }
                if t == 3 { m += (c - 6) * 4; e += (c - 6) * 5 } else if t == 4 { m += (c - 7) * 2; e += (c - 7) * 4 } else { m += c - 13; e += (c - 13) * 2 }
                if t == 4 && pf[own + f] == 0 { m += pf[opp + f] == 0 ? 22 : 11 }
            }
            mg += sg * m; eg += sg * e
        } }
        if bw > 1 { mg += 28; eg += 48 }
        if bb > 1 { mg -= 28; eg -= 48 }
        let ph = min(24, phase)
        var s = Int((mg * ph + eg * (24 - ph)) / 24)
        s = s * (200 - min(half, 100)) / 200  // nothing happens: it goes towards a draw
        return (side > 0 ? s : -s) + 10
    }

    // MARK: Search

    private func rate(_ ply: Int, _ ttm: Int32) {
        let base = ply * ChessMaster.MOVES, h = hist + (side > 0 ? 0 : 16384)
        for i in base..<(base + Int(cnt[ply])) {
            let m = mv[i], v = Int(abs(b[Int((m >> 7) & 127)])), promo = (m >> 14) & 7
            if m == ttm { sc[i] = 1 << 30 }
            else if v != 0 || promo == 5 || m >> 17 == 1 { sc[i] = (1 << 26) + (VMG[v] + (promo == 5 ? 900 : 0)) * 16 - abs(b[Int(m & 127)]) }
            else if m == killer[ply * 2] { sc[i] = (1 << 25) + 1 }
            else if m == killer[ply * 2 + 1] { sc[i] = 1 << 25 }
            else { sc[i] = h[Int(m & 16383)] }
        }
    }

    @inline(__always) private func pick(_ base: Int, _ k: Int, _ c: Int) -> Int32 {
        var bi = base + k, i = bi + 1
        while i < base + c { if sc[i] > sc[bi] { bi = i }; i += 1 }
        let m = mv[bi], s = sc[bi]
        mv[bi] = mv[base + k]; sc[bi] = sc[base + k]; mv[base + k] = m; sc[base + k] = s
        return m
    }

    @inline(__always) private func tick() { nodes += 1; if nodes & 2047 == 0 && DispatchTime.now().uptimeNanoseconds > deadline { stop = true } }

    private func quiesce(_ alphaIn: Int, _ beta: Int, _ ply: Int) -> Int {
        typealias M = ChessMaster
        tick()
        if stop { return 0 }
        if ply >= M.PLY - 2 { return evaluate() }
        let chk = check(side)
        var alpha = alphaIn, best = -M.MATE + ply, stand = 0
        if !chk { stand = evaluate(); best = stand; if stand >= beta { return stand }; if stand > alpha { alpha = stand } }
        gen(ply, !chk); rate(ply, 0)
        let base = ply * M.MOVES, c = Int(cnt[ply])
        for k in 0..<c {
            let m = pick(base, k, c)
            if !chk {
                let to = Int((m >> 7) & 127), gain = Int(VMG[Int(abs(b[to]))]) + ((m >> 14) & 7 != 0 ? 900 : 0)
                if stand + gain + 200 < alpha { continue }
                // an expensive piece takes a cheap one that a pawn protects
                if (m >> 14) & 7 == 0 && Int(VMG[Int(abs(b[Int(m & 127)]))]) > gain + 100 {
                    let pr = to - 16 * Int(side)
                    if ((pr - 1) & 0x88 == 0 && b[pr - 1] == -side) || ((pr + 1) & 0x88 == 0 && b[pr + 1] == -side) { continue }
                }
            }
            if !make(ply, m) { continue }
            let s = -quiesce(-beta, -alpha, ply + 1)
            unmake(ply, m)
            if stop { return 0 }
            if s > best { best = s }
            if s > alpha { alpha = s }
            if alpha >= beta { break }
        }
        return best
    }

    private func search(_ depthIn: Int, _ alphaIn: Int, _ betaIn: Int, _ ply: Int, _ nullOk: Bool) -> Int {
        typealias M = ChessMaster
        let chk = check(side), depth = chk ? depthIn + 1 : depthIn
        if depth <= 0 { return quiesce(alphaIn, betaIn, ply) }
        tick()
        if stop { return 0 }
        if half >= 100 { return 0 }
        var i = keyN - 2
        let low = max(0, keyN - half)
        while i >= low { if keys[i] == hash { return 0 }; i -= 2 }
        if ply >= M.PLY - 2 { return evaluate() }
        var alpha = max(alphaIn, -M.MATE + ply)
        let beta = min(betaIn, M.MATE - ply - 1)
        if alpha >= beta { return alpha }
        let pv = beta - alpha > 1
        let slot = Int((hash ^ (hash >> 32)) & UInt64(M.TT - 1))
        var ttm: Int32 = 0
        if ttKey[slot] == hash {
            let inf = ttInfo[slot]
            ttm = ttMove[slot]
            if !pv && Int((inf >> 21) & 255) >= depth {
                var s = Int(inf & 0x1FFFFF) - (1 << 20)
                if s > M.MATE - 300 { s -= ply } else if s < -M.MATE + 300 { s += ply }
                switch inf >> 29 {
                case 1: return s
                case 2: if s >= beta { return s }
                case 3: if s <= alpha { return s }
                default: break
                }
            }
        }
        var ev = 0
        if !chk && !pv {
            ev = evaluate()
            if depth <= 3 && ev - 110 * depth >= beta && abs(beta) < M.MATE - 300 { return ev }
            if nullOk && depth >= 3 && ev >= beta && pieces(side) {
                keys[keyN] = hash; keyN += 1
                let e = ep, oh = hash, hf = half
                if ep >= 0 { hash ^= zobEp[ep] }
                hash ^= zobSide; ep = -1; side = -side; half = 0
                let s = -search(depth - 3 - depth / 4, -beta, -beta + 1, ply + 1, false)
                side = -side; ep = e; hash = oh; half = hf; keyN -= 1
                if stop { return 0 }
                if s >= beta { return s > M.MATE - 300 ? beta : s }
            }
        }
        gen(ply, false); rate(ply, ttm)
        let base = ply * M.MOVES, c = Int(cnt[ply]), a0 = alpha
        var best = -M.INF, bm: Int32 = 0, done = 0
        let h = hist + (side > 0 ? 0 : 16384)
        for k in 0..<c {
            let m = pick(base, k, c)
            let quiet = b[Int((m >> 7) & 127)] == 0 && (m >> 14) & 7 == 0 && m >> 17 != 1
            if !pv && !chk && quiet && depth <= 4 && best > -M.MATE + 300 && (done > 4 + depth * depth * 3 || (depth <= 2 && ev + 120 * depth + 60 < alpha)) { continue }
            if !make(ply, m) { continue }
            done += 1
            var s: Int
            if done == 1 { s = -search(depth - 1, -beta, -alpha, ply + 1, true) }
            else {
                var r = 0
                if depth >= 3 && done > 3 && quiet && !chk {
                    r = 1 + (done > 8 ? 1 : 0) + depth / 6
                    if pv { r -= 1 }
                    if m == killer[ply * 2] || m == killer[ply * 2 + 1] { r -= 1 }
                    r = max(0, min(r, depth - 2))
                }
                s = -search(depth - 1 - r, -alpha - 1, -alpha, ply + 1, true)
                if s > alpha && r > 0 { s = -search(depth - 1, -alpha - 1, -alpha, ply + 1, true) }
                if s > alpha && s < beta { s = -search(depth - 1, -beta, -alpha, ply + 1, true) }
            }
            unmake(ply, m)
            if stop { return 0 }
            if s > best { best = s; bm = m }
            if s > alpha { alpha = s }
            if alpha >= beta {
                if quiet {
                    if killer[ply * 2] != m { killer[ply * 2 + 1] = killer[ply * 2]; killer[ply * 2] = m }
                    let q = Int(m & 16383)
                    h[q] = min(h[q] + Int32(depth * depth), 1 << 22)
                }
                break
            }
        }
        if done == 0 { return chk ? -M.MATE + ply : 0 }
        var st = best
        if st > M.MATE - 300 { st += ply } else if st < -M.MATE + 300 { st -= ply }
        ttKey[slot] = hash; ttMove[slot] = bm
        ttInfo[slot] = UInt32(st + (1 << 20)) | UInt32(min(depth, 255)) << 21 | UInt32(best >= beta ? 2 : best <= a0 ? 3 : 1) << 29
        return best
    }

    private func pieces(_ sd: Int32) -> Bool { for r in 0..<8 { for f in 0..<8 { let a = b[r * 16 + f] * sd; if a >= 2 && a <= 5 { return true } } }; return false }

    /// The best move as "e2e4" / "e7e8q", or nil if there is none. `past`: FEN of the earlier positions of the game.
    func best(_ fen: String, past: [String], seconds: Double) -> String? {
        typealias M = ChessMaster
        busy.lock(); defer { busy.unlock() }
        keyN = 0
        for f in past.suffix(120) { load(f); keys[keyN] = hash; keyN += 1 }
        load(fen)
        if keyN > 0 && keys[keyN - 1] == hash { keyN -= 1 }
        for i in 0..<32768 { hist[i] >>= 3 }
        for i in 0..<(M.PLY * 2) { killer[i] = 0 }
        nodes = 0; stop = false; depthDone = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        deadline = t0 + UInt64(seconds * 1e9)
        gen(0, false); rate(0, 0)
        var root: [Int32] = []
        let c = Int(cnt[0])
        for k in 0..<c { let m = pick(0, k, c); if make(0, m) { unmake(0, m); root.append(m) } }
        guard !root.isEmpty else { return nil }
        if root.count > 1 {
            for d in 1...60 {
                var alpha = -M.INF, bi = 0
                for (k, m) in root.enumerated() {
                    _ = make(0, m)
                    var s = k == 0 ? -search(d - 1, -M.INF, -alpha, 1, true) : -search(d - 1, -alpha - 1, -alpha, 1, true)
                    if k > 0 && s > alpha && !stop { s = -search(d - 1, -M.INF, -alpha, 1, true) }
                    unmake(0, m)
                    if stop { break }
                    if s > alpha { alpha = s; bi = k }
                }
                // an unfinished depth still counts if it has already found something better than the old best move
                if stop && bi == 0 { break }
                root.insert(root.remove(at: bi), at: 0)
                if stop { break }
                depthDone = d
                if abs(alpha) > M.MATE - 300 && d > M.MATE - abs(alpha) || DispatchTime.now().uptimeNanoseconds - t0 > UInt64(seconds * 5e8) { break }
            }
        }
        let m = root[0], files = Array("abcdefgh")
        func name(_ s: Int) -> String { String(files[s & 7]) + "\(8 - (s >> 4))" }
        let promo = Int((m >> 14) & 7)
        return name(Int(m & 127)) + name(Int((m >> 7) & 127)) + (promo != 0 ? String(Array("pnbrqk")[promo - 1]) : "")
    }

    #if ENGINE_TEST
    func perft(_ fen: String, _ d: Int) -> Int { keyN = 0; load(fen); return count(d, 0) }
    private func count(_ d: Int, _ ply: Int) -> Int {
        if d == 0 { return 1 }
        gen(ply, false)
        var t = 0
        let base = ply * ChessMaster.MOVES
        for i in base..<(base + Int(cnt[ply])) { let m = mv[i]; if make(ply, m) { t += count(d - 1, ply + 1); unmake(ply, m) } }
        return t
    }
    #endif

    // Bonuses by square from White's side for each piece, the first number of a table is a8.
    private static let PMG: [Int32] = [Int32](repeating: 0, count: 64) + [
        0, 0, 0, 0, 0, 0, 0, 0, 98, 134, 61, 95, 68, 126, 34, -11, -6, 7, 26, 31, 65, 56, 25, -20, -14, 13, 6, 21, 23, 12, 17, -23, -27, -2, -5, 12, 17, 6, 10, -25, -26, -4, -4, -10, 3, 3, 33, -12, -35, -1, -20, -23, -15, 24, 38, -22, 0, 0, 0, 0, 0, 0, 0, 0,
        -167, -89, -34, -49, 61, -97, -15, -107, -73, -41, 72, 36, 23, 62, 7, -17, -47, 60, 37, 65, 84, 129, 73, 44, -9, 17, 19, 53, 37, 69, 18, 22, -13, 4, 16, 13, 28, 19, 21, -8, -23, -9, 12, 10, 19, 17, 25, -16, -29, -53, -12, -3, -1, 18, -14, -19, -105, -21, -58, -33, -17, -28, -19, -23,
        -29, 4, -82, -37, -25, -42, 7, -8, -26, 16, -18, -13, 30, 59, 18, -47, -16, 37, 43, 40, 35, 50, 37, -2, -4, 5, 19, 50, 37, 37, 7, -2, -6, 13, 13, 26, 34, 12, 10, 4, 0, 15, 15, 15, 14, 27, 18, 10, 4, 15, 16, 0, 7, 21, 33, 1, -33, -3, -14, -21, -13, -12, -39, -21,
        32, 42, 32, 51, 63, 9, 31, 43, 27, 32, 58, 62, 80, 67, 26, 44, -5, 19, 26, 36, 17, 45, 61, 16, -24, -11, 7, 26, 24, 35, -8, -20, -36, -26, -12, -1, 9, -7, 6, -23, -45, -25, -16, -17, 3, 0, -5, -33, -44, -16, -20, -9, -1, 11, -6, -71, -19, -13, 1, 17, 16, 7, -37, -26,
        -28, 0, 29, 12, 59, 44, 43, 45, -24, -39, -5, 1, -16, 57, 28, 54, -13, -17, 7, 8, 29, 56, 47, 57, -27, -27, -16, -16, -1, 17, -2, 1, -9, -26, -9, -10, -2, -4, 3, -3, -14, 2, -11, -2, -5, 2, 14, 5, -35, -8, 11, 2, 8, 15, -3, 1, -1, -18, -9, 10, -15, -25, -31, -50,
        -65, 23, 16, -15, -56, -34, 2, 13, 29, -1, -20, -7, -8, -4, -38, -29, -9, 24, 2, -16, -20, 6, 22, -22, -17, -20, -12, -27, -30, -25, -14, -36, -49, -1, -27, -39, -46, -44, -33, -51, -14, -14, -22, -46, -44, -30, -15, -27, 1, 7, -8, -64, -43, -16, 9, 8, -15, 36, 12, -54, 8, -28, 24, 14]
    private static let PEG: [Int32] = [Int32](repeating: 0, count: 64) + [
        0, 0, 0, 0, 0, 0, 0, 0, 178, 173, 158, 134, 147, 132, 165, 187, 94, 100, 85, 67, 56, 53, 82, 84, 32, 24, 13, 5, -2, 4, 17, 17, 13, 9, -3, -7, -7, -8, 3, -1, 4, 7, -6, 1, 0, -5, -1, -8, 13, 8, 8, 10, 13, 0, 2, -7, 0, 0, 0, 0, 0, 0, 0, 0,
        -58, -38, -13, -28, -31, -27, -63, -99, -25, -8, -25, -2, -9, -25, -24, -52, -24, -20, 10, 9, -1, -9, -19, -41, -17, 3, 22, 22, 22, 11, 8, -18, -18, -6, 16, 25, 16, 17, 4, -18, -23, -3, -1, 15, 10, -3, -20, -22, -42, -20, -10, -5, -2, -20, -23, -44, -29, -51, -23, -15, -22, -18, -50, -64,
        -14, -21, -11, -8, -7, -9, -17, -24, -8, -4, 7, -12, -3, -13, -4, -14, 2, -8, 0, -1, -2, 6, 0, 4, -3, 9, 12, 9, 14, 10, 3, 2, -6, 3, 13, 19, 7, 10, -3, -9, -12, -3, 8, 10, 13, 3, -7, -15, -14, -18, -7, -1, 4, -9, -15, -27, -23, -9, -23, -5, -9, -16, -5, -17,
        13, 10, 18, 15, 12, 12, 8, 5, 11, 13, 13, 11, -3, 3, 8, 3, 7, 7, 7, 5, 4, -3, -5, -3, 4, 3, 13, 1, 2, 1, -1, 2, 3, 5, 8, 4, -5, -6, -8, -11, -4, 0, -5, -1, -7, -12, -8, -16, -6, -6, 0, 2, -9, -9, -11, -3, -9, 2, 3, -1, -5, -13, 4, -20,
        -9, 22, 22, 27, 27, 19, 10, 20, -17, 20, 32, 41, 58, 25, 30, 0, -20, 6, 9, 49, 47, 35, 19, 9, 3, 22, 24, 45, 57, 40, 57, 36, -18, 28, 19, 47, 31, 34, 39, 23, -16, -27, 15, 6, 9, 17, 10, 5, -22, -23, -30, -16, -16, -23, -36, -32, -33, -28, -22, -43, -5, -32, -20, -41,
        -74, -35, -18, -18, -11, 15, 4, -17, -12, 17, 14, 17, 17, 38, 23, 11, 10, 17, 23, 15, 20, 45, 44, 13, -8, 22, 24, 27, 26, 33, 26, 3, -18, -4, 21, 24, 27, 23, 9, -11, -19, -3, 11, 21, 23, 16, 7, -9, -27, -11, 4, 13, 14, 4, -5, -17, -53, -34, -21, -11, -28, -14, -24, -43]
}
