import DiskPulseBloodC
import Foundation

public enum BloodRuntime {
    public static var coreVersion: UInt32 {
        withThread { dp_blood_core_version() }
    }

    @inline(__always)
    public static func withThread<T>(_ body: () -> T) -> T {
        _ = blood_thread_enter()
        defer { blood_thread_leave() }
        return body()
    }

    static func invokeJSON<Req: Encodable, Res: Decodable>(
        _ request: Req,
        call: (UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<UInt64>) -> UInt64
    ) throws -> Res {
        let data = try JSONEncoder().encode(request)
        var outLen: UInt64 = 0
        let addr: UInt64 = withThread {
            data.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                return call(ptr, data.count, &outLen)
            }
        }
        guard addr != 0, outLen > 0 else {
            throw NSError(domain: "DiskPulseBlood", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Blood C-ABI returned empty buffer"
            ])
        }
        defer {
            withThread { dp_blood_free_bytes(addr) }
        }
        let ptr = UnsafeRawPointer(bitPattern: UInt(addr))!
        let outData = Data(bytes: ptr, count: Int(outLen))
        return try JSONDecoder().decode(Res.self, from: outData)
    }
}
