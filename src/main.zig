const std = @import("std");
const clap = @import("clap");
const bencode = @import("bencode.zig");

const File = struct {
    name: []const u8,
    length: i64, // Length of the file in byte
    corruptChunks: std.ArrayList(i64),
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const arena: std.mem.Allocator = init.arena.allocator();

    const io = init.io;

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr_writer = &stderr_file_writer.interface;

    const params_string =
        \\-h, --help              Display this help and exit.
        \\-t, --torrentfile <str> Path to the .torrent file.
        \\-p, --path <str>        Path to the directory containing the files.
    ;
    const params = comptime clap.parseParamsComptime(params_string);

    var diag: clap.Diagnostic = .{};
    var res = clap.parse(clap.Help, &params, clap.parsers.default, init.minimal.args, .{
        .diagnostic = &diag,
        .allocator = allocator,
    }) catch |err| {
        try diag.reportToFile(init.io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        //try clap.usage(stdout_writer, clap.Help, &params);
        //try clap.usageToFile(io, .stdout(), clap.Help, &params);
        try stdout_writer.print("{s}\n", .{params_string});
        try stdout_writer.flush();
    }
    const torrent_path = res.args.torrentfile orelse {
        _ = try stdout_writer.write("Set path to .torrent file with -t\nFull example: torscan -t archlinux.org -p ./\n");
        try stdout_writer.flush();
        return;
    };
    const directory_path = res.args.path orelse {
        _ = try stdout_writer.write("Set path to downloaded torrent with -p\nFull example: torscan -t archlinux.org -p ./\n");
        try stdout_writer.flush();
        return;
    };

    try stdout_writer.print("Torrent: {s} | Directory: {s}\n", .{torrent_path, directory_path});
    try stdout_writer.flush();

    const cwd = std.Io.Dir.cwd();

    const file = try cwd.openFile(io, torrent_path, .{});
    defer file.close(io);

    var torrent_file_buf: [1024]u8 = undefined;
    var torrent_file_reader = file.reader(io, &torrent_file_buf);
    const torrent_reader = &torrent_file_reader.interface;

    const directory = try cwd.openDir(io, directory_path, .{});
    defer directory.close(io);

    try scan(allocator, arena, io, stdout_writer, stderr_writer, torrent_reader, directory);

    try stdout_writer.flush(); // Don't forget to flush!
}

const ScanErrors = error {
    NonSupportedBTVersion,
};

const FileReader = struct {
    file: std.Io.File,
    reader: std.Io.File.Reader,
    interface: *std.Io.Reader,
};

const ScanData = struct {
    pieces: []const u8,
    piece_length: i64,
    files: std.ArrayList(File),
    directory: std.Io.Dir,
    io: std.Io,
    cur_file: i64,
    cur_file_read: usize,
    cur_reader: ?FileReader,
    cur_file_good: bool,
    allocator: std.mem.Allocator,
    chunk_buf: []u8,
    chunk_buf_len: usize,
    file_buf: [4096]u8,
};

fn scan(allocator: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, stdout: *std.Io.Writer, stderr: *std.Io.Writer,torrent_file: *std.Io.Reader, directory: std.Io.Dir) !void {
    const torrent_tree = try bencode.parse(torrent_file, arena);
   //try stdout.print("{f}\n", .{torrent_tree});
   //try stdout.flush();

    std.debug.assert(torrent_tree == .dictionary);

    const tt = torrent_tree.dictionary;

    const bt_version = tt.get("meta version");
    std.log.debug("bt version: {any}", .{bt_version});

    var file_list: std.ArrayList(File) = .empty;
    defer file_list.deinit(allocator);

    if (bt_version) |btver| { // BitTorrent v2
        std.debug.assert(btver == .integer);
        try stderr.print("Non supported BitTorrent version: {}\n", .{btver.integer});
        try stderr.flush();
        return ScanErrors.NonSupportedBTVersion;
    } else {
        const info = tt.get("info").?.dictionary;

        const piece_length = info.get("piece length").?.integer;

        if (info.get("files")) |files| {
            for (files.list.items) |f| {
                const file = f.dictionary;
                const length = file.get("length").?.integer;
                const path_list = file.get("path").?.list;

                var path_str_size = path_list.items.len - 1;
                for (path_list.items) |path| {
                    path_str_size += path.byteString.len;
                }
                const path = try allocator.alloc(u8, path_str_size);

                var byte_written: usize = 0;
                for (path_list.items, 0..) |p, i| {
                    const sub_path = p.byteString;
                    @memcpy(path[byte_written..], sub_path);
                    byte_written += sub_path.len;
                    if (i < path_list.items.len - 1) {
                        path[byte_written] = '/';
                    }
                }
                try file_list.append(allocator, .{
                    .name = path,
                    .length = length,
                    .corruptChunks = .empty,
                });
            }
        } else {
            const length = info.get("length").?.integer;
            const name = info.get("name").?.byteString;
            try stdout.print("{}|{s}\n", .{length, name});
            try stdout.flush();

            try file_list.append(allocator, .{
                .name = try allocator.dupe(u8, name),
                .length = length,
                .corruptChunks = .empty,
            });
        }
        defer {
            for (file_list.items) |f| {
                allocator.free(f.name);
            }
        }

        const pieces = info.get("pieces").?.byteString;
        const nbr_chunks = @divExact(pieces.len, 20);
        var scanned_chunks: usize = 0;
        var scan_data: ScanData = .{
            .pieces = pieces,
            .piece_length = piece_length,
            .files = file_list,
            .directory = directory,
            .io = io,
            .cur_file = -1,
            .cur_file_read = 0,
            .cur_reader = null,
            .cur_file_good = true,
            .allocator = allocator,
            .chunk_buf = try allocator.alloc(u8, @intCast(piece_length)),
            .chunk_buf_len = 0,
            .file_buf = undefined,
        };
        defer allocator.free(scan_data.chunk_buf);
        var corruptChunks: std.ArrayList(usize) = .empty;
        defer corruptChunks.deinit(allocator);
        while (scanned_chunks < nbr_chunks) {
            try read_next_chunk2(&scan_data);

            var out_buf: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
            std.crypto.hash.Sha1.hash(scan_data.chunk_buf[0..scan_data.chunk_buf_len], &out_buf, .{});
            const next_piece = pieces[scanned_chunks * 20 .. scanned_chunks * 20 + 20];

           //try stderr.print("{x}|{x}\n", .{next_piece, out_buf});
           //try stderr.flush();
            if (!std.mem.eql(u8, next_piece, &out_buf)) {
                scan_data.cur_file_good = false;
                try corruptChunks.append(allocator, scanned_chunks);
            }
            //const cur_file = scan_data.files.items[@intCast(scan_data.cur_file)];
           //try stdout.print("\r{s} {s} | {}/{}", .{if (scan_data.cur_file_good) "OK" else "BAD", cur_file.name, scanned_chunks, std.math.ceil(divInt(cur_file.length, piece_length))});
           //try stdout.flush();

            scanned_chunks += 1;
            try stdout.print("\rScanned {}/{} chunks", .{scanned_chunks, nbr_chunks});
            try stdout.flush();
        }
        _ = try stdout.write("\n");
        try stdout.flush();

        if (corruptChunks.items.len > 0) {
            _ = try stdout.write("Some chunks are corrupt:\n");
            try stdout.flush();

            var parsed_bytes: usize = 0;
            var cur_file: usize = 0;
            var cur_file_byte: usize = 0;

            var chunk_ind: usize = 0;
            while (chunk_ind < corruptChunks.items.len) {
                const lower_range = corruptChunks.items[chunk_ind]; // Inclusive
                var upper_range = corruptChunks.items[chunk_ind]+1; // Exclusive
                chunk_ind += 1;

                for (chunk_ind..corruptChunks.items.len) |i| {
                    chunk_ind = i;
                    const chunk = corruptChunks.items[i];
                    if (chunk == upper_range) {
                        upper_range += 1;
                    } else {
                        break;
                    }
                }

                try stdout.print("Chunks {}-{}, which corresponds to files:\n", .{lower_range, upper_range});
                //try stdout.print("Bytes {}-{}\n", .{lower_range * @as(usize, @intCast(piece_length)), upper_range * @as(usize, @intCast(piece_length))});
                try stdout.flush();

                const lower_range_byte: usize = lower_range * @as(usize, @intCast(piece_length));
                const upper_range_byte: usize = upper_range * @as(usize, @intCast(piece_length));
                // We "read" as much bytes as needed to go to the lower range
                while (parsed_bytes < lower_range_byte) {
                    const remaining = lower_range_byte - parsed_bytes;

                    const file = file_list.items[cur_file];
                    const remaining_file_bytes = @as(usize, @intCast(file.length)) - cur_file_byte;
                    if (remaining < remaining_file_bytes) {
                        cur_file_byte += remaining;
                        parsed_bytes += remaining;
                    } else {
                        parsed_bytes += remaining_file_bytes;
                        cur_file_byte = 0;
                        cur_file += 1;
                    }
                }

                while (parsed_bytes < upper_range_byte-1 and cur_file < file_list.items.len) { // We check cur_file because last chunk might be smaller
                    const remaining = upper_range_byte - parsed_bytes;

                    const file = file_list.items[cur_file];
                    const remaining_file_bytes = @as(usize, @intCast(file.length)) - cur_file_byte;
                    if (remaining < remaining_file_bytes) { // Remaining unread bytes for this file is bigger than the range of the corrupt chunk
                        try stdout.print("{s}: {}-{}\n", .{file.name, cur_file_byte, cur_file_byte+remaining});
                        try stdout.flush();
                        parsed_bytes += remaining;
                        cur_file_byte += remaining;
                    } else {
                        if (cur_file_byte == 0) {
                            try stdout.print("{s}: WHOLE FILE\n", .{file.name});
                        } else {
                            try stdout.print("{s}: {}-{}\n", .{file.name, cur_file_byte, cur_file_byte+remaining});
                        }
                        try stdout.flush();
                        parsed_bytes += remaining_file_bytes;
                        cur_file_byte = 0;
                        cur_file += 1;
                    }
                }
            }
        } else {
            _ = try stdout.write("Torrent scan detected no integrity issue\n");
            try stdout.flush();
        }
    }
}

fn read_next_chunk(scan_data: *ScanData) !void {
    scan_data.chunk_buf_len = 0;
    while (scan_data.chunk_buf_len < scan_data.piece_length) {
        if (scan_data.cur_reader) |*reader| {
            const read_from_file = try reader.interface.readSliceShort(scan_data.chunk_buf[scan_data.chunk_buf_len..@intCast(scan_data.piece_length)]);
            scan_data.chunk_buf_len += read_from_file;

            if (scan_data.chunk_buf_len < scan_data.piece_length) {
                scan_data.cur_reader.?.file.close(scan_data.io);
                scan_data.cur_reader = null;
            }
        } else {
            scan_data.cur_file += 1;
            scan_data.cur_file_good = true;
            if (scan_data.cur_file == scan_data.files.items.len) {
                break;
            }
            const next_file = scan_data.files.items[@intCast(scan_data.cur_file)];
            //const file = try scan_data.directory.openFile(scan_data.io, next_file.name, .{});
            scan_data.cur_reader = .{
                .file = try scan_data.directory.openFile(scan_data.io, next_file.name, .{}),
                .reader = undefined,
                .interface = undefined,
            };
            scan_data.cur_reader.?.reader = scan_data.cur_reader.?.file.reader(scan_data.io, &scan_data.file_buf);
            scan_data.cur_reader.?.interface = &scan_data.cur_reader.?.reader.interface;
        }
    }
}

fn open_next_file(scan_data: *ScanData) void {
    const file_path = scan_data.files.items[@intCast(scan_data.cur_file)].name;
    const file = scan_data.directory.openFile(scan_data.io, file_path, .{});
    if (file) |f| {
        scan_data.cur_reader = .{
            .file = f,
            .reader = undefined,
            .interface = undefined,
        };
        scan_data.cur_reader.?.reader = scan_data.cur_reader.?.file.reader(scan_data.io, &scan_data.file_buf);
        scan_data.cur_reader.?.interface = &scan_data.cur_reader.?.reader.interface;
    } else |_| {
        scan_data.cur_reader = null;
        return;
    }
}

fn read_next_chunk2(scan_data: *ScanData) !void {
    scan_data.chunk_buf_len = 0;

    if (scan_data.cur_file == -1) {
        scan_data.cur_file = 0;
        open_next_file(scan_data);
    }

    var doneReading = false;
    while (!doneReading) {
        const file = scan_data.files.items[@intCast(scan_data.cur_file)];
        if (scan_data.cur_reader) |reader| {
            const read_from_file = try reader.interface.readSliceShort(scan_data.chunk_buf[scan_data.chunk_buf_len..@intCast(scan_data.piece_length)]);
            scan_data.chunk_buf_len += read_from_file;
            scan_data.cur_file_read += read_from_file;
        } else {
            const remaining_from_file = @as(usize, @intCast(file.length)) - scan_data.cur_file_read;
            const remaining_to_read = @min(remaining_from_file, @as(usize, @intCast(scan_data.piece_length)) - scan_data.chunk_buf_len);
            scan_data.cur_file_read += remaining_to_read;
            scan_data.chunk_buf_len += remaining_to_read;
            std.log.debug("{}/{}", .{remaining_from_file, remaining_to_read});
        }

        if (scan_data.chunk_buf_len == scan_data.piece_length or (scan_data.cur_file == scan_data.files.items.len - 1 and scan_data.cur_file_read == file.length)) {
            doneReading = true;
        }

        if (scan_data.cur_file_read == file.length) {
            scan_data.cur_file_read = 0;
            scan_data.cur_file += 1;
            if (scan_data.cur_file < scan_data.files.items.len) {
                open_next_file(scan_data);
            }
        }
    }
}
