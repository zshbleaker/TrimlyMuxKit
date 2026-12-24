# SMBPlayer

Plays an MKV, WebM or raw PCM file that is on an SMB share, with `AVPlayer`,
without copying it first. It shows how to give TrimlyMuxKit a source of your own:
[`Sources/SMBFileSource/SMBFileReader.swift`](Sources/SMBFileSource/SMBFileReader.swift)
reads with [TrimlySMBKit](https://github.com/zshbleaker/TrimlySMBKit). Copy that
file into your app; it builds for iOS, macOS, tvOS and visionOS.

## Running it

```sh
cd Examples/SMBPlayer
export SMB_HOST=nas.local SMB_USER=me SMB_PASSWORD=...
swift run SMBPlayer "Movies/film.mkv"
swift run SMBPlayer --pcm int24,48000,2 "Music/take.pcm"
```

The path starts with the name of the share. `--host`, `--port` and `--user` can be
given in place of the environment variables. The password comes from
`SMB_PASSWORD` only, as other processes can read a command line. `swift run
SMBPlayer --help` lists the rest.

It plays the sound and counts the pictures, as a command-line program has no
window to show them in.

## Why a package of its own

TrimlyMuxKit has no dependencies. TrimlySMBKit contains libsmb2, which is under
the LGPL. So the reader is not part of the library, and only who uses this example
takes on those terms. Read what TrimlySMBKit says about them before you ship it in
an app.

## Tests

```sh
swift test
```

They run on macOS, against the fake server of TrimlySMBKit on loopback, which
needs `python3`. They open the library's test files over SMB and compare what is
decoded with what is decoded from the same files on disk.
