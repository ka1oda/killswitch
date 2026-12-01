#!/bin/sh
# Read-only diagnostics for the Mac running Happ and Chrome.
set -eu
if [ "$(uname -s)" != Darwin ]; then
    echo "Запустите этот файл на Mac, где работают Happ и Chrome." >&2
    exit 2
fi
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
endpoint="https://api.ipify.org/?ks=$(date +%s)"
echo "Network interfaces and local addresses"
/sbin/ifconfig -a | awk '
    function flush() {
        if (name != "") print name " · " state (ips == "" ? "" : " · " ips)
    }
    /^[^[:space:]]+:/ {
        flush(); name=$1; sub(/:$/, "", name); ips=""
        state=($0 ~ /[<,]UP[,>]/ ? "UP" : "DOWN"); next
    }
    $1=="status:" {state=state "/" $2}
    $1=="inet" || $1=="inet6" {ips=ips (ips=="" ? "" : ", ") $2}
    END {flush()}'
echo
if [ "${1:-}" = "--app" ]; then
    echo "System proxy flags (1 = enabled)"
    /usr/sbin/scutil --proxy | awk '/^[[:space:]]*(HTTPEnable|HTTPSEnable|SOCKSEnable|ProxyAutoConfigEnable|ProxyAutoDiscoveryEnable)[[:space:]]*:/ {print; n++} END {if (!n) print "  none reported"}'
    exit 0
fi
echo "Адрес проверки: $endpoint"
if [ "${1:-}" != "--app" ]; then
    open -a "Google Chrome" "$endpoint" 2>/dev/null || echo "Откройте адрес в Chrome для сравнения."
fi
echo "Включённые типы системного прокси (1 = включён):"
/usr/sbin/scutil --proxy | awk '/^[[:space:]]*(HTTPEnable|HTTPSEnable|SOCKSEnable|ProxyAutoConfigEnable|ProxyAutoDiscoveryEnable)[[:space:]]*:/ {print; n++} END {if (!n) print "  активные параметры не указаны"}'
probe() {
    label=$1
    file=$2
    shift 2
    if info=$(/usr/bin/curl --disable --silent --fail --proto '=https' --max-time 8 --connect-timeout 4 --max-filesize 64 "$@" -o "$temp/$file" -w '%{remote_ip} %{time_total}' "$endpoint"); then
        peer=${info% *}
        interface=$(/sbin/route -n get "$peer" 2>/dev/null | awk '$1=="interface:" {print $2; exit}')
        printf '%s: %s · %s с · интерфейс до %s: %s\n' "$label" "$(cat "$temp/$file")" "${info##* }" "$peer" "${interface:-не определён}"
    else
        printf '%s: ошибка curl %s\n' "$label" "$?"
    fi
}
probe 'Без явного прокси' direct --noproxy '*' > "$temp/report-direct" &
direct_pid=$!
socks_pid=''
if [ "${2:-}" != "--no-socks" ]; then
    probe 'SOCKS5 (10808)' socks --noproxy '' --proxy socks5h://127.0.0.1:10808 > "$temp/report-socks" &
    socks_pid=$!
fi
if [ "${1:-}" != "--app" ]; then
system_ip=$(/usr/bin/osascript -l JavaScript - "$endpoint" 2>/dev/null <<'JXA'
ObjC.import('Foundation')
function run(argv) {
const url = $.NSURL.URLWithString(argv[0])
const request = $.NSURLRequest.requestWithURLCachePolicyTimeoutInterval(url, 1, 8)
const response = Ref()
const error = Ref()
const data = $.NSURLConnection.sendSynchronousRequestReturningResponseError(request, response, error)
let answer = 'ошибка запроса'
if (data && response[0] && Number(response[0].statusCode) === 200) {
    const ip = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding)).trim()
    if (ip.split('.').length === 4 && ip.split('.').every(n => /^(0|[1-9][0-9]{0,2})$/.test(n) && Number(n) <= 255)) answer = ip
}
return answer
}
JXA
) || system_ip='проверка недоступна'
fi
wait "$direct_pid"
cat "$temp/report-direct"
if [ -n "$socks_pid" ]; then
    wait "$socks_pid"
    cat "$temp/report-socks"
    echo "lo0 ведёт до локального SOCKS. Дальнейший маршрут выбирает VPN."
fi
if [ "${1:-}" != "--app" ]; then echo "Через настройки macOS: $system_ip"; fi
