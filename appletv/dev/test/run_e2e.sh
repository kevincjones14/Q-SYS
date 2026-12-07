#!/bin/bash
cd "$(dirname "$0")/.."
cp "${ATV_SCRIPT:-../AppleTV_Companion_TextController.lua}" /tmp/atv_run.lua
rm -f /tmp/fake_ports.json
python3 test/fake_atv.py > /tmp/fake_ports.json 2>/tmp/fake_err.log &
FAKE=$!
for i in $(seq 50); do [ -s /tmp/fake_ports.json ] && break; sleep 0.1; done
read TCP UDP CTL < <(python3 -c "import json;d=json.load(open('/tmp/fake_ports.json'));print(d['tcp'],d['udp'],d['ctl'])")
timeout 900 texlua test/test_e2e.lua /tmp/atv_run.lua $TCP $UDP $CTL; RC=$?
kill $FAKE 2>/dev/null
[ -s /tmp/fake_err.log ] && { echo "--- fake stderr ---"; tail -20 /tmp/fake_err.log; }
exit $RC
