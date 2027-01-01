t() { perl -e 'alarm shift; exec @ARGV or die' "$@"; r=$?; [ $r = 142 ] && echo "TIMED OUT: $*"; return $r; }
step() { echo "### $(date +%T) $*"; }
bash look/build.sh out
u=$(xcrun simctl list devices available -j | jq -r '.devices["com.apple.CoreSimulator.SimRuntime.iOS-27-0"][]|select(.name=="iPhone 17")|.udid')
step boot; t 60 xcrun simctl boot $u; t 240 xcrun simctl bootstatus $u -b > /dev/null
sleep 45; step power; t 90 xcrun simctl io $u screenConfig --display=CarPlay power on
sleep 10; step enumerate; t 60 xcrun simctl io $u enumerate > out/screens.txt; grep -iE "carplay|width|height|screen|name" out/screens.txt | head -50
step install; t 90 xcrun simctl install $u out/Look.app
for m in ${MODES:-plain details}; do
  step launch $m; SIMCTL_CHILD_MODE=$m t 60 xcrun simctl launch --terminate-running-process $u test.look
  sleep 12
  step shot; t 70 xcrun simctl io $u screenshot --display=CarPlay out/$m.png
done
t 60 xcrun simctl io $u screenshot --display=internal out/phone.png
step log; t 120 xcrun simctl spawn $u log show --last 3m --style compact --predicate 'eventMessage contains "LOOK" or process contains "CarPlay" or eventMessage contains "test.look"' > out/log.txt
grep LOOK out/log.txt | head -40; wc -l out/log.txt
cp ~/Library/Logs/DiagnosticReports/Look*.ips out/ 2>/dev/null
step end; ls -la out; true
