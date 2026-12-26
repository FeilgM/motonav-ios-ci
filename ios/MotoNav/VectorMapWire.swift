import Foundation

/// 圆屏纯矢量路网协议（#MB / #P），与 Android 纯矢量版及设备端 nav_protocol.cc 逐字节一致。
///
/// 数据链路：
///   高德 AMapNaviRoute.routeCoordinates / routeSegments[].coordinates（GCJ-02）
///   -> 走廊骨架（零依赖）或 OSM Overpass 道路线（WGS84 -> GCJ-02）
///   -> 包围盒等比投影到 0..1000 北朝上 -> Douglas-Peucker 抽稀
///   -> 小端压缩载荷 -> #MB 二进制分包（每帧 <=244B，一次 BLE 写入一帧）
///   -> 随 1Hz 状态推 #P,x,y,permille 更新车位置和已走进度
final class VectorMapWire {
    static let maxRoads = 48
    static let roadPoints = 24
    static let routePoints = 96
    static let norm = 1000
    static let chunk = 234          // v1 最大载荷；v2 由 maxWrite 自适应（<=232）
    static let headerV2 = 12        // v2 头：#MB + ver(2) + seq(2) + total(2) + idx(2) + chunk(2)
    static let frameMax = 244       // 设备端 nav_ble 单条 BLE 写入硬上限（>244B 整帧丢弃）
    static let maxPackets = 32      // 与设备端 NAV_MAP_MAX_PACKETS 一致
    static let minChunk = 32
    private static let pad = 0.05
    private static let overpassURL = "https://overpass-api.de/api/interpreter"

    typealias GeoPoint = (lat: Double, lng: Double)
    typealias RoadLine = (level: Int, pts: [GeoPoint])
    typealias NormPoint = (x: Int, y: Int)

    /// 投影后的地图数据，保留投影参数用于把 GPS 位置投到同一坐标系
    struct MapData {
        let roads: [(level: Int, pts: [NormPoint])]
        let route: [NormPoint]
        let dest: NormPoint?
        let cx: Double, cy: Double, cosLat: Double, span: Double

        func project(lat: Double, lng: Double) -> NormPoint {
            let usable = Double(VectorMapWire.norm) * (1.0 - 2 * VectorMapWire.pad)
            let x = Double(VectorMapWire.norm) / 2.0 + (lng - cx) * cosLat / span * usable
            let y = Double(VectorMapWire.norm) / 2.0 - (lat - cy) / span * usable
            return (Int(min(max(x, 0), Double(VectorMapWire.norm)).rounded()),
                    Int(min(max(y, 0), Double(VectorMapWire.norm)).rounded()))
        }
    }

    // MARK: - 走廊骨架（零外部依赖）

    /// 从导航路线各路段的端点与交叉短线推导走廊骨架
    static func buildStepSkeleton(segments: [[GeoPoint]]) -> [RoadLine] {
        var roads: [RoadLine] = []
        for (i, step) in segments.enumerated() where step.count >= 2 {
            let lv = 2 - (i % 3)
            let a = step[0], b = step[step.count - 1]
            let dLat = b.lat - a.lat, dLng = b.lng - a.lng
            let ext = 0.06
            var pts: [GeoPoint] = [(a.lat - dLat * ext, a.lng - dLng * ext)]
            pts.append(contentsOf: step)
            pts.append((b.lat + dLat * ext, b.lng + dLng * ext))
            roads.append((lv, pts))

            let p = step[0], q = step[1]
            let dx = q.lng - p.lng, dy = q.lat - p.lat
            let len = hypot(dx, dy)
            if len > 1e-8 {
                let nx = -dy / len * 0.0022, ny = dx / len * 0.0022
                roads.append((0, [(p.lat - ny, p.lng - nx), (p.lat + ny, p.lng + nx)]))
            }
        }
        return roads
    }

    // MARK: - 投影与抽稀

    /// 投影包围盒只取【路线本身】（+两边各 5% 留白），周边道路按同一投影裁剪到画面内。
    /// 若把 OSM 道路也纳入包围盒，范围一大且不对称，路线会被压到屏幕一侧只剩一条。
    static func build(route: [GeoPoint], roads: [RoadLine]) -> MapData? {
        guard route.count >= 2 else { return nil }
        var minLat = Double.greatestFiniteMagnitude, maxLat = -Double.greatestFiniteMagnitude
        var minLng = Double.greatestFiniteMagnitude, maxLng = -Double.greatestFiniteMagnitude
        func include(_ p: GeoPoint) {
            if p.lat < minLat { minLat = p.lat }
            if p.lat > maxLat { maxLat = p.lat }
            if p.lng < minLng { minLng = p.lng }
            if p.lng > maxLng { maxLng = p.lng }
        }
        for p in route { include(p) }

        let cosLat = max(cos((minLat + maxLat) / 2.0 * .pi / 180.0), 0.1)
        let spanX = max((maxLng - minLng) * cosLat, 1e-6)
        let spanY = max(maxLat - minLat, 1e-6)
        let span = max(spanX, spanY)
        let cx = (minLng + maxLng) / 2.0
        let cy = (minLat + maxLat) / 2.0

        // 不做 0..1000 夹紧的原始投影（后续按正方形裁剪）
        func projectRaw(_ p: GeoPoint) -> (Double, Double) {
            let usable = Double(norm) * (1.0 - 2 * pad)
            let x = Double(norm) / 2.0 + (p.lng - cx) * cosLat / span * usable
            let y = Double(norm) / 2.0 - (p.lat - cy) / span * usable
            return (x, y)
        }
        func toNorm(_ x: Double, _ y: Double) -> NormPoint {
            (Int(min(max(x, 0), Double(norm)).rounded()),
             Int(min(max(y, 0), Double(norm)).rounded()))
        }
        func project(_ p: GeoPoint) -> NormPoint {
            let r = projectRaw(p)
            return toNorm(r.0, r.1)
        }

        let routeNorm = thinTo(simplifyDP(route.map(project), eps: 2.0), maxN: routePoints)

        // 道路：Liang–Barsky 逐段裁剪到 0..1000 正方形内，再抽稀；全在屏外的段丢弃
        var normRoads: [(level: Int, pts: [NormPoint])] = []
        for r in roads {
            if normRoads.count >= maxRoads { break }
            let raw = r.pts.map(projectRaw)
            guard raw.count >= 2 else { continue }
            var runs: [[NormPoint]] = []
            var cur: [NormPoint] = []
            func flushRun() {
                if cur.count >= 2 { runs.append(cur) }
                cur = []
            }
            for i in 0..<(raw.count - 1) {
                if let seg = clipSegment(raw[i].0, raw[i].1, raw[i + 1].0, raw[i + 1].1) {
                    let pa = toNorm(seg.0.0, seg.0.1), pb = toNorm(seg.1.0, seg.1.1)
                    if cur.isEmpty || cur.last! != pa { flushRun(); cur = [pa] }
                    if cur.last! != pb { cur.append(pb) }
                } else {
                    flushRun()
                }
            }
            flushRun()
            let lv = max(0, min(2, r.level))
            for run in runs {
                if normRoads.count >= maxRoads { break }
                let rp = thinTo(simplifyDP(run, eps: 2.0), maxN: roadPoints)
                if rp.count >= 2 { normRoads.append((lv, rp)) }
            }
        }
        return MapData(roads: normRoads, route: routeNorm, dest: routeNorm.last,
                       cx: cx, cy: cy, cosLat: cosLat, span: span)
    }

    /// Liang–Barsky 线段裁剪到 [0, norm] 正方形；全在外返回 nil
    private static func clipSegment(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double)
        -> ((Double, Double), (Double, Double))? {
        let lo = 0.0, hi = Double(norm)
        var t0 = 0.0, t1 = 1.0
        let dx = x1 - x0, dy = y1 - y0
        func edge(_ p: Double, _ q: Double) -> Bool {
            if p == 0 { return q >= 0 }
            let r = q / p
            if p < 0 {
                if r > t1 { return false }
                if r > t0 { t0 = r }
            } else {
                if r < t0 { return false }
                if r < t1 { t1 = r }
            }
            return true
        }
        guard edge(-dx, x0 - lo), edge(dx, hi - x0),
              edge(-dy, y0 - lo), edge(dy, hi - y0) else { return nil }
        return ((x0 + t0 * dx, y0 + t0 * dy), (x0 + t1 * dx, y0 + t1 * dy))
    }

    /// 迭代版 Douglas-Peucker 抽稀（输入已是 0..1000 坐标）
    private static func simplifyDP(_ pts: [NormPoint], eps: Double) -> [NormPoint] {
        if pts.count <= 2 { return pts }
        var keep = [Bool](repeating: false, count: pts.count)
        keep[0] = true; keep[pts.count - 1] = true
        var stack: [(Int, Int)] = [(0, pts.count - 1)]
        while let seg = stack.popLast() {
            let a = seg.0, b = seg.1
            if b - a < 2 { continue }
            let ax = Double(pts[a].x), ay = Double(pts[a].y)
            let bx = Double(pts[b].x), by = Double(pts[b].y)
            let dx = bx - ax, dy = by - ay
            let l2 = dx * dx + dy * dy
            var far = a + 1
            var best = -1.0
            for i in (a + 1)..<b {
                let px = Double(pts[i].x), py = Double(pts[i].y)
                let d: Double
                if l2 == 0.0 {
                    d = hypot(px - ax, py - ay)
                } else {
                    let t = max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / l2))
                    d = hypot(px - (ax + t * dx), py - (ay + t * dy))
                }
                if d > best { best = d; far = i }
            }
            if best > eps {
                keep[far] = true
                stack.append((a, far))
                stack.append((far, b))
            }
        }
        var out: [NormPoint] = []
        for i in 0..<pts.count where keep[i] { out.append(pts[i]) }
        return out
    }

    private static func thinTo(_ pts: [NormPoint], maxN: Int) -> [NormPoint] {
        if pts.count <= maxN || maxN < 2 { return pts }
        var out: [NormPoint] = []
        for i in 0..<maxN { out.append(pts[i * (pts.count - 1) / (maxN - 1)]) }
        return out
    }

    // MARK: - #MB 编码

    /// 序列化 #MB 载荷（小端），字节布局与设备端 NavProto_DecodeMapPayload 一一对应
    static func encodePayload(_ data: MapData) -> [UInt8] {
        var b: [UInt8] = []
        func u8(_ v: Int) { b.append(UInt8(truncatingIfNeeded: v)) }
        func i16(_ v: Int) {
            let s = max(-32768, min(32767, v))
            b.append(UInt8(truncatingIfNeeded: s))
            b.append(UInt8(truncatingIfNeeded: s >> 8))
        }
        u8(min(data.roads.count, maxRoads))
        u8(min(data.route.count, routePoints))
        i16(data.dest?.x ?? -1)
        i16(data.dest?.y ?? -1)
        for r in data.roads.prefix(maxRoads) {
            let p = Array(r.pts.prefix(roadPoints))
            u8(p.count); u8(r.level)
            for xy in p { i16(xy.x); i16(xy.y) }
        }
        for xy in data.route.prefix(routePoints) { i16(xy.x); i16(xy.y) }
        return b
    }

    /// 生成 #MB v2 帧列表：12B 头（含 chunk）+ ≤chunk 载荷，每帧一次 BLE 写入。
    /// chunk 随 maxWrite 自适应：iPhone ATT_MTU=185 → 单次可写约 182B → chunk=170
    /// （旧版固定 234 + 10B 头需 244，被 guard 跳过，设备永远只显示演示网格）。
    static func encodeFrames(data: MapData, seq: Int, maxWrite: Int) -> [Data] {
        // v2 头 12B + 载荷必须 <= 设备端 244B 写入上限；否则整帧会被设备静默丢弃。
        let ch = min(chunk, frameMax - headerV2, maxWrite - headerV2)
        guard ch >= minChunk else { return [] }
        var payload = encodePayload(data)
        if (payload.count + ch - 1) / ch > maxPackets {
            let routeBytes = 4 + data.route.count * 4
            let budget = maxPackets * ch - routeBytes
            var keep = data.roads.count
            while keep > 0 && (4 + keep * (2 + roadPoints * 4) + routeBytes) > budget { keep -= 1 }
            let cut = MapData(roads: Array(data.roads.prefix(keep)), route: data.route, dest: data.dest,
                              cx: data.cx, cy: data.cy, cosLat: data.cosLat, span: data.span)
            payload = encodePayload(cut)
        }
        let total = (payload.count + ch - 1) / ch
        guard total >= 1 && total <= maxPackets else { return [] }
        let s = seq & 0xFFFF
        var frames: [Data] = []
        for i in 0..<total {
            let off = i * ch
            let len = min(ch, payload.count - off)
            var f = [UInt8]()
            f.append(UInt8(ascii: "#")); f.append(UInt8(ascii: "M")); f.append(UInt8(ascii: "B"))
            f.append(2)
            f.append(UInt8(truncatingIfNeeded: s));  f.append(UInt8(truncatingIfNeeded: s >> 8))
            f.append(UInt8(truncatingIfNeeded: total)); f.append(UInt8(truncatingIfNeeded: total >> 8))
            f.append(UInt8(truncatingIfNeeded: i));  f.append(UInt8(truncatingIfNeeded: i >> 8))
            f.append(UInt8(truncatingIfNeeded: ch)); f.append(UInt8(truncatingIfNeeded: ch >> 8))
            f.append(contentsOf: payload[off..<(off + len)])
            frames.append(Data(f))
        }
        return frames
    }

    /// seq=0 清除圆屏矢量概览层
    static func clearFrame() -> Data {
        Data([UInt8(ascii: "#"), UInt8(ascii: "M"), UInt8(ascii: "B"), 1, 0, 0, 0, 0, 0, 0])
    }

    /// 按已走里程在归一化路线上取车位置和整条路线进度（每 1Hz 随状态推送）
    static func positionLine(data: MapData, remainM: Int, allLengthM: Int) -> String {
        let total = max(1, allLengthM)
        let permille = max(0, min(1000, (total - max(0, min(total, remainM))) * 1000 / total))
        let xy: NormPoint = data.route.isEmpty ? (x: 500, y: 500) : data.route[max(0, min(data.route.count - 1,
                                                                                        permille * (data.route.count - 1) / 1000))]
        return "#P,\(xy.0),\(xy.1),\(permille)"
    }

    // MARK: - OSM Overpass 可选周边路网（异步，失败静默降级到走廊骨架）

    private static var lastOsmAt: TimeInterval = 0
    private static var lastOsmCenter: GeoPoint?
    private static var osmRoads: [RoadLine] = []

    /// 异步按当前位置请求约 ±2km 的 OSM 道路线；坐标从 WGS84 转回 GCJ-02 后在主线程回调
    static func requestOsmRoads(centerLat: Double, centerLng: Double,
                                onResult: @escaping ([RoadLine]) -> Void) {
        let now = Date().timeIntervalSince1970
        if now - lastOsmAt < 300, let c = lastOsmCenter, haversineM((lat: centerLat, lng: centerLng), c) < 200 {
            if !osmRoads.isEmpty { onResult(osmRoads) }
            return
        }
        let wgs = MapGeo.gcjToWgs(centerLat, centerLng)
        let d = 0.018
        let q = String(format: "[out:json][timeout:8];way[\"highway\"~\"^(motorway|trunk|primary|secondary|tertiary|residential|unclassified|living_street)$\"](%.5f,%.5f,%.5f,%.5f);out geom;",
                       wgs.lat - d, wgs.lng - d, wgs.lat + d, wgs.lng + d)
        var req = URLRequest(url: URL(string: overpassURL)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.httpBody = Data(q.utf8)
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let elems = obj["elements"] as? [[String: Any]] else { return }
            var parsed: [RoadLine] = []
            for e in elems {
                guard let hw = e["highway"] as? String,
                      let geom = e["geometry"] as? [[String: Any]] else { continue }
                let level: Int
                switch hw {
                case "motorway", "trunk", "primary": level = 2
                case "secondary", "tertiary": level = 1
                default: level = 0
                }
                var pts: [GeoPoint] = []
                for g in geom {
                    guard let la = g["lat"] as? Double, let lo = g["lon"] as? Double else { continue }
                    let gcj = MapGeo.wgsToGcj(la, lo)
                    pts.append((gcj.lat, gcj.lng))
                }
                if pts.count >= 2 { parsed.append((level, pts)) }
            }
            guard !parsed.isEmpty else { return }
            osmRoads = parsed
            lastOsmAt = Date().timeIntervalSince1970
            lastOsmCenter = (centerLat, centerLng)
            DispatchQueue.main.async { onResult(parsed) }
        }.resume()
    }

    private static func haversineM(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let r = 6371000.0
        let dLat = (b.lat - a.lat) * .pi / 180.0
        let dLng = (b.lng - a.lng) * .pi / 180.0
        let sd = sin(dLat / 2), sl = sin(dLng / 2)
        let s = sd * sd + cos(a.lat * .pi / 180.0) * cos(b.lat * .pi / 180.0) * sl * sl
        return 2 * r * asin(min(1.0, sqrt(s)))
    }
}
