#!/usr/bin/env bash
set -euo pipefail

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/scripts"
cp scripts/{with-simulator-lifecycle,parse-booted-iphone-ids}.sh "$scratch/scripts/"
cd "$scratch"
export device=00000000-0000-0000-0000-000000000001

cat > scripts/xcrun.sh <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "$1" == simctl ]]
if [[ "$2" == list ]]; then
  if [[ "$scenario" == borrowed || -f booted ]]; then
    jq -n --arg id "$device" '{devices:{iOS:[{udid:$id,state:"Booted",name:"Test phone",
      deviceTypeIdentifier:"com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]}}'
  else
    echo '{"devices":{}}'
  fi
  exit 0
fi
[[ "$3" == "$device" && "$#" == 3 ]] || exit 64
echo "$2" >> events
case "$2" in
  boot)
    [[ "$scenario" == failed-boot ]] || touch booted
    [[ "$scenario" != race && "$scenario" != failed-boot ]] ;;
  bootstatus) [[ "$scenario" != failed-ready ]] ;;
  shutdown) rm -f booted ;;
  *) exit 64 ;;
esac
EOF
chmod +x scripts/xcrun.sh

check() {
  export scenario="$1"
  rm -f booted
  : > events
  local status=0
  scripts/with-simulator-lifecycle.sh "$device" bash -c \
    'echo test >> events
     case "$scenario" in
       failed-test) exit 65 ;;
       terminated) kill -TERM "$PPID" ;;
       lost) rm booted ;;
     esac' \
    2> stderr || status=$?
  if [[ "$status" != "$2" || "$(paste -sd, events)" != "$3" ]]; then
    echo "$scenario: status $status, events $(paste -sd, events)" >&2
    cat stderr >&2
    exit 1
  fi
}

check owned 0 boot,bootstatus,test,shutdown
check borrowed 0 bootstatus,test
check race 0 boot,bootstatus,test
check failed-boot 1 boot
check failed-ready 1 boot,bootstatus,shutdown
check failed-test 65 boot,bootstatus,test,shutdown
check terminated 143 boot,bootstatus,test,shutdown
check lost 0 boot,bootstatus,test
grep -q "shut down before the command finished" stderr
