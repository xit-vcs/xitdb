//! you're looking at my hopeless attempt to implement
//! my dream database. it will be embedded and immutable.
//! it will be practical for both on-disk and in-memory use.
//! there is so much work to do, and so much to learn. we're
//! gonna leeroy jenkins our way through this.

const std = @import("std");
const builtin = @import("builtin");

const BIT_COUNT = 4;
pub const SLOT_COUNT = 1 << BIT_COUNT;
pub const MASK: u64 = SLOT_COUNT - 1;

const SlotInt = u72;
pub const Slot = packed struct {
    value: u64 = 0,
    tag: Tag = .none,
    // "full" means different things depending on the tag:
    // 1. if `none`, it means the slot should be treated as
    //    being used. this allows us to distinguish between
    //    an unused slot (whose tag is always `none`) and
    //    a slot that was explicitly set to `none`.
    // 2. if `bytes` or `short_bytes`, it means the byte
    //    array has a special format tag stored immediately
    //    after it. this format tag is two bytes long and
    //    has no special meaning to xitdb, but users can
    //    use it to interpret the bytes a certain way.
    full: bool = false,

    pub fn eql(self: Slot, other: Slot) bool {
        const self_int: SlotInt = @bitCast(self);
        const other_int: SlotInt = @bitCast(other);
        return self_int == other_int;
    }

    pub fn empty(self: Slot) bool {
        return self.tag == .none and !self.full;
    }
};

pub const SlotPointer = struct {
    position: ?u64,
    slot: Slot,
};

// reordering is a breaking change
pub const Tag = enum(u7) {
    none,
    index,
    array_list,
    linked_array_list,
    hash_map,
    kv_pair,
    bytes,
    short_bytes,
    uint,
    int,
    float,
    hash_set,
    counted_hash_map,
    counted_hash_set,
    sorted_map,
    sorted_set,
    sorted_kv_pair,

    pub fn validate(self: Tag) !void {
        if (null == std.enums.fromInt(Tag, @backingInt(self))) {
            return error.InvalidEnumTag;
        }
    }
};

const MAGIC_NUMBER: u24 = std.mem.readInt(u24, "xit", .big);

// the database version. bump for format-breaking changes.
//
// version 0:
//   the design that xitdb had for its first few years of life.
//   this format was *mostly* append-only, but the top-level
//   data structure was mutable, making replication impractical.
//   support has been completely removed because xitdb had
//   basically one user for the duration of this version.
// version 1:
//   introduces the root header, and a trailer at the end of
//   every commit. the top-level data structure is now fully
//   immutable, which means the *only* thing mutated is the
//   root header. this made replication trivial, and as a
//   side benefit, even top-level hash maps are transactional.
// version 2:
//   fixes a small flaw in the version 1 root header that made
//   tearing possible when reading during a commit. the file
//   size was at a misaligned offset, which on typical CPUs
//   meant that it could contain a torn value leading to a
//   read error. now it is stored at offset 24.
pub const VERSION: u16 = 2;

const DatabaseHeaderInt = u160;
pub const DatabaseHeader = packed struct {
    // a random ID that never changes. it is part of every trailer's checksum,
    // so a replica can't be extended with bytes from a different file.
    file_id: u64,
    // id of the hash algorithm being used. xitdb never looks at
    // this, because it never hashes anything directly, so it
    // doesn't need to know the hash algorithm. it is only here
    // for the sake of readers of the db.
    hash_id: HashId,
    // the size in bytes of all hashes used by the database.
    hash_size: u16,
    // the file format version
    version: u16,
    // currently unused
    padding: u8 = 0,
    // a value that allows for a quick sanity check when determining
    // if the file is a valid database. it also provides a quick
    // visual indicator that this is a xitdb file to anyone looking
    // directly at the bytes.
    magic_number: u24 = MAGIC_NUMBER,

    pub fn read(reader: *std.Io.Reader) !DatabaseHeader {
        return @bitCast(try takeInt(reader, DatabaseHeaderInt, .big));
    }

    pub fn write(self: DatabaseHeader, writer: *std.Io.Writer) !void {
        try writer.writeInt(DatabaseHeaderInt, @bitCast(self), .big);
    }

    pub fn validate(self: DatabaseHeader) !void {
        if (self.magic_number != MAGIC_NUMBER) {
            return error.InvalidDatabase;
        }
        if (self.version != 1 and self.version != VERSION) {
            return error.InvalidVersion;
        }
    }
};

pub const HashId = packed struct(u32) {
    id: u32,

    pub fn fromBytes(hash_name: *const [4]u8) HashId {
        return .{ .id = std.mem.readInt(u32, hash_name, .big) };
    }

    pub fn toBytes(self: HashId) [4]u8 {
        var bytes: [4]u8 = @splat(0);
        std.mem.writeInt(u32, &bytes, self.id, .big);
        return bytes;
    }
};

/// what a replica sends its source, so the source knows which
/// bytes to send back (see `Database.replicationStart`)
pub const ReplicaState = struct {
    committed_size: u64,
    // the checksum of the trailer that ends the committed bytes. it covers the
    // file ID and the commit's random ID, so it identifies both the file and the
    // history that led to the commit.
    checksum: u64,
};

pub const WriteMode = enum {
    read_only,
    read_write,
};

pub const DatabaseKind = enum {
    memory,
    file,
    buffered_file,
};

pub const InitOptsMemory = struct {
    buffer: *std.Io.Writer.Allocating,
    max_size: ?u64 = null,
    hash_id: ?HashId = null,
    file_id: ?u64 = null, // the file ID of a new database. if null, a random one is used.
};

pub const InitOptsFile = struct {
    fsync: bool = true,
    file: std.Io.File,
    hash_id: ?HashId = null,
    file_id: ?u64 = null, // the file ID of a new database. if null, a random one is used.
};

pub const InitOptsBufferedFile = struct {
    fsync: bool = true,
    file: std.Io.File,
    buffer: *std.Io.Writer.Allocating,
    max_size: u64 = 2 * 1024 * 1024, // flushes before the memory would grow beyond this size
    hash_id: ?HashId = null,
    file_id: ?u64 = null, // the file ID of a new database. if null, a random one is used.
};

pub fn InitOpts(comptime db_kind: DatabaseKind) type {
    return switch (db_kind) {
        .memory => InitOptsMemory,
        .file => InitOptsFile,
        .buffered_file => InitOptsBufferedFile,
    };
}

pub fn Core(comptime db_kind: DatabaseKind) type {
    return switch (db_kind) {
        .memory => CoreMemory,
        .file => CoreFile,
        .buffered_file => CoreBufferedFile,
    };
}

pub fn Database(comptime db_kind: DatabaseKind, comptime HashInt: type) type {
    return struct {
        io: std.Io,
        core: Core(db_kind),
        header: DatabaseHeader,
        tx_start: ?u64,

        // internal constants

        const HASH_SIZE = byteSizeOf(HashInt);
        const INDEX_BLOCK_SIZE = byteSizeOf(Slot) * SLOT_COUNT;
        const MAX_BRANCH_LENGTH: usize = 16;
        // a b-tree's height is at most log2 of a u64 size = 64, given the minimum
        // fan-out of 2
        const MAX_BTREE_DEPTH = byteSizeOf(u64) * 8;
        // the iterator pushes one stack level per tree level. the deepest
        // iterable structure is the hash trie (HASH_SIZE*8/BIT_COUNT levels) or
        // a b-tree; the array list's radix trie is shallower than both.
        const ITERATOR_STACK_SIZE = @max(HASH_SIZE * 8 / BIT_COUNT, MAX_BTREE_DEPTH);

        const ArrayListHeaderInt = u128;
        const ArrayListHeader = packed struct {
            ptr: u64,
            size: u64,
        };

        // the database header is followed by the root header. the top-level data
        // is a root slot of any type, and every write to it is a copy-on-write
        // transaction that appends a trailer holding the new root slot. the root
        // header only says where the latest trailer ends, so every other committed
        // byte is immutable, and a replica stays in sync by copying the bytes it
        // doesn't have.
        const ROOT_HEADER_START = byteSizeOf(DatabaseHeader);

        // the root header is the size of the committed bytes. a commit rewrites it
        // in place, and a concurrent read from another `Database` must not see it
        // half written. so it is written by itself, and it starts at a multiple of
        // 8 bytes, which lets a CPU read and write it as a single unit. the bytes
        // before it are padding.
        const FILE_SIZE_START = std.mem.alignForward(u64, ROOT_HEADER_START, byteSizeOf(u64));

        // the size of the committed bytes, and the root slot from the trailer that ends them
        const RootHeader = struct {
            file_size: u64,
            root: Slot,
        };

        // appended at the end of every transaction, so the committed bytes (up to
        // the root header's `file_size`) always end with one. it is written big
        // endian, so `root` comes first on disk.
        const RootTrailerInt = u200;
        const RootTrailer = packed struct {
            checksum: u64,
            // random for every transaction except the first, so separately written
            // copies of a file can't end up with the same trailers, even when they
            // write data of the same size. that is how a replica notices it is being
            // sent bytes from a different history.
            commit_id: u64,
            root: Slot,

            fn init(file_id: u64, position: u64, root: Slot, commit_id: u64) RootTrailer {
                return .{ .checksum = computeChecksum(file_id, position, root, commit_id), .commit_id = commit_id, .root = root };
            }

            // CRC-64/XZ of the file ID, the trailer's position, `root`, and `commit_id`,
            // all big endian. including the file ID and position means the trailer can't
            // be mistaken for one written elsewhere. 64 bits makes it safe to find the
            // last trailer by scanning a file whose root header can't be trusted.
            fn computeChecksum(file_id: u64, position: u64, root: Slot, commit_id: u64) u64 {
                const root_end = comptime 16 + byteSizeOf(Slot);
                var bytes: [root_end + 8]u8 = undefined;
                std.mem.writeInt(u64, bytes[0..8], file_id, .big);
                std.mem.writeInt(u64, bytes[8..16], position, .big);
                std.mem.writeInt(SlotInt, bytes[16..root_end], @bitCast(root), .big);
                std.mem.writeInt(u64, bytes[root_end..], commit_id, .big);
                return std.hash.crc.@"CRC-64/XZ".hash(&bytes);
            }
        };

        const KeyValuePairInt = @typeInfo(KeyValuePair).@"struct".backing_integer.?;
        const KeyValuePair = packed struct {
            value_slot: Slot,
            key_slot: Slot,
            hash: HashInt,
        };

        // a `KeyValuePair` without the hash, which sorted maps don't need
        const SortedKeyValuePairInt = @typeInfo(SortedKeyValuePair).@"struct".backing_integer.?;
        const SortedKeyValuePair = packed struct {
            value_slot: Slot,
            key_slot: Slot,
        };

        fn isKeyOnlyEntry(entry: Slot) bool {
            return entry.tag == .bytes or entry.tag == .short_bytes;
        }

        // where a key-value entry's key slot is. a key-only entry has no separate slot.
        fn kvKeyPosition(entry: Slot) ?u64 {
            if (isKeyOnlyEntry(entry)) return null;
            return entry.value + @as(u64, if (entry.tag == .kv_pair) byteSizeOf(HashInt) else 0);
        }

        // where a key-value entry's value slot is. it follows the key slot.
        fn kvValuePosition(entry: Slot) ?u64 {
            const key_position = kvKeyPosition(entry) orelse return null;
            return key_position + byteSizeOf(Slot);
        }

        const BTREE_SLOT_COUNT = SLOT_COUNT; // max entries per leaf / children per branch
        const BTREE_SPLIT_COUNT = (BTREE_SLOT_COUNT + 1) / 2; // left side of a split
        // on-disk node block: [kind: u8][num: u8] followed by, for a leaf,
        // BTREE_SLOT_COUNT value slots; for a branch, BTREE_SLOT_COUNT child
        // slots then BTREE_SLOT_COUNT u64 subtree counts
        const BTREE_NODE_HEADER_SIZE = byteSizeOf(u8) * 2;
        const BTREE_LEAF_BLOCK_SIZE = BTREE_NODE_HEADER_SIZE + byteSizeOf(Slot) * BTREE_SLOT_COUNT;
        const BTREE_BRANCH_BLOCK_SIZE = BTREE_NODE_HEADER_SIZE + (byteSizeOf(Slot) + byteSizeOf(u64)) * BTREE_SLOT_COUNT;

        const BTreeHeaderInt = u128;
        const BTreeHeader = packed struct {
            root_ptr: u64,
            size: u64,
        };

        const BTreeNodeKind = enum(u8) { leaf, branch };

        const BTreeNode = struct {
            kind: BTreeNodeKind,
            num: u8,
            values: [BTREE_SLOT_COUNT]Slot = @splat(.{}), // leaf
            children: [BTREE_SLOT_COUNT]Slot = @splat(.{}), // branch
            counts: [BTREE_SLOT_COUNT]u64 = @splat(0), // branch

            fn subtreeCount(self: *const BTreeNode) u64 {
                if (self.kind == .leaf) return self.num;
                var total: u64 = 0;
                for (self.counts[0..self.num]) |c| total += c;
                return total;
            }
        };

        const BTreeInsertResult = struct {
            node_ptr: u64,
            count: u64,
            // file position of the newly inserted element's value slot, so the
            // caller can write the value into it
            value_position: u64,
            // set when this node overflowed and split off a new right sibling
            split: ?struct { node_ptr: u64, count: u64 },
        };

        const HashMapSlotKind = enum {
            kv_pair,
            key,
            value,
        };

        // sorted_map / sorted_set: a count-augmented B+tree keyed on arbitrary
        // byte strings, ordered lexicographically. reuses the b-tree's capacity
        // constants, persistence model (tx_start reuse), and the
        // `BTreeHeader{root_ptr, size}` header (identical layout).
        const SortedNodeKind = enum(u8) { leaf, branch };

        // on-disk node block: [kind: u8][num: u8] followed by, for a leaf,
        // BTREE_SLOT_COUNT entry slots in ascending key order (see `readKvPair`);
        // for a branch, BTREE_SLOT_COUNT child slots (.index), then BTREE_SLOT_COUNT
        // separator slots (a bytes/short_bytes slot = the smallest key in that
        // child's subtree; separators[0] is an unused sentinel), then
        // BTREE_SLOT_COUNT u64 subtree counts.
        const SORTED_LEAF_BLOCK_SIZE = BTREE_NODE_HEADER_SIZE + byteSizeOf(Slot) * BTREE_SLOT_COUNT;
        const SORTED_BRANCH_BLOCK_SIZE = BTREE_NODE_HEADER_SIZE + (byteSizeOf(Slot) * 2 + byteSizeOf(u64)) * BTREE_SLOT_COUNT;

        const SortedNode = struct {
            kind: SortedNodeKind,
            num: u8,
            entries: [BTREE_SLOT_COUNT]Slot = @splat(.{}), // leaf
            children: [BTREE_SLOT_COUNT]Slot = @splat(.{}), // branch
            separators: [BTREE_SLOT_COUNT]Slot = @splat(.{}), // branch
            counts: [BTREE_SLOT_COUNT]u64 = @splat(0), // branch

            fn subtreeCount(self: *const SortedNode) u64 {
                if (self.kind == .leaf) return self.num;
                var total: u64 = 0;
                for (self.counts[0..self.num]) |c| total += c;
                return total;
            }
        };

        // insert/replace result: the entry to read or write, whether a new entry
        // was added (vs replacing), and the new right sibling if this node split
        const SortedInsertResult = struct {
            node_ptr: u64,
            count: u64,
            entry: Slot,
            added: bool,
            split: ?struct { node_ptr: u64, count: u64, separator: Slot },
        };

        // remove result threaded back up the descent: the rewritten node and whether
        // the key was found. separators are stable lower-bound boundaries (not exact
        // mins), so deletions never need to refresh them; an emptied leaf is simply
        // left in place (its slot is reclaimed by compaction), which keeps every leaf
        // at equal depth with no rebalancing.
        const SortedRemoveResult = struct {
            node_ptr: u64,
            found: bool,
        };

        pub const Bytes = struct {
            value: []const u8,
            // the format tag can be any arbitrary two bytes.
            // this is never used by xitdb itself, but it is
            // stored with the byte array and can be retrieved
            // by calling `readBytesObject`. the purpose is to
            // allow users to interpret byte arrays in special
            // ways. for example, if you need to store an int
            // that is larger than 64 bits, you could store it
            // as a byte array and give it a format tag such
            // as "bi" so you can interpret it as a big integer.
            format_tag: ?[2]u8 = null,

            pub fn isShort(self: Bytes) bool {
                const total_size = if (self.format_tag != null) byteSizeOf(u64) - 2 else byteSizeOf(u64);
                return self.value.len <= total_size and null == std.mem.findScalar(u8, self.value, 0);
            }
        };

        pub const WriteableData = union(enum) {
            slot: ?Slot,
            uint: u64,
            int: i64,
            float: f64,
            bytes: []const u8,
            bytes_object: Bytes,
        };

        pub fn PathPart(comptime Ctx: type) type {
            return union(enum) {
                array_list_init,
                array_list_get: i65,
                array_list_append,
                array_list_slice: struct {
                    size: u64,
                },
                linked_array_list_init,
                linked_array_list_get: i65,
                linked_array_list_append,
                linked_array_list_slice: struct {
                    offset: u64,
                    size: u64,
                },
                linked_array_list_concat: struct {
                    list: Slot,
                },
                linked_array_list_insert: i65,
                linked_array_list_remove: i65,
                hash_map_init: struct {
                    counted: bool = false,
                    set: bool = false,
                },
                hash_map_get: union(HashMapSlotKind) {
                    kv_pair: HashInt,
                    key: HashInt,
                    value: HashInt,
                },
                hash_map_remove: HashInt,
                sorted_map_init: struct {
                    set: bool = false,
                },
                sorted_map_get: union(HashMapSlotKind) {
                    kv_pair: []const u8,
                    key: []const u8,
                    value: []const u8,
                },
                sorted_map_get_index: i65,
                sorted_map_remove: []const u8,
                write: WriteableData,
                ctx: Ctx,
            };
        }

        // init

        pub fn init(io: std.Io, opts: InitOpts(db_kind)) !Database(db_kind, HashInt) {
            // the buffer only holds writes that haven't been flushed yet, so it
            // must start empty. anything left in it from an earlier use would be
            // treated as unflushed data at the start of the file.
            if (db_kind == .buffered_file) {
                opts.buffer.clearRetainingCapacity();
            }

            var self: Database(db_kind, HashInt) = switch (db_kind) {
                .memory => .{
                    .io = io,
                    .core = .{
                        .buffer = opts.buffer,
                        .max_size = opts.max_size,
                    },
                    .header = undefined,
                    .tx_start = null,
                },
                .file => .{
                    .io = io,
                    .core = .{
                        .io = io,
                        .file = opts.file,
                        .fsync = opts.fsync,
                    },
                    .header = undefined,
                    .tx_start = null,
                },
                .buffered_file => .{
                    .io = io,
                    .core = .{
                        .memory = .{
                            .buffer = opts.buffer,
                            .max_size = null,
                        },
                        .memory_max_size = opts.max_size,
                        .file = .{
                            .io = io,
                            .file = opts.file,
                            .fsync = opts.fsync,
                        },
                    },
                    .header = undefined,
                    .tx_start = null,
                },
            };

            // a database whose first commit never finished holds nothing. if it is no
            // bigger than a new database, it was interrupted while being created, so
            // it is created again. otherwise it is a full copy that was interrupted
            // (see `applyReplicated`), which is left for the next sync to replace.
            var has_commit = false;
            if (try self.core.length() > 0) {
                var reader = self.core.reader();
                self.header = try readAndValidateHeader(&reader.interface);
                has_commit = try self.readFileSize() > 0;
                const new_size = fileSizeStart(self.header.version) + byteSizeOf(u64) + byteSizeOf(RootTrailer);
                if (!has_commit and try self.core.length() <= new_size) try self.core.setLength(0);
            }

            if (try self.core.length() == 0) {
                self.header = .{
                    .file_id = opts.file_id orelse self.randomU64(),
                    .hash_id = opts.hash_id orelse .{ .id = 0 },
                    .hash_size = byteSizeOf(HashInt),
                    .version = VERSION,
                };
                try self.writeHeaders();
                // commit an empty root, so the file ends with a trailer like after
                // any transaction. the first commit's ID is 0, so a new database's
                // bytes only depend on its file ID
                try self.commitRoot(.{}, 0);
                try self.core.sync();
            } else if (has_commit) {
                _ = try self.committedSize();
            }

            return self;
        }

        pub fn rootCursor(self: *Database(db_kind, HashInt)) Cursor(.read_write) {
            // the cursor only holds a snapshot of the root slot, and every
            // operation that starts at it reads the root again. if this read
            // fails, the cursor looks empty and the next operation returns the error.
            const root = self.readRootSlot() catch Slot{};
            return .{ .slot_ptr = .{ .position = ROOT_HEADER_START, .slot = root }, .db = self };
        }

        /// runs `ctx.run(cursor)` with a write cursor to the root in a single
        /// transaction, discarding everything it wrote if it returns an error.
        /// use it to group writes to a root that isn't an array list, such as a
        /// hash map. for an array list root, `appendContext` does the same.
        pub fn runContext(self: *Database(db_kind, HashInt), ctx: anytype) !void {
            _ = try self.rootCursor().writePath(@TypeOf(ctx), &.{.{ .ctx = ctx }});
        }

        /// finish byte writers before freezing; reinitialize writable collections and
        /// reacquire nested write cursors from the moment root before further writes
        pub fn freeze(self: *Database(db_kind, HashInt)) !void {
            if (self.tx_start != null) {
                self.tx_start = try self.core.length();
            } else {
                return error.ExpectedTxStart;
            }
        }

        /// this database's `ReplicaState`.
        pub fn replicaState(self: *Database(db_kind, HashInt)) !ReplicaState {
            // a full copy that didn't finish has no first commit (see `applyReplicated`)
            if (try self.readFileSize() == 0) return .{ .committed_size = 0, .checksum = 0 };
            const committed_size = try self.committedSize();
            return .{ .committed_size = committed_size, .checksum = (try self.readRootTrailer(committed_size)).checksum };
        }

        /// where to start sending committed bytes to a replica in `state`. that's
        /// its committed size if its bytes are a prefix of this database, or 0 if
        /// it must be replaced, because it's a replica of another file or it has
        /// diverged from this one.
        pub fn replicationStart(self: *Database(db_kind, HashInt), state: ReplicaState) !u64 {
            if (state.committed_size > try self.committedSize()) return 0;
            const trailer = self.readRootTrailer(state.committed_size) catch |err| switch (err) {
                error.InvalidDatabase, error.InvalidEnumTag => return 0,
                else => |e| return e,
            };
            return if (trailer.checksum == state.checksum) state.committed_size else 0;
        }

        /// writes the committed bytes from `start` up to `end` to `writer`. `start`
        /// is usually from `replicationStart`, and `end` can't be past
        /// `committedSize`. committed bytes never change except for the root
        /// header, so when `start` is 0, a root header matching `end` is written,
        /// making the bytes a complete database by themselves.
        pub fn readCommitted(self: *Database(db_kind, HashInt), start: u64, end: u64, writer: *std.Io.Writer) !void {
            if (start > end or end > try self.committedSize()) return error.InvalidRange;
            const file_size_start = fileSizeStart(self.header.version);
            const data_start = file_size_start + byteSizeOf(u64);
            if (start > 0 and start < data_start) return error.InvalidRange;
            var reader = self.core.reader();
            if (start == 0) {
                // the bytes must end with a trailer
                _ = try self.readRootTrailer(end);
                try reader.seekTo(0);
                try reader.interface.streamExact64(writer, file_size_start);
                try writer.writeInt(u64, end, .big);
                try reader.seekTo(data_start);
                try reader.interface.streamExact64(writer, end - data_start);
            } else {
                try reader.seekTo(start);
                try reader.interface.streamExact64(writer, end - start);
            }
        }

        /// writes `len` bytes from `reader` at `start` and commits them. they must
        /// be the bytes from `readCommitted`, so they end with a trailer. when
        /// `start` is 0, this database is replaced by them; otherwise `start` must
        /// be this database's `committedSize`.
        pub fn applyReplicated(self: *Database(db_kind, HashInt), start: u64, reader: *std.Io.Reader, len: u64) !void {
            const end = std.math.add(u64, start, len) catch return error.InvalidRange;
            var buffer: [4096]u8 = undefined;
            var position = start;
            if (start == 0) {
                // the bytes are a different database, with its own header. its root header
                // stays empty until the rest has arrived, so a copy that doesn't finish is
                // a database without a first commit (see `init`), which the next sync replaces.
                if (len < ROOT_HEADER_START) return error.InvalidRange;
                const header = try readAndValidateHeader(reader);
                position = fileSizeStart(header.version) + byteSizeOf(u64);
                if (len < position + byteSizeOf(RootTrailer)) return error.InvalidRange;
                try self.core.setLength(0);
                self.header = header;
                try self.writeHeaders();
                // sync the headers before the data, which could otherwise reach
                // the disk without them and leave a file that can't be opened
                try self.core.sync();
                // the root header that came with the bytes isn't needed
                try reader.readSliceAll(buffer[0 .. position - ROOT_HEADER_START]);
            } else if (start == try self.committedSize()) {
                // discard anything past the committed bytes, such as the remains of an interrupted sync
                try self.truncate();
            } else return error.InvalidRange;

            // copy through a buffer, because the core's writer doesn't have
            // one for the reader to stream into
            var writer = self.core.writer();
            try writer.seekTo(position);
            var remaining = end - position;
            while (remaining > 0) {
                const chunk = buffer[0..@min(buffer.len, remaining)];
                try reader.readSliceAll(chunk);
                try writer.interface.writeAll(chunk);
                remaining -= chunk.len;
            }

            if (len > 0) {
                // the bytes must end with a trailer. update the root header to match it.
                _ = try self.readRootTrailer(end);
                try self.core.sync();
                try self.writeRootHeader(end);
                try self.core.sync();
            }
        }

        /// offset_map may be `*std.AutoHashMap(u64, u64)` or a custom map exposing:
        ///
        /// reset() !void
        /// get(u64) !?u64
        /// put(u64, u64) !void
        ///
        /// all mappings must remain available until compaction finishes to preserve
        /// sharing and cycles.
        ///
        /// the target must be a new or empty database, or this returns
        /// `error.TargetNotEmpty`.
        pub fn compact(self: *Database(db_kind, HashInt), comptime target_db_kind: DatabaseKind, target_opts: InitOpts(target_db_kind), offset_map: anytype) !Database(target_db_kind, HashInt) {
            // cached offsets only apply to this compaction's target.
            if (@TypeOf(offset_map) == *std.AutoHashMap(u64, u64)) {
                offset_map.clearRetainingCapacity();
            } else {
                try offset_map.reset();
            }

            var opts = target_opts;
            opts.hash_id = target_opts.hash_id orelse self.header.hash_id;
            var target = try Database(target_db_kind, HashInt).init(self.io, opts);

            // the target must be a new or empty database, because compaction
            // writes to it with ordinary transactions. this also rejects
            // compacting a database into its own file.
            if (!(try target.readRootSlot()).empty()) return error.TargetNotEmpty;

            const source_root = try self.readRootSlot();

            // an empty root compacts to a new database. a root explicitly
            // set to null isn't empty, so it is remapped below.
            if (source_root.empty()) return target;

            // the target is written as one ordinary transaction, so it is committed
            // and fsynced like any other (callers typically rename it over an
            // existing database file). the remap must run inside the transaction,
            // because starting one truncates the target.
            const TargetDB = Database(target_db_kind, HashInt);
            var compactor = Compactor(target_db_kind, @TypeOf(offset_map)){
                .source_core = &self.core,
                .target_core = &target.core,
                .offset_map = offset_map,
            };
            const Ctx = struct {
                compactor: *@TypeOf(compactor),
                slot: Slot,

                pub fn run(ctx: @This(), cursor: *TargetDB.Cursor(.read_write)) !void {
                    try cursor.write(.{ .slot = try ctx.compactor.remapSlot(ctx.slot) });
                }
            };

            switch (source_root.tag) {
                // an array list root is a history, and its latest moment
                // becomes the only moment of a new one
                .array_list => {
                    if (try self.rootCursor().readPathSlot(void, &.{.{ .array_list_get = -1 }})) |last_moment| {
                        _ = try target.rootCursor().writePath(Ctx, &.{
                            .array_list_init,
                            .array_list_append,
                            .{ .ctx = .{ .compactor = &compactor, .slot = last_moment } },
                        });
                    }
                },
                // any other root is remapped whole
                else => try target.runContext(Ctx{ .compactor = &compactor, .slot = source_root }),
            }

            return target;
        }

        // private

        fn readAndValidateHeader(reader: *std.Io.Reader) !DatabaseHeader {
            const header = try DatabaseHeader.read(reader);
            try header.validate();
            if (header.hash_size != byteSizeOf(HashInt)) {
                return error.InvalidHashSize;
            }
            return header;
        }

        // writes the database header and an empty root header. the database has
        // no first commit until the root header is given its file size.
        fn writeHeaders(self: *Database(db_kind, HashInt)) !void {
            var writer = self.core.writer();
            try writer.seekTo(0);
            try self.header.write(&writer.interface);
            // version 1's root header is the biggest
            const root_header: [byteSizeOf(Slot) + byteSizeOf(u64)]u8 = @splat(0);
            try writer.interface.writeAll(root_header[0 .. fileSizeStart(self.header.version) + byteSizeOf(u64) - ROOT_HEADER_START]);
        }

        // the root header's file size. it is 0 until the first commit or full copy
        // has finished, including when the file was cut off before it.
        fn readFileSize(self: *Database(db_kind, HashInt)) !u64 {
            const file_size_start = fileSizeStart(self.header.version);
            if (try self.core.length() < file_size_start + byteSizeOf(u64)) return 0;
            var reader = self.core.reader();
            try reader.seekTo(file_size_start);
            return try takeInt(&reader.interface, u64, .big);
        }

        // TODO: retain frozen data on rollback to keep its read cursors valid
        fn truncate(self: *Database(db_kind, HashInt)) !void {
            const committed_size = try self.committedSize();
            if (try self.core.length() > committed_size) {
                try self.core.setLength(committed_size);
            }
        }

        /// the number of bytes that belong to committed transactions. they never
        /// change except for the root header (see `readCommitted`).
        pub fn committedSize(self: *Database(db_kind, HashInt)) !u64 {
            return (try self.readRootHeader()).file_size;
        }

        // where the root header's file size is. the committed data starts after it.
        // version 1 has a copy of the root slot before it, which isn't used or updated.
        fn fileSizeStart(version: u16) u64 {
            return if (version == 1) ROOT_HEADER_START + byteSizeOf(Slot) else FILE_SIZE_START;
        }

        // the file size from the root header, and the root slot from the trailer it points to
        fn readRootHeader(self: *Database(db_kind, HashInt)) !RootHeader {
            const file_size_start = fileSizeStart(self.header.version);
            var reader = self.core.reader();
            try reader.seekTo(file_size_start);
            const file_size = try takeInt(&reader.interface, u64, .big);
            const minimum_size = file_size_start + byteSizeOf(u64) + byteSizeOf(RootTrailer);
            if (file_size < minimum_size) return error.InvalidDatabase;
            if (try self.core.length() < file_size) return error.TruncatedDatabase;
            // the committed bytes must end with a trailer
            return .{ .file_size = file_size, .root = (try self.readRootTrailer(file_size)).root };
        }

        // the most recently committed root slot
        fn readRootSlot(self: *Database(db_kind, HashInt)) !Slot {
            return (try self.readRootHeader()).root;
        }

        // the trailer that ends at `end`
        fn readRootTrailer(self: *Database(db_kind, HashInt), end: u64) !RootTrailer {
            const minimum_size = fileSizeStart(self.header.version) + byteSizeOf(u64) + byteSizeOf(RootTrailer);
            if (end < minimum_size) return error.InvalidDatabase;
            const trailer_pos = end - byteSizeOf(RootTrailer);
            var reader = self.core.reader();
            try reader.seekTo(trailer_pos);
            const trailer: RootTrailer = @bitCast(try takeInt(&reader.interface, RootTrailerInt, .big));
            if (trailer.checksum != RootTrailer.computeChecksum(self.header.file_id, trailer_pos, trailer.root, trailer.commit_id)) return error.InvalidDatabase;
            try trailer.root.tag.validate();
            return trailer;
        }

        fn randomU64(self: *Database(db_kind, HashInt)) u64 {
            var bytes: [8]u8 = undefined;
            self.io.random(&bytes);
            return std.mem.readInt(u64, &bytes, .big);
        }

        // completes a transaction by appending a trailer for `root` and updating
        // the root header. callers must sync afterwards to make the header itself
        // durable.
        fn commitRoot(self: *Database(db_kind, HashInt), root: Slot, commit_id: u64) !void {
            const trailer_pos = try self.core.length();
            var writer = self.core.writer();
            try writer.seekTo(trailer_pos);
            try writer.interface.writeInt(RootTrailerInt, @bitCast(RootTrailer.init(self.header.file_id, trailer_pos, root, commit_id)), .big);

            // flush and fsync before updating the header, because updating
            // the header is what completes the transaction. without the
            // fsync, the OS could persist the header before the data it
            // points to, so a crash could commit a transaction whose data
            // never reached disk.
            try self.core.sync();

            try self.writeRootHeader(trailer_pos + byteSizeOf(RootTrailer));
        }

        // points the root header at the trailer ending at `file_size`.
        fn writeRootHeader(self: *Database(db_kind, HashInt), file_size: u64) !void {
            var writer = self.core.writer();
            try writer.seekTo(fileSizeStart(self.header.version));
            try writer.interface.writeInt(u64, file_size, .big);
        }

        // whether this slot pointer is the root of the database
        fn isRoot(slot_ptr: SlotPointer) bool {
            return slot_ptr.position == ROOT_HEADER_START;
        }

        // the collection tag that an init path part creates, if any
        fn initTag(comptime Ctx: type, part: PathPart(Ctx)) ?Tag {
            return switch (part) {
                .array_list_init => .array_list,
                .linked_array_list_init => .linked_array_list,
                .hash_map_init => |opts| if (opts.counted)
                    (if (opts.set) .counted_hash_set else .counted_hash_map)
                else
                    (if (opts.set) .hash_set else .hash_map),
                .sorted_map_init => |opts| if (opts.set) .sorted_set else .sorted_map,
                else => null,
            };
        }

        // the init path part for a collection tag, if any
        fn initPartFor(comptime Ctx: type, tag: Tag) ?PathPart(Ctx) {
            return switch (tag) {
                .array_list => .array_list_init,
                .linked_array_list => .linked_array_list_init,
                .hash_map => .{ .hash_map_init = .{ .counted = false, .set = false } },
                .hash_set => .{ .hash_map_init = .{ .counted = false, .set = true } },
                .counted_hash_map => .{ .hash_map_init = .{ .counted = true, .set = false } },
                .counted_hash_set => .{ .hash_map_init = .{ .counted = true, .set = true } },
                .sorted_map => .{ .sorted_map_init = .{ .set = false } },
                .sorted_set => .{ .sorted_map_init = .{ .set = true } },
                else => null,
            };
        }

        // whether the data at `ptr` predates this transaction, or the writing
        // cursor's freeze point, so it must be copied before it is modified.
        // writes only happen inside a transaction.
        fn isOld(self: *const Database(db_kind, HashInt), ptr: u64, frozen_at: u64) !bool {
            const tx_start = self.tx_start orelse return error.ExpectedTxStart;
            return ptr < @max(tx_start, frozen_at);
        }

        // copies an index block to the end unless it was made in this transaction
        fn copyIndexBlockIfOld(self: *Database(db_kind, HashInt), ptr: u64, frozen_at: u64) !u64 {
            if (!try self.isOld(ptr, frozen_at)) return ptr;
            var index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
            var reader = self.core.reader();
            try reader.seekTo(ptr);
            try reader.interface.readSliceAll(&index_block);
            const next_ptr = try self.core.length();
            var writer = self.core.writer();
            try writer.seekTo(next_ptr);
            try writer.interface.writeAll(&index_block);
            return next_ptr;
        }

        fn readSlotPointer(self: *Database(db_kind, HashInt), comptime write_mode: WriteMode, comptime Ctx: type, path: []const PathPart(Ctx), slot_ptr: SlotPointer, frozen_at: u64) !SlotPointer {
            const part = if (path.len > 0) path[0] else {
                if (write_mode == .read_only and slot_ptr.slot.empty()) {
                    return error.KeyNotFound;
                }
                return slot_ptr;
            };

            // every write that starts at the root is a transaction
            if (isRoot(slot_ptr)) {
                const root = try self.readRootSlot();

                // the position of a read path doesn't matter, but it must not be
                // ROOT_HEADER_START or this would recurse forever
                if (write_mode == .read_only) {
                    return self.readSlotPointer(write_mode, Ctx, path, .{ .position = null, .slot = root }, frozen_at);
                }

                // initializing an initialized root is free, so a wrapper like
                // `ArrayList` can hold a root cursor without a transaction. like
                // starting one, it discards data left by an unfinished transaction.
                // (`writePath` rejects root writes inside a transaction, so none
                // is open here.)
                if (path.len == 1 and root.tag != .none) {
                    if (initTag(Ctx, path[0])) |tag| {
                        if (tag == root.tag) {
                            try self.truncate();
                            return .{ .position = ROOT_HEADER_START, .slot = root };
                        }
                    }
                }

                // discard data left by an unfinished transaction after a crash
                try self.truncate();
                const scratch_pos = try self.core.length();
                self.tx_start = scratch_pos;
                defer self.tx_start = null;

                // the transaction works on a copy of the root slot
                var writer = self.core.writer();
                try writer.seekTo(scratch_pos);
                try writer.interface.writeInt(SlotInt, @bitCast(root), .big);
                var root_ptr = SlotPointer{ .position = scratch_pos, .slot = root };

                // every collection expects its init part to copy its header or root
                // block into the transaction before anything writes to it. the root
                // has no enclosing init part, so run one here.
                if (initPartFor(Ctx, root.tag)) |init_part| {
                    root_ptr = try self.readSlotPointer(write_mode, Ctx, &.{init_part}, root_ptr, frozen_at);
                }

                var result = try self.readSlotPointer(write_mode, Ctx, path, root_ptr, frozen_at);

                // the copy now holds the new root, so commit it
                var reader = self.core.reader();
                try reader.seekTo(scratch_pos);
                const next_root: Slot = @bitCast(try takeInt(&reader.interface, SlotInt, .big));
                try self.commitRoot(next_root, self.randomU64());

                // a path that ends at the root (such as an init or a write) returns
                // a root cursor, so it can be used for later transactions
                if (result.position == scratch_pos) {
                    result = .{ .position = ROOT_HEADER_START, .slot = next_root };
                }
                return result;
            }

            switch (part) {
                .array_list_init => {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    const position = slot_ptr.position orelse return error.CursorNotWriteable;

                    switch (slot_ptr.slot.tag) {
                        .none => {
                            // if slot was empty, insert the new list
                            var writer = self.core.writer();
                            const array_list_start = try self.core.length();
                            const array_list_ptr = array_list_start + byteSizeOf(ArrayListHeader);
                            try writer.seekTo(array_list_start);
                            try writer.interface.writeInt(ArrayListHeaderInt, @bitCast(ArrayListHeader{
                                .ptr = array_list_ptr,
                                .size = 0,
                            }), .big);
                            const array_list_index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                            try writer.interface.writeAll(&array_list_index_block);
                            // make slot point to list
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = array_list_start, .tag = .array_list } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        .array_list => {
                            var reader = self.core.reader();
                            var writer = self.core.writer();

                            var array_list_start = slot_ptr.slot.value;

                            // copy it to the end unless it was made in this transaction
                            if (try self.isOld(array_list_start, frozen_at)) {
                                // read existing block
                                try reader.seekTo(array_list_start);
                                var header: ArrayListHeader = @bitCast(try takeInt(&reader.interface, ArrayListHeaderInt, .big));
                                try reader.seekTo(header.ptr);
                                var array_list_index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                                try reader.interface.readSliceAll(&array_list_index_block);
                                // copy to the end
                                array_list_start = try self.core.length();
                                const next_array_list_ptr = array_list_start + byteSizeOf(ArrayListHeader);
                                header.ptr = next_array_list_ptr;
                                try writer.seekTo(array_list_start);
                                try writer.interface.writeInt(ArrayListHeaderInt, @bitCast(header), .big);
                                try writer.interface.writeAll(&array_list_index_block);
                            }

                            // make slot point to list
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = array_list_start, .tag = .array_list } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        else => return error.UnexpectedTag,
                    }
                },
                .array_list_get => |index| {
                    switch (slot_ptr.slot.tag) {
                        .none => return error.KeyNotFound,
                        .array_list => {},
                        else => return error.UnexpectedTag,
                    }

                    const next_array_list_start = slot_ptr.slot.value;

                    var reader = self.core.reader();
                    try reader.seekTo(next_array_list_start);
                    const header: ArrayListHeader = @bitCast(try takeInt(&reader.interface, ArrayListHeaderInt, .big));
                    if (index >= header.size or index < -@as(i65, header.size)) {
                        return error.KeyNotFound;
                    }

                    const key: u64 = if (index < 0)
                        @intCast(header.size - @abs(index))
                    else
                        @intCast(index);
                    const last_key = header.size - 1;
                    const shift: u6 = @intCast(if (last_key < SLOT_COUNT) 0 else std.math.log(u64, SLOT_COUNT, last_key));
                    const final_slot_ptr = try self.readArrayListSlot(header.ptr, key, shift, write_mode, frozen_at);

                    return self.readSlotPointer(write_mode, Ctx, path[1..], final_slot_ptr, frozen_at);
                },
                .array_list_append => {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (slot_ptr.slot.tag != .array_list) return error.UnexpectedTag;

                    var reader = self.core.reader();
                    const next_array_list_start = slot_ptr.slot.value;

                    // read header
                    try reader.seekTo(next_array_list_start);
                    const orig_header: ArrayListHeader = @bitCast(try takeInt(&reader.interface, ArrayListHeaderInt, .big));

                    // append
                    const append_result = try self.readArrayListSlotAppend(orig_header, write_mode, frozen_at);
                    // update the header before callbacks can freeze it
                    var writer = self.core.writer();
                    try writer.seekTo(next_array_list_start);
                    try writer.interface.writeInt(ArrayListHeaderInt, @bitCast(append_result.header), .big);
                    return self.readSlotPointer(write_mode, Ctx, path[1..], append_result.slot_ptr, frozen_at);
                },
                .array_list_slice => |array_list_slice| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (slot_ptr.slot.tag != .array_list) return error.UnexpectedTag;

                    var reader = self.core.reader();
                    const next_array_list_start = slot_ptr.slot.value;

                    // read header
                    try reader.seekTo(next_array_list_start);
                    const orig_header: ArrayListHeader = @bitCast(try takeInt(&reader.interface, ArrayListHeaderInt, .big));

                    // slice
                    const slice_header = try self.readArrayListSlice(orig_header, array_list_slice.size, frozen_at);
                    // update the header before callbacks can freeze it
                    var writer = self.core.writer();
                    try writer.seekTo(next_array_list_start);
                    try writer.interface.writeInt(ArrayListHeaderInt, @bitCast(slice_header), .big);
                    return self.readSlotPointer(write_mode, Ctx, path[1..], slot_ptr, frozen_at);
                },
                .linked_array_list_init => {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    const position = slot_ptr.position orelse return error.CursorNotWriteable;

                    var writer = self.core.writer();

                    switch (slot_ptr.slot.tag) {
                        .none => {
                            // create an empty tree: a single empty leaf plus a header
                            const root_ptr = try self.writeBTreeNode(.{ .kind = .leaf, .num = 0 });
                            const header_ptr = try self.core.length();
                            try writer.seekTo(header_ptr);
                            try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = root_ptr, .size = 0 }), .big);
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = header_ptr, .tag = .linked_array_list } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        .linked_array_list => {
                            var header_ptr = slot_ptr.slot.value;
                            // copy the header into this transaction unless it was made in it,
                            // so past moments still pointing at the old header are unaffected.
                            // b-tree nodes are always appended, so only the header (updated in
                            // place by later operations in this tx) needs copying.
                            if (try self.isOld(header_ptr, frozen_at)) {
                                var reader = self.core.reader();
                                try reader.seekTo(header_ptr);
                                const header_int = try takeInt(&reader.interface, BTreeHeaderInt, .big);
                                header_ptr = try self.core.length();
                                try writer.seekTo(header_ptr);
                                try writer.interface.writeInt(BTreeHeaderInt, header_int, .big);
                            }
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = header_ptr, .tag = .linked_array_list } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        else => return error.UnexpectedTag,
                    }
                },
                .linked_array_list_get => |index| {
                    switch (slot_ptr.slot.tag) {
                        .none => return error.KeyNotFound,
                        .linked_array_list => {},
                        else => return error.UnexpectedTag,
                    }

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));
                    if (index >= header.size or index < -@as(i65, header.size)) {
                        return error.KeyNotFound;
                    }
                    const rank: u64 = if (index < 0)
                        @intCast(header.size - @abs(index))
                    else
                        @intCast(index);

                    if (write_mode == .read_only) {
                        const final_slot_ptr = try self.descendByRank(header.root_ptr, rank, BTREE_BRANCH_BLOCK_SIZE);
                        return try self.readSlotPointer(write_mode, Ctx, path[1..], final_slot_ptr, frozen_at);
                    } else {
                        // path-copy down to the value slot so the write is persistent
                        const write_slot = try self.btreeGetForWrite(header.root_ptr, rank, frozen_at, 0);
                        // update the header before callbacks can freeze it
                        if (write_slot.node_ptr != header.root_ptr) {
                            var writer = self.core.writer();
                            try writer.seekTo(header_ptr);
                            try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = write_slot.node_ptr, .size = header.size }), .big);
                        }
                        return self.readSlotPointer(write_mode, Ctx, path[1..], .{ .position = write_slot.value_position, .slot = write_slot.slot }, frozen_at);
                    }
                },
                .linked_array_list_append => {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (slot_ptr.slot.tag != .linked_array_list) return error.UnexpectedTag;

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));
                    const new_size = std.math.add(u64, header.size, 1) catch return error.Overflow;

                    const result = try self.btreeInsert(header.root_ptr, header.size, frozen_at, 0);
                    const new_root_ptr = try self.btreeGrowRoot(result);

                    // update the header before filling in the value, so that a failure
                    // in the rest of the path leaves the tree and header consistent
                    var writer = self.core.writer();
                    try writer.seekTo(header_ptr);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = new_root_ptr, .size = new_size }), .big);

                    // fill in the value via the rest of the path
                    return self.readSlotPointer(write_mode, Ctx, path[1..], .{ .position = result.value_position, .slot = .{} }, frozen_at);
                },
                .linked_array_list_slice => |linked_array_list_slice| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (slot_ptr.slot.tag != .linked_array_list) return error.UnexpectedTag;

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));

                    // bounds-checked without overflow (offset + size could wrap)
                    if (linked_array_list_slice.offset > header.size or
                        linked_array_list_slice.size > header.size - linked_array_list_slice.offset)
                    {
                        return error.KeyNotFound;
                    }

                    // slice = drop [0, offset) then keep [0, size) of what's left
                    const after_offset = try self.btreeSplit(header.root_ptr, linked_array_list_slice.offset, 0);
                    const sliced = try self.btreeSplit(after_offset.right, linked_array_list_slice.size, 0);
                    const new_root_ptr = sliced.left;

                    // update the header before recursing into the rest of the path, so
                    // that a failure there leaves the tree and header consistent
                    var writer = self.core.writer();
                    try writer.seekTo(header_ptr);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = new_root_ptr, .size = linked_array_list_slice.size }), .big);

                    return self.readSlotPointer(write_mode, Ctx, path[1..], slot_ptr, frozen_at);
                },
                .linked_array_list_concat => |linked_array_list_concat| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (slot_ptr.slot.tag != .linked_array_list) return error.UnexpectedTag;

                    if (linked_array_list_concat.list.tag != .linked_array_list) return error.UnexpectedTag;

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header_a: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));
                    try reader.seekTo(linked_array_list_concat.list.value);
                    const header_b: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));
                    const new_size = std.math.add(u64, header_a.size, header_b.size) catch return error.Overflow;

                    // the join result shares subtrees with both operands (and the
                    // second operand stays live), so freeze everything created so far:
                    // later in-place mutations will then copy those nodes instead of
                    // overwriting a node that is still referenced elsewhere.
                    self.tx_start = try self.core.length();
                    const new_root_ptr = try self.btreeJoin(header_a.root_ptr, header_b.root_ptr);

                    // update the header before recursing into the rest of the path, so
                    // that a failure there leaves the tree and header consistent
                    var writer = self.core.writer();
                    try writer.seekTo(header_ptr);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = new_root_ptr, .size = new_size }), .big);

                    return self.readSlotPointer(write_mode, Ctx, path[1..], slot_ptr, frozen_at);
                },
                .linked_array_list_insert => |index| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (slot_ptr.slot.tag != .linked_array_list) return error.UnexpectedTag;

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));
                    const new_size = std.math.add(u64, header.size, 1) catch return error.Overflow;

                    if (index >= header.size or index < -@as(i65, header.size)) {
                        return error.KeyNotFound;
                    }
                    const rank: u64 = if (index < 0)
                        @intCast(header.size - @abs(index))
                    else
                        @intCast(index);

                    const result = try self.btreeInsert(header.root_ptr, rank, frozen_at, 0);
                    const new_root_ptr = try self.btreeGrowRoot(result);

                    // update the header before filling in the value, so that a failure
                    // in the rest of the path leaves the tree and header consistent
                    var writer = self.core.writer();
                    try writer.seekTo(header_ptr);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = new_root_ptr, .size = new_size }), .big);

                    return self.readSlotPointer(write_mode, Ctx, path[1..], .{ .position = result.value_position, .slot = .{} }, frozen_at);
                },
                .linked_array_list_remove => |index| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (slot_ptr.slot.tag != .linked_array_list) return error.UnexpectedTag;

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));

                    if (index >= header.size or index < -@as(i65, header.size)) {
                        return error.KeyNotFound;
                    }
                    const rank: u64 = if (index < 0)
                        @intCast(header.size - @abs(index))
                    else
                        @intCast(index);

                    const new_root_ptr = if (header.size == 1) try self.btreeNewRoot() else blk: {
                        var root = try self.btreeRemove(header.root_ptr, rank, frozen_at, 0);
                        var root_ptr = try self.btreeWriteNode(root, header.root_ptr, frozen_at);
                        // a root left with one child is replaced by it
                        while (root.kind == .branch and root.num == 1) {
                            root_ptr = root.children[0].value;
                            root = try self.readBTreeNode(root_ptr);
                        }
                        break :blk root_ptr;
                    };

                    // update the header before recursing into the rest of the path, so
                    // that a failure there leaves the tree and header consistent
                    var writer = self.core.writer();
                    try writer.seekTo(header_ptr);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = new_root_ptr, .size = header.size - 1 }), .big);

                    return self.readSlotPointer(write_mode, Ctx, path[1..], slot_ptr, frozen_at);
                },
                .hash_map_init => |hash_map_init| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    const tag: Tag = if (hash_map_init.counted)
                        (if (hash_map_init.set) .counted_hash_set else .counted_hash_map)
                    else
                        (if (hash_map_init.set) .hash_set else .hash_map);

                    const position = slot_ptr.position orelse return error.CursorNotWriteable;

                    switch (slot_ptr.slot.tag) {
                        .none => {
                            // if slot was empty, insert the new map
                            var writer = self.core.writer();
                            const map_start = try self.core.length();
                            try writer.seekTo(map_start);
                            if (hash_map_init.counted) {
                                try writer.interface.writeInt(u64, 0, .big);
                            }
                            const map_index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                            try writer.interface.writeAll(&map_index_block);
                            // make slot point to map
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = map_start, .tag = tag } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        .hash_map, .hash_set, .counted_hash_map, .counted_hash_set => {
                            if (hash_map_init.counted) {
                                switch (slot_ptr.slot.tag) {
                                    .counted_hash_map, .counted_hash_set => {},
                                    else => return error.UnexpectedTag,
                                }
                            } else {
                                switch (slot_ptr.slot.tag) {
                                    .hash_map, .hash_set => {},
                                    else => return error.UnexpectedTag,
                                }
                            }

                            var reader = self.core.reader();
                            var writer = self.core.writer();

                            var map_start = slot_ptr.slot.value;

                            // copy it to the end unless it was made in this transaction
                            if (try self.isOld(map_start, frozen_at)) {
                                // read existing block
                                try reader.seekTo(map_start);
                                const map_count_maybe = if (hash_map_init.counted) try takeInt(&reader.interface, u64, .big) else null;
                                var map_index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                                try reader.interface.readSliceAll(&map_index_block);
                                // copy to the end
                                map_start = try self.core.length();
                                try writer.seekTo(map_start);
                                if (map_count_maybe) |map_count| try writer.interface.writeInt(u64, map_count, .big);
                                try writer.interface.writeAll(&map_index_block);
                            }

                            // make slot point to map
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = map_start, .tag = tag } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        else => return error.UnexpectedTag,
                    }
                },
                .hash_map_get => |hash_map_get| {
                    var counted = false;
                    switch (slot_ptr.slot.tag) {
                        .none => return error.KeyNotFound,
                        .hash_map, .hash_set => {},
                        .counted_hash_map, .counted_hash_set => counted = true,
                        else => return error.UnexpectedTag,
                    }

                    const index_pos = if (counted) slot_ptr.slot.value + byteSizeOf(u64) else slot_ptr.slot.value;

                    const res = switch (hash_map_get) {
                        .kv_pair => |kv_pair| try self.readMapSlot(index_pos, kv_pair, 0, write_mode, .kv_pair, frozen_at),
                        .key => |key| try self.readMapSlot(index_pos, key, 0, write_mode, .key, frozen_at),
                        .value => |value| try self.readMapSlot(index_pos, value, 0, write_mode, .value, frozen_at),
                    };

                    if (write_mode == .read_write and counted and res.is_empty) {
                        var reader = self.core.reader();
                        var writer = self.core.writer();
                        try reader.seekTo(slot_ptr.slot.value);
                        const map_count = try takeInt(&reader.interface, u64, .big);
                        try writer.seekTo(slot_ptr.slot.value);
                        try writer.interface.writeInt(u64, map_count + 1, .big);
                    }

                    return self.readSlotPointer(write_mode, Ctx, path[1..], res.slot_ptr, frozen_at);
                },
                .hash_map_remove => |key_hash| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    var counted = false;
                    switch (slot_ptr.slot.tag) {
                        .none => return error.KeyNotFound,
                        .hash_map, .hash_set => {},
                        .counted_hash_map, .counted_hash_set => counted = true,
                        else => return error.UnexpectedTag,
                    }

                    const index_pos = if (counted) slot_ptr.slot.value + byteSizeOf(u64) else slot_ptr.slot.value;

                    var key_found = true;
                    _ = self.removeMapSlot(index_pos, key_hash, 0, frozen_at) catch |err| switch (err) {
                        error.KeyNotFound => key_found = false,
                        else => |e| return e,
                    };

                    if (write_mode == .read_write and counted and key_found) {
                        var reader = self.core.reader();
                        var writer = self.core.writer();
                        try reader.seekTo(slot_ptr.slot.value);
                        const map_count = try takeInt(&reader.interface, u64, .big);
                        try writer.seekTo(slot_ptr.slot.value);
                        try writer.interface.writeInt(u64, map_count - 1, .big);
                    }

                    if (!key_found) return error.KeyNotFound;

                    return slot_ptr;
                },
                .sorted_map_init => |opts| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;
                    const position = slot_ptr.position orelse return error.CursorNotWriteable;
                    const tag: Tag = if (opts.set) .sorted_set else .sorted_map;
                    var writer = self.core.writer();
                    switch (slot_ptr.slot.tag) {
                        .none => {
                            const root_ptr = try self.writeSortedNode(.{ .kind = .leaf, .num = 0 });
                            const header_ptr = try self.core.length();
                            try writer.seekTo(header_ptr);
                            try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = root_ptr, .size = 0 }), .big);
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = header_ptr, .tag = tag } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        .sorted_map, .sorted_set => {
                            var header_ptr = slot_ptr.slot.value;
                            // copy the header into this transaction unless it was made in it
                            if (try self.isOld(header_ptr, frozen_at)) {
                                var reader = self.core.reader();
                                try reader.seekTo(header_ptr);
                                const header_int = try takeInt(&reader.interface, BTreeHeaderInt, .big);
                                header_ptr = try self.core.length();
                                try writer.seekTo(header_ptr);
                                try writer.interface.writeInt(BTreeHeaderInt, header_int, .big);
                            }
                            const next_slot_ptr = SlotPointer{ .position = position, .slot = .{ .value = header_ptr, .tag = tag } };
                            try writer.seekTo(position);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot_ptr.slot), .big);
                            return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                        },
                        else => return error.UnexpectedTag,
                    }
                },
                .sorted_map_get => |sorted_map_get| {
                    switch (slot_ptr.slot.tag) {
                        .none => return error.KeyNotFound,
                        .sorted_map, .sorted_set => {},
                        else => return error.UnexpectedTag,
                    }

                    const target: HashMapSlotKind = sorted_map_get;
                    const key: []const u8 = switch (sorted_map_get) {
                        .kv_pair => |k| k,
                        .key => |k| k,
                        .value => |k| k,
                    };

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));

                    if (write_mode == .read_only) {
                        const entry = (try self.sortedGet(header.root_ptr, key)) orelse return error.KeyNotFound;
                        const target_slot = try self.sortedTargetSlot(entry, target);
                        return self.readSlotPointer(write_mode, Ctx, path[1..], target_slot, frozen_at);
                    } else {
                        // only a set that is just touching the key can leave out the value
                        const key_only = slot_ptr.slot.tag == .sorted_set and target == .key;
                        const result = try self.sortedPut(header.root_ptr, key, key_only, frozen_at, 0);
                        const new_root_ptr = try self.sortedGrowRoot(result);

                        // update the header before filling in the value, so that a
                        // failure in the rest of the path leaves the tree and header
                        // consistent (the entry exists with an empty value) rather
                        // than inserted-but-uncounted
                        var writer = self.core.writer();
                        try writer.seekTo(header_ptr);
                        try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = new_root_ptr, .size = header.size + @as(u64, if (result.added) 1 else 0) }), .big);

                        const target_slot = try self.sortedTargetSlot(result.entry, target);
                        return self.readSlotPointer(write_mode, Ctx, path[1..], target_slot, frozen_at);
                    }
                },
                .sorted_map_get_index => |index| {
                    if (write_mode == .read_write) return error.WriteNotAllowed;

                    switch (slot_ptr.slot.tag) {
                        .none => return error.KeyNotFound,
                        .sorted_map, .sorted_set => {},
                        else => return error.UnexpectedTag,
                    }

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));

                    if (index >= header.size or index < -@as(i65, header.size)) {
                        return error.KeyNotFound;
                    }
                    const rank: u64 = if (index < 0)
                        @intCast(header.size - @abs(index))
                    else
                        @intCast(index);

                    // return the entry so the caller can read key and value
                    const target_slot = try self.descendByRank(header.root_ptr, rank, SORTED_BRANCH_BLOCK_SIZE);
                    return self.readSlotPointer(write_mode, Ctx, path[1..], target_slot, frozen_at);
                },
                .sorted_map_remove => |key| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    switch (slot_ptr.slot.tag) {
                        .none => return error.KeyNotFound,
                        .sorted_map, .sorted_set => {},
                        else => return error.UnexpectedTag,
                    }

                    const header_ptr = slot_ptr.slot.value;
                    var reader = self.core.reader();
                    try reader.seekTo(header_ptr);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));

                    const result = try self.sortedRemove(header.root_ptr, key, frozen_at, 0);
                    if (!result.found) return error.KeyNotFound;

                    var writer = self.core.writer();
                    try writer.seekTo(header_ptr);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{ .root_ptr = result.node_ptr, .size = header.size - 1 }), .big);

                    return slot_ptr;
                },
                .write => |data| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    const position = slot_ptr.position orelse return error.CursorNotWriteable;

                    var core_writer = self.core.writer();

                    var slot: Slot = write_switch: switch (data) {
                        .slot => |slot_maybe| slot_maybe orelse .{ .tag = .none },
                        .uint => |uint| .{ .value = uint, .tag = .uint },
                        .int => |int| .{ .value = @bitCast(int), .tag = .int },
                        .float => |float| .{ .value = @bitCast(float), .tag = .float },
                        .bytes => |bytes| continue :write_switch .{ .bytes_object = .{ .value = bytes } },
                        .bytes_object => |bytes| blk: {
                            if (bytes.isShort()) {
                                var value: [byteSizeOf(u64)]u8 = @splat(0);
                                @memcpy(value[0..bytes.value.len], bytes.value);
                                if (bytes.format_tag) |format_tag| {
                                    @memcpy(value[value.len - 2 ..], &format_tag);
                                }
                                const value_int = std.mem.readInt(u64, &value, .big);
                                break :blk .{ .value = value_int, .tag = .short_bytes, .full = bytes.format_tag != null };
                            } else {
                                var next_cursor = Cursor(.read_write){
                                    .slot_ptr = slot_ptr,
                                    .db = self,
                                };
                                var writer = try next_cursor.writer(&.{});
                                writer.format_tag = bytes.format_tag; // the writer will write the format tag when finish is called
                                try writer.interface.writeAll(bytes.value);
                                try writer.finish();
                                break :blk writer.slot;
                            }
                        },
                    };

                    // this bit allows us to distinguish between a slot explicitly set to .none
                    // and a slot that hasn't been set yet
                    if (slot.tag == .none) {
                        slot.full = true;
                    }

                    try core_writer.seekTo(position);
                    try core_writer.interface.writeInt(SlotInt, @bitCast(slot), .big);

                    const next_slot_ptr = SlotPointer{ .position = slot_ptr.position, .slot = slot };
                    return self.readSlotPointer(write_mode, Ctx, path[1..], next_slot_ptr, frozen_at);
                },
                .ctx => |ctx| {
                    if (write_mode == .read_only) return error.WriteNotAllowed;

                    if (path.len > 1) return error.PathPartMustBeAtEnd;

                    if (@TypeOf(ctx) == void) {
                        return error.NotImplemented;
                    } else {
                        var next_cursor = Cursor(.read_write){
                            .slot_ptr = slot_ptr,
                            .db = self,
                            .frozen_at = frozen_at,
                        };
                        try ctx.run(&next_cursor);
                        return next_cursor.slot_ptr;
                    }
                },
            }
        }

        // hash_map

        const HashMapGetResult = struct {
            slot_ptr: SlotPointer,
            is_empty: bool,
        };

        fn readMapSlot(self: *Database(db_kind, HashInt), index_pos: u64, key_hash: HashInt, key_offset: u16, comptime write_mode: WriteMode, target: HashMapSlotKind, frozen_at: u64) !HashMapGetResult {
            if (key_offset >= (HASH_SIZE * 8) / BIT_COUNT) {
                return error.KeyOffsetExceeded;
            }

            var reader = self.core.reader();
            var writer = self.core.writer();

            const i: u4 = @intCast((key_hash >> @intCast(key_offset * BIT_COUNT)) & MASK);
            const slot_pos = index_pos + (byteSizeOf(Slot) * i);
            try reader.seekTo(slot_pos);
            const slot: Slot = @bitCast(try takeInt(&reader.interface, SlotInt, .big));
            try slot.tag.validate();

            const ptr = slot.value;

            switch (slot.tag) {
                .none => {
                    switch (write_mode) {
                        .read_only => return error.KeyNotFound,
                        .read_write => {
                            // write hash and key/val slots
                            const hash_pos = try self.core.length();
                            const key_slot_pos = hash_pos + byteSizeOf(HashInt);
                            const value_slot_pos = key_slot_pos + byteSizeOf(Slot);
                            const kv_pair = KeyValuePair{
                                .value_slot = @bitCast(@as(SlotInt, 0)),
                                .key_slot = @bitCast(@as(SlotInt, 0)),
                                .hash = key_hash,
                            };
                            try writer.seekTo(hash_pos);
                            try writer.interface.writeInt(KeyValuePairInt, @bitCast(kv_pair), .big);

                            // point slot to hash pos
                            const next_slot = Slot{ .value = hash_pos, .tag = .kv_pair };
                            try writer.seekTo(slot_pos);
                            try writer.interface.writeInt(SlotInt, @bitCast(next_slot), .big);

                            return .{
                                .slot_ptr = switch (target) {
                                    .kv_pair => SlotPointer{ .position = slot_pos, .slot = next_slot },
                                    .key => SlotPointer{ .position = key_slot_pos, .slot = kv_pair.key_slot },
                                    .value => SlotPointer{ .position = value_slot_pos, .slot = kv_pair.value_slot },
                                },
                                .is_empty = true,
                            };
                        },
                    }
                },
                .index => {
                    var next_ptr = ptr;
                    if (write_mode == .read_write) {
                        next_ptr = try self.copyIndexBlockIfOld(ptr, frozen_at);
                        if (next_ptr != ptr) {
                            // make slot point to the copied block
                            try writer.seekTo(slot_pos);
                            try writer.interface.writeInt(SlotInt, @bitCast(Slot{ .value = next_ptr, .tag = .index }), .big);
                        }
                    }
                    return self.readMapSlot(next_ptr, key_hash, key_offset + 1, write_mode, target, frozen_at);
                },
                .kv_pair => {
                    try reader.seekTo(ptr);
                    const kv_pair: KeyValuePair = @bitCast(try takeInt(&reader.interface, KeyValuePairInt, .big));
                    try kv_pair.key_slot.tag.validate();
                    try kv_pair.value_slot.tag.validate();

                    if (kv_pair.hash == key_hash) {
                        if (write_mode == .read_write) {
                            if (try self.isOld(ptr, frozen_at)) {
                                // write hash and key/val slots
                                const hash_pos = try self.core.length();
                                const key_slot_pos = hash_pos + byteSizeOf(HashInt);
                                const value_slot_pos = key_slot_pos + byteSizeOf(Slot);
                                try writer.seekTo(hash_pos);
                                try writer.interface.writeInt(KeyValuePairInt, @bitCast(kv_pair), .big);

                                // point slot to hash pos
                                const next_slot = Slot{ .value = hash_pos, .tag = .kv_pair };
                                try writer.seekTo(slot_pos);
                                try writer.interface.writeInt(SlotInt, @bitCast(next_slot), .big);

                                return .{
                                    .slot_ptr = switch (target) {
                                        .kv_pair => SlotPointer{ .position = slot_pos, .slot = next_slot },
                                        .key => SlotPointer{ .position = key_slot_pos, .slot = kv_pair.key_slot },
                                        .value => SlotPointer{ .position = value_slot_pos, .slot = kv_pair.value_slot },
                                    },
                                    .is_empty = false,
                                };
                            }
                        }

                        const key_slot_pos = ptr + byteSizeOf(HashInt);
                        const value_slot_pos = key_slot_pos + byteSizeOf(Slot);
                        return .{
                            .slot_ptr = switch (target) {
                                .kv_pair => SlotPointer{ .position = slot_pos, .slot = slot },
                                .key => SlotPointer{ .position = key_slot_pos, .slot = kv_pair.key_slot },
                                .value => SlotPointer{ .position = value_slot_pos, .slot = kv_pair.value_slot },
                            },
                            .is_empty = false,
                        };
                    } else {
                        switch (write_mode) {
                            .read_only => return error.KeyNotFound,
                            .read_write => {
                                // append new index block
                                if (key_offset + 1 >= (HASH_SIZE * 8) / BIT_COUNT) {
                                    return error.KeyOffsetExceeded;
                                }
                                const next_i: u4 = @intCast((kv_pair.hash >> @intCast((key_offset + 1) * BIT_COUNT)) & MASK);
                                const next_index_pos = try self.core.length();
                                var index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                                try writer.seekTo(next_index_pos);
                                try writer.interface.writeAll(&index_block);
                                try writer.seekTo(next_index_pos + (byteSizeOf(Slot) * next_i));
                                try writer.interface.writeInt(SlotInt, @bitCast(slot), .big);
                                const res = try self.readMapSlot(next_index_pos, key_hash, key_offset + 1, write_mode, target, frozen_at);
                                try writer.seekTo(slot_pos);
                                try writer.interface.writeInt(SlotInt, @bitCast(Slot{ .value = next_index_pos, .tag = .index }), .big);
                                return res;
                            },
                        }
                    }
                },
                else => return error.UnexpectedTag,
            }
        }

        fn removeMapSlot(self: *Database(db_kind, HashInt), index_pos: u64, key_hash: HashInt, key_offset: u16, frozen_at: u64) !Slot {
            if (key_offset >= (HASH_SIZE * 8) / BIT_COUNT) {
                return error.KeyOffsetExceeded;
            }

            var reader = self.core.reader();
            var writer = self.core.writer();

            // read block
            var slot_block: [SLOT_COUNT]Slot = @splat(.{});
            try reader.seekTo(index_pos);
            var index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
            try reader.interface.readSliceAll(&index_block);
            var block_reader = std.Io.Reader.fixed(&index_block);
            for (&slot_block) |*block_slot| {
                block_slot.* = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                try block_slot.tag.validate();
            }

            // get the current slot
            const i: u4 = @intCast((key_hash >> @intCast(key_offset * BIT_COUNT)) & MASK);
            const slot_pos = index_pos + (byteSizeOf(Slot) * i);
            const slot = slot_block[i];

            // get the slot that will replace the current slot
            const next_slot: Slot = switch (slot.tag) {
                .none => return error.KeyNotFound,
                .index => try self.removeMapSlot(slot.value, key_hash, key_offset + 1, frozen_at),
                .kv_pair => blk: {
                    try reader.seekTo(slot.value);
                    const kv_pair: KeyValuePair = @bitCast(try takeInt(&reader.interface, KeyValuePairInt, .big));
                    try kv_pair.key_slot.tag.validate();
                    try kv_pair.value_slot.tag.validate();
                    if (kv_pair.hash == key_hash) {
                        break :blk .{ .tag = .none };
                    } else {
                        return error.KeyNotFound;
                    }
                },
                else => return error.UnexpectedTag,
            };

            // if we're the root node, just write the new slot and finish
            if (key_offset == 0) {
                try writer.seekTo(slot_pos);
                try writer.interface.writeInt(SlotInt, @bitCast(next_slot), .big);
                return .{ .value = index_pos, .tag = .index };
            }

            // get slot to return if there is only one used slot
            // in this index block
            var slot_to_return_maybe: ?Slot = .{ .tag = .none };
            slot_block[i] = next_slot;
            for (slot_block) |block_slot| {
                if (block_slot.tag == .none) continue;

                // if there is already a slot to return, that
                // means there is more than one used slot in this
                // index block, so we can't return just a single slot
                if (slot_to_return_maybe) |slot_to_return| {
                    if (slot_to_return.tag != .none) {
                        slot_to_return_maybe = null;
                        break;
                    }
                }

                slot_to_return_maybe = block_slot;
            }

            // if there were either no used slots, or a single .kv_pair
            // slot, this index block doesn't need to exist anymore
            if (slot_to_return_maybe) |slot_to_return| {
                switch (slot_to_return.tag) {
                    .none, .kv_pair => return slot_to_return,
                    else => {},
                }
            }

            // there was more than one used slot, or a single .index slot,
            // so we must keep this index block. update the slot in it,
            // copying the block first unless it belongs to this transaction.
            const next_index_pos = try self.copyIndexBlockIfOld(index_pos, frozen_at);
            try writer.seekTo(next_index_pos + (byteSizeOf(Slot) * i));
            try writer.interface.writeInt(SlotInt, @bitCast(next_slot), .big);
            return .{ .value = next_index_pos, .tag = .index };
        }

        // array_list

        const ArrayListAppendResult = struct {
            header: ArrayListHeader,
            slot_ptr: SlotPointer,
        };

        fn readArrayListSlotAppend(self: *Database(db_kind, HashInt), header: ArrayListHeader, comptime write_mode: WriteMode, frozen_at: u64) !ArrayListAppendResult {
            var writer = self.core.writer();

            var index_pos = header.ptr;

            const key = header.size;

            const prev_shift: u6 = @intCast(if (key < SLOT_COUNT) 0 else std.math.log(u64, SLOT_COUNT, key - 1));
            const next_shift: u6 = @intCast(if (key < SLOT_COUNT) 0 else std.math.log(u64, SLOT_COUNT, key));

            if (prev_shift != next_shift) {
                // root overflow
                const next_index_pos = try self.core.length();
                var index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                try writer.seekTo(next_index_pos);
                try writer.interface.writeAll(&index_block);
                try writer.seekTo(next_index_pos);
                try writer.interface.writeInt(SlotInt, @bitCast(Slot{ .value = index_pos, .tag = .index }), .big);
                index_pos = next_index_pos;
            }

            var slot_ptr = try self.readArrayListSlot(index_pos, key, next_shift, write_mode, frozen_at);
            // clear values left by a rollback or slice. the slot is written as a `.none`
            // slot marked `full`, so it counts as an element even if nothing is written to it.
            slot_ptr.slot = .{};
            try writer.seekTo(slot_ptr.position orelse unreachable);
            try writer.interface.writeInt(SlotInt, @bitCast(Slot{ .full = true }), .big);

            return .{
                .header = .{
                    .ptr = index_pos,
                    .size = header.size + 1,
                },
                .slot_ptr = slot_ptr,
            };
        }

        fn readArrayListSlot(self: *Database(db_kind, HashInt), index_pos: u64, key: u64, shift: u6, comptime write_mode: WriteMode, frozen_at: u64) !SlotPointer {
            if (shift >= MAX_BRANCH_LENGTH) return error.MaxShiftExceeded;

            var reader = self.core.reader();

            const i: u4 = @intCast(key >> (shift * BIT_COUNT) & MASK);
            const slot_pos = index_pos + (byteSizeOf(Slot) * i);
            try reader.seekTo(slot_pos);
            const slot: Slot = @bitCast(try takeInt(&reader.interface, SlotInt, .big));
            try slot.tag.validate();

            if (shift == 0) {
                return SlotPointer{ .position = slot_pos, .slot = slot };
            }

            const ptr = slot.value;

            switch (slot.tag) {
                .none => {
                    switch (write_mode) {
                        .read_only => return error.KeyNotFound,
                        .read_write => {
                            var writer = self.core.writer();
                            const next_index_pos = try self.core.length();
                            var index_block: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                            try writer.seekTo(next_index_pos);
                            try writer.interface.writeAll(&index_block);
                            try writer.seekTo(slot_pos);
                            try writer.interface.writeInt(SlotInt, @bitCast(Slot{ .value = next_index_pos, .tag = .index }), .big);
                            return try self.readArrayListSlot(next_index_pos, key, shift - 1, write_mode, frozen_at);
                        },
                    }
                },
                .index => {
                    var next_ptr = ptr;
                    if (write_mode == .read_write) {
                        next_ptr = try self.copyIndexBlockIfOld(ptr, frozen_at);
                        if (next_ptr != ptr) {
                            // make slot point to the copied block
                            var writer = self.core.writer();
                            try writer.seekTo(slot_pos);
                            try writer.interface.writeInt(SlotInt, @bitCast(Slot{ .value = next_ptr, .tag = .index }), .big);
                        }
                    }
                    return self.readArrayListSlot(next_ptr, key, shift - 1, write_mode, frozen_at);
                },
                else => return error.UnexpectedTag,
            }
        }

        fn readArrayListSlice(self: *Database(db_kind, HashInt), header: ArrayListHeader, size: u64, frozen_at: u64) !ArrayListHeader {
            var core_reader = self.core.reader();

            if (size > header.size) {
                return error.KeyNotFound;
            }

            const prev_shift: u6 = @intCast(if (header.size < SLOT_COUNT + 1) 0 else std.math.log(u64, SLOT_COUNT, header.size - 1));
            const next_shift: u6 = @intCast(if (size < SLOT_COUNT + 1) 0 else std.math.log(u64, SLOT_COUNT, size - 1));

            if (prev_shift == next_shift) {
                // the root node doesn't need to change
                return .{
                    .ptr = header.ptr,
                    .size = size,
                };
            } else {
                // keep following the first slot until we are at the correct shift
                var shift = prev_shift;
                var index_pos = header.ptr;
                while (shift > next_shift) {
                    try core_reader.seekTo(index_pos);
                    const slot: Slot = @bitCast(try takeInt(&core_reader.interface, SlotInt, .big));
                    try slot.tag.validate();
                    shift -= 1;
                    index_pos = slot.value;
                }

                // the new root may still belong to a past moment. unlike child
                // nodes, root nodes are written directly, so copy it now.
                index_pos = try self.copyIndexBlockIfOld(index_pos, frozen_at);
                return .{
                    .ptr = index_pos,
                    .size = size,
                };
            }
        }

        // b-tree

        fn readBTreeNode(self: *Database(db_kind, HashInt), ptr: u64) !BTreeNode {
            // read the whole block at once, so a file-based db doesn't need a system
            // call per field. a leaf may be at the end of the db, so reading a
            // branch's worth of bytes can come up short.
            var block: [BTREE_BRANCH_BLOCK_SIZE]u8 = undefined;
            var reader = self.core.reader();
            try reader.seekTo(ptr);
            const size = try reader.interface.readSliceShort(&block);
            var block_reader = std.Io.Reader.fixed(block[0..size]);
            const kind_int = try takeInt(&block_reader, u8, .big);
            const kind = std.enums.fromInt(BTreeNodeKind, kind_int) orelse return error.InvalidBTreeNodeKind;
            const num = try takeInt(&block_reader, u8, .big);
            if (num > BTREE_SLOT_COUNT or (kind == .branch and num == 0)) return error.InvalidBTreeNode;
            var node = BTreeNode{ .kind = kind, .num = num };
            switch (kind) {
                .leaf => {
                    for (&node.values) |*s| {
                        s.* = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                        try s.tag.validate();
                    }
                },
                .branch => {
                    for (&node.children) |*s| {
                        s.* = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                        try s.tag.validate();
                    }
                    for (&node.counts) |*c| {
                        c.* = try takeInt(&block_reader, u64, .big);
                    }
                },
            }
            return node;
        }

        // always appends the node as a fresh block and returns its position.
        // b-tree mutations are persistent: every node on the path from the root
        // is rewritten, while untouched subtrees are shared by pointer.
        fn writeBTreeNodeAt(self: *Database(db_kind, HashInt), node: BTreeNode, ptr: u64) !void {
            // write the whole block at once, so a file-based db doesn't need a system
            // call per field
            var block: [BTREE_BRANCH_BLOCK_SIZE]u8 = undefined;
            var block_writer = std.Io.Writer.fixed(&block);
            try block_writer.writeInt(u8, @backingInt(node.kind), .big);
            try block_writer.writeInt(u8, node.num, .big);
            switch (node.kind) {
                .leaf => {
                    for (node.values) |s| try block_writer.writeInt(SlotInt, @bitCast(s), .big);
                },
                .branch => {
                    for (node.children) |s| try block_writer.writeInt(SlotInt, @bitCast(s), .big);
                    for (node.counts) |c| try block_writer.writeInt(u64, c, .big);
                },
            }

            var writer = self.core.writer();
            try writer.seekTo(ptr);
            try writer.interface.writeAll(block_writer.buffered());
        }

        // appends `node` as a fresh block and returns its position.
        fn writeBTreeNode(self: *Database(db_kind, HashInt), node: BTreeNode) !u64 {
            const ptr = try self.core.length();
            try self.writeBTreeNodeAt(node, ptr);
            return ptr;
        }

        // a node is safe to mutate in place when it was created in the current
        // transaction after the writing cursor's freeze point (see `isOld`), since
        // no committed moment and no pre-`concat` sharing can reference it. `concat`
        // advances tx_start (an implicit freeze) precisely so its shared subtrees
        // fall below it here.
        fn btreeReusable(self: *Database(db_kind, HashInt), ptr: u64, frozen_at: u64) bool {
            // nothing can be reused outside a transaction
            const old = self.isOld(ptr, frozen_at) catch return false;
            return !old;
        }

        // write a new version of a node, reusing `old_ptr`'s position in place if
        // that node belongs to this transaction, otherwise appending a copy
        fn btreeWriteNode(self: *Database(db_kind, HashInt), node: BTreeNode, old_ptr: u64, frozen_at: u64) !u64 {
            if (self.btreeReusable(old_ptr, frozen_at)) {
                try self.writeBTreeNodeAt(node, old_ptr);
                return old_ptr;
            }
            return try self.writeBTreeNode(node);
        }

        // descend to the slot at the given rank (0-based), decoding only the counts
        // and slot needed from each node. linked array lists and sorted maps/sets
        // share this because their leaves are identical and their branches start
        // with the children and end with the counts, so only the size differs.
        fn descendByRank(self: *Database(db_kind, HashInt), root_ptr: u64, rank: u64, comptime branch_block_size: usize) !SlotPointer {
            const slot_size = comptime byteSizeOf(Slot);
            const count_size = comptime byteSizeOf(u64);
            const counts_pos = branch_block_size - BTREE_SLOT_COUNT * count_size;
            var reader = self.core.reader();
            var node_ptr = root_ptr;
            var rem = rank;
            for (0..MAX_BTREE_DEPTH) |_| {
                // a leaf may be at the end of the db, so reading a whole
                // branch's worth of bytes can come up short
                var block: [branch_block_size]u8 = undefined;
                try reader.seekTo(node_ptr);
                const size = try reader.interface.readSliceShort(&block);
                if (size < BTREE_LEAF_BLOCK_SIZE) return error.EndOfStream;
                const kind = std.enums.fromInt(BTreeNodeKind, block[0]) orelse return error.InvalidBTreeNodeKind;
                const num = block[1];
                if (num > BTREE_SLOT_COUNT or (kind == .branch and num == 0)) return error.InvalidBTreeNode;
                if (kind == .branch and size < branch_block_size) return error.EndOfStream;

                var i: usize = 0;
                switch (kind) {
                    .leaf => {
                        if (rem >= num) return error.InvalidBTreeNode;
                        i = @intCast(rem);
                    },
                    .branch => {
                        while (i + 1 < num) : (i += 1) {
                            const count = std.mem.readInt(u64, block[counts_pos + i * count_size ..][0..count_size], .big);
                            if (rem < count) break;
                            rem -= count;
                        }
                    },
                }

                const slot_pos = BTREE_NODE_HEADER_SIZE + i * slot_size;
                const slot: Slot = @bitCast(std.mem.readInt(SlotInt, block[slot_pos..][0..slot_size], .big));
                try slot.tag.validate();
                switch (kind) {
                    .leaf => return .{ .position = node_ptr + slot_pos, .slot = slot },
                    .branch => node_ptr = slot.value,
                }
            } else return error.InvalidBTreeNode;
        }

        // insert a placeholder slot at `rank` within the subtree at node_ptr,
        // writing new nodes along the path. the caller fills in the value at the
        // returned `value_position`.
        fn btreeInsert(self: *Database(db_kind, HashInt), node_ptr: u64, rank: u64, frozen_at: u64, depth: usize) anyerror!BTreeInsertResult {
            if (depth >= MAX_BTREE_DEPTH) return error.InvalidBTreeNode;
            const node = try self.readBTreeNode(node_ptr);
            switch (node.kind) {
                .leaf => {
                    if (rank > node.num) return error.InvalidBTreeNode;
                    // build the entries with a placeholder spliced in at `rank`.
                    // the placeholder is a `.none` slot marked `full` so that, if the
                    // caller never writes a value (e.g. appendCursor), iteration still
                    // counts it as an element rather than skipping it as padding.
                    var vals: [BTREE_SLOT_COUNT + 1]Slot = @splat(.{});
                    const r: usize = @intCast(rank);
                    @memcpy(vals[0..r], node.values[0..r]);
                    vals[r] = .{ .full = true };
                    @memcpy(vals[r + 1 .. node.num + 1], node.values[r..node.num]);
                    const total: usize = node.num + 1;

                    if (total <= BTREE_SLOT_COUNT) {
                        var leaf = BTreeNode{ .kind = .leaf, .num = @intCast(total) };
                        @memcpy(leaf.values[0..total], vals[0..total]);
                        const ptr = try self.btreeWriteNode(leaf, node_ptr, frozen_at);
                        return .{
                            .node_ptr = ptr,
                            .count = total,
                            .value_position = ptr + BTREE_NODE_HEADER_SIZE + r * byteSizeOf(Slot),
                            .split = null,
                        };
                    }

                    // overflow: split into two leaves (reuse this node for the left half)
                    const left_n = BTREE_SPLIT_COUNT;
                    const right_n = total - left_n;
                    var left = BTreeNode{ .kind = .leaf, .num = @intCast(left_n) };
                    @memcpy(left.values[0..left_n], vals[0..left_n]);
                    var right = BTreeNode{ .kind = .leaf, .num = @intCast(right_n) };
                    @memcpy(right.values[0..right_n], vals[left_n..total]);
                    const left_ptr = try self.btreeWriteNode(left, node_ptr, frozen_at);
                    const right_ptr = try self.writeBTreeNode(right);
                    const value_position = if (r < left_n)
                        left_ptr + BTREE_NODE_HEADER_SIZE + r * byteSizeOf(Slot)
                    else
                        right_ptr + BTREE_NODE_HEADER_SIZE + (r - left_n) * byteSizeOf(Slot);
                    return .{
                        .node_ptr = left_ptr,
                        .count = left_n,
                        .value_position = value_position,
                        .split = .{ .node_ptr = right_ptr, .count = right_n },
                    };
                },
                .branch => {
                    // pick the child that contains `rank`
                    var i: u8 = 0;
                    var rem = rank;
                    while (i + 1 < node.num and rem > node.counts[i]) : (i += 1) {
                        rem -= node.counts[i];
                    }
                    const child = try self.btreeInsert(node.children[i].value, rem, frozen_at, depth + 1);

                    // rebuild this branch with the (possibly split) child
                    var children: [BTREE_SLOT_COUNT + 1]Slot = @splat(.{});
                    var counts: [BTREE_SLOT_COUNT + 1]u64 = @splat(0);
                    @memcpy(children[0..node.num], node.children[0..node.num]);
                    @memcpy(counts[0..node.num], node.counts[0..node.num]);
                    children[i] = .{ .value = child.node_ptr, .tag = .index };
                    counts[i] = child.count;
                    var total: usize = node.num;
                    if (child.split) |split| {
                        var j: usize = node.num;
                        while (j > i + 1) : (j -= 1) {
                            children[j] = children[j - 1];
                            counts[j] = counts[j - 1];
                        }
                        children[i + 1] = .{ .value = split.node_ptr, .tag = .index };
                        counts[i + 1] = split.count;
                        total = node.num + 1;
                    }

                    if (total <= BTREE_SLOT_COUNT) {
                        var branch = BTreeNode{ .kind = .branch, .num = @intCast(total) };
                        @memcpy(branch.children[0..total], children[0..total]);
                        @memcpy(branch.counts[0..total], counts[0..total]);
                        const ptr = try self.btreeWriteNode(branch, node_ptr, frozen_at);
                        return .{
                            .node_ptr = ptr,
                            .count = branch.subtreeCount(),
                            .value_position = child.value_position,
                            .split = null,
                        };
                    }

                    // overflow: split into two branches (reuse this node for the left half)
                    const left_n = BTREE_SPLIT_COUNT;
                    const right_n = total - left_n;
                    var left = BTreeNode{ .kind = .branch, .num = @intCast(left_n) };
                    @memcpy(left.children[0..left_n], children[0..left_n]);
                    @memcpy(left.counts[0..left_n], counts[0..left_n]);
                    var right = BTreeNode{ .kind = .branch, .num = @intCast(right_n) };
                    @memcpy(right.children[0..right_n], children[left_n..total]);
                    @memcpy(right.counts[0..right_n], counts[left_n..total]);
                    const left_ptr = try self.btreeWriteNode(left, node_ptr, frozen_at);
                    const right_ptr = try self.writeBTreeNode(right);
                    return .{
                        .node_ptr = left_ptr,
                        .count = left.subtreeCount(),
                        .value_position = child.value_position,
                        .split = .{ .node_ptr = right_ptr, .count = right.subtreeCount() },
                    };
                },
            }
        }

        // create a new, empty tree (a single empty leaf) and return its root pointer
        fn btreeNewRoot(self: *Database(db_kind, HashInt)) !u64 {
            return try self.writeBTreeNode(.{ .kind = .leaf, .num = 0 });
        }

        // turn an insert result into a root pointer, growing the tree a level if
        // the old root split (shares the root-building logic with btreeMakeRoot)
        fn btreeGrowRoot(self: *Database(db_kind, HashInt), result: BTreeInsertResult) !u64 {
            return try self.btreeMakeRoot(.{
                .node_ptr = result.node_ptr,
                .count = result.count,
                .split = if (result.split) |split| .{ .node_ptr = split.node_ptr, .count = split.count } else null,
            });
        }

        const BTreeWriteSlot = struct {
            node_ptr: u64,
            value_position: u64,
            slot: Slot,
        };

        // descend to the value slot at `rank` for writing, copy-on-writing only the
        // nodes that belong to a past transaction. the element count is unchanged,
        // so when the whole path is already this-transaction nothing is rewritten
        // and the caller writes straight into the existing leaf.
        fn btreeGetForWrite(self: *Database(db_kind, HashInt), node_ptr: u64, rank: u64, frozen_at: u64, depth: usize) anyerror!BTreeWriteSlot {
            if (depth >= MAX_BTREE_DEPTH) return error.InvalidBTreeNode;
            const node = try self.readBTreeNode(node_ptr);
            switch (node.kind) {
                .leaf => {
                    if (rank >= node.num) return error.InvalidBTreeNode;
                    const new_ptr = if (self.btreeReusable(node_ptr, frozen_at)) node_ptr else try self.writeBTreeNode(node);
                    return .{
                        .node_ptr = new_ptr,
                        .value_position = new_ptr + BTREE_NODE_HEADER_SIZE + rank * byteSizeOf(Slot),
                        .slot = node.values[@intCast(rank)],
                    };
                },
                .branch => {
                    var i: u8 = 0;
                    var rem = rank;
                    while (i + 1 < node.num and rem >= node.counts[i]) : (i += 1) {
                        rem -= node.counts[i];
                    }
                    const child = try self.btreeGetForWrite(node.children[i].value, rem, frozen_at, depth + 1);
                    // if the child stayed put, this branch is unchanged too
                    if (child.node_ptr == node.children[i].value) {
                        return .{ .node_ptr = node_ptr, .value_position = child.value_position, .slot = child.slot };
                    }
                    var new_node = node;
                    new_node.children[i] = .{ .value = child.node_ptr, .tag = .index };
                    const new_ptr = try self.btreeWriteNode(new_node, node_ptr, frozen_at);
                    return .{ .node_ptr = new_ptr, .value_position = child.value_position, .slot = child.slot };
                },
            }
        }

        // remove the element at `rank` within the subtree at node_ptr, returning
        // the node left behind for the caller to write. an emptied child is
        // dropped and a child left under half full is merged with a neighbor it
        // fits with, so every leaf stays at the same depth.
        fn btreeRemove(self: *Database(db_kind, HashInt), node_ptr: u64, rank: u64, frozen_at: u64, depth: usize) anyerror!BTreeNode {
            if (depth >= MAX_BTREE_DEPTH) return error.InvalidBTreeNode;
            var node = try self.readBTreeNode(node_ptr);
            switch (node.kind) {
                .leaf => {
                    if (rank >= node.num) return error.InvalidBTreeNode;
                    const r: usize = @intCast(rank);
                    std.mem.copyForwards(Slot, node.values[r .. node.num - 1], node.values[r + 1 .. node.num]);
                    node.num -= 1;
                    node.values[node.num] = .{};
                },
                .branch => {
                    var i: u8 = 0;
                    var rem = rank;
                    while (i + 1 < node.num and rem >= node.counts[i]) : (i += 1) {
                        rem -= node.counts[i];
                    }
                    const child_ptr = node.children[i].value;
                    var child = try self.btreeRemove(child_ptr, rem, frozen_at, depth + 1);
                    if (child.num == 0) {
                        btreeDropChild(&node, i);
                        return node;
                    }
                    if (child.num < BTREE_SPLIT_COUNT and node.num > 1) {
                        // the pair is i and its right neighbor, or its left one if it is last
                        const first = if (i + 1 < node.num) i else i - 1;
                        const neighbor = try self.readBTreeNode(node.children[if (first == i) i + 1 else first].value);
                        if (child.num + neighbor.num <= BTREE_SLOT_COUNT) {
                            child = if (first == i) btreeConcatNodes(child, neighbor) else btreeConcatNodes(neighbor, child);
                            btreeDropChild(&node, first + 1);
                            i = first;
                        }
                    }
                    node.children[i] = .{ .value = try self.btreeWriteNode(child, child_ptr, frozen_at), .tag = .index };
                    node.counts[i] = child.subtreeCount();
                },
            }
            return node;
        }

        fn btreeDropChild(branch: *BTreeNode, i: usize) void {
            std.mem.copyForwards(Slot, branch.children[i .. branch.num - 1], branch.children[i + 1 .. branch.num]);
            std.mem.copyForwards(u64, branch.counts[i .. branch.num - 1], branch.counts[i + 1 .. branch.num]);
            branch.num -= 1;
            branch.children[branch.num] = .{};
            branch.counts[branch.num] = 0;
        }

        // two nodes of the same kind whose entries fit in one node, a before b
        fn btreeConcatNodes(a: BTreeNode, b: BTreeNode) BTreeNode {
            var node = a;
            switch (a.kind) {
                .leaf => @memcpy(node.values[a.num .. a.num + b.num], b.values[0..b.num]),
                .branch => {
                    @memcpy(node.children[a.num .. a.num + b.num], b.children[0..b.num]);
                    @memcpy(node.counts[a.num .. a.num + b.num], b.counts[0..b.num]);
                },
            }
            node.num = a.num + b.num;
            return node;
        }

        // join (concat): a true O(log n), structure-sharing concatenation of two
        // trees where every element of `a` precedes every element of `b`. unlike
        // the rebuild helpers above, untouched subtrees are shared by pointer, so
        // concatenating a list with itself stays cheap.

        const BTreeJoinResult = struct {
            node_ptr: u64,
            count: u64,
            // set if assembling overflowed and produced a right sibling
            split: ?struct { node_ptr: u64, count: u64 },
        };

        // height of a tree = number of branch levels above the leaves
        fn btreeHeight(self: *Database(db_kind, HashInt), root_ptr: u64) !u8 {
            var ptr = root_ptr;
            var height: u8 = 0;
            for (0..MAX_BTREE_DEPTH) |_| {
                const node = try self.readBTreeNode(ptr);
                if (node.kind == .leaf) return height;
                height += 1;
                ptr = node.children[0].value;
            } else return error.InvalidBTreeNode;
        }

        fn btreeMakeRoot(self: *Database(db_kind, HashInt), result: BTreeJoinResult) !u64 {
            if (result.split) |split| {
                var root = BTreeNode{ .kind = .branch, .num = 2 };
                root.children[0] = .{ .value = result.node_ptr, .tag = .index };
                root.children[1] = .{ .value = split.node_ptr, .tag = .index };
                root.counts[0] = result.count;
                root.counts[1] = split.count;
                return try self.writeBTreeNode(root);
            }
            return result.node_ptr;
        }

        // write `vals` as one leaf, or split into two balanced leaves if it
        // exceeds the node capacity
        fn btreeAssembleLeaf(self: *Database(db_kind, HashInt), vals: []const Slot) !BTreeJoinResult {
            const total = vals.len;
            if (total <= BTREE_SLOT_COUNT) {
                var leaf = BTreeNode{ .kind = .leaf, .num = @intCast(total) };
                @memcpy(leaf.values[0..total], vals);
                return .{ .node_ptr = try self.writeBTreeNode(leaf), .count = total, .split = null };
            }
            const left_n = total / 2;
            var left = BTreeNode{ .kind = .leaf, .num = @intCast(left_n) };
            @memcpy(left.values[0..left_n], vals[0..left_n]);
            var right = BTreeNode{ .kind = .leaf, .num = @intCast(total - left_n) };
            @memcpy(right.values[0 .. total - left_n], vals[left_n..]);
            return .{
                .node_ptr = try self.writeBTreeNode(left),
                .count = left_n,
                .split = .{ .node_ptr = try self.writeBTreeNode(right), .count = total - left_n },
            };
        }

        // write `children`/`counts` as one branch, or split into two balanced branches
        fn btreeAssembleBranch(self: *Database(db_kind, HashInt), children: []const Slot, counts: []const u64) !BTreeJoinResult {
            const total = children.len;
            if (total <= BTREE_SLOT_COUNT) {
                var branch = BTreeNode{ .kind = .branch, .num = @intCast(total) };
                @memcpy(branch.children[0..total], children);
                @memcpy(branch.counts[0..total], counts);
                return .{ .node_ptr = try self.writeBTreeNode(branch), .count = branch.subtreeCount(), .split = null };
            }
            const left_n = total / 2;
            var left = BTreeNode{ .kind = .branch, .num = @intCast(left_n) };
            @memcpy(left.children[0..left_n], children[0..left_n]);
            @memcpy(left.counts[0..left_n], counts[0..left_n]);
            var right = BTreeNode{ .kind = .branch, .num = @intCast(total - left_n) };
            @memcpy(right.children[0 .. total - left_n], children[left_n..]);
            @memcpy(right.counts[0 .. total - left_n], counts[left_n..]);
            return .{
                .node_ptr = try self.writeBTreeNode(left),
                .count = left.subtreeCount(),
                .split = .{ .node_ptr = try self.writeBTreeNode(right), .count = right.subtreeCount() },
            };
        }

        // merge two nodes of equal height (a precedes b) into one or two nodes
        fn btreeMergeNodes(self: *Database(db_kind, HashInt), a: BTreeNode, b: BTreeNode) !BTreeJoinResult {
            switch (a.kind) {
                .leaf => {
                    var vals: [2 * BTREE_SLOT_COUNT]Slot = undefined;
                    @memcpy(vals[0..a.num], a.values[0..a.num]);
                    @memcpy(vals[a.num .. a.num + b.num], b.values[0..b.num]);
                    return try self.btreeAssembleLeaf(vals[0 .. a.num + b.num]);
                },
                .branch => {
                    var children: [2 * BTREE_SLOT_COUNT]Slot = undefined;
                    var counts: [2 * BTREE_SLOT_COUNT]u64 = undefined;
                    @memcpy(children[0..a.num], a.children[0..a.num]);
                    @memcpy(counts[0..a.num], a.counts[0..a.num]);
                    @memcpy(children[a.num .. a.num + b.num], b.children[0..b.num]);
                    @memcpy(counts[a.num .. a.num + b.num], b.counts[0..b.num]);
                    return try self.btreeAssembleBranch(children[0 .. a.num + b.num], counts[0 .. a.num + b.num]);
                },
            }
        }

        // join b (shorter) into the rightmost spine of a (taller), at height hb
        fn btreeJoinRight(self: *Database(db_kind, HashInt), a_ptr: u64, ha: u8, b_ptr: u64, hb: u8) anyerror!BTreeJoinResult {
            const a = try self.readBTreeNode(a_ptr);
            const last = a.num - 1;
            const sub = if (ha - 1 == hb)
                try self.btreeMergeNodes(try self.readBTreeNode(a.children[last].value), try self.readBTreeNode(b_ptr))
            else
                try self.btreeJoinRight(a.children[last].value, ha - 1, b_ptr, hb);

            var children: [BTREE_SLOT_COUNT + 1]Slot = undefined;
            var counts: [BTREE_SLOT_COUNT + 1]u64 = undefined;
            @memcpy(children[0..a.num], a.children[0..a.num]);
            @memcpy(counts[0..a.num], a.counts[0..a.num]);
            children[last] = .{ .value = sub.node_ptr, .tag = .index };
            counts[last] = sub.count;
            var total: usize = a.num;
            if (sub.split) |split| {
                children[total] = .{ .value = split.node_ptr, .tag = .index };
                counts[total] = split.count;
                total += 1;
            }
            return try self.btreeAssembleBranch(children[0..total], counts[0..total]);
        }

        // join a (shorter) into the leftmost spine of b (taller), at height ha
        fn btreeJoinLeft(self: *Database(db_kind, HashInt), a_ptr: u64, ha: u8, b_ptr: u64, hb: u8) anyerror!BTreeJoinResult {
            const b = try self.readBTreeNode(b_ptr);
            const sub = if (hb - 1 == ha)
                try self.btreeMergeNodes(try self.readBTreeNode(a_ptr), try self.readBTreeNode(b.children[0].value))
            else
                try self.btreeJoinLeft(a_ptr, ha, b.children[0].value, hb - 1);

            var children: [BTREE_SLOT_COUNT + 1]Slot = undefined;
            var counts: [BTREE_SLOT_COUNT + 1]u64 = undefined;
            children[0] = .{ .value = sub.node_ptr, .tag = .index };
            counts[0] = sub.count;
            var head: usize = 1;
            if (sub.split) |split| {
                children[1] = .{ .value = split.node_ptr, .tag = .index };
                counts[1] = split.count;
                head = 2;
            }
            @memcpy(children[head .. head + b.num - 1], b.children[1..b.num]);
            @memcpy(counts[head .. head + b.num - 1], b.counts[1..b.num]);
            return try self.btreeAssembleBranch(children[0 .. head + b.num - 1], counts[0 .. head + b.num - 1]);
        }

        fn btreeJoin(self: *Database(db_kind, HashInt), root_a: u64, root_b: u64) !u64 {
            const ha = try self.btreeHeight(root_a);
            const hb = try self.btreeHeight(root_b);
            const result = if (ha == hb)
                try self.btreeMergeNodes(try self.readBTreeNode(root_a), try self.readBTreeNode(root_b))
            else if (ha > hb)
                try self.btreeJoinRight(root_a, ha, root_b, hb)
            else
                try self.btreeJoinLeft(root_a, ha, root_b, hb);
            return try self.btreeMakeRoot(result);
        }

        // split (used by slice): a true O(log n), structure-sharing
        // split of a tree into [0, rank) and [rank, size). partial nodes along the
        // path are reassembled with join, so the result trees stay balanced.

        const BTreeSplitResult = struct { left: u64, right: u64 };

        // build a tree from a run of sibling children (already height-h-1 subtrees):
        // empty -> a new empty leaf, one -> that child unwrapped, many -> a branch
        fn btreeSubtree(self: *Database(db_kind, HashInt), children: []const Slot, counts: []const u64) !u64 {
            if (children.len == 0) return try self.btreeNewRoot();
            if (children.len == 1) return children[0].value;
            // children.len <= BTREE_SLOT_COUNT here, so this never splits
            const result = try self.btreeAssembleBranch(children, counts);
            return result.node_ptr;
        }

        fn btreeSplit(self: *Database(db_kind, HashInt), root_ptr: u64, rank: u64, depth: usize) anyerror!BTreeSplitResult {
            if (depth >= MAX_BTREE_DEPTH) return error.InvalidBTreeNode;
            const node = try self.readBTreeNode(root_ptr);
            switch (node.kind) {
                .leaf => {
                    if (rank > node.num) return error.InvalidBTreeNode;
                    const r: usize = @intCast(rank);
                    var left = BTreeNode{ .kind = .leaf, .num = @intCast(r) };
                    @memcpy(left.values[0..r], node.values[0..r]);
                    var right = BTreeNode{ .kind = .leaf, .num = @intCast(node.num - r) };
                    @memcpy(right.values[0 .. node.num - r], node.values[r..node.num]);
                    return .{ .left = try self.writeBTreeNode(left), .right = try self.writeBTreeNode(right) };
                },
                .branch => {
                    var i: u8 = 0;
                    var rem = rank;
                    while (i + 1 < node.num and rem > node.counts[i]) : (i += 1) {
                        rem -= node.counts[i];
                    }
                    const child = try self.btreeSplit(node.children[i].value, rem, depth + 1);
                    const left_sub = try self.btreeSubtree(node.children[0..i], node.counts[0..i]);
                    const right_sub = try self.btreeSubtree(node.children[i + 1 .. node.num], node.counts[i + 1 .. node.num]);
                    return .{
                        .left = try self.btreeJoin(left_sub, child.left),
                        .right = try self.btreeJoin(child.right, right_sub),
                    };
                },
            }
        }

        // sorted_map / sorted_set

        fn readSortedNode(self: *Database(db_kind, HashInt), ptr: u64) !SortedNode {
            // read the whole block at once, so a file-based db doesn't need a system
            // call per field. a leaf may be at the end of the db, so reading a
            // branch's worth of bytes can come up short.
            var block: [SORTED_BRANCH_BLOCK_SIZE]u8 = undefined;
            var reader = self.core.reader();
            try reader.seekTo(ptr);
            const size = try reader.interface.readSliceShort(&block);
            var block_reader = std.Io.Reader.fixed(block[0..size]);
            const kind_int = try takeInt(&block_reader, u8, .big);
            const kind = std.enums.fromInt(SortedNodeKind, kind_int) orelse return error.InvalidBTreeNodeKind;
            const num = try takeInt(&block_reader, u8, .big);
            if (num > BTREE_SLOT_COUNT or (kind == .branch and num == 0)) return error.InvalidBTreeNode;
            var node = SortedNode{ .kind = kind, .num = num };
            switch (kind) {
                .leaf => {
                    for (&node.entries) |*s| {
                        s.* = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                        try s.tag.validate();
                    }
                },
                .branch => {
                    for (&node.children) |*s| {
                        s.* = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                        try s.tag.validate();
                    }
                    for (&node.separators) |*s| {
                        s.* = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                        try s.tag.validate();
                    }
                    for (&node.counts) |*c| {
                        c.* = try takeInt(&block_reader, u64, .big);
                    }
                },
            }
            return node;
        }

        fn writeSortedNodeAt(self: *Database(db_kind, HashInt), node: SortedNode, ptr: u64) !void {
            // write the whole block at once, so a file-based db doesn't need a system
            // call per field
            var block: [SORTED_BRANCH_BLOCK_SIZE]u8 = undefined;
            var block_writer = std.Io.Writer.fixed(&block);
            try block_writer.writeInt(u8, @backingInt(node.kind), .big);
            try block_writer.writeInt(u8, node.num, .big);
            switch (node.kind) {
                .leaf => {
                    for (node.entries) |s| try block_writer.writeInt(SlotInt, @bitCast(s), .big);
                },
                .branch => {
                    for (node.children) |s| try block_writer.writeInt(SlotInt, @bitCast(s), .big);
                    for (node.separators) |s| try block_writer.writeInt(SlotInt, @bitCast(s), .big);
                    for (node.counts) |c| try block_writer.writeInt(u64, c, .big);
                },
            }

            var writer = self.core.writer();
            try writer.seekTo(ptr);
            try writer.interface.writeAll(block_writer.buffered());
        }

        fn writeSortedNode(self: *Database(db_kind, HashInt), node: SortedNode) !u64 {
            const ptr = try self.core.length();
            try self.writeSortedNodeAt(node, ptr);
            return ptr;
        }

        // reuse old_ptr's position in place when it belongs to this transaction
        // (mirrors btreeWriteNode / the tx_start path-copying model)
        fn sortedWriteNode(self: *Database(db_kind, HashInt), node: SortedNode, old_ptr: u64, frozen_at: u64) !u64 {
            if (self.btreeReusable(old_ptr, frozen_at)) {
                try self.writeSortedNodeAt(node, old_ptr);
                return old_ptr;
            }
            return try self.writeSortedNode(node);
        }

        // decodes a .kv_pair or .sorted_kv_pair entry. a .sorted_kv_pair has no hash, so it is 0.
        fn decodeKvPair(reader: *std.Io.Reader, tag: Tag) !KeyValuePair {
            const kv_pair: KeyValuePair = switch (tag) {
                .kv_pair => @bitCast(try takeInt(reader, KeyValuePairInt, .big)),
                .sorted_kv_pair => blk: {
                    const pair: SortedKeyValuePair = @bitCast(try takeInt(reader, SortedKeyValuePairInt, .big));
                    break :blk .{ .value_slot = pair.value_slot, .key_slot = pair.key_slot, .hash = 0 };
                },
                else => return error.UnexpectedTag,
            };
            try kv_pair.key_slot.tag.validate();
            try kv_pair.value_slot.tag.validate();
            return kv_pair;
        }

        // encodes a .kv_pair or .sorted_kv_pair entry. a .sorted_kv_pair leaves out the hash.
        fn encodeKvPair(writer: *std.Io.Writer, tag: Tag, kv_pair: KeyValuePair) !void {
            switch (tag) {
                .kv_pair => try writer.writeInt(KeyValuePairInt, @bitCast(kv_pair), .big),
                .sorted_kv_pair => try writer.writeInt(SortedKeyValuePairInt, @bitCast(SortedKeyValuePair{
                    .value_slot = kv_pair.value_slot,
                    .key_slot = kv_pair.key_slot,
                }), .big),
                else => unreachable,
            }
        }

        // reads a key-value entry, which is one of these:
        // 1. a .bytes or .short_bytes slot: the key by itself, stored directly in a
        //    sorted set's leaf. it has no value slot, so its value is empty.
        // 2. a .kv_pair or .sorted_kv_pair slot: a pointer to the key and value.
        // sorted maps and sets can be reinterpreted as each other, so one leaf can
        // contain both. always look at the entry's tag, not the container's. a cursor
        // doesn't know its container, so any bytes can be read as a key-only entry.
        fn readKvPair(self: *Database(db_kind, HashInt), entry: Slot) !KeyValuePair {
            if (isKeyOnlyEntry(entry)) return .{ .value_slot = .{}, .key_slot = entry, .hash = 0 };
            var reader = self.core.reader();
            try reader.seekTo(entry.value);
            return decodeKvPair(&reader.interface, entry.tag);
        }

        // writes a .kv_pair or .sorted_kv_pair entry at the end and returns its slot
        fn writeKvPair(self: *Database(db_kind, HashInt), tag: Tag, kv_pair: KeyValuePair) !Slot {
            const pos = try self.core.length();
            var writer = self.core.writer();
            try writer.seekTo(pos);
            try encodeKvPair(&writer.interface, tag, kv_pair);
            return .{ .value = pos, .tag = tag };
        }

        // lexicographic comparison of the byte key stored at `key_slot` (a bytes or
        // short_bytes slot) against the in-memory `target`. streams external bytes so
        // keys of any length work without allocation.
        fn compareKey(self: *Database(db_kind, HashInt), key_slot: Slot, target: []const u8) !std.math.Order {
            switch (key_slot.tag) {
                .short_bytes => {
                    var buf: [byteSizeOf(u64)]u8 = @splat(0);
                    std.mem.writeInt(u64, &buf, key_slot.value, .big);
                    const total = if (key_slot.full) byteSizeOf(u64) - 2 else byteSizeOf(u64);
                    const len = std.mem.findScalar(u8, buf[0..total], 0) orelse total;
                    return std.mem.order(u8, buf[0..len], target);
                },
                .bytes => {
                    // read the length and the start of the key together, so a key
                    // that fits in one chunk only needs one read
                    var chunk: [256]u8 = undefined;
                    var reader = self.core.reader();
                    try reader.seekTo(key_slot.value);
                    const size = try reader.interface.readSliceShort(&chunk);
                    const len_size = comptime byteSizeOf(u64);
                    if (size < len_size) return error.EndOfStream;
                    var remaining = std.mem.readInt(u64, chunk[0..len_size], .big);
                    var stored: []const u8 = chunk[len_size..size];
                    var rest = target;
                    while (true) {
                        const n: usize = @intCast(@min(stored.len, remaining));
                        const order = std.mem.order(u8, stored[0..n], rest[0..@min(n, rest.len)]);
                        if (order != .eq) return order;
                        rest = rest[n..];
                        remaining -= n;
                        if (remaining == 0) return if (rest.len > 0) .lt else .eq;
                        stored = chunk[0..try reader.interface.readSliceShort(&chunk)];
                        if (stored.len == 0) return error.EndOfStream;
                    }
                },
                else => return error.UnexpectedTag,
            }
        }

        const SortedLeafSearch = struct { index: u8, found: bool };

        // binary search for the child whose subtree may contain `key`: the last
        // child whose separator is <= `key`, or the first child if there is none.
        // separators[0] is an unused sentinel, so it is never compared.
        fn sortedBranchSearch(self: *Database(db_kind, HashInt), node: *const SortedNode, key: []const u8) !u8 {
            var lo: u8 = 1;
            var hi = node.num;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                switch (try self.compareKey(node.separators[mid], key)) {
                    .lt, .eq => lo = mid + 1,
                    .gt => hi = mid,
                }
            }
            return lo - 1;
        }

        // binary search for `key` among a leaf's entries. if it isn't found, the
        // index is where it would be inserted. since keys are unique, the index
        // is the number of entries less than `key` either way.
        fn sortedLeafSearch(self: *Database(db_kind, HashInt), node: *const SortedNode, key: []const u8) !SortedLeafSearch {
            var lo: u8 = 0;
            var hi = node.num;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const kv = try self.readKvPair(node.entries[mid]);
                switch (try self.compareKey(kv.key_slot, key)) {
                    .eq => return .{ .index = mid, .found = true },
                    .lt => lo = mid + 1,
                    .gt => hi = mid,
                }
            }
            return .{ .index = lo, .found = false };
        }

        // descend by key to the matching leaf entry, or null
        fn sortedGet(self: *Database(db_kind, HashInt), root_ptr: u64, key: []const u8) !?Slot {
            var node_ptr = root_ptr;
            for (0..MAX_BTREE_DEPTH) |_| {
                const node = try self.readSortedNode(node_ptr);
                switch (node.kind) {
                    .leaf => {
                        const search = try self.sortedLeafSearch(&node, key);
                        if (!search.found) return null;
                        return node.entries[search.index];
                    },
                    .branch => {
                        const i = try self.sortedBranchSearch(&node, key);
                        node_ptr = node.children[i].value;
                    },
                }
            } else return error.InvalidBTreeNode;
        }

        // number of keys strictly less than `key` (the inverse of getByIndex)
        fn sortedRank(self: *Database(db_kind, HashInt), root_ptr: u64, key: []const u8) !u64 {
            var node_ptr = root_ptr;
            var rank: u64 = 0;
            for (0..MAX_BTREE_DEPTH) |_| {
                const node = try self.readSortedNode(node_ptr);
                switch (node.kind) {
                    .leaf => {
                        const search = try self.sortedLeafSearch(&node, key);
                        return rank + search.index;
                    },
                    .branch => {
                        const i = try self.sortedBranchSearch(&node, key);
                        for (node.counts[0..i]) |c| rank += c;
                        node_ptr = node.children[i].value;
                    },
                }
            } else return error.InvalidBTreeNode;
        }

        // write a byte key as a short_bytes (inline, <=8 bytes, no interior zero) or
        // external bytes slot
        fn writeKey(self: *Database(db_kind, HashInt), key: []const u8) !Slot {
            if (key.len <= byteSizeOf(u64) and std.mem.findScalar(u8, key, 0) == null) {
                var value: [byteSizeOf(u64)]u8 = @splat(0);
                @memcpy(value[0..key.len], key);
                return .{ .value = std.mem.readInt(u64, &value, .big), .tag = .short_bytes };
            }
            var writer = self.core.writer();
            const pos = try self.core.length();
            try writer.seekTo(pos);
            try writer.interface.writeInt(u64, key.len, .big);
            try writer.interface.writeAll(key);
            return .{ .value = pos, .tag = .bytes };
        }

        // wraps a key slot in a new key-value pair with an empty value (the caller
        // fills it in). navigation is by key bytes, so the pair has no hash.
        fn writeSortedPair(self: *Database(db_kind, HashInt), key_slot: Slot) !Slot {
            return try self.writeKvPair(.sorted_kv_pair, .{ .value_slot = .{}, .key_slot = key_slot, .hash = 0 });
        }

        // insert `key` (or locate it for replacement) within the subtree at node_ptr,
        // path-copying nodes and maintaining separators + counts. the caller writes the
        // value of the returned entry, unless `key_only` is true. in that case, a new key
        // is stored as a key-only entry, and an existing entry is left alone. otherwise,
        // the returned entry is a key-value pair with a writeable value.
        fn sortedPut(self: *Database(db_kind, HashInt), node_ptr: u64, key: []const u8, key_only: bool, frozen_at: u64, depth: usize) anyerror!SortedInsertResult {
            if (depth >= MAX_BTREE_DEPTH) return error.InvalidBTreeNode;
            const node = try self.readSortedNode(node_ptr);
            switch (node.kind) {
                .leaf => {
                    // find the matching or insertion index
                    const search = try self.sortedLeafSearch(&node, key);
                    const idx = search.index;

                    if (search.found) {
                        if (key_only) return .{ .node_ptr = node_ptr, .count = node.num, .entry = node.entries[idx], .added = false, .split = null };

                        // replace: return a writable value slot, moving a key-only entry
                        // into a pair or copy-on-writing a pair from a past moment
                        var leaf = node;
                        var entry = node.entries[idx];
                        if (isKeyOnlyEntry(entry)) {
                            entry = try self.writeSortedPair(entry);
                        } else if (!self.btreeReusable(entry.value, frozen_at)) {
                            entry = try self.writeKvPair(entry.tag, try self.readKvPair(entry));
                        }
                        leaf.entries[idx] = entry;
                        const ptr = try self.sortedWriteNode(leaf, node_ptr, frozen_at);
                        return .{ .node_ptr = ptr, .count = node.num, .entry = entry, .added = false, .split = null };
                    }

                    // insert a new entry at idx
                    const key_slot = try self.writeKey(key);
                    const entry = if (key_only) key_slot else try self.writeSortedPair(key_slot);
                    var entries: [BTREE_SLOT_COUNT + 1]Slot = @splat(.{});
                    @memcpy(entries[0..idx], node.entries[0..idx]);
                    entries[idx] = entry;
                    @memcpy(entries[idx + 1 .. node.num + 1], node.entries[idx..node.num]);
                    const total: usize = node.num + 1;

                    if (total <= BTREE_SLOT_COUNT) {
                        var leaf = SortedNode{ .kind = .leaf, .num = @intCast(total) };
                        @memcpy(leaf.entries[0..total], entries[0..total]);
                        const ptr = try self.sortedWriteNode(leaf, node_ptr, frozen_at);
                        return .{ .node_ptr = ptr, .count = total, .entry = entry, .added = true, .split = null };
                    }

                    // overflow: split into two leaves; the new sibling's separator is the
                    // key of its first entry
                    const left_n = BTREE_SPLIT_COUNT;
                    const right_n = total - left_n;
                    var left = SortedNode{ .kind = .leaf, .num = @intCast(left_n) };
                    @memcpy(left.entries[0..left_n], entries[0..left_n]);
                    var right = SortedNode{ .kind = .leaf, .num = @intCast(right_n) };
                    @memcpy(right.entries[0..right_n], entries[left_n..total]);
                    const separator = (try self.readKvPair(entries[left_n])).key_slot;
                    const left_ptr = try self.sortedWriteNode(left, node_ptr, frozen_at);
                    const right_ptr = try self.writeSortedNode(right);
                    return .{
                        .node_ptr = left_ptr,
                        .count = left_n,
                        .entry = entry,
                        .added = true,
                        .split = .{ .node_ptr = right_ptr, .count = right_n, .separator = separator },
                    };
                },
                .branch => {
                    const i = try self.sortedBranchSearch(&node, key);
                    const child = try self.sortedPut(node.children[i].value, key, key_only, frozen_at, depth + 1);
                    // nothing below changed, so don't copy this node for no reason
                    if (!child.added and child.node_ptr == node.children[i].value) {
                        return .{ .node_ptr = node_ptr, .count = node.subtreeCount(), .entry = child.entry, .added = false, .split = null };
                    }

                    var children: [BTREE_SLOT_COUNT + 1]Slot = @splat(.{});
                    var separators: [BTREE_SLOT_COUNT + 1]Slot = @splat(.{});
                    var counts: [BTREE_SLOT_COUNT + 1]u64 = @splat(0);
                    @memcpy(children[0..node.num], node.children[0..node.num]);
                    @memcpy(separators[0..node.num], node.separators[0..node.num]);
                    @memcpy(counts[0..node.num], node.counts[0..node.num]);
                    children[i] = .{ .value = child.node_ptr, .tag = .index };
                    counts[i] = child.count;
                    var total: usize = node.num;
                    if (child.split) |split| {
                        var j: usize = node.num;
                        while (j > i + 1) : (j -= 1) {
                            children[j] = children[j - 1];
                            separators[j] = separators[j - 1];
                            counts[j] = counts[j - 1];
                        }
                        children[i + 1] = .{ .value = split.node_ptr, .tag = .index };
                        separators[i + 1] = split.separator;
                        counts[i + 1] = split.count;
                        total = node.num + 1;
                    }

                    if (total <= BTREE_SLOT_COUNT) {
                        var branch = SortedNode{ .kind = .branch, .num = @intCast(total) };
                        @memcpy(branch.children[0..total], children[0..total]);
                        @memcpy(branch.separators[0..total], separators[0..total]);
                        @memcpy(branch.counts[0..total], counts[0..total]);
                        const ptr = try self.sortedWriteNode(branch, node_ptr, frozen_at);
                        return .{ .node_ptr = ptr, .count = branch.subtreeCount(), .entry = child.entry, .added = child.added, .split = null };
                    }

                    // overflow: split into two branches; the new sibling's separator is the
                    // smallest key of its first child (separators[left_n] of the combined)
                    const left_n = BTREE_SPLIT_COUNT;
                    const right_n = total - left_n;
                    var left = SortedNode{ .kind = .branch, .num = @intCast(left_n) };
                    @memcpy(left.children[0..left_n], children[0..left_n]);
                    @memcpy(left.separators[0..left_n], separators[0..left_n]);
                    @memcpy(left.counts[0..left_n], counts[0..left_n]);
                    var right = SortedNode{ .kind = .branch, .num = @intCast(right_n) };
                    @memcpy(right.children[0..right_n], children[left_n..total]);
                    @memcpy(right.separators[1..right_n], separators[left_n + 1 .. total]);
                    @memcpy(right.counts[0..right_n], counts[left_n..total]);
                    const separator = separators[left_n];
                    const left_ptr = try self.sortedWriteNode(left, node_ptr, frozen_at);
                    const right_ptr = try self.writeSortedNode(right);
                    return .{
                        .node_ptr = left_ptr,
                        .count = left.subtreeCount(),
                        .entry = child.entry,
                        .added = child.added,
                        .split = .{ .node_ptr = right_ptr, .count = right.subtreeCount(), .separator = separator },
                    };
                },
            }
        }

        // remove `key` from the subtree at node_ptr, path-copying nodes and
        // decrementing counts. an emptied leaf is left in place (see SortedRemoveResult).
        fn sortedRemove(self: *Database(db_kind, HashInt), node_ptr: u64, key: []const u8, frozen_at: u64, depth: usize) anyerror!SortedRemoveResult {
            if (depth >= MAX_BTREE_DEPTH) return error.InvalidBTreeNode;
            const node = try self.readSortedNode(node_ptr);
            switch (node.kind) {
                .leaf => {
                    const search = try self.sortedLeafSearch(&node, key);
                    if (!search.found) return .{ .node_ptr = node_ptr, .found = false };
                    const idx = search.index;

                    var leaf = SortedNode{ .kind = .leaf, .num = node.num - 1 };
                    @memcpy(leaf.entries[0..idx], node.entries[0..idx]);
                    @memcpy(leaf.entries[idx .. node.num - 1], node.entries[idx + 1 .. node.num]);
                    const ptr = try self.sortedWriteNode(leaf, node_ptr, frozen_at);
                    return .{ .node_ptr = ptr, .found = true };
                },
                .branch => {
                    const i = try self.sortedBranchSearch(&node, key);
                    const child = try self.sortedRemove(node.children[i].value, key, frozen_at, depth + 1);
                    if (!child.found) return .{ .node_ptr = node_ptr, .found = false };

                    var branch = node;
                    branch.children[i] = .{ .value = child.node_ptr, .tag = .index };
                    branch.counts[i] -= 1;
                    const ptr = try self.sortedWriteNode(branch, node_ptr, frozen_at);
                    return .{ .node_ptr = ptr, .found = true };
                },
            }
        }

        fn sortedGrowRoot(self: *Database(db_kind, HashInt), result: SortedInsertResult) !u64 {
            if (result.split) |split| {
                var root = SortedNode{ .kind = .branch, .num = 2 };
                root.children[0] = .{ .value = result.node_ptr, .tag = .index };
                root.children[1] = .{ .value = split.node_ptr, .tag = .index };
                root.separators[1] = split.separator; // separators[0] is an unused sentinel
                root.counts[0] = result.count;
                root.counts[1] = split.count;
                return try self.writeSortedNode(root);
            }
            return result.node_ptr;
        }

        // turn a located/inserted entry into the slot for the requested target. only
        // the value is writeable (that is how put works); the key and the entry
        // pointer are immutable — overwriting a key would leave the entry mis-ordered
        // (it stays in place and separators aren't updated) — so they are returned
        // with no writeable position. reads use slot.value, not position.
        fn sortedTargetSlot(self: *Database(db_kind, HashInt), entry: Slot, target: HashMapSlotKind) !SlotPointer {
            return switch (target) {
                .kv_pair => .{ .position = null, .slot = entry },
                .key => .{ .position = null, .slot = (try self.readKvPair(entry)).key_slot },
                .value => .{ .position = kvValuePosition(entry), .slot = (try self.readKvPair(entry)).value_slot },
            };
        }

        // Cursor

        pub fn KeyValuePairCursor(comptime write_mode: WriteMode) type {
            return struct {
                value_cursor: Cursor(write_mode),
                key_cursor: Cursor(write_mode),
                hash: HashInt,
            };
        }

        pub fn Cursor(comptime write_mode: WriteMode) type {
            return struct {
                slot_ptr: SlotPointer,
                db: *Database(db_kind, HashInt),
                // writes through this cursor copy any data written before this
                // position, even within the transaction (see `freeze`)
                frozen_at: u64 = 0,

                pub const Reader = struct {
                    parent: *Cursor(write_mode),
                    interface: std.Io.Reader,
                    size: u64,
                    start_position: u64,
                    pos: u64,
                    short_bytes: ?[byteSizeOf(u64)]u8 = null,

                    pub fn seekTo(self: *Reader, offset: u64) !void {
                        const logical_pos = self.logicalPos();
                        if (offset < logical_pos or offset >= self.pos) {
                            self.interface.seek = 0;
                            self.interface.end = 0;
                            self.pos = offset;
                        } else {
                            const logical_delta: usize = @intCast(offset - logical_pos);
                            self.interface.seek += logical_delta;
                        }
                    }

                    pub fn logicalPos(self: Reader) u64 {
                        return self.pos - self.interface.bufferedLen();
                    }

                    fn stream(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
                        const r: *Reader = @alignCast(@fieldParentPtr("interface", io_r));

                        if (r.pos >= r.size) return error.EndOfStream;

                        const new_limit: std.Io.Limit = .limited64(@min(@backingInt(limit), r.size - r.pos));
                        const dest = new_limit.slice(try io_w.writableSliceGreedy(1));

                        if (r.short_bytes) |bytes| {
                            const start: usize = @intCast(r.pos);
                            @memcpy(dest, bytes[start..][0..dest.len]);
                            r.pos += dest.len;
                            io_w.advance(dest.len);
                            return dest.len;
                        }

                        var core_reader = r.parent.db.core.reader();
                        core_reader.seekTo(r.start_position + r.pos) catch return error.ReadFailed;
                        const size = try core_reader.interface.readSliceShort(dest);
                        if (size == 0 and dest.len > 0) return error.EndOfStream;
                        r.pos += size;
                        io_w.advance(size);
                        return size;
                    }
                };

                pub const Writer = struct {
                    parent: *Cursor(.read_write),
                    interface: std.Io.Writer,
                    size: u64,
                    slot: Slot,
                    start_position: u64,
                    pos: u64,
                    format_tag: ?[2]u8,

                    pub fn finish(self: *Writer) !void {
                        if (self.parent.db.tx_start == null) return error.ExpectedTxStart;
                        try self.interface.flush();

                        var core_writer = self.parent.db.core.writer();

                        if (self.format_tag) |format_tag| {
                            self.slot.full = true; // byte arrays with format tags must have this set to true
                            const format_tag_pos = try self.parent.db.core.length();
                            try core_writer.seekTo(format_tag_pos);
                            if (self.start_position + self.size != format_tag_pos) return error.UnexpectedWriterPosition;
                            try core_writer.interface.writeAll(&format_tag);
                        }

                        try core_writer.seekTo(self.slot.value);
                        try core_writer.interface.writeInt(u64, self.size, .big);

                        const position = self.parent.slot_ptr.position orelse return error.CursorNotWriteable;
                        try core_writer.seekTo(position);
                        try core_writer.interface.writeInt(SlotInt, @bitCast(self.slot), .big);

                        self.parent.slot_ptr.slot = self.slot;
                    }

                    pub fn seekTo(self: *Writer, offset: u64) !void {
                        try self.interface.flush();
                        self.pos = offset;
                    }

                    fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
                        const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));

                        const bytes = io_w.buffered();
                        if (bytes.len > 0) {
                            return try w.writeAll(bytes);
                        }

                        for (data[0 .. data.len - 1]) |buf| {
                            if (buf.len == 0) continue;
                            return try w.writeAll(buf);
                        }

                        // the last element is repeated `splat` times, which may be zero.
                        // a partial write is fine; the caller will call again for the rest.
                        const pattern = data[data.len - 1];
                        if (pattern.len == 0 or splat == 0) return 0;
                        if (pattern.len == 1 and splat > 1) {
                            // padding from `print` arrives here one byte at a time
                            var chunk: [256]u8 = undefined;
                            const n = @min(splat, chunk.len);
                            @memset(chunk[0..n], pattern[0]);
                            return try w.writeAll(chunk[0..n]);
                        }
                        return try w.writeAll(pattern);
                    }

                    fn writeAll(self: *Writer, bytes: []const u8) std.Io.Writer.Error!usize {
                        if (self.parent.db.tx_start == null) return error.WriteFailed;
                        const n = bytes.len;
                        const new_position = self.pos + @as(u64, @intCast(n));

                        // another allocation may now follow this byte array.
                        // extending it would overwrite that allocation.
                        if (new_position > self.size) {
                            const end = self.parent.db.core.length() catch return error.WriteFailed;
                            if (end != self.start_position + self.size) return error.WriteFailed;
                        }

                        var core_writer = self.parent.db.core.writer();
                        core_writer.seekTo(self.start_position + self.pos) catch return error.WriteFailed;
                        try core_writer.interface.writeAll(bytes);

                        self.pos = new_position;
                        if (self.pos > self.size) {
                            self.size = self.pos;
                        }

                        return self.interface.consume(n);
                    }
                };

                // a root cursor only has a snapshot of the root slot,
                // which goes stale after the next transaction, so read it again.
                // the result points at the copy of the root slot in the newest
                // trailer, not the root header, so it is a fixed snapshot: the
                // trailer never changes, so everything read through it comes from
                // one commit, even if more are made.
                // every method that reads `slot_ptr` must go through this.
                fn resolved(self: Cursor(write_mode)) !SlotPointer {
                    if (isRoot(self.slot_ptr)) {
                        const header = try self.db.readRootHeader();
                        // the root slot is the first thing in the trailer
                        return .{ .position = header.file_size - byteSizeOf(RootTrailer), .slot = header.root };
                    }
                    return self.slot_ptr;
                }

                fn resolvedCursor(self: Cursor(write_mode)) !Cursor(write_mode) {
                    return .{ .slot_ptr = try self.resolved(), .db = self.db, .frozen_at = self.frozen_at };
                }

                pub fn readOnly(self: Cursor(.read_write)) Cursor(.read_only) {
                    return .{
                        .slot_ptr = self.slot_ptr,
                        .db = self.db,
                    };
                }

                pub fn readPath(self: Cursor(write_mode), comptime Ctx: type, path: []const PathPart(Ctx)) !?Cursor(.read_only) {
                    const slot_ptr = self.db.readSlotPointer(.read_only, Ctx, path, try self.resolved(), self.frozen_at) catch |err| {
                        switch (err) {
                            error.KeyNotFound => return null,
                            else => |e| return e,
                        }
                    };
                    return .{
                        .slot_ptr = slot_ptr,
                        .db = self.db,
                    };
                }

                pub fn readPathSlot(self: Cursor(write_mode), comptime Ctx: type, path: []const PathPart(Ctx)) !?Slot {
                    const slot_ptr = self.db.readSlotPointer(.read_only, Ctx, path, try self.resolved(), self.frozen_at) catch |err| {
                        switch (err) {
                            error.KeyNotFound => return null,
                            else => |e| return e,
                        }
                    };
                    if (!slot_ptr.slot.empty()) {
                        return slot_ptr.slot;
                    } else {
                        return null;
                    }
                }

                pub fn writePath(self: Cursor(.read_write), comptime Ctx: type, path: []const PathPart(Ctx)) !Cursor(.read_write) {
                    // writes below the root must run inside a transaction
                    if (self.db.tx_start == null and !isRoot(self.slot_ptr) and path.len > 0) {
                        return error.ExpectedTxStart;
                    }
                    // nested top-level writes could commit before the outer transaction ends
                    if (self.db.tx_start != null and isRoot(self.slot_ptr) and path.len > 0) {
                        return error.NestedTopLevelWrite;
                    }
                    // an earlier write through this cursor may have moved what its
                    // slot points to, so start from what the slot holds now
                    var start = self.slot_ptr;
                    if (!isRoot(start)) {
                        if (start.position) |position| {
                            var core_reader = self.db.core.reader();
                            try core_reader.seekTo(position);
                            start.slot = @bitCast(try takeInt(&core_reader.interface, SlotInt, .big));
                            try start.slot.tag.validate();
                        }
                    }
                    const slot_ptr = self.db.readSlotPointer(.read_write, Ctx, path, start, self.frozen_at) catch |err| {
                        // only truncate when the error escapes the outer write.
                        // a nested callback's caller may still commit its work.
                        if (self.db.tx_start == null) {
                            self.db.truncate() catch {};
                        }
                        return err;
                    };
                    if (self.db.tx_start == null) {
                        try self.db.core.sync();
                    }
                    return .{
                        .slot_ptr = slot_ptr,
                        .db = self.db,
                        .frozen_at = self.frozen_at,
                    };
                }

                /// makes writes through this cursor, and cursors made from it afterward,
                /// copy what the transaction wrote so far instead of changing it in
                /// place. call it after pointing this slot at data still referred to
                /// elsewhere, and before wrapping the cursor in a collection, which keeps
                /// its own copy. unlike `Database.freeze`, other cursors keep writing in place.
                pub fn freeze(self: *Cursor(.read_write)) !void {
                    if (self.db.tx_start == null) return error.ExpectedTxStart;
                    self.frozen_at = try self.db.core.length();
                }

                pub fn readUint(self: Cursor(write_mode)) !u64 {
                    const slot_ptr = try self.resolved();
                    if (slot_ptr.slot.tag != .uint) {
                        return error.UnexpectedTag;
                    }
                    return slot_ptr.slot.value;
                }

                pub fn readInt(self: Cursor(write_mode)) !i64 {
                    const slot_ptr = try self.resolved();
                    if (slot_ptr.slot.tag != .int) {
                        return error.UnexpectedTag;
                    }
                    return @bitCast(slot_ptr.slot.value);
                }

                pub fn readFloat(self: Cursor(write_mode)) !f64 {
                    const slot_ptr = try self.resolved();
                    if (slot_ptr.slot.tag != .float) {
                        return error.UnexpectedTag;
                    }
                    return @bitCast(slot_ptr.slot.value);
                }

                pub fn readBytesAlloc(self: Cursor(write_mode), allocator: std.mem.Allocator, max_size_maybe: ?usize) ![]const u8 {
                    return (try self.readBytesObjectAlloc(allocator, max_size_maybe)).value;
                }

                pub fn readBytes(self: Cursor(write_mode), buffer: []u8) ![]const u8 {
                    return (try self.readBytesObject(buffer)).value;
                }

                pub fn readBytesObjectAlloc(self: Cursor(write_mode), allocator: std.mem.Allocator, max_size_maybe: ?usize) !Bytes {
                    const slot_ptr = try self.resolved();
                    var core_reader = self.db.core.reader();

                    switch (slot_ptr.slot.tag) {
                        .none => return .{ .value = try allocator.alloc(u8, 0) },
                        .bytes => {
                            try core_reader.seekTo(slot_ptr.slot.value);
                            const value_size = try takeInt(&core_reader.interface, u64, .big);

                            if (max_size_maybe) |max_size| {
                                if (value_size > max_size) {
                                    return error.StreamTooLong;
                                }
                            }

                            const start_position = core_reader.pos;

                            const value = try allocator.alloc(u8, value_size);
                            errdefer allocator.free(value);

                            try core_reader.interface.readSliceAll(value);

                            const format_tag = if (slot_ptr.slot.full) blk: {
                                try core_reader.seekTo(start_position + value_size);
                                var buf: [2]u8 = @splat(0);
                                try core_reader.interface.readSliceAll(&buf);
                                break :blk buf;
                            } else null;

                            return .{ .value = value, .format_tag = format_tag };
                        },
                        .short_bytes => {
                            var bytes: [byteSizeOf(u64)]u8 = @splat(0);
                            std.mem.writeInt(u64, &bytes, slot_ptr.slot.value, .big);
                            const total_size = if (slot_ptr.slot.full) byteSizeOf(u64) - 2 else byteSizeOf(u64);
                            const value_size = std.mem.findScalar(u8, bytes[0..total_size], 0) orelse total_size;

                            if (max_size_maybe) |max_size| {
                                if (value_size > max_size) {
                                    return error.StreamTooLong;
                                }
                            }

                            const value = try allocator.alloc(u8, value_size);
                            errdefer allocator.free(value);
                            @memcpy(value, bytes[0..value_size]);

                            const format_tag = if (slot_ptr.slot.full) blk: {
                                var buf: [2]u8 = @splat(0);
                                @memcpy(&buf, bytes[total_size..]);
                                break :blk buf;
                            } else null;

                            return .{ .value = value, .format_tag = format_tag };
                        },
                        else => return error.UnexpectedTag,
                    }
                }

                pub fn readBytesObject(self: Cursor(write_mode), buffer: []u8) !Bytes {
                    const slot_ptr = try self.resolved();
                    var core_reader = self.db.core.reader();

                    switch (slot_ptr.slot.tag) {
                        .none => return .{ .value = buffer[0..0] },
                        .bytes => {
                            try core_reader.seekTo(slot_ptr.slot.value);
                            const value_size = try takeInt(&core_reader.interface, u64, .big);

                            if (value_size > buffer.len) {
                                return error.StreamTooLong;
                            }

                            const start_position = core_reader.pos;

                            try core_reader.interface.readSliceAll(buffer[0..value_size]);
                            const value = buffer[0..value_size];

                            const format_tag = if (slot_ptr.slot.full) blk: {
                                try core_reader.seekTo(start_position + value_size);
                                var buf: [2]u8 = @splat(0);
                                try core_reader.interface.readSliceAll(&buf);
                                break :blk buf;
                            } else null;

                            return .{ .value = value, .format_tag = format_tag };
                        },
                        .short_bytes => {
                            var bytes: [byteSizeOf(u64)]u8 = @splat(0);
                            std.mem.writeInt(u64, &bytes, slot_ptr.slot.value, .big);
                            const total_size = if (slot_ptr.slot.full) byteSizeOf(u64) - 2 else byteSizeOf(u64);
                            const value_size = std.mem.findScalar(u8, bytes[0..total_size], 0) orelse total_size;

                            if (value_size > buffer.len) {
                                return error.StreamTooLong;
                            }

                            @memcpy(buffer[0..value_size], bytes[0..value_size]);
                            const value = buffer[0..value_size];

                            const format_tag = if (slot_ptr.slot.full) blk: {
                                var buf: [2]u8 = @splat(0);
                                @memcpy(&buf, bytes[total_size..]);
                                break :blk buf;
                            } else null;

                            return .{ .value = value, .format_tag = format_tag };
                        },
                        else => return error.UnexpectedTag,
                    }
                }

                pub fn readKeyValuePair(self: Cursor(write_mode)) !KeyValuePairCursor(write_mode) {
                    const slot_ptr = try self.resolved();
                    const kv_pair = try self.db.readKvPair(slot_ptr.slot);

                    return .{
                        .value_cursor = .{ .slot_ptr = .{ .position = kvValuePosition(slot_ptr.slot), .slot = kv_pair.value_slot }, .db = self.db, .frozen_at = self.frozen_at },
                        // a key-only entry is its own key slot, so its key is where the entry is
                        .key_cursor = .{ .slot_ptr = .{ .position = kvKeyPosition(slot_ptr.slot) orelse slot_ptr.position, .slot = kv_pair.key_slot }, .db = self.db, .frozen_at = self.frozen_at },
                        .hash = kv_pair.hash,
                    };
                }

                pub fn write(self: *Cursor(.read_write), data: WriteableData) !void {
                    self.* = try self.writePath(void, &.{.{ .write = data }});
                }

                pub fn writeIfEmpty(self: *Cursor(.read_write), data: WriteableData) !void {
                    const slot_ptr = try self.resolved();
                    if (slot_ptr.slot.empty()) {
                        try self.write(data);
                    }
                }

                pub fn reader(self: *Cursor(write_mode), buffer: []u8) !Reader {
                    const slot_ptr = try self.resolved();
                    var core_reader = self.db.core.reader();

                    switch (slot_ptr.slot.tag) {
                        .bytes => {
                            try core_reader.seekTo(slot_ptr.slot.value);
                            const size: u64 = @intCast(try takeInt(&core_reader.interface, u64, .big));
                            const start_position = core_reader.pos;
                            return .{
                                .parent = self,
                                .interface = .{
                                    .vtable = &.{ .stream = Reader.stream },
                                    .buffer = buffer,
                                    .seek = 0,
                                    .end = 0,
                                },
                                .size = size,
                                .start_position = start_position,
                                .pos = 0,
                            };
                        },
                        .short_bytes => {
                            var bytes: [byteSizeOf(u64)]u8 = @splat(0);
                            std.mem.writeInt(u64, &bytes, slot_ptr.slot.value, .big);
                            const total_size = if (slot_ptr.slot.full) byteSizeOf(u64) - 2 else byteSizeOf(u64);
                            const value_size = std.mem.findScalar(u8, bytes[0..total_size], 0) orelse total_size;
                            return .{
                                .parent = self,
                                .interface = .{
                                    .vtable = &.{ .stream = Reader.stream },
                                    .buffer = buffer,
                                    .seek = 0,
                                    .end = 0,
                                },
                                .size = value_size,
                                .start_position = 0,
                                .pos = 0,
                                .short_bytes = bytes,
                            };
                        },
                        else => return error.UnexpectedTag,
                    }
                }

                pub fn writer(self: *Cursor(.read_write), buffer: []u8) !Writer {
                    // bytes are written to the root with `write`, which runs
                    // inside a transaction
                    if (isRoot(self.slot_ptr)) return error.CursorNotWriteable;
                    if (self.db.tx_start == null) return error.ExpectedTxStart;
                    var core_writer = self.db.core.writer();
                    const ptr_pos = try self.db.core.length();
                    try core_writer.seekTo(ptr_pos);
                    try core_writer.interface.writeInt(u64, 0, .big);
                    const start_position = core_writer.pos;

                    return .{
                        .parent = self,
                        .interface = .{
                            .vtable = &.{ .drain = Writer.drain },
                            .buffer = buffer,
                        },
                        .size = 0,
                        .slot = .{ .value = ptr_pos, .tag = .bytes },
                        .start_position = start_position,
                        .pos = 0,
                        .format_tag = null,
                    };
                }

                pub fn slot(self: Cursor(write_mode)) !Slot {
                    return (try self.resolved()).slot;
                }

                pub fn count(self: Cursor(write_mode)) !u64 {
                    const slot_ptr = try self.resolved();
                    var core_reader = self.db.core.reader();
                    switch (slot_ptr.slot.tag) {
                        .none => return 0,
                        .array_list => {
                            try core_reader.seekTo(slot_ptr.slot.value);
                            const header: ArrayListHeader = @bitCast(try takeInt(&core_reader.interface, ArrayListHeaderInt, .big));
                            return header.size;
                        },
                        .linked_array_list, .sorted_map, .sorted_set => {
                            try core_reader.seekTo(slot_ptr.slot.value);
                            const header: BTreeHeader = @bitCast(try takeInt(&core_reader.interface, BTreeHeaderInt, .big));
                            return header.size;
                        },
                        .bytes => {
                            try core_reader.seekTo(slot_ptr.slot.value);
                            return try takeInt(&core_reader.interface, u64, .big);
                        },
                        .short_bytes => {
                            var bytes: [byteSizeOf(u64)]u8 = @splat(0);
                            std.mem.writeInt(u64, &bytes, slot_ptr.slot.value, .big);
                            const total_size = if (slot_ptr.slot.full) byteSizeOf(u64) - 2 else byteSizeOf(u64);
                            return std.mem.findScalar(u8, bytes[0..total_size], 0) orelse total_size;
                        },
                        .counted_hash_map, .counted_hash_set => {
                            try core_reader.seekTo(slot_ptr.slot.value);
                            return try takeInt(&core_reader.interface, u64, .big);
                        },
                        else => return error.UnexpectedTag,
                    }
                }

                pub const Iter = struct {
                    cursor: Cursor(write_mode),
                    core: struct {
                        size: u64,
                        index: u64,
                        stack: BoundedArray(Level, ITERATOR_STACK_SIZE),
                    },

                    pub const Level = struct {
                        position: u64,
                        block: [SLOT_COUNT]Slot,
                        index: u8,
                    };

                    pub fn init(unresolved_cursor: Cursor(write_mode)) !Iter {
                        var iter: Iter = undefined;
                        try iter.fill(unresolved_cursor);
                        return iter;
                    }

                    // fills in place, because in debug builds every error return from a
                    // function returning !Iter makes its own copy of the iterator
                    fn fill(self: *Iter, unresolved_cursor: Cursor(write_mode)) !void {
                        const cursor = try unresolved_cursor.resolvedCursor();
                        self.reset(cursor);
                        switch (cursor.slot_ptr.slot.tag) {
                            .none => {},
                            .array_list => {
                                const header = try arrayListHeader(cursor);
                                self.core.size = header.size;
                                try pushLevel(&self.core.stack, cursor, header.ptr);
                            },
                            .linked_array_list, .sorted_map, .sorted_set => {
                                const header = try btreeHeader(cursor);
                                self.core.size = header.size;
                                try pushLevel(&self.core.stack, cursor, header.root_ptr + BTREE_NODE_HEADER_SIZE);
                            },
                            .hash_map, .hash_set => try pushLevel(&self.core.stack, cursor, cursor.slot_ptr.slot.value),
                            .counted_hash_map, .counted_hash_set => try pushLevel(&self.core.stack, cursor, cursor.slot_ptr.slot.value + byteSizeOf(u64)),
                            else => return error.UnexpectedTag,
                        }
                    }

                    fn resolveStartIndex(index: i65, size: u64) ?u64 {
                        const ssize: i65 = @intCast(size);
                        const resolved_index: i65 = if (index < 0) index + ssize else index;
                        if (resolved_index < 0 or resolved_index >= ssize) return null;
                        return @intCast(resolved_index);
                    }

                    // resets self to an empty iterator over cursor
                    fn reset(self: *Iter, cursor: Cursor(write_mode)) void {
                        self.cursor = cursor;
                        self.core.size = 0;
                        self.core.index = 0;
                        self.core.stack.len = 0;
                    }

                    pub fn initSortedFromIndex(unresolved_cursor: Cursor(write_mode), start_index: i65) !Iter {
                        var iter: Iter = undefined;
                        try iter.fillSortedFromIndex(unresolved_cursor, start_index);
                        return iter;
                    }

                    fn fillSortedFromIndex(self: *Iter, unresolved_cursor: Cursor(write_mode), start_index: i65) !void {
                        const cursor = try unresolved_cursor.resolvedCursor();
                        self.reset(cursor);
                        switch (cursor.slot_ptr.slot.tag) {
                            // an unwritten map is .none (like iterator()): yield nothing
                            .none => return,
                            .sorted_map, .sorted_set => {},
                            else => return error.UnexpectedTag,
                        }
                        const header = try btreeHeader(cursor);
                        const idx = resolveStartIndex(start_index, header.size) orelse return;
                        try sortedStackFromIndex(&self.core.stack, cursor, header.root_ptr, idx);
                        self.core.size = header.size;
                        self.core.index = idx;
                    }

                    pub fn initSortedFromKey(unresolved_cursor: Cursor(write_mode), start_key: []const u8) !Iter {
                        var iter: Iter = undefined;
                        try iter.fillSortedFromKey(unresolved_cursor, start_key);
                        return iter;
                    }

                    fn fillSortedFromKey(self: *Iter, unresolved_cursor: Cursor(write_mode), start_key: []const u8) !void {
                        const cursor = try unresolved_cursor.resolvedCursor();
                        self.reset(cursor);
                        switch (cursor.slot_ptr.slot.tag) {
                            .none => return,
                            .sorted_map, .sorted_set => {},
                            else => return error.UnexpectedTag,
                        }
                        const header = try btreeHeader(cursor);
                        const before = try sortedStackFromKey(&self.core.stack, cursor, header.root_ptr, start_key);
                        self.core.size = header.size;
                        self.core.index = before;
                    }

                    pub fn initArrayListFromIndex(unresolved_cursor: Cursor(write_mode), start_index: i65) !Iter {
                        var iter: Iter = undefined;
                        try iter.fillArrayListFromIndex(unresolved_cursor, start_index);
                        return iter;
                    }

                    fn fillArrayListFromIndex(self: *Iter, unresolved_cursor: Cursor(write_mode), start_index: i65) !void {
                        const cursor = try unresolved_cursor.resolvedCursor();
                        self.reset(cursor);
                        switch (cursor.slot_ptr.slot.tag) {
                            .none => return,
                            .array_list => {},
                            else => return error.UnexpectedTag,
                        }
                        const header = try arrayListHeader(cursor);
                        const idx = resolveStartIndex(start_index, header.size) orelse return;
                        const last_key = header.size - 1;
                        const shift: u6 = @intCast(if (last_key < SLOT_COUNT) 0 else std.math.log(u64, SLOT_COUNT, last_key));
                        try arrayListStackFromIndex(&self.core.stack, cursor, header.ptr, idx, shift);
                        self.core.size = header.size;
                        self.core.index = idx;
                    }

                    pub fn initLinkedArrayListFromIndex(unresolved_cursor: Cursor(write_mode), start_index: i65) !Iter {
                        var iter: Iter = undefined;
                        try iter.fillLinkedArrayListFromIndex(unresolved_cursor, start_index);
                        return iter;
                    }

                    fn fillLinkedArrayListFromIndex(self: *Iter, unresolved_cursor: Cursor(write_mode), start_index: i65) !void {
                        const cursor = try unresolved_cursor.resolvedCursor();
                        self.reset(cursor);
                        switch (cursor.slot_ptr.slot.tag) {
                            .none => return,
                            .linked_array_list => {},
                            else => return error.UnexpectedTag,
                        }
                        const header = try btreeHeader(cursor);
                        const idx = resolveStartIndex(start_index, header.size) orelse return;
                        try btreeStackFromIndex(&self.core.stack, cursor, header.root_ptr, idx);
                        self.core.size = header.size;
                        self.core.index = idx;
                    }

                    fn arrayListHeader(cursor: Cursor(write_mode)) !ArrayListHeader {
                        var core_reader = cursor.db.core.reader();
                        try core_reader.seekTo(cursor.slot_ptr.slot.value);
                        return @bitCast(try takeInt(&core_reader.interface, ArrayListHeaderInt, .big));
                    }

                    fn btreeHeader(cursor: Cursor(write_mode)) !BTreeHeader {
                        var core_reader = cursor.db.core.reader();
                        try core_reader.seekTo(cursor.slot_ptr.slot.value);
                        return @bitCast(try takeInt(&core_reader.interface, BTreeHeaderInt, .big));
                    }

                    fn sortedStackFromIndex(stack: *BoundedArray(Level, ITERATOR_STACK_SIZE), cursor: Cursor(write_mode), root_ptr: u64, start_index: u64) !void {
                        var node_ptr = root_ptr;
                        var rem = start_index;
                        while (true) {
                            const node = try cursor.db.readSortedNode(node_ptr);
                            const position = node_ptr + BTREE_NODE_HEADER_SIZE;
                            switch (node.kind) {
                                .leaf => {
                                    if (rem >= node.num) return error.InvalidBTreeNode;
                                    try stack.append(.{ .position = position, .block = node.entries, .index = @intCast(rem) });
                                    return;
                                },
                                .branch => {
                                    var i: u8 = 0;
                                    while (i + 1 < node.num and rem >= node.counts[i]) : (i += 1) {
                                        rem -= node.counts[i];
                                    }
                                    try stack.append(.{ .position = position, .block = node.children, .index = i });
                                    node_ptr = node.children[i].value;
                                },
                            }
                        }
                    }

                    fn sortedStackFromKey(stack: *BoundedArray(Level, ITERATOR_STACK_SIZE), cursor: Cursor(write_mode), root_ptr: u64, key: []const u8) !u64 {
                        var node_ptr = root_ptr;
                        var before: u64 = 0;
                        while (true) {
                            const node = try cursor.db.readSortedNode(node_ptr);
                            const position = node_ptr + BTREE_NODE_HEADER_SIZE;
                            switch (node.kind) {
                                .leaf => {
                                    const search = try cursor.db.sortedLeafSearch(&node, key);
                                    before += search.index;
                                    try stack.append(.{ .position = position, .block = node.entries, .index = search.index });
                                    return before;
                                },
                                .branch => {
                                    const i = try cursor.db.sortedBranchSearch(&node, key);
                                    for (node.counts[0..i]) |c| before += c;
                                    try stack.append(.{ .position = position, .block = node.children, .index = i });
                                    node_ptr = node.children[i].value;
                                },
                            }
                        }
                    }

                    // descend the array-list radix trie to `start_index`, pushing one
                    // Level per tier with its index set to that tier's child slot.
                    // nextInternal then walks forward from there.
                    fn arrayListStackFromIndex(stack: *BoundedArray(Level, ITERATOR_STACK_SIZE), cursor: Cursor(write_mode), root_ptr: u64, start_index: u64, shift: u6) !void {
                        var pos = root_ptr;
                        var sh = shift;
                        while (true) {
                            const block = try readSlotBlock(cursor, pos);
                            const i: u8 = @intCast(start_index >> (sh * BIT_COUNT) & MASK);
                            try stack.append(.{ .position = pos, .block = block, .index = i });
                            if (sh == 0) return;
                            // every tier above the leaf is a populated .index slot for
                            // any start_index < size, so this child always exists
                            pos = block[i].value;
                            sh -= 1;
                        }
                    }

                    // descend the linked-array-list count b-tree to `start_index`; the
                    // positional analog of sortedStackFromIndex (no separator keys).
                    fn btreeStackFromIndex(stack: *BoundedArray(Level, ITERATOR_STACK_SIZE), cursor: Cursor(write_mode), root_ptr: u64, start_index: u64) !void {
                        var node_ptr = root_ptr;
                        var rem = start_index;
                        while (true) {
                            const node = try cursor.db.readBTreeNode(node_ptr);
                            const position = node_ptr + BTREE_NODE_HEADER_SIZE;
                            switch (node.kind) {
                                .leaf => {
                                    if (rem >= node.num) return error.InvalidBTreeNode;
                                    try stack.append(.{ .position = position, .block = node.values, .index = @intCast(rem) });
                                    return;
                                },
                                .branch => {
                                    var i: u8 = 0;
                                    while (i + 1 < node.num and rem >= node.counts[i]) : (i += 1) {
                                        rem -= node.counts[i];
                                    }
                                    try stack.append(.{ .position = position, .block = node.children, .index = i });
                                    node_ptr = node.children[i].value;
                                },
                            }
                        }
                    }

                    // iterators don't copy shared nodes, so their cursors must
                    // be read-only. this also prevents changes to sorted keys.
                    pub fn next(self: *Iter) !?Cursor(.read_only) {
                        switch (self.cursor.slot_ptr.slot.tag) {
                            .none => return null,
                            .array_list => {
                                if (self.core.index == self.core.size) return null;
                                return try self.nextInternal(0);
                            },
                            .linked_array_list, .sorted_map, .sorted_set => {
                                if (self.core.index == self.core.size) return null;
                                // b-tree nodes have a kind+num header before their slots,
                                // so child pointers are offset by BTREE_NODE_HEADER_SIZE
                                return try self.nextInternal(BTREE_NODE_HEADER_SIZE);
                            },
                            .hash_map, .hash_set, .counted_hash_map, .counted_hash_set => return try self.nextInternal(0),
                            else => return error.UnexpectedTag,
                        }
                    }

                    // read a 16-slot index block (the iterable structures all use
                    // 9-byte slots in their index/node blocks)
                    fn readSlotBlock(cursor: Cursor(write_mode), position: u64) ![SLOT_COUNT]Slot {
                        var core_reader = cursor.db.core.reader();
                        try core_reader.seekTo(position);
                        var index_block_bytes: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                        try core_reader.interface.readSliceAll(&index_block_bytes);
                        var index_block: [SLOT_COUNT]Slot = undefined;
                        var block_reader = std.Io.Reader.fixed(&index_block_bytes);
                        for (&index_block) |*block_slot| {
                            block_slot.* = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                            try block_slot.tag.validate();
                        }
                        return index_block;
                    }

                    fn pushLevel(stack: *BoundedArray(Level, ITERATOR_STACK_SIZE), cursor: Cursor(write_mode), position: u64) !void {
                        try stack.append(.{
                            .position = position,
                            .block = try readSlotBlock(cursor, position),
                            .index = 0,
                        });
                    }

                    fn nextInternal(self: *Iter, comptime node_offset: u64) !?Cursor(.read_only) {
                        while (self.core.stack.slice().len > 0) {
                            const level = self.core.stack.slice()[self.core.stack.slice().len - 1];
                            if (level.index == level.block.len) {
                                _ = self.core.stack.pop();
                                if (self.core.stack.slice().len > 0) {
                                    self.core.stack.slice()[self.core.stack.slice().len - 1].index += 1;
                                }
                                continue;
                            } else {
                                const next_slot = level.block[level.index];
                                if (next_slot.tag == .index) {
                                    // node_offset skips a b-tree node's kind+num header
                                    const next_pos = next_slot.value + node_offset;
                                    try self.core.stack.append(.{
                                        .position = next_pos,
                                        .block = try readSlotBlock(self.cursor, next_pos),
                                        .index = 0,
                                    });
                                    continue;
                                } else {
                                    self.core.stack.slice()[self.core.stack.slice().len - 1].index += 1;
                                    // normally a slot that is .none should be skipped because it doesn't
                                    // have a value, but if it's set to full, then it is actually a valid
                                    // item that should be returned.
                                    if (!next_slot.empty()) {
                                        // counted only once found, so an error can't
                                        // leave the index ahead of the stack
                                        self.core.index += 1;
                                        const position = level.position + (level.index * byteSizeOf(Slot));
                                        return .{
                                            .slot_ptr = .{ .position = position, .slot = next_slot },
                                            .db = self.cursor.db,
                                            .frozen_at = self.cursor.frozen_at,
                                        };
                                    } else {
                                        continue;
                                    }
                                }
                            }
                        }
                        return null;
                    }
                };

                pub fn iterator(self: Cursor(write_mode)) !Iter {
                    return try Iter.init(self);
                }
            };
        }

        // high level API

        // writes a hash map key if its slot is empty, as the last part of a path.
        // keys are only written if empty, because their value should always be
        // the same at a given hash. writing it in the same path keeps it in the
        // same transaction, which matters when the map is the root.
        const WriteKeyIfEmpty = struct {
            data: WriteableData,

            pub fn run(self: @This(), cursor: *Cursor(.read_write)) !void {
                try cursor.writeIfEmpty(self.data);
            }
        };

        pub fn HashMap(comptime write_mode: WriteMode) type {
            return struct {
                cursor: Database(db_kind, HashInt).Cursor(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !HashMap(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .hash_map, .hash_set => .{ .cursor = cursor },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .cursor = try cursor.writePath(void, &.{.{ .hash_map_init = .{ .counted = false, .set = false } }}),
                        },
                    };
                }

                pub fn readOnly(self: HashMap(.read_write)) HashMap(.read_only) {
                    return .{ .cursor = self.cursor.readOnly() };
                }

                pub fn slot(self: HashMap(write_mode)) !Slot {
                    return try self.cursor.slot();
                }

                pub fn iterator(self: HashMap(write_mode)) !Cursor(write_mode).Iter {
                    return try self.cursor.iterator();
                }

                pub fn getCursor(self: HashMap(write_mode), hash: HashInt) !?Cursor(.read_only) {
                    return try self.cursor.readPath(void, &.{
                        .{ .hash_map_get = .{ .value = hash } },
                    });
                }

                pub fn getSlot(self: HashMap(write_mode), hash: HashInt) !?Slot {
                    return try self.cursor.readPathSlot(void, &.{
                        .{ .hash_map_get = .{ .value = hash } },
                    });
                }

                pub fn getKeyCursor(self: HashMap(write_mode), hash: HashInt) !?Cursor(.read_only) {
                    return try self.cursor.readPath(void, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                    });
                }

                pub fn getKeySlot(self: HashMap(write_mode), hash: HashInt) !?Slot {
                    return try self.cursor.readPathSlot(void, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                    });
                }

                pub fn getKeyValuePair(self: HashMap(write_mode), hash: HashInt) !?KeyValuePairCursor(.read_only) {
                    var cursor = (try self.cursor.readPath(void, &.{
                        .{ .hash_map_get = .{ .kv_pair = hash } },
                    })) orelse return null;
                    return try cursor.readKeyValuePair();
                }

                pub fn put(self: HashMap(.read_write), hash: HashInt, data: WriteableData) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .hash_map_get = .{ .value = hash } },
                        .{ .write = data },
                    });
                }

                pub fn putCursor(self: HashMap(.read_write), hash: HashInt) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .{ .hash_map_get = .{ .value = hash } },
                    });
                }

                pub fn putKey(self: HashMap(.read_write), hash: HashInt, data: WriteableData) !void {
                    _ = try self.cursor.writePath(WriteKeyIfEmpty, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                        .{ .ctx = .{ .data = data } },
                    });
                }

                pub fn putKeyCursor(self: HashMap(.read_write), hash: HashInt) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                    });
                }

                pub fn remove(self: HashMap(.read_write), hash: HashInt) !bool {
                    _ = self.cursor.writePath(void, &.{
                        .{ .hash_map_remove = hash },
                    }) catch |err| switch (err) {
                        error.KeyNotFound => return false,
                        else => |e| return e,
                    };
                    return true;
                }
            };
        }

        pub fn CountedHashMap(comptime write_mode: WriteMode) type {
            return struct {
                map: HashMap(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !CountedHashMap(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .counted_hash_map, .counted_hash_set => .{ .map = .{ .cursor = cursor } },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .map = .{ .cursor = try cursor.writePath(void, &.{.{ .hash_map_init = .{ .counted = true, .set = false } }}) },
                        },
                    };
                }

                pub fn readOnly(self: CountedHashMap(.read_write)) CountedHashMap(.read_only) {
                    return .{ .map = self.map.readOnly() };
                }

                pub fn slot(self: CountedHashMap(write_mode)) !Slot {
                    return try self.map.cursor.slot();
                }

                pub fn count(self: CountedHashMap(write_mode)) !u64 {
                    return try self.map.cursor.count();
                }

                pub fn iterator(self: CountedHashMap(write_mode)) !Cursor(write_mode).Iter {
                    return try self.map.iterator();
                }

                pub fn getCursor(self: CountedHashMap(write_mode), hash: HashInt) !?Cursor(.read_only) {
                    return try self.map.getCursor(hash);
                }

                pub fn getSlot(self: CountedHashMap(write_mode), hash: HashInt) !?Slot {
                    return try self.map.getSlot(hash);
                }

                pub fn getKeyCursor(self: CountedHashMap(write_mode), hash: HashInt) !?Cursor(.read_only) {
                    return try self.map.getKeyCursor(hash);
                }

                pub fn getKeySlot(self: CountedHashMap(write_mode), hash: HashInt) !?Slot {
                    return try self.map.getKeySlot(hash);
                }

                pub fn getKeyValuePair(self: CountedHashMap(write_mode), hash: HashInt) !?KeyValuePairCursor(.read_only) {
                    return try self.map.getKeyValuePair(hash);
                }

                pub fn put(self: CountedHashMap(.read_write), hash: HashInt, data: WriteableData) !void {
                    try self.map.put(hash, data);
                }

                pub fn putCursor(self: CountedHashMap(.read_write), hash: HashInt) !Cursor(.read_write) {
                    return try self.map.putCursor(hash);
                }

                pub fn putKey(self: CountedHashMap(.read_write), hash: HashInt, data: WriteableData) !void {
                    try self.map.putKey(hash, data);
                }

                pub fn putKeyCursor(self: CountedHashMap(.read_write), hash: HashInt) !Cursor(.read_write) {
                    return try self.map.putKeyCursor(hash);
                }

                pub fn remove(self: CountedHashMap(.read_write), hash: HashInt) !bool {
                    return try self.map.remove(hash);
                }
            };
        }

        pub fn HashSet(comptime write_mode: WriteMode) type {
            return struct {
                cursor: Database(db_kind, HashInt).Cursor(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !HashSet(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .hash_map, .hash_set => .{ .cursor = cursor },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .cursor = try cursor.writePath(void, &.{.{ .hash_map_init = .{ .counted = false, .set = true } }}),
                        },
                    };
                }

                pub fn readOnly(self: HashSet(.read_write)) HashSet(.read_only) {
                    return .{ .cursor = self.cursor.readOnly() };
                }

                pub fn slot(self: HashSet(write_mode)) !Slot {
                    return try self.cursor.slot();
                }

                pub fn iterator(self: HashSet(write_mode)) !Cursor(write_mode).Iter {
                    return try self.cursor.iterator();
                }

                pub fn getCursor(self: HashSet(write_mode), hash: HashInt) !?Cursor(.read_only) {
                    return try self.cursor.readPath(void, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                    });
                }

                pub fn getSlot(self: HashSet(write_mode), hash: HashInt) !?Slot {
                    return try self.cursor.readPathSlot(void, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                    });
                }

                pub fn put(self: HashSet(.read_write), hash: HashInt, data: WriteableData) !void {
                    _ = try self.cursor.writePath(WriteKeyIfEmpty, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                        .{ .ctx = .{ .data = data } },
                    });
                }

                pub fn putCursor(self: HashSet(.read_write), hash: HashInt) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .{ .hash_map_get = .{ .key = hash } },
                    });
                }

                pub fn remove(self: HashSet(.read_write), hash: HashInt) !bool {
                    _ = self.cursor.writePath(void, &.{
                        .{ .hash_map_remove = hash },
                    }) catch |err| switch (err) {
                        error.KeyNotFound => return false,
                        else => |e| return e,
                    };
                    return true;
                }
            };
        }

        pub fn CountedHashSet(comptime write_mode: WriteMode) type {
            return struct {
                set: HashSet(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !CountedHashSet(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .counted_hash_map, .counted_hash_set => .{ .set = .{ .cursor = cursor } },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .set = .{ .cursor = try cursor.writePath(void, &.{.{ .hash_map_init = .{ .counted = true, .set = true } }}) },
                        },
                    };
                }

                pub fn readOnly(self: CountedHashSet(.read_write)) CountedHashSet(.read_only) {
                    return .{ .set = self.set.readOnly() };
                }

                pub fn slot(self: CountedHashSet(write_mode)) !Slot {
                    return try self.set.cursor.slot();
                }

                pub fn count(self: CountedHashSet(write_mode)) !u64 {
                    return try self.set.cursor.count();
                }

                pub fn iterator(self: CountedHashSet(write_mode)) !Cursor(write_mode).Iter {
                    return try self.set.iterator();
                }

                pub fn getCursor(self: CountedHashSet(write_mode), hash: HashInt) !?Cursor(.read_only) {
                    return try self.set.getCursor(hash);
                }

                pub fn getSlot(self: CountedHashSet(write_mode), hash: HashInt) !?Slot {
                    return try self.set.getSlot(hash);
                }

                pub fn put(self: CountedHashSet(.read_write), hash: HashInt, data: WriteableData) !void {
                    try self.set.put(hash, data);
                }

                pub fn putCursor(self: CountedHashSet(.read_write), hash: HashInt) !Cursor(.read_write) {
                    return try self.set.putCursor(hash);
                }

                pub fn remove(self: CountedHashSet(.read_write), hash: HashInt) !bool {
                    return try self.set.remove(hash);
                }
            };
        }

        // an ordered map keyed on arbitrary byte strings (lexicographic order),
        // backed by a count-augmented B+tree. supports key lookup, ordered iteration
        // (from a key or an index), and order-statistics (getByIndex / rank).
        pub fn SortedMap(comptime write_mode: WriteMode) type {
            return struct {
                cursor: Database(db_kind, HashInt).Cursor(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !SortedMap(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .sorted_map, .sorted_set => .{ .cursor = cursor },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .cursor = try cursor.writePath(void, &.{.{ .sorted_map_init = .{ .set = false } }}),
                        },
                    };
                }

                pub fn readOnly(self: SortedMap(.read_write)) SortedMap(.read_only) {
                    return .{ .cursor = self.cursor.readOnly() };
                }

                pub fn slot(self: SortedMap(write_mode)) !Slot {
                    return try self.cursor.slot();
                }

                pub fn count(self: SortedMap(write_mode)) !u64 {
                    return try self.cursor.count();
                }

                pub fn iterator(self: SortedMap(write_mode)) !Cursor(write_mode).Iter {
                    return try self.cursor.iterator();
                }

                pub fn iteratorFrom(self: SortedMap(write_mode), start_key: []const u8) !Cursor(write_mode).Iter {
                    return try Cursor(write_mode).Iter.initSortedFromKey(self.cursor, start_key);
                }

                pub fn iteratorFromIndex(self: SortedMap(write_mode), start_index: i65) !Cursor(write_mode).Iter {
                    return try Cursor(write_mode).Iter.initSortedFromIndex(self.cursor, start_index);
                }

                pub fn getCursor(self: SortedMap(write_mode), key: []const u8) !?Cursor(.read_only) {
                    return try self.cursor.readPath(void, &.{
                        .{ .sorted_map_get = .{ .value = key } },
                    });
                }

                pub fn getSlot(self: SortedMap(write_mode), key: []const u8) !?Slot {
                    return try self.cursor.readPathSlot(void, &.{
                        .{ .sorted_map_get = .{ .value = key } },
                    });
                }

                pub fn getKeyValuePair(self: SortedMap(write_mode), key: []const u8) !?KeyValuePairCursor(.read_only) {
                    var cursor = (try self.cursor.readPath(void, &.{
                        .{ .sorted_map_get = .{ .kv_pair = key } },
                    })) orelse return null;
                    return try cursor.readKeyValuePair();
                }

                // the key/value pair at the given rank (negative counts from the end)
                pub fn getIndexKeyValuePair(self: SortedMap(write_mode), index: i65) !?KeyValuePairCursor(.read_only) {
                    var cursor = (try self.cursor.readPath(void, &.{
                        .{ .sorted_map_get_index = index },
                    })) orelse return null;
                    return try cursor.readKeyValuePair();
                }

                pub fn put(self: SortedMap(.read_write), key: []const u8, data: WriteableData) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .sorted_map_get = .{ .value = key } },
                        .{ .write = data },
                    });
                }

                pub fn putCursor(self: SortedMap(.read_write), key: []const u8) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .{ .sorted_map_get = .{ .value = key } },
                    });
                }

                pub fn remove(self: SortedMap(.read_write), key: []const u8) !bool {
                    _ = self.cursor.writePath(void, &.{
                        .{ .sorted_map_remove = key },
                    }) catch |err| switch (err) {
                        error.KeyNotFound => return false,
                        else => |e| return e,
                    };
                    return true;
                }

                // number of keys strictly less than `key` (the inverse of getByIndex)
                pub fn rank(self: SortedMap(write_mode), key: []const u8) !u64 {
                    const slot_ptr = try self.cursor.resolved();
                    switch (slot_ptr.slot.tag) {
                        .none => return 0,
                        .sorted_map, .sorted_set => {},
                        else => return error.UnexpectedTag,
                    }
                    var core_reader = self.cursor.db.core.reader();
                    try core_reader.seekTo(slot_ptr.slot.value);
                    const header: BTreeHeader = @bitCast(try takeInt(&core_reader.interface, BTreeHeaderInt, .big));
                    return try self.cursor.db.sortedRank(header.root_ptr, key);
                }
            };
        }

        // a sorted set of byte-string keys (a SortedMap with no values). keys are
        // stored directly in the leaves, which avoids a key-value pair per entry.
        pub fn SortedSet(comptime write_mode: WriteMode) type {
            return struct {
                map: SortedMap(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !SortedSet(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .sorted_map, .sorted_set => .{ .map = .{ .cursor = cursor } },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .map = .{ .cursor = try cursor.writePath(void, &.{.{ .sorted_map_init = .{ .set = true } }}) },
                        },
                    };
                }

                pub fn readOnly(self: SortedSet(.read_write)) SortedSet(.read_only) {
                    return .{ .map = self.map.readOnly() };
                }

                pub fn slot(self: SortedSet(write_mode)) !Slot {
                    return try self.map.cursor.slot();
                }

                pub fn count(self: SortedSet(write_mode)) !u64 {
                    return try self.map.cursor.count();
                }

                pub fn iterator(self: SortedSet(write_mode)) !Cursor(write_mode).Iter {
                    return try self.map.iterator();
                }

                pub fn iteratorFrom(self: SortedSet(write_mode), start_key: []const u8) !Cursor(write_mode).Iter {
                    return try self.map.iteratorFrom(start_key);
                }

                pub fn iteratorFromIndex(self: SortedSet(write_mode), start_index: i65) !Cursor(write_mode).Iter {
                    return try self.map.iteratorFromIndex(start_index);
                }

                pub fn put(self: SortedSet(.read_write), key: []const u8) !void {
                    _ = try self.map.cursor.writePath(void, &.{
                        .{ .sorted_map_get = .{ .key = key } },
                    });
                }

                pub fn contains(self: SortedSet(write_mode), key: []const u8) !bool {
                    const cursor = try self.map.cursor.readPath(void, &.{
                        .{ .sorted_map_get = .{ .key = key } },
                    });
                    return cursor != null;
                }

                pub fn getIndexKeyValuePair(self: SortedSet(write_mode), index: i65) !?KeyValuePairCursor(.read_only) {
                    return try self.map.getIndexKeyValuePair(index);
                }

                pub fn remove(self: SortedSet(.read_write), key: []const u8) !bool {
                    return try self.map.remove(key);
                }

                pub fn rank(self: SortedSet(write_mode), key: []const u8) !u64 {
                    return try self.map.rank(key);
                }
            };
        }

        pub fn ArrayList(comptime write_mode: WriteMode) type {
            return struct {
                cursor: Database(db_kind, HashInt).Cursor(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !ArrayList(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .array_list => .{ .cursor = cursor },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .cursor = try cursor.writePath(void, &.{.array_list_init}),
                        },
                    };
                }

                pub fn readOnly(self: ArrayList(.read_write)) ArrayList(.read_only) {
                    return .{ .cursor = self.cursor.readOnly() };
                }

                pub fn slot(self: ArrayList(write_mode)) !Slot {
                    return try self.cursor.slot();
                }

                pub fn count(self: ArrayList(write_mode)) !u64 {
                    return try self.cursor.count();
                }

                pub fn iterator(self: ArrayList(write_mode)) !Cursor(write_mode).Iter {
                    return try self.cursor.iterator();
                }

                pub fn iteratorFrom(self: ArrayList(write_mode), index: i65) !Cursor(write_mode).Iter {
                    return try Cursor(write_mode).Iter.initArrayListFromIndex(self.cursor, index);
                }

                pub fn getCursor(self: ArrayList(write_mode), index: i65) !?Cursor(.read_only) {
                    return try self.cursor.readPath(void, &.{
                        .{ .array_list_get = index },
                    });
                }

                pub fn getSlot(self: ArrayList(write_mode), index: i65) !?Slot {
                    return try self.cursor.readPathSlot(void, &.{
                        .{ .array_list_get = index },
                    });
                }

                pub fn put(self: ArrayList(.read_write), index: i65, data: WriteableData) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .array_list_get = index },
                        .{ .write = data },
                    });
                }

                pub fn putCursor(self: ArrayList(.read_write), index: i65) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .{ .array_list_get = index },
                    });
                }

                pub fn append(self: ArrayList(.read_write), data: WriteableData) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .array_list_append,
                        .{ .write = data },
                    });
                }

                pub fn appendCursor(self: ArrayList(.read_write)) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .array_list_append,
                    });
                }

                pub fn appendContext(self: ArrayList(.read_write), data: WriteableData, ctx: anytype) !void {
                    const Ctx = @TypeOf(ctx);
                    _ = try self.cursor.writePath(Ctx, &.{
                        .array_list_append,
                        .{ .write = data },
                        .{ .ctx = ctx },
                    });
                }

                pub fn slice(self: ArrayList(.read_write), size: u64) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .array_list_slice = .{ .size = size } },
                    });
                }
            };
        }

        pub fn LinkedArrayList(comptime write_mode: WriteMode) type {
            return struct {
                cursor: Database(db_kind, HashInt).Cursor(write_mode),

                pub fn init(cursor: Database(db_kind, HashInt).Cursor(write_mode)) !LinkedArrayList(write_mode) {
                    return switch (write_mode) {
                        .read_only => switch ((try cursor.resolved()).slot.tag) {
                            .none, .linked_array_list => .{ .cursor = cursor },
                            else => error.UnexpectedTag,
                        },
                        .read_write => .{
                            .cursor = try cursor.writePath(void, &.{.linked_array_list_init}),
                        },
                    };
                }

                pub fn readOnly(self: LinkedArrayList(.read_write)) LinkedArrayList(.read_only) {
                    return .{ .cursor = self.cursor.readOnly() };
                }

                pub fn slot(self: LinkedArrayList(write_mode)) !Slot {
                    return try self.cursor.slot();
                }

                pub fn count(self: LinkedArrayList(write_mode)) !u64 {
                    return try self.cursor.count();
                }

                pub fn iterator(self: LinkedArrayList(write_mode)) !Cursor(write_mode).Iter {
                    return try self.cursor.iterator();
                }

                pub fn iteratorFrom(self: LinkedArrayList(write_mode), index: i65) !Cursor(write_mode).Iter {
                    return try Cursor(write_mode).Iter.initLinkedArrayListFromIndex(self.cursor, index);
                }

                pub fn getCursor(self: LinkedArrayList(write_mode), index: i65) !?Cursor(.read_only) {
                    return try self.cursor.readPath(void, &.{
                        .{ .linked_array_list_get = index },
                    });
                }

                pub fn getSlot(self: LinkedArrayList(write_mode), index: i65) !?Slot {
                    return try self.cursor.readPathSlot(void, &.{
                        .{ .linked_array_list_get = index },
                    });
                }

                pub fn put(self: LinkedArrayList(.read_write), index: i65, data: WriteableData) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .linked_array_list_get = index },
                        .{ .write = data },
                    });
                }

                pub fn putCursor(self: LinkedArrayList(.read_write), index: i65) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .{ .linked_array_list_get = index },
                    });
                }

                pub fn append(self: LinkedArrayList(.read_write), data: WriteableData) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .linked_array_list_append,
                        .{ .write = data },
                    });
                }

                pub fn appendCursor(self: LinkedArrayList(.read_write)) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .linked_array_list_append,
                    });
                }

                pub fn appendContext(self: LinkedArrayList(.read_write), data: WriteableData, ctx: anytype) !void {
                    const Ctx = @TypeOf(ctx);
                    _ = try self.cursor.writePath(Ctx, &.{
                        .linked_array_list_append,
                        .{ .write = data },
                        .{ .ctx = ctx },
                    });
                }

                pub fn slice(self: LinkedArrayList(.read_write), offset: u64, size: u64) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .linked_array_list_slice = .{ .offset = offset, .size = size } },
                    });
                }

                pub fn concat(self: LinkedArrayList(.read_write), list: Slot) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .linked_array_list_concat = .{ .list = list } },
                    });
                }

                pub fn insert(self: LinkedArrayList(.read_write), index: i65, data: WriteableData) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .linked_array_list_insert = index },
                        .{ .write = data },
                    });
                }

                pub fn insertCursor(self: LinkedArrayList(.read_write), index: i65) !Cursor(.read_write) {
                    return try self.cursor.writePath(void, &.{
                        .{ .linked_array_list_insert = index },
                    });
                }

                pub fn remove(self: LinkedArrayList(.read_write), index: i65) !void {
                    _ = try self.cursor.writePath(void, &.{
                        .{ .linked_array_list_remove = index },
                    });
                }
            };
        }

        // compaction helpers

        fn Compactor(comptime target_db_kind: DatabaseKind, comptime OffsetMap: type) type {
            return struct {
                source_core: *Core(db_kind),
                target_core: *Core(target_db_kind),
                offset_map: OffsetMap,

                const Self = @This();
                const NodeHeader = struct {
                    kind_int: u8,
                    num: u8,
                };

                fn getOffset(self: *Self, source_offset: u64) !?u64 {
                    return self.offset_map.get(source_offset);
                }

                fn reserveBlock(self: *Self, comptime size: usize) !u64 {
                    const offset = try self.target_core.length();
                    var writer = self.target_core.writer();
                    try writer.seekTo(offset);
                    const empty_block: [size]u8 = @splat(0);
                    try writer.interface.writeAll(&empty_block);
                    return offset;
                }

                fn visitObject(self: *Self, source_offset: u64, comptime size: usize, context: anytype, comptime populate: anytype) anyerror!u64 {
                    if (try self.getOffset(source_offset)) |target_offset| {
                        return target_offset;
                    }

                    const target_offset = try self.reserveBlock(size);
                    try self.offset_map.put(source_offset, target_offset);
                    try populate(self, source_offset, target_offset, context);
                    return target_offset;
                }

                fn remapSlot(self: *Self, slot: Slot) anyerror!Slot {
                    const new_offset = switch (slot.tag) {
                        .none, .uint, .int, .float, .short_bytes => return slot,
                        .bytes => try self.remapBytes(slot),
                        .index => try self.visitObject(slot.value, INDEX_BLOCK_SIZE, {}, populateIndex),
                        .array_list => try self.visitObject(slot.value, byteSizeOf(ArrayListHeader), {}, populateArrayList),
                        .linked_array_list => try self.visitObject(slot.value, byteSizeOf(BTreeHeader), {}, populateBTree),
                        .hash_map, .hash_set => try self.visitObject(slot.value, INDEX_BLOCK_SIZE, {}, populateHashMapOrSet),
                        .counted_hash_map, .counted_hash_set => try self.visitObject(slot.value, INDEX_BLOCK_SIZE + byteSizeOf(u64), {}, populateCountedHashMapOrSet),
                        .kv_pair => try self.visitObject(slot.value, byteSizeOf(KeyValuePair), Tag.kv_pair, populateKvPair),
                        .sorted_kv_pair => try self.visitObject(slot.value, byteSizeOf(SortedKeyValuePair), Tag.sorted_kv_pair, populateKvPair),
                        .sorted_map, .sorted_set => try self.visitObject(slot.value, byteSizeOf(BTreeHeader), {}, populateSortedMap),
                    };
                    return .{ .value = new_offset, .tag = slot.tag, .full = slot.full };
                }

                fn remapBytes(self: *Self, slot: Slot) !u64 {
                    if (try self.getOffset(slot.value)) |target_offset| {
                        return target_offset;
                    }

                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();

                    try reader.seekTo(slot.value);
                    const length = try takeInt(&reader.interface, u64, .big);

                    // total size: u64 length + bytes + optional 2-byte format_tag
                    const format_tag_size: u64 = if (slot.full) 2 else 0;
                    const total_payload = length + format_tag_size;

                    const new_offset = try self.target_core.length();
                    try writer.seekTo(new_offset);
                    try writer.interface.writeInt(u64, length, .big);

                    // copy bytes in chunks
                    var remaining = total_payload;
                    var buf: [4096]u8 = undefined;
                    while (remaining > 0) {
                        const chunk = @min(remaining, buf.len);
                        try reader.interface.readSliceAll(buf[0..chunk]);
                        try writer.interface.writeAll(buf[0..chunk]);
                        remaining -= chunk;
                    }

                    // bytes contain no references, so they can be streamed before they
                    // are memoized without opening a recursive cycle.
                    try self.offset_map.put(slot.value, new_offset);
                    return new_offset;
                }

                fn populateIndex(self: *Self, source_offset: u64, target_offset: u64, _: void) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();

                    // read 144-byte block (16 slots)
                    try reader.seekTo(source_offset);
                    var block_bytes: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                    try reader.interface.readSliceAll(&block_bytes);

                    // remap each slot
                    var block_reader = std.Io.Reader.fixed(&block_bytes);
                    var remapped_slots: [SLOT_COUNT]Slot = undefined;
                    for (&remapped_slots) |*s| {
                        const child_slot: Slot = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                        try child_slot.tag.validate();
                        s.* = try self.remapSlot(child_slot);
                    }

                    // write remapped block to target
                    try writer.seekTo(target_offset);
                    for (remapped_slots) |s| {
                        try writer.interface.writeInt(SlotInt, @bitCast(s), .big);
                    }
                }

                fn remapArrayListIndex(self: *Self, source_offset: u64, size: u64, shift: u6) anyerror!u64 {
                    const child_size = @as(u64, 1) << (shift * BIT_COUNT);

                    // full blocks can use the normal cache. partial blocks may
                    // be shared by lists with different sizes, so copy them
                    // separately and leave the slots beyond the size empty.
                    if (@as(u128, size) == @as(u128, child_size) * SLOT_COUNT) {
                        return (try self.remapSlot(.{ .value = source_offset, .tag = .index })).value;
                    }

                    const target_offset = try self.reserveBlock(INDEX_BLOCK_SIZE);
                    var reader = self.source_core.reader();
                    try reader.seekTo(source_offset);
                    var slots: [SLOT_COUNT]Slot = @splat(.{});
                    var remaining = size;
                    for (&slots) |*slot| {
                        if (remaining == 0) break;
                        const child_slot: Slot = @bitCast(try takeInt(&reader.interface, SlotInt, .big));
                        try child_slot.tag.validate();
                        const count = @min(remaining, child_size);
                        if (shift == 0) {
                            slot.* = try self.remapSlot(child_slot);
                        } else {
                            if (child_slot.tag != .index) return error.UnexpectedTag;
                            slot.* = child_slot;
                            slot.value = try self.remapArrayListIndex(child_slot.value, count, shift - 1);
                        }
                        remaining -= count;
                    }

                    var writer = self.target_core.writer();
                    try writer.seekTo(target_offset);
                    for (slots) |slot| {
                        try writer.interface.writeInt(SlotInt, @bitCast(slot), .big);
                    }
                    return target_offset;
                }

                fn populateArrayList(self: *Self, source_offset: u64, target_offset: u64, _: void) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();

                    // read ArrayListHeader (16 bytes)
                    try reader.seekTo(source_offset);
                    const header: ArrayListHeader = @bitCast(try takeInt(&reader.interface, ArrayListHeaderInt, .big));

                    const shift: u6 = @intCast(if (header.size <= SLOT_COUNT) 0 else std.math.log(u64, SLOT_COUNT, header.size - 1));
                    const remapped_index = try self.remapArrayListIndex(header.ptr, header.size, shift);

                    // write new ArrayListHeader with remapped ptr
                    try writer.seekTo(target_offset);
                    try writer.interface.writeInt(ArrayListHeaderInt, @bitCast(ArrayListHeader{
                        .ptr = remapped_index,
                        .size = header.size,
                    }), .big);
                }

                fn populateBTree(self: *Self, source_offset: u64, target_offset: u64, _: void) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();

                    try reader.seekTo(source_offset);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));

                    const remapped_root = try self.remapBTreeNode(header.root_ptr);

                    try writer.seekTo(target_offset);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{
                        .root_ptr = remapped_root,
                        .size = header.size,
                    }), .big);
                }

                fn remapBTreeNode(self: *Self, node_offset: u64) anyerror!u64 {
                    if (try self.getOffset(node_offset)) |target_offset| {
                        return target_offset;
                    }

                    var reader = self.source_core.reader();

                    // read the header first because the node kind determines its size
                    try reader.seekTo(node_offset);
                    const kind_int = try takeInt(&reader.interface, u8, .big);
                    const kind = std.enums.fromInt(BTreeNodeKind, kind_int) orelse return error.InvalidBTreeNodeKind;
                    const num = try takeInt(&reader.interface, u8, .big);
                    if (num > BTREE_SLOT_COUNT or (kind == .branch and num == 0)) return error.InvalidBTreeNode;

                    const header = NodeHeader{ .kind_int = kind_int, .num = num };
                    return switch (kind) {
                        .leaf => self.visitObject(node_offset, BTREE_LEAF_BLOCK_SIZE, header, populateBTreeLeaf),
                        .branch => self.visitObject(node_offset, BTREE_BRANCH_BLOCK_SIZE, header, populateBTreeBranch),
                    };
                }

                fn populateBTreeLeaf(self: *Self, source_offset: u64, target_offset: u64, header: NodeHeader) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();
                    try reader.seekTo(source_offset + BTREE_NODE_HEADER_SIZE);

                    var body: [BTREE_LEAF_BLOCK_SIZE - BTREE_NODE_HEADER_SIZE]u8 = @splat(0);
                    try reader.interface.readSliceAll(&body);
                    var body_reader = std.Io.Reader.fixed(&body);

                    var slots: [BTREE_SLOT_COUNT]Slot = undefined;
                    for (&slots) |*s| {
                        const value_slot: Slot = @bitCast(try takeInt(&body_reader, SlotInt, .big));
                        try value_slot.tag.validate();
                        s.* = try self.remapSlot(value_slot);
                    }

                    try writer.seekTo(target_offset);
                    try writer.interface.writeInt(u8, header.kind_int, .big);
                    try writer.interface.writeInt(u8, header.num, .big);
                    for (slots) |s| try writer.interface.writeInt(SlotInt, @bitCast(s), .big);
                }

                fn populateBTreeBranch(self: *Self, source_offset: u64, target_offset: u64, header: NodeHeader) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();
                    try reader.seekTo(source_offset + BTREE_NODE_HEADER_SIZE);

                    var body: [BTREE_BRANCH_BLOCK_SIZE - BTREE_NODE_HEADER_SIZE]u8 = @splat(0);
                    try reader.interface.readSliceAll(&body);
                    var body_reader = std.Io.Reader.fixed(&body);

                    var children: [BTREE_SLOT_COUNT]Slot = undefined;
                    for (&children) |*s| {
                        const child: Slot = @bitCast(try takeInt(&body_reader, SlotInt, .big));
                        try child.tag.validate();
                        if (child.tag == .index) {
                            const remapped_ptr = try self.remapBTreeNode(child.value);
                            s.* = .{ .value = remapped_ptr, .tag = .index, .full = child.full };
                        } else {
                            s.* = child;
                        }
                    }
                    var counts: [BTREE_SLOT_COUNT]u64 = undefined;
                    for (&counts) |*c| c.* = try takeInt(&body_reader, u64, .big);

                    try writer.seekTo(target_offset);
                    try writer.interface.writeInt(u8, header.kind_int, .big);
                    try writer.interface.writeInt(u8, header.num, .big);
                    for (children) |s| try writer.interface.writeInt(SlotInt, @bitCast(s), .big);
                    for (counts) |c| try writer.interface.writeInt(u64, c, .big);
                }

                fn populateHashMapOrSet(self: *Self, source_offset: u64, target_offset: u64, _: void) anyerror!void {
                    return self.populateHashMapOrSetCounted(source_offset, target_offset, false);
                }

                fn populateCountedHashMapOrSet(self: *Self, source_offset: u64, target_offset: u64, _: void) anyerror!void {
                    return self.populateHashMapOrSetCounted(source_offset, target_offset, true);
                }

                fn populateHashMapOrSetCounted(self: *Self, source_offset: u64, target_offset: u64, comptime counted: bool) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();

                    try reader.seekTo(source_offset);

                    const count_value: ?u64 = if (counted) try takeInt(&reader.interface, u64, .big) else null;

                    // read 144-byte root index block
                    var block_bytes: [INDEX_BLOCK_SIZE]u8 = @splat(0);
                    try reader.interface.readSliceAll(&block_bytes);

                    // remap each child slot in the block
                    var block_reader = std.Io.Reader.fixed(&block_bytes);
                    var remapped_slots: [SLOT_COUNT]Slot = undefined;
                    for (&remapped_slots) |*s| {
                        const child_slot: Slot = @bitCast(try takeInt(&block_reader, SlotInt, .big));
                        try child_slot.tag.validate();
                        s.* = try self.remapSlot(child_slot);
                    }

                    // write [optional count][remapped block] contiguously to target
                    try writer.seekTo(target_offset);
                    if (count_value) |c| {
                        try writer.interface.writeInt(u64, c, .big);
                    }
                    for (remapped_slots) |s| {
                        try writer.interface.writeInt(SlotInt, @bitCast(s), .big);
                    }
                }

                fn populateKvPair(self: *Self, source_offset: u64, target_offset: u64, tag: Tag) anyerror!void {
                    var reader = self.source_core.reader();
                    try reader.seekTo(source_offset);
                    var kv_pair = try decodeKvPair(&reader.interface, tag);

                    // remap key_slot and value_slot, and write the pair in the same form
                    kv_pair.key_slot = try self.remapSlot(kv_pair.key_slot);
                    kv_pair.value_slot = try self.remapSlot(kv_pair.value_slot);
                    var writer = self.target_core.writer();
                    try writer.seekTo(target_offset);
                    try encodeKvPair(&writer.interface, tag, kv_pair);
                }

                fn populateSortedMap(self: *Self, source_offset: u64, target_offset: u64, _: void) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();

                    try reader.seekTo(source_offset);
                    const header: BTreeHeader = @bitCast(try takeInt(&reader.interface, BTreeHeaderInt, .big));

                    const remapped_root = try self.remapSortedMapNode(header.root_ptr);

                    try writer.seekTo(target_offset);
                    try writer.interface.writeInt(BTreeHeaderInt, @bitCast(BTreeHeader{
                        .root_ptr = remapped_root,
                        .size = header.size,
                    }), .big);
                }

                fn remapSortedMapNode(self: *Self, node_offset: u64) anyerror!u64 {
                    if (try self.getOffset(node_offset)) |target_offset| {
                        return target_offset;
                    }

                    var reader = self.source_core.reader();

                    try reader.seekTo(node_offset);
                    const kind_int = try takeInt(&reader.interface, u8, .big);
                    const kind = std.enums.fromInt(SortedNodeKind, kind_int) orelse return error.InvalidBTreeNodeKind;
                    const num = try takeInt(&reader.interface, u8, .big);
                    if (num > BTREE_SLOT_COUNT or (kind == .branch and num == 0)) return error.InvalidBTreeNode;

                    const header = NodeHeader{ .kind_int = kind_int, .num = num };
                    return switch (kind) {
                        .leaf => self.visitObject(node_offset, SORTED_LEAF_BLOCK_SIZE, header, populateSortedMapLeaf),
                        .branch => self.visitObject(node_offset, SORTED_BRANCH_BLOCK_SIZE, header, populateSortedMapBranch),
                    };
                }

                fn populateSortedMapLeaf(self: *Self, source_offset: u64, target_offset: u64, header: NodeHeader) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();
                    try reader.seekTo(source_offset + BTREE_NODE_HEADER_SIZE);

                    var body: [SORTED_LEAF_BLOCK_SIZE - BTREE_NODE_HEADER_SIZE]u8 = @splat(0);
                    try reader.interface.readSliceAll(&body);
                    var body_reader = std.Io.Reader.fixed(&body);

                    var entries: [BTREE_SLOT_COUNT]Slot = undefined;
                    for (&entries) |*s| {
                        const entry: Slot = @bitCast(try takeInt(&body_reader, SlotInt, .big));
                        try entry.tag.validate();
                        s.* = try self.remapSlot(entry);
                    }

                    try writer.seekTo(target_offset);
                    try writer.interface.writeInt(u8, header.kind_int, .big);
                    try writer.interface.writeInt(u8, header.num, .big);
                    for (entries) |s| try writer.interface.writeInt(SlotInt, @bitCast(s), .big);
                }

                fn populateSortedMapBranch(self: *Self, source_offset: u64, target_offset: u64, header: NodeHeader) anyerror!void {
                    var reader = self.source_core.reader();
                    var writer = self.target_core.writer();
                    try reader.seekTo(source_offset + BTREE_NODE_HEADER_SIZE);

                    var body: [SORTED_BRANCH_BLOCK_SIZE - BTREE_NODE_HEADER_SIZE]u8 = @splat(0);
                    try reader.interface.readSliceAll(&body);
                    var body_reader = std.Io.Reader.fixed(&body);

                    var children: [BTREE_SLOT_COUNT]Slot = undefined;
                    for (&children) |*s| {
                        const child: Slot = @bitCast(try takeInt(&body_reader, SlotInt, .big));
                        try child.tag.validate();
                        if (child.tag == .index) {
                            const remapped_ptr = try self.remapSortedMapNode(child.value);
                            s.* = .{ .value = remapped_ptr, .tag = .index, .full = child.full };
                        } else {
                            s.* = child;
                        }
                    }
                    var separators: [BTREE_SLOT_COUNT]Slot = undefined;
                    for (&separators) |*s| {
                        const sep: Slot = @bitCast(try takeInt(&body_reader, SlotInt, .big));
                        try sep.tag.validate();
                        s.* = try self.remapSlot(sep);
                    }
                    var counts: [BTREE_SLOT_COUNT]u64 = undefined;
                    for (&counts) |*c| c.* = try takeInt(&body_reader, u64, .big);

                    try writer.seekTo(target_offset);
                    try writer.interface.writeInt(u8, header.kind_int, .big);
                    try writer.interface.writeInt(u8, header.num, .big);
                    for (children) |s| try writer.interface.writeInt(SlotInt, @bitCast(s), .big);
                    for (separators) |s| try writer.interface.writeInt(SlotInt, @bitCast(s), .big);
                    for (counts) |c| try writer.interface.writeInt(u64, c, .big);
                }
            };
        }
    };
}

const CoreMemory = struct {
    buffer: *std.Io.Writer.Allocating,
    max_size: ?u64,

    pub const Reader = struct {
        parent: *CoreMemory,
        interface: std.Io.Reader,
        pos: u64 = 0,

        pub fn seekTo(self: *Reader, offset: u64) !void {
            self.pos = offset;
        }

        fn stream(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const r: *Reader = @alignCast(@fieldParentPtr("interface", io_r));

            if (r.pos >= r.parent.buffer.written().len) return error.EndOfStream;

            const max_size = @min(@backingInt(limit), r.parent.buffer.written().len - r.pos);
            if (max_size == 0) return 0;

            const size = try io_w.write(r.parent.buffer.written()[r.pos..(r.pos + max_size)]);
            r.pos += size;
            return size;
        }
    };

    const Writer = struct {
        parent: *CoreMemory,
        interface: std.Io.Writer,
        pos: u64 = 0,

        fn resizeBuffer(self: Writer, new_size: u64) !void {
            if (new_size > self.parent.buffer.written().len) {
                if (self.parent.max_size) |max_size| {
                    if (new_size > max_size) {
                        return error.MaxSizeExceeded;
                    }
                }
                try self.parent.buffer.ensureTotalCapacity(new_size);
                self.parent.buffer.writer.end = new_size;
            }
        }

        pub fn seekTo(self: *Writer, offset: u64) !void {
            self.pos = offset;
        }

        pub fn logicalPos(self: Writer) u64 {
            return self.pos;
        }

        fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));

            if (splat != 1) unreachable; // splat isn't supported
            if (io_w.buffered().len > 0) unreachable; // buffering isn't supported

            for (data) |buf| {
                const n = buf.len;
                if (n == 0) continue;
                const old_size = w.parent.buffer.written().len;
                const new_position = w.pos + @as(u64, @intCast(n));
                w.resizeBuffer(new_position) catch return error.WriteFailed;
                if (w.pos > old_size) {
                    @memset(w.parent.buffer.written()[old_size..w.pos], 0);
                }
                @memcpy(w.parent.buffer.written()[w.pos..new_position], buf);
                w.pos = new_position;
                return io_w.consume(n);
            }

            return error.WriteFailed;
        }
    };

    pub fn reader(self: *CoreMemory) Reader {
        return .{
            .parent = self,
            .interface = .{
                .vtable = &.{ .stream = Reader.stream },
                .buffer = &.{},
                .seek = 0,
                .end = 0,
            },
        };
    }

    pub fn writer(self: *CoreMemory) Writer {
        return .{
            .parent = self,
            .interface = .{
                .vtable = &.{ .drain = Writer.drain },
                .buffer = &.{},
            },
        };
    }

    pub fn length(self: *const CoreMemory) !u64 {
        return self.buffer.written().len;
    }

    pub fn setLength(self: *CoreMemory, len: u64) !void {
        if (len > self.buffer.written().len) return error.InvalidLength;
        self.buffer.shrinkRetainingCapacity(@intCast(len));
    }

    pub fn sync(_: *const CoreMemory) !void {}

    pub fn flush(_: *CoreMemory) !void {}
};

const CoreFile = struct {
    io: std.Io,
    file: std.Io.File,
    fsync: bool,

    pub const Reader = std.Io.File.Reader;
    pub const Writer = std.Io.File.Writer;

    pub fn reader(self: *const CoreFile) Reader {
        return self.file.reader(self.io, &.{});
    }

    pub fn writer(self: *const CoreFile) Writer {
        return self.file.writer(self.io, &.{});
    }

    pub fn length(self: *const CoreFile) !u64 {
        return try self.file.length(self.io);
    }

    pub fn setLength(self: *const CoreFile, len: u64) !void {
        try self.file.setLength(self.io, len);
    }

    pub fn sync(self: *const CoreFile) !void {
        if (!self.fsync) return;
        try self.file.sync(self.io);
    }

    pub fn flush(_: *const CoreFile) !void {}
};

const CoreBufferedFile = struct {
    memory: CoreMemory,
    memory_max_size: u64,
    memory_pos: u64 = 0,
    file: CoreFile,
    // the file's length, cached so that `length` doesn't need to ask the OS
    // every time data is allocated. another process may write to the file
    // whenever this one isn't, so it is only set once we begin writing, and
    // it is cleared when the writes are flushed.
    file_len: ?u64 = null,

    pub const Reader = struct {
        parent: *CoreBufferedFile,
        interface: std.Io.Reader,
        pos: u64 = 0,

        pub fn seekTo(self: *Reader, offset: u64) !void {
            self.pos = offset;
        }

        fn stream(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const r: *Reader = @alignCast(@fieldParentPtr("interface", io_r));

            const dest = limit.slice(try io_w.writableSliceGreedy(1));
            const buffer_len = r.parent.memory.buffer.written().len;

            // read from the in-memory buffer
            if (r.pos >= r.parent.memory_pos and r.pos < r.parent.memory_pos + buffer_len) {
                const mem_pos: usize = @intCast(r.pos - r.parent.memory_pos);
                const size = @min(dest.len, buffer_len - mem_pos);
                @memcpy(dest[0..size], r.parent.memory.buffer.written()[mem_pos..][0..size]);
                r.pos += size;
                io_w.advance(size);
                return size;
            }
            // read from the disk
            else {
                var file_reader = r.parent.file.reader();
                file_reader.seekTo(r.pos) catch return error.ReadFailed;
                const before_buffer = buffer_len > 0 and r.pos < r.parent.memory_pos;
                const max_size: usize = if (before_buffer) @intCast(@min(dest.len, r.parent.memory_pos - r.pos)) else dest.len;
                const size = file_reader.interface.readSliceShort(dest[0..max_size]) catch return error.ReadFailed;
                if (size == 0 and max_size > 0) {
                    // a sparse write can position the buffer past the file's end;
                    // the gap between disk EOF and memory_pos reads as zeroes.
                    if (before_buffer) {
                        @memset(dest[0..max_size], 0);
                        r.pos += max_size;
                        io_w.advance(max_size);
                        return max_size;
                    }
                    return error.EndOfStream;
                }
                r.pos += size;
                io_w.advance(size);
                return size;
            }
        }
    };

    pub const Writer = struct {
        parent: *CoreBufferedFile,
        interface: std.Io.Writer,
        pos: u64 = 0,

        pub fn seekTo(self: *Writer, offset: u64) !void {
            self.pos = offset;
        }

        fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));
            const parent = w.parent;

            if (splat != 1) unreachable; // splat isn't supported
            if (io_w.buffered().len > 0) unreachable; // buffering isn't supported

            for (data) |buf| {
                const n = buf.len;
                if (n == 0) continue;

                // the in-memory buffer is a single contiguous window of the file
                // starting at memory_pos. start a new window at this position if
                // the buffer is empty, the write is past the end of the window,
                // or the write would grow the window beyond the max size.
                const buffer_size = parent.memory.buffer.written().len;
                if (buffer_size == 0 or
                    w.pos > parent.memory_pos + buffer_size or
                    (w.pos >= parent.memory_pos and w.pos - parent.memory_pos + n > parent.memory_max_size))
                {
                    parent.flush() catch return error.WriteFailed;
                    parent.memory_pos = w.pos;
                }

                // write to the in-memory buffer
                if (w.pos >= parent.memory_pos and w.pos - parent.memory_pos + n <= parent.memory_max_size) {
                    var memory_writer = parent.memory.writer();
                    memory_writer.seekTo(w.pos - parent.memory_pos) catch return error.WriteFailed;
                    memory_writer.interface.writeAll(buf) catch return error.WriteFailed;
                }
                // write to the disk
                else {
                    // a direct disk write that overlaps the buffered region would be
                    // clobbered by a later flush of stale buffer bytes, so flush first
                    if (w.pos < parent.memory_pos + parent.memory.buffer.written().len and w.pos + n > parent.memory_pos) {
                        parent.flush() catch return error.WriteFailed;
                    }
                    parent.writeToFile(w.pos, buf) catch return error.WriteFailed;
                }

                // cache the file's length only after a successful write. a failed
                // one may leave nothing to flush, so nothing would clear it.
                if (parent.file_len == null) {
                    parent.file_len = parent.file.length() catch return error.WriteFailed;
                }

                w.pos += n;
                return io_w.consume(n);
            }

            return error.WriteFailed;
        }
    };

    pub fn reader(self: *CoreBufferedFile) Reader {
        return .{
            .parent = self,
            .interface = .{
                .vtable = &.{ .stream = Reader.stream },
                .buffer = &.{},
                .seek = 0,
                .end = 0,
            },
        };
    }

    pub fn writer(self: *CoreBufferedFile) Writer {
        return .{
            .parent = self,
            .interface = .{
                .vtable = &.{ .drain = Writer.drain },
                .buffer = &.{},
            },
        };
    }

    pub fn length(self: *const CoreBufferedFile) !u64 {
        const file_len = self.file_len orelse try self.file.length();
        const buffer_size = self.memory.buffer.written().len;
        // a failed allocation or a rollback can leave an empty
        // buffer positioned beyond the file's end.
        if (buffer_size == 0) return file_len;
        return @max(self.memory_pos + buffer_size, file_len);
    }

    pub fn setLength(self: *CoreBufferedFile, len: u64) !void {
        // discard buffered bytes past the new end rather than flushing them.
        // a rollback must not depend on writing the data it is throwing away,
        // because that write may be what failed (e.g. the disk is full).
        const buffer_size = self.memory.buffer.written().len;
        if (len <= self.memory_pos) {
            self.memory.buffer.clearRetainingCapacity();
        } else if (len < self.memory_pos + buffer_size) {
            self.memory.buffer.shrinkRetainingCapacity(@intCast(len - self.memory_pos));
        }
        self.file_len = null;
        try self.file.setLength(len);
    }

    pub fn sync(self: *CoreBufferedFile) !void {
        try self.flush();
        try self.file.sync();
    }

    pub fn flush(self: *CoreBufferedFile) !void {
        self.file_len = null;
        if (self.memory.buffer.written().len > 0) {
            try self.writeToFile(self.memory_pos, self.memory.buffer.written());
            self.memory.buffer.clearRetainingCapacity();
        }
    }

    fn writeToFile(self: *CoreBufferedFile, pos: u64, bytes: []const u8) !void {
        // if the write fails partway, the file's length is unknown
        const file_len = self.file_len;
        self.file_len = null;

        var file_writer = self.file.writer();
        try file_writer.seekTo(pos);
        try file_writer.interface.writeAll(bytes);

        if (file_len) |len| self.file_len = @max(len, pos + bytes.len);
    }
};

fn byteSizeOf(T: type) u16 {
    return @bitSizeOf(T) / 8;
}

fn takeInt(reader: *std.Io.Reader, comptime T: type, endian: std.lang.Endian) !T {
    var buffer: [byteSizeOf(T)]u8 = undefined;
    try reader.readSliceAll(&buffer);
    return std.mem.readInt(T, &buffer, endian);
}

fn BoundedArray(comptime T: type, comptime buffer_capacity: usize) type {
    const alignment: std.mem.Alignment = .of(T);
    return struct {
        const Self = @This();
        buffer: [buffer_capacity]T align(alignment.toByteUnits()) = undefined,
        len: usize = 0,

        pub fn init(len: usize) error{Overflow}!Self {
            if (len > buffer_capacity) return error.Overflow;
            return Self{ .len = len };
        }

        pub fn slice(self: anytype) switch (@TypeOf(&self.buffer)) {
            *align(alignment.toByteUnits()) [buffer_capacity]T => []align(alignment.toByteUnits()) T,
            *align(alignment.toByteUnits()) const [buffer_capacity]T => []align(alignment.toByteUnits()) const T,
            else => unreachable,
        } {
            return self.buffer[0..self.len];
        }

        pub fn constSlice(self: *const Self) []align(alignment.toByteUnits()) const T {
            return self.slice();
        }

        pub fn get(self: *const Self, i: usize) T {
            return self.constSlice()[i];
        }

        pub fn set(self: *Self, i: usize, item: T) void {
            self.slice()[i] = item;
        }

        pub fn ensureUnusedCapacity(self: *const Self, additional_count: usize) error{Overflow}!void {
            if (self.len + additional_count > buffer_capacity) {
                return error.Overflow;
            }
        }

        pub fn addOne(self: *Self) error{Overflow}!*T {
            try self.ensureUnusedCapacity(1);
            return self.addOneAssumeCapacity();
        }

        pub fn addOneAssumeCapacity(self: *Self) *T {
            std.debug.assert(self.len < buffer_capacity);
            self.len += 1;
            return &self.slice()[self.len - 1];
        }

        pub fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            const item = self.get(self.len - 1);
            self.len -= 1;
            return item;
        }

        pub fn append(self: *Self, item: T) error{Overflow}!void {
            const new_item_ptr = try self.addOne();
            new_item_ptr.* = item;
        }
    };
}
