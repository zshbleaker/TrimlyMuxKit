#!/usr/bin/env bash
# Make the MKV and MKA files of the tests, in Tests/TrimlyMuxKitTests/Fixtures/MKV.
#
#   Tools/make-mkv-fixtures.sh
#
# The files are committed, so that the tests need no ffmpeg. Run this only when one
# has to change: another version of ffmpeg writes other bytes, and tests compare
# digests. Every file is 2 s of 320x180 testsrc2 and a 440 Hz sine, small enough to
# keep the whole set under 2 MB.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${ROOT}/Tests/TrimlyMuxKitTests/Fixtures/MKV"
mkdir -p "${OUT}"

VIDEO=(-f lavfi -i "testsrc2=size=320x180:rate=30")
AUDIO=(-f lavfi -i "sine=frequency=440:sample_rate=48000")
OUTOPTS=(-t 2 -map_metadata -1 -fflags +bitexact)

ff() { ffmpeg -hide_banner -loglevel error -y "$@"; }

ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libx264 -preset veryfast -bf 3 -b_strategy 0 -g 30 \
    -c:a aac -b:a 96k -metadata title="Trimly fixture" "${OUT}/h264_bframes_aac.mkv"
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libx264 -preset veryfast -bf 0 -g 15 -c:a ac3 \
    "${OUT}/h264_nobframes_ac3.mkv"
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libx265 -preset fast -pix_fmt yuv420p10le -tag:v hvc1 \
    -x265-params "log-level=error:bframes=3:keyint=30:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
    -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -c:a eac3 \
    "${OUT}/hevc_hdr10_eac3.mkv"
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v prores_ks -profile:v 0 -c:a pcm_s16le "${OUT}/prores_pcm.mkv"
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libx264 -preset veryfast -bf 0 -g 30 -c:a flac "${OUT}/h264_flac.mkv"
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libx264 -preset veryfast -bf 0 -g 30 -c:a alac "${OUT}/h264_alac.mkv"
ff "${VIDEO[@]}" "${AUDIO[@]}" "${OUTOPTS[@]}" -c:v libx264 -preset veryfast -bf 0 -g 30 -c:a libmp3lame \
    "${OUT}/h264_mp3.mkv"
ff "${VIDEO[@]}" "${OUTOPTS[@]}" -c:v libx264 -preset veryfast -bf 2 -vf "select='not(mod(n\,3))'" -fps_mode vfr \
    "${OUT}/h264_vfr.mkv"
ff "${AUDIO[@]}" "${OUTOPTS[@]}" -c:a aac -b:a 96k "${OUT}/aac_only.mka"
# Cues sit at the end of an ffmpeg-written file: cutting the tail leaves a
# file with no Cues and a partial last cluster.
size=$(stat -f%z "${OUT}/h264_bframes_aac.mkv")
head -c $((size - 6000)) "${OUT}/h264_bframes_aac.mkv" > "${OUT}/h264_truncated_nocues.mkv"

# Ground truth: per-packet pts / flags / size for every stream.
for f in "${OUT}"/*.mkv "${OUT}"/*.mka; do
    ffprobe -v error -show_entries "packet=stream_index,pts_time,duration_time,flags,size,pos" \
        -show_entries "stream=index,codec_name,codec_type,width,height,sample_rate,channels" \
        -of json "$f" > "${f}.expected.json" || true
done

ls -l "${OUT}"
