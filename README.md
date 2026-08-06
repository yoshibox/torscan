# What it is
An offline torrent integrity checker based on [torrentcheck](https://sourceforge.net/projects/torrentcheck/) that will tell you if your files are corrupted and which range of bytes is actually corrupted.

# How to use
## 1. Compile (with zig 0.16)
```
git clone https://github.com/yoshibox/torscan
cd torscan
zig build -Doptimize=ReleaseFast
```
## 2. Usage
`./zig-out/bin/torscan -t a.torrent -p path_to_download`

# Things that I need to do
- Cleanup the code
- Better reporting of errors
- Add BitTorrent v2 support

# Credits
- [zig-clap](https://github.com/Hejsil/zig-clap) Library used to parse command line arguments
- [torrentcheck](https://sourceforge.net/projects/torrentcheck/) The original project on which torscan is based
