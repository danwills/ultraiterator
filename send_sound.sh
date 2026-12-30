#!/bin/sh
# Sends this Linux machine's sound (what its speakers play) to UltraIterator on a phone, for Audio ›
# Listen to Audio › Network: RTP with 44.1 kHz 16-bit stereo samples, to port 46000, the address the
# app's Audio › Status shows. Works with PulseAudio and PipeWire (through pipewire-pulse). Ctrl+C stops.
#
#   send_sound.sh                       # find the phone on the local network (it must be on Network)
#   send_sound.sh 192.168.1.50          # a phone by its address
#   send_sound.sh 192.168.1.50 SOURCE   # another source (pactl list short sources)
#   send_sound.sh --find-phone          # just list the phones listening, and stop
#   send_sound.sh --delay 250 [PHONE]   # also hold this machine's speakers back 250 ms, to meet the visuals
#
# --delay: the phone's visuals trail what it hears by the network and its analysis, so the speakers here can
# be held back to match: what plays to the speakers goes through a null sink (net_sound), sent from there as
# it is and played on to the speakers through a loopback that far behind. Ctrl+C puts it all back as it was.
#
# Without ffmpeg, PulseAudio/PipeWire can send it themselves (until `pactl unload-module module-rtp-send`):
#   pactl load-module module-rtp-send source=$(pactl get-default-sink).monitor destination_ip=PHONE port=46000
# Windows: Voicemeeter's VBAN, an outgoing stream to the phone's address, port 6980.
set -e

# Broadcasts FIND to port 46000 on every network this machine is on; each phone listening answers
# "ULTRAITERATOR <model>". Prints "address model" a line, for 1.5 s of answers.
find_phones() {
    python3 -I - <<'EOF'
import socket, subprocess, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
s.settimeout(0.25)
out = subprocess.run(["ip", "-o", "-4", "addr", "show"], capture_output=True, text=True).stdout.split()
targets = {"255.255.255.255"} | {out[i + 1] for i, w in enumerate(out) if w == "brd"}
seen, end, sent = set(), time.time() + 1.5, 0
while time.time() < end:
    if time.time() > sent + 0.5:          # a few tries, in case wifi drops one
        for t in targets:
            try: s.sendto(b"ULTRAITERATOR?", (t, 46000))
            except OSError: pass
        sent = time.time()
    try: data, (addr, _) = s.recvfrom(256)
    except socket.timeout: continue
    if data.startswith(b"ULTRAITERATOR ") and addr not in seen:
        seen.add(addr); print(addr, data[14:].decode(errors="replace"), flush=True)
EOF
}

delay=0
case "$1" in --delay) delay=${2:?--delay needs milliseconds}; shift 2 ;; --delay=*) delay=${1#--delay=}; shift ;; esac
case "$delay" in *[!0-9]*) echo "--delay takes whole milliseconds"; exit 1 ;; esac

case "$1" in
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    --find-phone|--find) found=$(find_phones); [ -n "$found" ] && echo "$found" && exit 0
        echo "No phone answered (is UltraIterator open, on Audio › Listen to Audio › Network?)"; exit 1 ;;
    "") found=$(find_phones)
        [ -n "$found" ] || { echo "No phone answered (is UltraIterator open, on Audio › Listen to Audio › Network?)"; exit 1; }
        [ "$(echo "$found" | wc -l)" -eq 1 ] || { echo "Several phones answered, pick one:"; echo "$found"; exit 1; }
        echo "Found $found"; phone=${found%% *} ;;
    *) phone=$1 ;;
esac
send() {
    # Small capture fragments and no input buffering, so the visuals trail the speakers as little as can be.
    ffmpeg -loglevel warning -nostdin -fflags nobuffer -f pulse -fragment_size 1024 -i "$1" \
        -ac 2 -ar 44100 -acodec pcm_s16be -f rtp -pkt_size 1200 "rtp://$phone:46000" > /dev/null
}
if [ "$delay" -eq 0 ]; then
    src=${2:-$(pactl get-default-sink).monitor}
    echo "Sending $src to $phone:46000 (Ctrl+C stops)"
    send "$src"; exit
fi

# Delayed speakers: what plays straight to the speakers (an app, or PulseEffects' output) -> net_sound (a null
# sink), whose monitor is sent as it is and played on to the speakers through a loopback that delay behind.
# Only those streams move (picked before the loopback exists, so its own output isn't caught in the loop);
# ones going elsewhere (into PulseEffects, say) stay put.
speakers=$(pactl get-default-sink)
[ "$speakers" = net_sound ] && { echo "net_sound is already the default sink (another net_sound running?)"; exit 1; }
idx=$(pactl list short sinks | awk -v n="$speakers" '$2 == n {print $1}')
moved=$(pactl list short sink-inputs | awk -v s="$idx" '$2 == s {print $1}')
null=$(pactl load-module module-null-sink sink_name=net_sound sink_properties=device.description=net_sound)
# (sink_dont_move: PulseEffects pulls new streams into its own input, which made a loop of it, and silence.
# adjust_time 2: its latency is put right every 2 s, not 10, as it wandered ~410-500 ms of 600 between.)
loop=$(pactl load-module module-loopback source=net_sound.monitor sink="$speakers" sink_dont_move=true latency_msec="$delay" adjust_time=2)
# The loopback stutters for a moment while it settles on its latency, so its
# stream starts silent and fades in once it has (the phone gets the sound from the start either way).
lin=$(pactl list sink-inputs | awk -v m="$loop" '/^Sink Input #/ {i = substr($3, 2)} /Owner Module:/ && $3 == m {print i}')
if [ -n "$lin" ]; then
    pactl set-sink-input-volume "$lin" 0%
    (sleep "${SETTLE:-2}"; for v in 5 12 22 35 50 66 82 100; do pactl set-sink-input-volume "$lin" "$v%" 2>/dev/null || exit 0; sleep 0.07; done) &
fi
restore() {
    trap - EXIT INT TERM
    pactl set-default-sink "$speakers"
    # What's on net_sound now (the moved streams, and any started meanwhile) back to the speakers.
    ns=$(pactl list short sinks | awk '$2 == "net_sound" {print $1}')
    for i in $(pactl list short sink-inputs | awk -v s="$ns" '$2 == s {print $1}'); do pactl move-sink-input "$i" "$speakers" 2>/dev/null || true; done
    pactl unload-module "$loop" 2>/dev/null || true
    pactl unload-module "$null" 2>/dev/null || true
    echo "Speakers back to $speakers, undelayed"
}
trap restore EXIT INT TERM
pactl set-default-sink net_sound
for i in $moved; do pactl move-sink-input "$i" net_sound 2>/dev/null || true; done
echo "Sending to $phone:46000, the speakers ($speakers) $delay ms behind (Ctrl+C stops)"
send net_sound.monitor || true
