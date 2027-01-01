import Foundation

/// What Docker says it could give back (`docker system df`). Its files live inside one disk image,
/// so RamClean can't measure or trash them itself.
public enum DockerSpace {
    public struct Usage: Equatable, Sendable {
        public var buildCache: Int64 = 0
        public var unusedImages: Int64 = 0
    }

    /// Reads one JSON object per line: {"Type":"Build Cache","Reclaimable":"2.606GB",…}.
    static func parse(_ output: String) -> Usage? {
        var usage = Usage(), found = false
        for line in output.split(separator: "\n") {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = row["Type"] as? String, let bytes = (row["Reclaimable"] as? String).flatMap(bytes) else { continue }
            found = true
            if type == "Build Cache" { usage.buildCache = bytes }
            if type == "Images" { usage.unusedImages = bytes }
        }
        return found ? usage : nil
    }

    /// "12.78GB (59%)" → 12,780,000,000. Docker counts in thousands.
    static func bytes(_ text: String) -> Int64? {
        let word = text.split(separator: " ").first.map(String.init) ?? ""
        let number = word.prefix { $0.isNumber || $0 == "." }
        let units: [String: Double] = ["b": 1, "kb": 1e3, "mb": 1e6, "gb": 1e9, "tb": 1e12]
        guard let n = Double(number), let unit = units[word.dropFirst(number.count).lowercased()] else { return nil }
        return Int64(n * unit)
    }

    /// Nil when Docker isn't running or doesn't answer.
    public static func ask(docker: String) -> Usage? {
        guard let r = try? ToolRunner.run([docker, "system", "df", "--format", "{{json .}}"], timeout: 30), r.status == 0 else { return nil }
        return parse(r.output)
    }

    /// Two cleanups that lose no data: containers, volumes and images in use stay.
    static func items(_ usage: Usage, docker: String, path: String, minimum: Int64) -> [DiskItem] {
        [DiskItem(name: "Docker build cache", path: path, bytes: usage.buildCache, kind: .cache,
                  reason: "Saved build steps no build is using now. The next docker build makes them again, so it takes longer",
                  canTrash: false, cleanupCommand: [docker, "builder", "prune", "--all", "--force"], part: "build-cache"),
         DiskItem(name: "Docker images not in use", path: path, bytes: usage.unusedImages, kind: .cache,
                  reason: "Images no container uses, running or stopped. Ones from a registry download again when needed",
                  caution: "Images you built yourself have to be built again",
                  canTrash: false, cleanupCommand: [docker, "image", "prune", "--all", "--force"], part: "images")]
            .filter { ($0.bytes ?? 0) >= minimum }
    }
}
