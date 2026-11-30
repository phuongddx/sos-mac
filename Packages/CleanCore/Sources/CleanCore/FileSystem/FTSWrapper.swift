import CFTS
import Foundation

/// Streams filesystem entries instead of buffering a whole tree in memory —
/// this backs every scanner that walks large directory trees (Junk Scanner,
/// Space Lens, Duplicate Finder), so buffering the full result set up front
/// would defeat the point of using fts() over FileManager's enumerator.
public enum FTSWrapper {
    /// The fts_open options every walk uses. `FTS_XDEV` keeps a scan of one
    /// root on one device: a volume or disk image mounted inside the root is
    /// reported as a plain mount-point entry and never descended into, which
    /// stops double-counting through firmlinks and stalls on slow network
    /// mounts. Exposed so tests can assert the flag without a real mount.
    static let openOptions: Int32 = FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV

    /// - Parameter onUnreadable: Called with the path of every entry the walk
    ///   could not stat or read (FTS_ERR / FTS_NS / FTS_DNR). The stream itself
    ///   still skips or yields those entries exactly as before; the callback is
    ///   how a safety check (`FileIdentityValidator`) learns that part of a tree
    ///   was not inspected, so it can fail closed. It runs on the walk's own
    ///   task, before the stream finishes.
    public static func walk(
        root: String,
        onUnreadable: (@Sendable (String) -> Void)? = nil
    ) -> AsyncStream<ScanItem> {
        AsyncStream { continuation in
            let walkTask = Task.detached(priority: .utility) {
                var pathArgv: [UnsafeMutablePointer<CChar>?] = [strdup(root), nil]
                defer {
                    if let raw = pathArgv[0] { free(raw) }
                }

                guard let fts = cfts_open(&pathArgv, openOptions) else {
                    continuation.finish()
                    return
                }
                defer { cfts_close(fts) }

                // Without this, a consumer that stops early (`break` after the
                // first match, or a user cancelling a running scan) would leave
                // this walk running — and buffering into an unbounded stream —
                // for the rest of a potentially full-disk tree.
                while !Task.isCancelled, let ent = cfts_read(fts) {
                    let info = Int32(cfts_entry_info(ent))

                    if let onUnreadable,
                       info == FTS_ERR || info == FTS_NS || info == FTS_DNR,
                       let cPath = cfts_entry_path(ent) {
                        onUnreadable(String(cString: cPath))
                    }

                    // FTS_DC marks a symlink cycle back to an ancestor directory:
                    // skip it rather than yield/descend, which is what keeps this
                    // walk from looping forever on a self-referential symlink.
                    if info == FTS_DC || info == FTS_ERR || info == FTS_NS || info == FTS_DP {
                        continue
                    }

                    guard let cPath = cfts_entry_path(ent) else { continue }
                    let path = String(cString: cPath)

                    let kind: ScanItemKind
                    switch info {
                    case FTS_D:
                        kind = .directory
                    case FTS_SL, FTS_SLNONE:
                        kind = .symlink
                    default:
                        kind = .file
                    }

                    let size = Int64(cfts_entry_size(ent))
                    let atimeSeconds = cfts_entry_atime(ent)
                    let lastAccessed = atimeSeconds > 0
                        ? Date(timeIntervalSince1970: TimeInterval(atimeSeconds))
                        : nil
                    let mtimeSeconds = cfts_entry_mtime(ent)
                    let lastModified = mtimeSeconds > 0
                        ? Date(timeIntervalSince1970: TimeInterval(mtimeSeconds))
                        : nil

                    // Stat identity for delete-time revalidation and size
                    // accuracy (Track A/B). ino == 0 never occurs for a
                    // successfully statted entry (FTS_NS is skipped above),
                    // so it is treated as "no stat data" and the identity
                    // fields stay nil — callers must not claim identity they
                    // don't have.
                    let statInode = UInt64(cfts_entry_ino(ent))
                    let hasStat = statInode != 0
                    let mtimeNs = Int64(cfts_entry_mtime_ns(ent))

                    continuation.yield(
                        ScanItem(
                            path: path,
                            size: size,
                            kind: kind,
                            lastAccessed: lastAccessed,
                            lastModified: lastModified,
                            deviceID: hasStat ? UInt64(cfts_entry_dev(ent)) : nil,
                            inode: hasStat ? statInode : nil,
                            linkCount: hasStat ? UInt32(cfts_entry_nlink(ent)) : nil,
                            isDataless: hasStat
                                ? (cfts_entry_flags(ent) & UInt32(bitPattern: SF_DATALESS)) != 0
                                : false,
                            mtimeNanoseconds: hasStat && mtimeNs > 0 ? mtimeNs : nil
                        )
                    )
                }

                continuation.finish()
            }

            continuation.onTermination = { _ in
                walkTask.cancel()
            }
        }
    }
}
