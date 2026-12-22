#!/bin/bash
# Tests of module/recording.sh: the end of a session with another one active (adb forwards, the STF broadcast 'off'),
# the lock of the broadcast and the watchdog of the recordings without a session end.
source "$(dirname "$0")/lib.sh"
require_cmd jq
require_cmd python3
cd "$REPO" || exit 1

export LOG_DIR="$WORK/log" BROADCAST_HOST=device BROADCAST_PORT=2223 BROADCAST_LOCK="$WORK/broadcast.lock"
export PLATFORM_NAME=android APPIUM_PORT=4723 LOGGER_LEVEL=INFO
mkdir -p "$LOG_DIR"
PATH="${WORK}/bin:${PATH}"
# shellcheck source=../files/util/logger.sh
source files/util/logger.sh
# shellcheck source=../files/module/recording.sh
source files/module/recording.sh

# the tools of the module: nc and adb record their calls (nc with its input), no ffmpeg reads the broadcast
stub nc "echo \"nc|\$*|\$(cat)\" >> '${WORK}/calls.log'"
record_stub adb
record_stub pkill
stub pgrep 'exit 1'

reset_state() {
  reset_calls
  rm -rf "${LOG_DIR:?}"/.recording-artifact-* "$BROADCAST_LOCK"
  RECORDING_ORPHANS=""
}

section "the end of a session"
# the share itself is the subject of tests/e2e_test.sh
share() {
  echo "share|$1" >> "${WORK}/calls.log"
}
reset_state
recordingEnded s1 > /dev/null
wait
check "the adb forwards are removed without another session" "forward|--remove-all" "$(calls adb)"
check "the recording is shared" "s1" "$(calls share)"
reset_state
touch "$LOG_DIR/.recording-artifact-s2"
out="$(recordingEnded s1)"
wait
check "the adb forwards of another active session stay" "" "$(calls adb)"
check_contains "the kept forwards are logged" "another session is active, its adb forwarding stays" "$out"
check "the recording is shared with another session active" "s1" "$(calls share)"
check "the active recordings are the markers" "s2" "$(activeRecordings)"
rm -f "$LOG_DIR/.recording-artifact-s2"
run_check "no active recordings without markers" bash -c "! (source files/util/logger.sh; source files/module/recording.sh; LOG_DIR='$LOG_DIR' activeRecordings)"
unset -f share
# shellcheck source=../files/module/recording.sh
source files/module/recording.sh

section "the share of a recording"
export TASK_LOG="$LOG_DIR/appium.log" LOG_FILE=session.log WDA_LOG_FILE="$LOG_DIR/wda.log" RECORDING_INFO_DIR="$WORK"
reset_state
echo "session s1" > "$TASK_LOG"
touch "$LOG_DIR/.recording-artifact-s1"
# the next session starts while the video of s1 is finalized
stopFfmpeg() {
  echo "next session" >> "$TASK_LOG"
}
share s1 > /dev/null 2>&1
check "the session log is shared before the video is finalized" "session s1" "$(cat "$LOG_DIR/s1/session.log")"
check "the lines of the next session stay in TASK_LOG" "next session" "$(cat "$TASK_LOG")"
check "the shared recording is registered for the uploader" "artifactId=s1" "$(cat "$LOG_DIR/.artifact-s1")"
check "the marker and the lock of the share are removed" "no|no" \
  "$(test -e "$LOG_DIR/.recording-artifact-s1" && echo yes || echo no)|$(test -e "$LOG_DIR/.sharing-artifact-s1" && echo yes || echo no)"

reset_state
echo "session s6" > "$TASK_LOG"
touch "$LOG_DIR/.recording-artifact-s6"
# the uploader reads .artifact-<id> on its creation (inotify): mv records whether the marker existed and what it gets
stub mv "if [[ \"\$2\" == '$LOG_DIR/.artifact-s6' ]]; then
  echo \"marker|\$(test -e \"\$2\" && echo exists)|\$(cat \"\$1\")\" >> '${WORK}/calls.log'
fi
exec '$(command -v mv)' \"\$@\""
# the earlier shares hashed the path of mv
hash -r
share s6 > /dev/null 2>&1
rm -f "${WORK}/bin/mv"
hash -r
check "the marker of the uploader appears complete: a written file is renamed to it" "|artifactId=s6" "$(calls marker)"
check "the marker of the uploader is the only file of the share left in LOG_DIR" ".artifact-s6" \
  "$(cd "$LOG_DIR" && echo .*artifact-s6)"

# share_wda <id> <SHARE_WDA_LOG> <content of the WDA log>: shares a session with the WDA log written by the connector
share_wda() {
  reset_state
  echo "session $1" > "$TASK_LOG"
  touch "$LOG_DIR/.recording-artifact-$1"
  printf '%s' "$3" > "$WDA_LOG_FILE"
  SHARE_WDA_LOG="$2" share "$1" > "$WORK/share.log" 2>&1
}
share_wda w1 false "wda w1"
check "SHARE_WDA_LOG=false: the WDA log is not shared" "no" "$(test -e "$LOG_DIR/w1/wda.log" && echo yes || echo no)"
check "SHARE_WDA_LOG=false: the WDA log of an older connector is emptied" "yes|" \
  "$(test -f "$WDA_LOG_FILE" && echo yes || echo no)|$(cat "$WDA_LOG_FILE")"
check_contains "SHARE_WDA_LOG=false: the emptied WDA log is logged" "is not shared (SHARE_WDA_LOG=false), emptied" "$(cat "$WORK/share.log")"
check "SHARE_WDA_LOG=false: the session is shared" "session w1" "$(cat "$LOG_DIR/w1/session.log")"
share_wda w2 false ""
check_not_contains "SHARE_WDA_LOG=false: an empty WDA log is not logged" "emptied" "$(cat "$WORK/share.log")"
share_wda w3 true "wda w3"
check "SHARE_WDA_LOG=true: the WDA log is shared and emptied" "wda w3|" "$(cat "$LOG_DIR/w3/wda.log")|$(cat "$WDA_LOG_FILE")"
check_contains "SHARE_WDA_LOG=true: the shared WDA log is logged" "Sharing file: $WDA_LOG_FILE" "$(cat "$WORK/share.log")"
share_wda w4 TRUE "wda w4"
check "SHARE_WDA_LOG=TRUE: the WDA log is shared and emptied, as the connector reads it in any case" "wda w4|" \
  "$(cat "$LOG_DIR/w4/wda.log" 2> /dev/null)|$(cat "$WDA_LOG_FILE")"
rm -f "$WDA_LOG_FILE"

reset_state
echo "session s4" > "$TASK_LOG"
touch "$LOG_DIR/.recording-artifact-s4"
# the files of the session, of another session and of the connector (appium#519)
for name in s4.log s4-logcat.txt s4_report.html s40.log s5.log tunnel.log wda-run.out background.exit; do
  echo "$name" > "$LOG_DIR/$name"
done
: > "$LOG_DIR/s4-empty.txt"
share s4 > /dev/null 2>&1
check "only the files named by the session id are shared with it" "s4-logcat.txt s4.log s4_report.html session.log" \
  "$(find "$LOG_DIR/s4" -type f -exec basename {} \; | LC_ALL=C sort | xargs)"
check "the files of the connector and of the other sessions stay in LOG_DIR" "background.exit s4-empty.txt s40.log s5.log tunnel.log wda-run.out" \
  "$(find "$LOG_DIR" -maxdepth 1 -type f ! -name '.*' ! -name appium.log -exec basename {} \; | LC_ALL=C sort | xargs)"
rm -f "$LOG_DIR"/s4-empty.txt "$LOG_DIR"/s40.log "$LOG_DIR"/s5.log "$LOG_DIR"/tunnel.log "$LOG_DIR"/wda-run.out "$LOG_DIR"/background.exit
# shellcheck source=../files/module/recording.sh
source files/module/recording.sh

reset_state
echo "session s2" > "$TASK_LOG"
touch "$LOG_DIR/.recording-artifact-s2"
finishRecordings > /dev/null 2>&1
# the uploader takes the recording, the next session writes into TASK_LOG
mv "$LOG_DIR/.artifact-s2" "$LOG_DIR/.uploading-artifact-s2"
echo "next session" > "$TASK_LOG"
# the deletion of the marker by finishRecordings runs share again (the inotify loop of the entrypoint)
out="$(share s2 2>&1)"
check "docker stop: the recording is not shared again on the deletion of its marker" "session s2|no" \
  "$(cat "$LOG_DIR/s2/session.log")|$(test -e "$LOG_DIR/.artifact-s2" && echo yes || echo no)"
check_contains "docker stop: the second share is logged" "s2 is already shared" "$out"
check "docker stop: TASK_LOG keeps the next session" "next session" "$(cat "$TASK_LOG")"
check "docker stop: the lock of the share is removed" "no" "$(test -e "$LOG_DIR/.sharing-artifact-s2" && echo yes || echo no)"

reset_state
echo "session s3" > "$TASK_LOG"
touch "$LOG_DIR/.recording-artifact-s3"
# the end of the session and docker stop at the same time
share s3 > "$WORK/share1.log" 2>&1 &
share s3 > "$WORK/share2.log" 2>&1 &
wait
check "two shares at the same time: the recording is shared once" "session s3" "$(cat "$LOG_DIR/s3/session.log")"
check_contains "two shares at the same time: the other one waits for it" "other thread shared artifacts for s3" \
  "$(cat "$WORK/share1.log" "$WORK/share2.log")"

section "the STF broadcast"
# mkdir of uutils coreutils (Ubuntu 26.04) gives one directory to two processes at once
for i in $(seq 20); do
  (takeLock "$WORK/race.lock" && echo "$i" >> "$WORK/race.won") &
done
wait
check "a lock taken by many processes at the same time is taken once" "1" "$(wc -l < "$WORK/race.won" | xargs)"
rm -f "$WORK/race.lock" "$WORK/race.won"
reset_state
broadcastOff > /dev/null
check "'off' is sent when no recording reads the broadcast" "device 2223 -q 0 -v|off" "$(calls nc)"
check "the lock is released" "no" "$(test -e "$BROADCAST_LOCK" && echo yes || echo no)"
reset_state
stub pgrep '[[ "$*" == "--full ffmpeg.*tcp://device:2223" ]] && echo 4242'
out="$(broadcastOff)"
check "'off' is not sent while another recording reads the broadcast" "" "$(calls nc)"
check_contains "the kept broadcast is logged" "another recording reads the STF broadcast, it stays 'on'" "$out"
stub pgrep 'exit 1'
reset_state
broadcastLock
(
  broadcastLock
  echo "second" >> "${WORK}/calls.log"
  broadcastUnlock
) &
sleep 0.5
check "the lock waits for its holder" "" "$(grep -x second "${WORK}/calls.log")"
broadcastUnlock
wait
check "the lock is taken after its release" "second" "$(grep -x second "${WORK}/calls.log")"
reset_state
touch "$BROADCAST_LOCK"
out="$(
  sleep() { :; }
  broadcastLock
)"
check_contains "the lock of a killed process is taken over" "the STF broadcast lock is held for 10 s, it is taken over" "$out"

section "the watchdog: stale markers"
# Appium knows the session "live"; "dead" and "live" are older than RECORDING_STALE_SEC, "fresh" is new
appium_sessions() {
  stub curl "echo '$1'"
}
stale_markers() {
  reset_state
  touch -t 202001010000 "$LOG_DIR/.recording-artifact-dead" "$LOG_DIR/.recording-artifact-live"
  touch "$LOG_DIR/.recording-artifact-fresh"
  removeStaleMarkers > "$WORK/watchdog.log" 2>&1
  activeRecordings | sort | tr '\n' ' ' | sed 's/ $//'
}
appium_sessions '{"value":[{"id":"live","created":1}]}'
check "the old marker of a session unknown to Appium is removed" "fresh live" "$(stale_markers)"
check_contains "the removal is logged" "the session dead is unknown to Appium" "$(cat "$WORK/watchdog.log")"
appium_sessions '{"value":[]}'
check "no session: every old marker is removed" "fresh" "$(stale_markers)"
stub curl 'exit 7'
check "Appium does not answer: no marker is removed" "dead fresh live" "$(stale_markers)"
appium_sessions '{"value":{"error":"unknown"}}'
check "an unexpected answer: no marker is removed" "dead fresh live" "$(stale_markers)"
appium_sessions '{"value":[]}'
check "ROUTER_UUID names the markers: no marker is removed" "dead fresh live" "$(ROUTER_UUID=router-1 stale_markers)"

section "the watchdog: ffmpeg without a session"
# a real process stands for the ffmpeg of the session "orphan", ps shows its command line; an async process of a
# script ignores SIGINT, so it is a python one that handles it like ffmpeg
python3 -c 'import signal, time; signal.signal(signal.SIGINT, signal.default_int_handler); time.sleep(60)' 2> /dev/null &
orphan=$!
stub pgrep "[[ \"\$*\" == '-x ffmpeg' ]] && echo $orphan; exit 0"
stub ps "if [[ \"\$1\" == -o ]]; then echo 'ffmpeg -f mjpeg -i tcp://device:2223 -y /tmp/orphan.mp4'; else exec /bin/ps \"\$@\"; fi"
reset_state
touch "$LOG_DIR/.recording-artifact-orphan"
RECORDING_ORPHAN_CHECKS=2 stopOrphanRecordings > /dev/null
check "an ffmpeg with the marker of its session is not counted" "" "$RECORDING_ORPHANS"
rm -f "$LOG_DIR/.recording-artifact-orphan"
touch "$LOG_DIR/.sharing-artifact-orphan"
RECORDING_ORPHAN_CHECKS=2 stopOrphanRecordings > /dev/null
check "an ffmpeg of a share in progress is not counted" "" "$RECORDING_ORPHANS"
rm -f "$LOG_DIR/.sharing-artifact-orphan"
RECORDING_ORPHAN_CHECKS=2 stopOrphanRecordings > /dev/null
check "an ffmpeg without a session is counted" "${orphan}:1" "$(echo "$RECORDING_ORPHANS" | xargs)"
check "it runs until RECORDING_ORPHAN_CHECKS" "yes" "$(kill -0 "$orphan" 2> /dev/null && echo yes || echo no)"
RECORDING_ORPHAN_CHECKS=2 stopOrphanRecordings > "$WORK/watchdog.log" 2>&1
wait "$orphan" 2> /dev/null
check "it is stopped after RECORDING_ORPHAN_CHECKS" "no" "$(kill -0 "$orphan" 2> /dev/null && echo yes || echo no)"
check_contains "the stop is logged" "records orphan without a session for 2 checks, it is stopped" "$(cat "$WORK/watchdog.log")"
check "the broadcast it read is switched off" "device 2223 -q 0 -v|off" "$(calls nc)"
check "the MJPEG relay of its recording is stopped" '--full|mjpeg-relay\.js .* orphan$' "$(calls pkill)"
check "the forgotten ffmpeg is not counted anymore" "" "$RECORDING_ORPHANS"

finish
