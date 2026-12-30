import Foundation

/// exFAT, FAT and some network volumes cannot store extended attributes (Finder tags, resource
/// forks…). macOS keeps those of "X" there in a file "._X" beside it (AppleDouble format), shows
/// them as attributes of "X", and moves or deletes the companion together with "X".
///
/// Such a companion is not an item of its own. Taken for one, it looks like a file that exists only
/// in the backup, and `--delete` would erase the attributes that were just copied.
enum Companions {
    /// False only when the volume says that it has no extended attributes of its own.
    static func hasNativeAttributes(_ path: String) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        // Reply: its length, four words of capabilities, four words saying which of those are valid.
        var reply = [UInt32](repeating: 0, count: 9)
        guard getattrlist(path, &request, &reply, reply.count * 4, 0) == 0 else { return true }
        let bit = UInt32(VOL_CAP_INT_EXTENDED_ATTR), interfaces = Int(VOL_CAPABILITIES_INTERFACES)
        return reply[5 + interfaces] & bit == 0 || reply[1 + interfaces] & bit != 0
    }

    /// The item whose attributes "._X" would hold, by path; nil for any other name.
    static func owner(of relPath: String) -> String? {
        let slash = relPath.utf8.lastIndex(of: UInt8(ascii: "/"))
        let start = slash.map { relPath.utf8.index(after: $0) } ?? relPath.startIndex
        let name = relPath[start...]
        guard name.hasPrefix("._"), name.utf8.count > 2 else { return nil }
        return String(relPath[..<start]) + String(name.dropFirst(2))
    }

    /// Keys of the companion files in a tree scanned from a volume without native attributes.
    static func find(in tree: Tree) -> Set<String> {
        var found = Set<String>()
        for (key, e) in tree.entries where e.kind == .file {
            guard let owner = owner(of: e.relPath) else { continue }
            // Asked of the disk, not of the tree: the owner may have been excluded from the scan.
            var st = stat()
            guard lstat(tree.absolutePath(owner), &st) == 0, isAppleDouble(tree.absolutePath(e.relPath)) else { continue }
            found.insert(key)
        }
        return found
    }

    private static func isAppleDouble(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var magic = [UInt8](repeating: 0, count: 4)
        return read(fd, &magic, 4) == 4 && magic == [0x00, 0x05, 0x16, 0x07]
    }

    /// Takes companions out of both trees: they follow their owner, whose attributes are copied with
    /// it. One that the other side holds as an ordinary file of that name stays an ordinary file.
    ///
    /// The exception cannot be stored: a source with an ordinary "._X" *and* attributes on "X", on
    /// the way to a volume that needs that name for the attributes. Whichever is written last would
    /// destroy the other, so that is an error, never a silent loss.
    static func settle(source: Tree, destination: Tree) {
        if !destination.rootSeen {   // a dry run whose destination does not exist yet
            destination.nativeAttributes = hasNativeAttributes((destination.root as NSString).deletingLastPathComponent)
        }
        let inSource = source.companions, inDestination = destination.companions
        for key in inSource where destination.entries[key] == nil || inDestination.contains(key) {
            source.entries[key] = nil
        }
        for key in inDestination where source.entries[key] == nil { destination.entries[key] = nil }

        guard !destination.nativeAttributes else { return }
        for (key, e) in source.entries where e.kind == .file && !inSource.contains(key) {
            guard let owner = owner(of: e.relPath), source[owner] != nil,
                  FileOps.hasAttributes(source.absolutePath(owner)) else { continue }
            source.errors.append(SyncError(path: source.absolutePath(e.relPath), op: "scan",
                                           message: "the destination volume needs this name for the tags and attributes of '\((owner as NSString).lastPathComponent)', so this file is not backed up; exclude it with --exclude if it is not needed"))
            source.entries[key] = nil
            destination.entries[key] = nil
        }
    }
}

extension Tree {
    /// Call once both trees are scanned, before planning. See `Companions`.
    public static func settleCompanions(source: Tree, destination: Tree) {
        Companions.settle(source: source, destination: destination)
    }
}
