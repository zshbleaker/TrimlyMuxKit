#!/usr/bin/env bash
# Make the WebM files of the tests, in Tests/TrimlyMuxKitTests/Fixtures/WebM.
#
#   Tools/make-webm-fixtures.sh
#
# The files are committed, so that the tests need no ffmpeg. Run this only when one
# has to change: another version of ffmpeg writes other bytes, and tests compare
# digests. 2 s of 320x180 testsrc2, as in make-mkv-fixtures.sh,
# but the audio is a 200 → 1400 Hz chirp (amplitude 1/8) instead of a sine: it
# never repeats, so a decoded start can be lined up with the source to the
# sample and a priming trimmed twice (or not at all) shows. Needs an ffmpeg
# with libvpx, libsvtav1 and libopus (Homebrew's); Vorbis uses ffmpeg's
# native encoder, which only writes stereo.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${ROOT}/Tests/TrimlyMuxKitTests/Fixtures/WebM"
mkdir -p "${OUT}"

VIDEO=(-f lavfi -i "testsrc2=size=320x180:rate=30")
CHIRP="0.125*sin(2*PI*(200*t+300*t*t))"
AUDIO=(-f lavfi -i "aevalsrc=${CHIRP}:s=48000")
STEREO=(-f lavfi -i "aevalsrc=${CHIRP}|${CHIRP}:s=48000")
OUTOPTS=(-t 2 -map_metadata -1 -fflags +bitexact)

ff() { ffmpeg -hide_banner -loglevel error -y "$@"; }

ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libvpx-vp9 -b:v 300k -g 30 -c:a libopus -b:a 64k \
    "${OUT}/vp9_opus.webm"
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libsvtav1 -g 30 -svtav1-params "log-level=0" -c:a libopus -b:a 64k \
    "${OUT}/av1_opus.webm"
ff "${VIDEO[@]}" "${STEREO[@]}" "${OUTOPTS[@]}" -c:v libvpx-vp9 -b:v 300k -g 30 -c:a vorbis -strict -2 \
    "${OUT}/vp9_vorbis.webm"
# Profile 2 (10-bit) with an HDR10 Colour element: the vpcC comes from the
# keyframe, the transfer function from Colour. The frames must be tagged
# (setparams): libvpx ignores -color_trc / -color_primaries on the output.
ff "${VIDEO[@]}" "${OUTOPTS[@]}" -vf "setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc" \
    -c:v libvpx-vp9 -b:v 300k -g 30 -pix_fmt yuv420p10le -profile:v 2 "${OUT}/vp9_hdr10.webm"
# No system decoder for VP8: the whole file is refused.
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libvpx -b:v 300k -c:a libopus "${OUT}/vp8_opus.webm"
# Audio-only WebM, 2.5 ms Opus frames: 120 samples, not a whole millisecond.
ff "${AUDIO[@]}" "${OUTOPTS[@]}" -c:a libopus -b:a 64k -frame_duration 2.5 "${OUT}/opus_only.webm"
# What a browser's MediaRecorder writes: no Cues, no Duration, unknown-size
# Segment and Clusters.
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libvpx-vp9 -b:v 300k -g 30 -deadline realtime -c:a libopus \
    -live 1 "${OUT}/vp9_opus_live.webm"

# Many key frames, for seeking and thumbnails: 8 s, a key frame every second, no
# audio.
ff -f lavfi -i "testsrc2=size=160x90:rate=30" -t 8 -map_metadata -1 -fflags +bitexact \
    -c:v libvpx-vp9 -b:v 60k -g 30 -keyint_min 30 "${OUT}/vp9_gop.webm"

# Ground truth: per-packet pts / flags / size for every stream.
for f in "${OUT}"/*.webm; do
    ffprobe -v error -show_entries "packet=stream_index,pts_time,duration_time,flags,size,pos" \
        -show_entries "stream=index,codec_name,codec_type,width,height,sample_rate,channels" \
        -of json "$f" > "${f}.expected.json" || true
done

ls -l "${OUT}"
