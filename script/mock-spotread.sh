#!/bin/bash
# Stands in for ArgyllCMS spotread, so the Spot Read page can be checked with no instrument attached. It imitates
# one instrument from mock-instruments.tsv: what it prints about itself, how it asks to be calibrated, the
# measurement conditions it refuses, and whether it gives a spectrum. It prints spotread's own phrases and takes
# its keys. It measures nothing: never record what it prints as a real reading.
#
# The phrases are the literals held in the spotread 3.5.0 program. Where blank lines fall, and the lines
# of the ready menu an instrument leaves out, have not been checked against a recorded session of any instrument.
#
#   LIGHTPRESS_MOCK_INSTRUMENT  the instrument to imitate, by its id in mock-instruments.tsv (required)
#   LIGHTPRESS_MOCK_DELAY     seconds before a reading takes itself (whole seconds; 0, the default, waits for a key)
#   LIGHTPRESS_MOCK_FAULTS    problems to stage once each, as READING:kind with kind one of misread, position,
#                           calibrate (default "3:misread")
#   LIGHTPRESS_MOCK_READINGS  file of readings to return in turn, one "X Y Z L a b" per line, repeating
set -euo pipefail
[ -t 0 ] && [ -t 1 ] || exit 71
filter="";spectrum=0;calibrate=1;log=""
for arg in "$@"; do
  case "$arg" in -Fn) filter=n;; -F5) filter=5;; -Fu) filter=u;; -Fp) filter=p;; -s) spectrum=1;; -N) calibrate=0;; -*) ;; *) log=$arg;; esac
done
instrument=$(awk -F'\t' -v id="${LIGHTPRESS_MOCK_INSTRUMENT:-}" '$1==id' "$(dirname "$0")/mock-instruments.tsv")
[ -n "$instrument" ] || { echo "mock-spotread: set LIGHTPRESS_MOCK_INSTRUMENT to an id in mock-instruments.tsv"; exit 64; }
IFS=$'\t' read -r id name reads filters spectral calibration banner <<< "$instrument"
# A colorimeter has no spectrum to give, whatever is asked of it.
[ "$spectral" = yes ] || spectrum=0
delay=${LIGHTPRESS_MOCK_DELAY:-0}
faults=" ${LIGHTPRESS_MOCK_FAULTS-3:misread} "
readings=("41.129953 43.066378 31.262763 71.600000 -1.199999 6.300000" "14.021670 9.865530 3.584536 37.600001 31.899994 22.099999" "78.531555 81.604457 66.240762 92.400000 -0.300001 1.000000")
if [ -n "${LIGHTPRESS_MOCK_READINGS:-}" ]; then
  readings=()
  while IFS= read -r line || [ -n "$line" ]; do [ -n "$line" ] && readings+=("$line"); done < "$LIGHTPRESS_MOCK_READINGS"
  [ "${#readings[@]}" -gt 0 ] || { echo "mock-spotread: no readings in '$LIGHTPRESS_MOCK_READINGS'"; exit 1; }
fi

pressed=""
# A timed-out wait counts as the instrument switch. A closed terminal ends the stand-in, as it ends spotread.
key() {
  local status=0
  IFS= read -r -s -n 1 "$@" pressed || status=$?
  # A timed wait that ran out reports failure too (as 1 in bash 3.2), and leaves the last key in place.
  if [ "$status" -ne 0 ]; then if [ $# -gt 0 ]; then pressed=""; else exit 0; fi; fi
}
white() {
  printf '%s\r\n and then hit any key to continue,\r\n or hit Esc or Q to abort: ' "$calibration"
  key
  case "$pressed" in q|Q|$'\e') printf '\r\nSpot read got abort or error from calibration\r\n'; exit 1;; esac
  printf '\r\nCalibration complete\r\n'
}

printf 'Connecting to the instrument ..\r\n'
[ -n "$banner" ] && printf '%s\n' "$banner" | awk -F'|' '{for(k=1;k<=NF;k++)printf "%s\r\n",$k}'
case "$filters" in *"$filter"*) ;; *) printf 'Setting requested filter not supported by instrument\r\n'; exit 1;; esac
printf 'Init instrument success !\r\n\r\n'
[ "$calibrate" = 1 ] && white
[ -n "$log" ] && printf 'Reading\tX\tY\tZ\tL*\ta*\tb*\n' > "$log"

taken=0;attempt=0;last=""
while :; do
  printf '\r\nPlace instrument on spot to be measured,\r\n'
  printf "and hit [A-Z] to read white and setup FWA compensation (keyed to letter)\r\n[a-z] to read and make FWA compensated reading from keyed reference\r\n"
  printf "'r' to set reference, 's' to save spectrum,\r\n'h' to toggle high res., 'k' to do a calibration\r\n"
  printf 'Hit ESC or Q to exit, instrument switch or any other key to take a reading: '
  if [ "$delay" -gt 0 ]; then key -t "$delay"; else key; fi
  printf '\r\n'
  case "$pressed" in
    q|Q|$'\e') printf '\r\nSpot read stopped at user request!\r\n'; exit 0;;
    k) printf '\r\nDoing a calibration\r\n'; white; continue;;
    h) printf '\r\n Instrument set to high resolution spectrum mode\r\n'; continue;;
    r) if [ -n "$last" ]; then set -- $last; printf '\r\n Reference is now XYZ: %s %s %s Lab: %s %s %s\r\n' "$@"; else printf '\r\n No previous reading to use as reference\r\n'; fi; continue;;
    s) printf '\r\nEnter filename (ie. xxxx.sp): '; IFS= read -r name || exit 0
       if [ -z "$name" ]; then printf '\r\nNo filename, nothing saved\r\n'
       elif [ -z "$last" ]; then printf '\r\nNo previous spectral reading to save to file (Use -s flag ?)\r\n'
       elif : > "$name"; then printf "\r\nWriting file '%s' succeeded\r\n" "$name"; else printf "\r\nWriting file '%s' failed\r\n" "$name"; fi; continue;;
  esac
  attempt=$((taken+1))
  staged=""
  for kind in misread position calibrate; do
    case "$faults" in *" $attempt:$kind "*) staged=$kind; faults=${faults/ $attempt:$kind / };; esac
  done
  case "$staged" in
    misread) printf '\r\n\r\nSpot read failed due to misread (Sample read failure)\r\n';;
    position) printf '\r\n\r\nSpot read failed due to the sensor being in the wrong position\r\n(Sensor should be in surface position)\r\n';;
    calibrate) printf '\r\n\r\nSpot read failed because instruments needs calibration.\r\n';;
  esac
  if [ -n "$staged" ]; then
    printf 'Hit Esc or Q to give up, any other key to retry:'
    key
    printf '\r\n'
    case "$pressed" in q|Q|$'\e') printf '\r\nSpot read stopped at user request!\r\n'; exit 0;; esac
    [ "$staged" = calibrate ] && { printf '\r\nSpot read needs a calibration before continuing\r\n'; white; }
    continue
  fi
  last=${readings[$((taken % ${#readings[@]}))]}
  taken=$((taken+1))
  set -- $last
  # spotread prints the spectrum ahead of the result it belongs to.
  if [ "$spectrum" = 1 ]; then
    printf '\r\nSpectrum from 380.000 to 730.000 nm in 36 steps\r\n'
    awk -v y="$2" 'BEGIN{for(k=0;k<36;k++)printf "%s%g",(k?", ":""),y;printf "\r\n"}'
  fi
  printf '\r\n Result is XYZ: %s %s %s, D50 Lab: %s %s %s\r\n' "$@"
  [ -n "$log" ] && printf '%d\t%s\t%s\t%s\t%s\t%s\t%s\n' "$taken" "$@" >> "$log"
done
