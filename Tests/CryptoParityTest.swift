import Foundation

@main
struct CryptoParityTest {
    static func main() throws {
        MedusaV5.imageFilePathOverride = "Resources/player-v5-data.gz"

        // 1. Verify MetasecVm against player-v5-digests.jsonl (8 vectors covering all 5 branches)
        let digestLines = try String(contentsOfFile: "Tests/Fixtures/player-v5-digests.jsonl", encoding: .utf8)
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var branches = Set<Int>()
        for (idx, line) in digestLines.enumerated() {
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            let q = ByteUtils.unhex(obj["queryHash"] as! String)
            let m = ByteUtils.unhex(obj["bodyHash"] as! String)
            let ts = (obj["timestamp"] as! NSNumber).int64Value
            let expected = obj["digest"] as! String
            let branch = Int(Sign.passportIV(ByteUtils.cat(q, m, ByteUtils.le32(ts)), 0x20230928) & 15)
            branches.insert(branch)
            let actual = ByteUtils.hex(try MedusaV5.digestForTest(queryHash: q, bodyHash: m, timestamp: ts))
            guard actual == expected else {
                fatalError("V5 digest mismatch at line \(idx): expected \(expected), got \(actual)")
            }
        }
        guard branches == Set([2, 5, 8, 12, 14]) else {
            fatalError("Expected branches {2,5,8,12,14}, got \(branches)")
        }
        print("PASS: MetasecVm V5 digests (\(digestLines.count) vectors, branches \(branches.sorted()))")

        // 2. Verify PlayerSign.singleHeaders against tv-player-signing.json
        let tvData = try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/tv-player-signing.json"))
        let tvCases = try JSONSerialization.jsonObject(with: tvData) as! [[String: Any]]
        for (idx, row) in tvCases.enumerated() {
            let query = row["query"] as! String
            let bodyStr = row["body"] as? String
            let body = bodyStr.map { ByteUtils.utf8($0) }
            let device = row["deviceId"] as! String
            let now = (row["now"] as! NSNumber).int64Value
            let nonce = ByteUtils.unhex(row["nonce"] as! String)
            let expected = row["headers"] as! [String: String]
            let actual = try PlayerSign.singleHeaders(query: query, body: body, device: device, now: now, nonce: nonce)
            let actualLower = Dictionary(uniqueKeysWithValues: actual.map { ($0.key.lowercased(), $0.value) })
            for (k, expVal) in expected {
                let got = actualLower[k.lowercased()]
                guard got == expVal else {
                    fatalError("TV singleHeaders mismatch case \(idx) header \(k): expected \(expVal), got \(got ?? "nil")")
                }
            }
        }
        print("PASS: PlayerSign.singleHeaders (\(tvCases.count) vectors)")

        // 3. Verify PlayerSign.openHeaders against open-player-signing.json
        let openData = try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/open-player-signing.json"))
        let openCases = try JSONSerialization.jsonObject(with: openData) as! [[String: Any]]
        for (idx, row) in openCases.enumerated() {
            let query = row["query"] as! String
            let bodyStr = row["body"] as! String
            let now = (row["now"] as! NSNumber).int64Value
            let expArgus = row["argus"] as! String
            let expLadon = row["ladon"] as! String
            let actual = try PlayerSign.openHeaders(
                query: query,
                body: ByteUtils.utf8(bodyStr),
                now: now,
                salt: ByteUtils.unhex("01020304"),
                random: 659662259
            )
            guard actual["X-Argus"] == expArgus else {
                fatalError("Open argus mismatch case \(idx): expected \(expArgus), got \(actual["X-Argus"] ?? "nil")")
            }
            guard actual["X-Ladon"] == expLadon else {
                fatalError("Open ladon mismatch case \(idx): expected \(expLadon), got \(actual["X-Ladon"] ?? "nil")")
            }
        }
        print("PASS: PlayerSign.openHeaders (\(openCases.count) vectors)")

        // 4. Smoke test Sign.sign & MedusaV5.signPlay & signVideoTab
        let s1 = Sign.sign(values: ["aid": "8662", "tab_type": "16"], body: [], stamp: 1730000000000, deviceID: "7312345678901234567")
        assert(s1.headers["X-Medusa"] != nil && s1.headers["X-Gorgon"]?.count == 52)
        let s2 = try MedusaV5.signPlay(iid: "7312345678901234568", cdid: "11111111-2222-3333-4444-555555555555", did: "7312345678901234567", xttdt: "", body: ByteUtils.utf8("{}"), stamp: 1730000000000)
        assert(s2.headers["X-Medusa"] != nil && s2.headers["X-Gorgon"]?.count == 52)
        let s3 = try MedusaV5.signVideoTab(iid: "7312345678901234568", cdid: "11111111-2222-3333-4444-555555555555", did: "7312345678901234567", vid: "v123", stamp: 1730000000000)
        assert(s3.headers["X-Medusa"] != nil)
        print("PASS: Sign.sign, MedusaV5.signPlay, MedusaV5.signVideoTab smoke")
    }
}
