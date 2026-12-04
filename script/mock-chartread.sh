#!/bin/bash
# Stands in for ArgyllCMS chartread, so the scan page can be checked with no instrument attached. It imitates one
# instrument from mock-instruments.tsv: what it prints about itself, how it asks to be calibrated, the measurement
# conditions it refuses, whether it reads by strip, by patch or on a table, and whether it saves spectra.
# It prints chartread's own phrases, takes its menu keys, and saves a TI3 holding the chart's expected colours
# for what it "read". It measures nothing: never build a profile from what it saves.
#
# Only an i1 Pro 3 Plus has been recorded. For the others the phrases are the literals held in the chartread 3.5.0
# program, in the order of that recording.
#
#   LIGHTPRESS_MOCK_INSTRUMENT  the instrument to imitate, by its id in mock-instruments.tsv (required)
#   LIGHTPRESS_MOCK_DELAY       seconds before a reading takes itself (whole seconds; 0, the default, waits for a key)
#   LIGHTPRESS_MOCK_FAULTS      strip problems to stage once each, as ROW:kind with kind one of short, wrong, patch,
#                             far (default "C:short E:wrong G:patch")
[ -t 0 ] && [ -t 1 ] || exit 71
resume=0;mode=;filter=
for arg in "$@"; do
  case "$arg" in -r) resume=1;; -Fn) mode=M0;filter=n;; -F5) mode=M1;filter=5;; -Fu) mode=M2;filter=u;; -Fp) mode=M3;filter=p;; esac
done
base="${!#}"
[ -r "$base.ti2" ] || { echo "chartread: Error - CGATS file read error : Unable to open file '$base.ti2'"; exit 1; }
instrument=$(awk -F'\t' -v id="${LIGHTPRESS_MOCK_INSTRUMENT:-}" '$1==id' "$(dirname "$0")/mock-instruments.tsv")
[ -n "$instrument" ] || { echo "mock-chartread: set LIGHTPRESS_MOCK_INSTRUMENT to an id in mock-instruments.tsv"; exit 64; }
IFS=$'\t' read -r id name reads filters spectral calibration banner <<< "$instrument"
delay=${LIGHTPRESS_MOCK_DELAY:-0}
faults=" ${LIGHTPRESS_MOCK_FAULTS-C:short E:wrong G:patch} "

data() { awk '/^BEGIN_DATA$/{on=1;next} /^END_DATA$/{on=0} on' "$1"; }
# A row is a location less its trailing run of digits, or else of letters: A1 is in row A, 6N in row 6.
strip='function strip(loc){if(match(loc,/[0-9]+$/)||match(loc,/[A-Z]+$/))return substr(loc,1,RSTART-1);return loc}'
rows=($(data "$base.ti2" | awk "$strip"'$1!="0"{gsub(/"/,"",$2);$2=strip($2);print length($2),$2}' | sort -k1,1n -k2,2 | uniq | cut -d' ' -f2))
count=${#rows[@]}
[ "$count" -gt 0 ] || { echo "chartread: Error - No strip locations in '$base.ti2'"; exit 1; }
# What has been read: whole rows by strip, single locations by patch or on a table.
read_rows=" ";read_locs=" "
if [ "$resume" = 1 ]; then
  [ -s "$base.ti3" ] || { echo "chartread: Error - Unable to resume '$base.ti3'"; exit 1; }
  if [ "$reads" = strip ]; then
    for row in $(data "$base.ti3" | awk "$strip"'{gsub(/"/,"",$2);print strip($2)}' | sort -u); do read_rows="$read_rows$row "; done
  else
    for loc in $(data "$base.ti3" | awk '{gsub(/"/,"",$2);print $2}'); do read_locs="$read_locs$loc "; done
  fi
fi
is_read() { case "$read_rows" in *" $1 "*) return 0;; esac; return 1; }
unread() { local n=0 row; for row in "${rows[@]}"; do is_read "$row" || n=$((n+1)); done; echo $n; }
next_unread() { local step at; for ((step=1;step<=count;step++)); do at=$(((i+step)%count)); is_read "${rows[$at]}" || { i=$at; return; }; done; }
key() { IFS= read -r -s -n 1 "$@" pressed; }
save() {
  awk -v rows="$read_rows" -v locs="$read_locs" -v mode="$mode" -v bands="$([ "$spectral" = yes ] && echo 36 || echo 0)" "$strip"'
    /^BEGIN_DATA$/{on=1;next} /^END_DATA$/{on=0}
    on && $1!="0" {loc=$2;gsub(/"/,"",loc);row=strip(loc)
      if(index(rows," " row " ")||index(locs," " loc " ")){n++;line[n]=$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8;y[n]=$7}}
    END{print "CTI3   ";print "";print "DESCRIPTOR \"Argyll Calibration Target chart information 3\"";print "ORIGINATOR \"Lightpress Printer Profiler scripted instrument\""
        print "DEVICE_CLASS \"OUTPUT\"";print "COLOR_REP \"iRGB_XYZ\"";if(mode!="")print "MEASUREMENT_CONDITION \"" mode "\""
        # The range of an i1 Pro 3, the one spectral instrument recorded. A spectrum here is the patch Y at every band.
        if(bands){print "SPECTRAL_BANDS \"" bands "\"";print "SPECTRAL_START_NM \"380.000000\"";print "SPECTRAL_END_NM \"730.000000\""}
        fields="SAMPLE_ID SAMPLE_LOC RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z";for(b=0;b<bands;b++)fields=fields " SPEC_" (380+b*10)
        print "";print "NUMBER_OF_FIELDS " (8+bands);print "BEGIN_DATA_FORMAT";print fields;print "END_DATA_FORMAT";print ""
        print "NUMBER_OF_SETS " n;print "BEGIN_DATA";for(k=1;k<=n;k++){out=line[k];for(b=0;b<bands;b++)out=out " " y[k];print out};print "END_DATA"}' "$base.ti2" > "$base.ti3.new" && mv "$base.ti3.new" "$base.ti3"
}
calibrate() {
  printf '%s\r\n and then hit any key to continue,\r\n or hit Esc or Q to abort: ' "$calibration"
  key
  printf '\r\nCalibration complete\r\n\r\n'
}
abort() { printf '\r\nAbort ? - Are you sure ? [y/n]:'; key; printf '\r\n'; [ "$pressed" = y ] && exit 1; }
written() { save; printf 'Written %s.ti3 file\r\n' "$base"; exit 0; }

# One patch at a time, for an instrument that reads no strips.
read_patches() {
  local ids=() locs=() pid loc at=0 total note left step goto found
  while read -r pid loc; do ids+=("$pid"); locs+=("$loc"); done < <(data "$base.ti2" | awk '$1!="0"{gsub(/"/,"",$2);print $1,$2}')
  total=${#locs[@]}
  got() { case "$read_locs" in *" $1 "*) return 0;; esac; return 1; }
  onward() { for ((step=1;step<=total;step++)); do found=$(((at+step)%total)); got "${locs[$found]}" || { at=$found; return; }; done; }
  got "${locs[0]}" && onward
  while :; do
    left=0; for loc in "${locs[@]}"; do got "$loc" || left=$((left+1)); done
    if [ "$left" = 0 ]; then note=" (All patches read!)"; elif got "${locs[$at]}"; then note=" (Already read)"; else note=""; fi
    printf "Ready to read patch '%s' at '%s'%s\r\n" "${ids[$at]}" "${locs[$at]}" "$note"
    printf "hit 'f' to move forward, 'F' move forward 10,\r\n    'b' to move back,    'B; to move back 10,\r\n    'n' for next unread, 'g' to goto patch,\r\n    'd' when done,       'k' to calibrate, <esc> to abort,\r\n    Instrument switch,   <return> or <space> to read:"
    if [ "$delay" -gt 0 ] && [ -z "$note" ]; then key -t "$delay" || pressed=; else key; fi
    printf '\r\n'
    case "$pressed" in
      f) at=$(((at+1)%total));;
      F) at=$(((at+10)%total));;
      b) at=$(((at+total-1)%total));;
      B) at=$(((at+total*10-10)%total));;
      n) onward;;
      k) calibrate;;
      g) printf 'Enter patch to go to: '; IFS= read -r goto || exit 1; found=
         for ((step=0;step<total;step++)); do [ "${locs[$step]}" = "$goto" ] && found=$step; done
         if [ -n "$found" ]; then at=$found; else printf "Patch '%s' not found\r\n" "$goto"; fi;;
      $'\e') abort;;
      d) if [ "$left" != 0 ]; then
           for ((step=0;step<total;step++)); do got "${locs[$step]}" || break; done
           printf 'Done ? - At least one unread patch (%s, %s), Are you sure [y/n]: ' "${ids[$step]}" "${locs[$step]}"
           key; printf '\r\n'; [ "$pressed" = y ] || continue
         fi
         written;;
      ''|' ') got "${locs[$at]}" || read_locs="$read_locs${locs[$at]} "; printf ' Patch read OK\r\n'; onward;;
      *) printf 'Error - unrecognised input\r\n';;
    esac
  done
}

# The whole sheet at once, for a table that moves the instrument itself once the sheet is lined up.
read_sheet() {
  local locs=($(data "$base.ti2" | awk '$1!="0"{gsub(/"/,"",$2);print $2}')) loc
  proceed() { if [ "$delay" -gt 0 ]; then key -t "$delay" || pressed=; else key; fi; case "$pressed" in q|$'\e') printf '\r\n'; exit 1;; esac; }
  printf "Please place sheet 1 of 1 on table, then\r\nhit return to continue, Esc or 'q' to give up"
  proceed
  for loc in "${locs[0]}" "${locs[$((${#locs[@]}/2))]}" "${locs[$((${#locs[@]}-1))]}"; do
    printf "\r\nUsing the XY table controls, locate patch %s with the sight,\r\nthen hit return to continue, Esc or 'q' to give up" "$loc"
    proceed
  done
  read_locs=" ${locs[*]} "
  printf '\r\nSheet 1 of 1 read OK\r\nPlease remove last sheet from table\r\n'
  written
}

printf 'Connecting to the instrument ..\r\n'
[ -n "$banner" ] && printf '%s\n' "$banner" | awk -F'|' '{for(k=1;k<=NF;k++)printf "%s\r\n",$k}'
case "$filters" in *"$filter"*) ;; *) printf 'Setting requested filter not supported by instrument\r\n'; exit 1;; esac
printf '\r\n'
calibrate
[ "$reads" = patch ] && read_patches
[ "$reads" = xy ] && read_sheet

i=0; is_read "${rows[0]}" && next_unread
while :; do
  row=${rows[$i]}
  if [ "$(unread)" = 0 ]; then note=" (!! ALL ROWS READ !!)"; else note=""; fi
  printf "Ready to read strip pass %s%s\r\n" "$row" "$note"
  printf "Press 'f' to move forward, 'b' to move back, 'n' for next unread,\r\n 'd' when done, Esc or 'q' to quit without saving.\r\nTrigger instrument switch or any other key to start:"
  if [ "$delay" -gt 0 ] && [ -z "$note" ]; then key -t "$delay" || pressed=scan; else key; fi
  case "$pressed" in
    f) printf '\r\n'; i=$(((i+1)%count)); continue;;
    b) printf '\r\n'; i=$(((i+count-1)%count)); continue;;
    n) printf '\r\n'; next_unread; continue;;
    q|$'\e') abort; continue;;
    d) if [ "$(unread)" != 0 ]; then
         first=; for name in "${rows[@]}"; do is_read "$name" || { first=$name; break; }; done
         printf "\r\nDone ? - At least one unread patch (%s, %s), Are you sure [y/n]: " $(data "$base.ti2" | awk -v row="$first" "$strip"'$1!="0"{gsub(/"/,"",$2);if(strip($2)==row){print $1,$2;exit}}')
         key; printf '\r\n'; [ "$pressed" = y ] || continue
       else printf '\r\n'; fi
       written;;
  esac
  kind=
  case "$faults" in *" $row:"*) kind=${faults#* $row:}; kind=${kind%% *}; faults=${faults/ $row:$kind / };; esac
  ask="Hit Return to use it anyway, any other key to retry, Esc or 'q' to give up:"
  case "$kind" in
    short) printf '\r\nStrip read failed due to misread (Reading is too short)\r\nHit Esc to give up, any other key to retry:'; key; printf '\r\n'; continue;;
    patch) printf '\r\nStrip read failed due to misread (Patch recog failed - patch 7 is inconsistent)\r\nHit Esc to give up, any other key to retry:'; key; printf '\r\n'; continue;;
    wrong) printf '\r\n(Warning) Seem to have read strip pass %s rather than %s!\r\n%s' "${rows[$(((i+2)%count))]}" "$row" "$ask"; key; printf '\r\n'; [ -z "$pressed" ] || continue;;
    far) printf '\r\nThere is at least one patch with an very unexpected response! (DeltaE 23.400000)\r\n%s' "$ask"; key; printf '\r\n'; [ -z "$pressed" ] || continue;;
  esac
  if is_read "$row"; then printf '\r\n Strip read OK (Already read)\r\n'; else printf '\r\n Strip read OK\r\n'; read_rows="$read_rows$row "; fi
  next_unread
done
