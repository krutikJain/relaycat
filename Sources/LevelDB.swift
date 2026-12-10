import Foundation

// Read-only walk over the values in a Chromium IndexedDB LevelDB folder.
// claude.ai caches the signed-in account there. Large records go to separate blob files (read by
// Scanner.scanBlobs), but newer versions of Claude keep smaller ones inline in the table (.ldb) and
// write-ahead log (.log) files, so both are read here. Every read is bounds-checked: a damaged or
// half-written file yields fewer values, never a crash.
enum LevelDB {
    // Values in one .ldb or .log file, with IndexedDB's own Snappy wrapper removed.
    static func values(in d: [UInt8], isLog: Bool) -> [[UInt8]] {
        var out: [[UInt8]] = []
        if isLog { logValues(d) { out.append(unwrap($0)) } } else { tableValues(d) { out.append(unwrap($0)) } }
        return out
    }

    // Chromium marks a compressed IndexedDB value with FF 11 02 near its start.
    static func unwrap(_ v: [UInt8]) -> [UInt8] {
        let limit = min(v.count - 3, 8)
        guard limit >= 0 else { return v }
        for i in 0...limit where v[i] == 0xFF && v[i + 1] == 0x11 && v[i + 2] == 0x02 {
            if let d = Snappy.decompress(Array(v[(i + 3)...])) { return d }
        }
        return v
    }

    // MARK: Tables (.ldb)

    static func tableValues(_ d: [UInt8], _ each: ([UInt8]) -> Void) {
        guard d.count >= 48 else { return }
        let footer = Array(d[(d.count - 48)...])
        var p = 0
        guard Snappy.varint(footer, &p) != nil, Snappy.varint(footer, &p) != nil,
              let indexOff = Snappy.varint(footer, &p), let indexSize = Snappy.varint(footer, &p),
              let index = block(d, indexOff, indexSize) else { return }
        var blocks = 0
        entries(index) { _, handle in
            // A damaged index could point at the same block over and over; a real table has far fewer.
            blocks += 1
            guard blocks <= 20_000 else { return }
            var q = 0
            guard let off = Snappy.varint(handle, &q), let size = Snappy.varint(handle, &q),
                  let b = block(d, off, size) else { return }
            entries(b) { _, v in each(v) }
        }
    }

    static func block(_ d: [UInt8], _ off: Int, _ size: Int) -> [UInt8]? {
        guard off >= 0, size >= 0, off + size < d.count else { return nil }
        let raw = Array(d[off..<(off + size)])
        switch d[off + size] {
        case 0: return raw
        case 1: return Snappy.decompress(raw)
        default: return nil
        }
    }

    static func entries(_ b: [UInt8], _ each: ([UInt8], [UInt8]) -> Void) {
        guard b.count >= 4 else { return }
        let restarts = Int(b[b.count - 4]) | Int(b[b.count - 3]) << 8 | Int(b[b.count - 2]) << 16 | Int(b[b.count - 1]) << 24
        let end = b.count - 4 - 4 * restarts
        guard restarts >= 0, end >= 0 else { return }
        var p = 0
        var key: [UInt8] = []
        while p < end {
            guard let shared = Snappy.varint(b, &p), let fresh = Snappy.varint(b, &p), let vlen = Snappy.varint(b, &p),
                  shared <= key.count, fresh >= 0, vlen >= 0, p + fresh + vlen <= end else { return }
            key = Array(key[0..<shared]) + b[p..<(p + fresh)]
            p += fresh
            each(key, Array(b[p..<(p + vlen)]))
            p += vlen
        }
    }

    // MARK: Write-ahead log (.log)

    static func logValues(_ d: [UInt8], _ each: ([UInt8]) -> Void) {
        let blockSize = 32768
        var p = 0
        var record: [UInt8] = []
        while p + 7 <= d.count {
            let room = blockSize - p % blockSize
            if room < 7 { p += room; continue }
            let len = Int(d[p + 4]) | Int(d[p + 5]) << 8
            let type = d[p + 6]
            // Type 0 is preallocated zeros: the rest of this block holds nothing.
            if type == 0 || type > 4 { p += room; record = []; continue }
            guard p + 7 + len <= d.count else { return }
            let frag = d[(p + 7)..<(p + 7 + len)]
            p += 7 + len
            switch type {
            case 1: record = Array(frag); batch(record, each); record = []   // full
            case 2: record = Array(frag)                                     // first
            case 3: record += frag                                           // middle
            default: record += frag; batch(record, each); record = []       // last
            }
        }
    }

    static func batch(_ r: [UInt8], _ each: ([UInt8]) -> Void) {
        guard r.count >= 12 else { return }
        let count = Int(r[8]) | Int(r[9]) << 8 | Int(r[10]) << 16 | Int(r[11]) << 24
        var p = 12
        for _ in 0..<min(count, 1_000_000) {
            guard p < r.count else { return }
            let kind = r[p]; p += 1
            guard let klen = Snappy.varint(r, &p), klen >= 0, p + klen <= r.count else { return }
            p += klen
            if kind == 1 {
                guard let vlen = Snappy.varint(r, &p), vlen >= 0, p + vlen <= r.count else { return }
                each(Array(r[p..<(p + vlen)]))
                p += vlen
            }
        }
    }
}
