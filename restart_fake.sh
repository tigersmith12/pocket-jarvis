#!/usr/bin/env bash
# Restart the fake-phone agent without pkill patterns that could match the
# calling shell's own command line.
set -u
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for p in $(pgrep -f "fakephone/agent[.]sh" || true); do
  kill -9 "$p" 2>/dev/null
done
for p in $(pgrep -f "fake_phone[.]sh" || true); do
  kill -9 "$p" 2>/dev/null
done
sleep 1
# Keep the session token and client id, exactly like a phone that is
# merely restarting its agent. Only the agent process is replaced.
rm -f /tmp/fakephone/agent.sh /tmp/fakephone/.bridge-poll /tmp/fakephone/.bridge-health

setsid nohup bash "$BASE/fake_phone.sh" > /tmp/agent_test.log 2>&1 < /dev/null &
sleep 7
tail -1 /tmp/agent_test.log
echo "agent pid: $(pgrep -f 'fakephone/agent[.]sh' | head -1)"
