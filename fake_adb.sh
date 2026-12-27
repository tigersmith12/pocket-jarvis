#!/usr/bin/env bash
# Fake `adb` so the real agent.sh can be exercised on this machine.
#
#   adb devices            -> lists one device
#   adb shell CMD          -> echoes back the command
#   adb exec-out CMD       -> emits a real 1x1 PNG
#   adb shell input ...    -> echoes the input command
#   adb connect / pair     -> succeeds
#
# The -s <serial> flag is accepted and ignored.
set -u

LOG="${FAKE_ADB_LOG:-/tmp/fake-adb.log}"
printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >>"$LOG"

# Drop a leading "-s <serial>" pair.
if [ "${1:-}" = "-s" ]; then
  shift 2
fi

case "${1:-}" in
  devices)
    printf 'List of devices attached\nemulator-5554\tdevice\n'
    ;;
  connect|pair)
    printf 'connected to 127.0.0.1:5555\n'
    ;;
  tcpip)
    printf 'restarting in TCP mode port: 5555\n'
    ;;
  shell)
    shift
    if [ "${1:-}" = "input" ]; then
      shift
      printf 'FAKE-INPUT %s\n' "$*"
    elif printf '%s' "$*" | grep -q 'cat .*uidump'; then
      # Serve a sample uiautomator hierarchy so bridge_mcp's tree
      # parsing can be exercised end-to-end against the real agent.
      cat <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
<hierarchy rotation="0">
  <node index="0" text="Pocket Jarvis" class="android.widget.TextView" clickable="false" enabled="true" bounds="[40,60][600,140]" />
  <node index="1" text="Settings" class="android.widget.LinearLayout" clickable="true" enabled="true" bounds="[40,200][1030,300]" />
  <node index="2" text="" content-desc="Search" class="android.widget.EditText" clickable="true" enabled="true" bounds="[40,340][1030,440]" />
  <node index="3" text="OK" class="android.widget.Button" clickable="true" enabled="true" bounds="[40,500][300,600]" />
  <node index="4" text="OK" class="android.widget.Button" clickable="true" enabled="true" bounds="[340,500][600,600]" />
</hierarchy>
XML
    elif printf '%s' "$*" | grep -q 'uiautomator dump'; then
      printf 'UI hierchary dumped to: /sdcard/uidump.xml\n'
    else
      printf 'FAKE-SHELL %s\n' "$*"
    fi
    ;;
  exec-out)
    shift
    printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89'
    printf '\x00\x00\x00\nIDATx\x9cc\xfc\xcf\xc0\xf0\x9f\x81\x81\x01\x00\x18\xdd\x8d\xb0\x00\x00\x00\x00IEND\xaeB`\x82'
    ;;
  *)
    printf 'fake-adb: unhandled %s\n' "$*" >&2
    ;;
esac
