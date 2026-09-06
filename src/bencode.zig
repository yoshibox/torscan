const std = @import("std");

pub const DictType = std.array_hash_map.String(BEncode);
pub const ListType = std.ArrayList(BEncode);

const BEncode = union(enum) {
    none,
    byteString: []const u8,
    dictionary: DictType,
    integer: i64,
    list: ListType,

    pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .none => {
            },
            .byteString => |str| {
                try writer.print("{s}", .{str});
            },
            .dictionary => |dict| {
                var iter = dict.iterator();
                while (iter.next()) |entry| {
                    try writer.print("{s}: {f}\n", .{entry.key_ptr.*, entry.value_ptr.*});
                }
            },
            .integer => |int| {
                _ = int;
            },
            .list => |list| {
                _ = list;
            }
        }
        try writer.flush();
    }

    pub fn is_torrent(be: *const BEncode) bool {
        if (be.* != .dictionary) {
            return false;
        }

        // TODO: Check if it contains all the keys https://en.wikipedia.org/wiki/Torrent_file#File_structure


        return true;
    }
};

const ParseError = error {
    NoNumber,
    WrongType,
} || std.Io.Reader.DelimiterError || std.Io.Writer.Error || std.fmt.ParseIntError || std.mem.Allocator.Error;

fn parse_dictionary(reader: *std.Io.Reader, allocator: std.mem.Allocator) ParseError!DictType {
    std.debug.assert(try reader.takeByte() == 'd');
    var dict: DictType = .empty;

    while (true) {
        const key = try parse_next(reader, allocator);
        if (key == .none) {
            break;
        }
        if (key != .byteString) {
            return ParseError.WrongType;
        }

        const value = try parse_next(reader, allocator);
        // TODO: Check if empty ?
        try dict.put(allocator, key.byteString, value);
    }

    std.debug.assert(try reader.takeByte() == 'e');
    return dict;
}

fn parse_byte_string(reader: *std.Io.Reader, allocator: std.mem.Allocator) ParseError![]const u8 {
    const nbr_str = try reader.takeDelimiter(':') orelse {
        return ParseError.NoNumber;
    };
    const nbr = try std.fmt.parseInt(u32, nbr_str, 10);
    const str = try reader.readAlloc(allocator, nbr);

    return str;
}

fn parse_integer(reader: *std.Io.Reader) !i64 {
    std.debug.assert(try reader.takeByte() == 'i');
    const nbr_str = try reader.takeDelimiter('e') orelse {
        return ParseError.NoNumber;
    };
    const nbr = try std.fmt.parseInt(i64, nbr_str, 10);
    return nbr;
}

fn parse_list(reader: *std.Io.Reader, allocator: std.mem.Allocator) ParseError!ListType {
    std.debug.assert(try reader.takeByte() == 'l');
    var list: ListType = .empty;
    while (true) {
        const next = try parse_next(reader, allocator);
        if (next == .none) {
            break;
        }
        try list.append(allocator, next);
    }
    std.debug.assert(try reader.takeByte() == 'e');
    return list;
}

fn parse_next(reader: *std.Io.Reader, allocator: std.mem.Allocator) !BEncode {
    const next_char = try reader.peekByte();
    switch (next_char) {
        'i' => { // Integer
            return .{ .integer = try parse_integer(reader) };
        },
        'l' => { // List
            return .{ .list = try parse_list(reader, allocator) };
        },
        'd' => { // Dictionary
            return .{ .dictionary = try parse_dictionary(reader, allocator)};
        },
        'e' => { // End
            return .none;
        },
        else => { // Byte string or error
            return .{ .byteString = try parse_byte_string(reader, allocator)};
        },
    }
}

pub fn parse(reader: *std.Io.Reader, allocator: std.mem.Allocator) !BEncode {
    const next_char = try reader.peekByte();
    std.debug.assert(next_char == 'd');
    return try parse_next(reader, allocator);
}
