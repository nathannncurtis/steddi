#!/usr/bin/env bash
id=$1; o=out/$2; mkdir -p "$o"; rm -rf /tmp/cards
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
date; lim 150 xcrun simctl bootstatus "$id" -b | tail -2; date
cp build.log "$o/"
T=560; config=${3:-Debug}; names="wireSpeed carConnectedFirst pushedThenDriven drivenThenPushed pluggedInAgain speedInTheUnit"
( lim $T xcrun simctl spawn "$id" log stream --style compact --level debug --predicate 'process == "Steddi" AND (subsystem CONTAINS[c] "carplay" OR eventMessage CONTAINS[c] "decod" OR eventMessage CONTAINS[c] "nsxpc" OR eventMessage CONTAINS[c] "exception" OR eventMessage CONTAINS[c] "navigation session" OR eventMessage CONTAINS[c] "template")' > "$o/log.txt" 2>&1 ) &
lim $T xcodebuild test-without-building -project Steddi.xcodeproj -scheme Steddi -configuration "$config" -destination "id=$id" -derivedDataPath dd \
  -parallel-testing-enabled NO $(for t in $names; do echo "-only-testing:SteddiTests/CarPlayCardsTests/$t()"; done) > "$o/test.log" 2>&1
code=$?
echo "xcodebuild ended $code"; date
grep -E "CARDS|Test .*(passed|failed|crash)|recorded an issue|Fatal|xception" "$o/test.log" | cut -c1-900 | head -90
tail -5 "$o/test.log" | cut -c1-300
cp -R /tmp/cards "$o/"; cp ~/Library/Logs/DiagnosticReports/Steddi*.ips "$o/" 2>/dev/null
ls -la "$o" "$o/cards"
exit $code
