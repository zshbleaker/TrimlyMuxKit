# Contributing

## Layout

```text
Package.swift
Sources/TrimlyMuxKit/     the library
  Asset/                  MuxAsset, MuxSource and the resource loader
  Cache/                  the movie cache, stored indexes, sharing and turns of scans
  Matroska/               reading MKV and WebM: parsing, the scan, codec ids
  Movie/                  the virtual QuickTime movie
  Codec/                  format descriptions and codec headers
  PCM/                    raw PCM and WAV
  Bytes/                  the byte readers
  TrimlyMuxKit.docc/      documentation
Snippets/                 the programs that README and documentation quote
Examples/SMBPlayer/       a reader for SMB and a player, a package of its own
Tests/                    the tests and their files
Tools/                    test script, and the scripts that make the test files
```

Reading starts at `Asset/MuxAsset.swift`, goes on to `Cache/MuxMovieCache.swift`
and from there to `Matroska/Index/MKVDemuxer.swift` and
`Movie/QuickTimeMovieBuilder.swift`. `Movie/` uses no type of `Matroska/`; the
dependency runs the other way. The scan writes a `MuxSampleIndex` of `Movie/`, and
`Matroska/MKVMovieBuilder.swift` describes each track as a `MovieTrackSource` and
hands it to `QuickTimeMovieBuilder`, which writes the movie header.

## Testing

```sh
Tools/test.sh                    # the library and the SMB example
Tools/test.sh --asan             # under AddressSanitizer
Tools/test.sh --tsan             # under ThreadSanitizer
Tools/test.sh --filter MuxAsset  # further arguments go to swift test
Tools/test.sh --platforms        # compile only, for iOS, tvOS and visionOS
```

The tests run on macOS. The example's tests need `python3` (3.8 or later) for the
fake SMB server of TrimlySMBKit, and the script fails when they did not run. AV1
is decoded only on a Mac with a hardware decoder for it; elsewhere those cases are
left out.

A fix starts with a test that fails for the reason of the fault. Tests use Swift
Testing.

Code in `README.md` and in the documentation has to be part of a program in
`Snippets/` or in the example, and a test compares them. Change the program and
the text together.

## Test files

The files in `Tests/TrimlyMuxKitTests/Fixtures` are committed, so the tests need
no ffmpeg. `Tools/make-mkv-fixtures.sh` and `Tools/make-webm-fixtures.sh` make
them; the `.expected.json` beside each file is what ffprobe says of it. Another
version of ffmpeg writes other bytes, so run a script only when a file has to
change, and commit no other change to the files.

## Header digests

`MatroskaFileTests` keeps a SHA-256 of the movie header of every test file. The
header decides how AVFoundation plays a file, and a small change in it can go
unnoticed on one system and break another, so any change shows there.

Update a digest only when the change to the header is meant. First check that the
file still plays, decodes and exports: the asset tests do that, and listen to and
look at what you changed. Sample descriptions are written by CoreMedia, so a new
version of the system can change a header too. The digests in the repository are
from macOS 27.3.

## Rules that must hold

**Stored indexes stay readable or are made anew.** `MuxSampleIndex.formatVersion`
goes up whenever what the scan produces changes, so that an older index is built
again and not trusted. The key of an index (`MuxIndexKey`, and the fingerprint of
the header in `MKVDemuxer`) and the file names of `MuxFileIndexStore` never
change: every index stored so far would be lost. The raw values of
`PCMFormat.Encoding` and `PCMFormat.ByteOrder` are stored by users and stay.

**The cooperative pool is never blocked.** Reading blocks, so it happens on a
dispatch queue or on the caller's own thread. An `async` function that has to read
goes through `BlockingWork` or a queue of its own. A pool whose threads all wait
stops the whole process.

**A damaged file never traps.** What is read from a file is checked before it is
used in arithmetic, an index or a conversion, and becomes a `MuxError`. The same
holds for a stored index, which carries no checksum. `MKVDamageTests` damages
files at random and on purpose.

**Asset readers in tests go into one serialized suite.** A suite that reads or
exports with AVFoundation is an extension of `AVFoundationTests`. In parallel they
make so many asset readers that none of them delivers a sample any more. A test
never blocks while it waits; `copyNextSampleBuffer()` runs on a thread of its own.

**Logs hold no paths.** The text of a `MuxLog.Message` names no file, folder or
server. The source's name goes into `sourceName`, apart from the text.

**Only `MuxError` and `MuxFormat` may grow.** They are `@nonexhaustive`, so a new
case breaks nobody. Keep the `#if` around the attribute as long as the tools
version allows a compiler before Swift 6.2.3. A new case of any other public enum
breaks clients, and waits for a major version.

**The library has no dependencies.** What needs one is an example in a package of
its own.

## Releasing

1. In `CHANGELOG.md`, put the changes under the new version and its date, and add
   the link to the release at the bottom.
2. Run `Tools/test.sh`, `Tools/test.sh --asan` and `Tools/test.sh --tsan`.
3. Build for iOS, tvOS and visionOS:
   `xcodebuild build -scheme TrimlyMuxKit -destination 'generic/platform=iOS'`,
   and the same for `tvOS` and `visionOS`.
4. Tag the commit with the bare version, such as `1.0.0`, and push the tag. A tag
   that has been pushed is never moved.
5. Make a GitHub release of the tag, with the changelog entries as its notes.
