#!/usr/bin/env bash
# =============================================================================
#  verify.sh — 설치 상태 점검 (읽기 전용, 아무것도 변경하지 않음)
#
#  사용법:
#    sudo ./verify.sh           도메인(DNS)으로 접속해 점검
#    sudo ./verify.sh --local   도메인을 127.0.0.1 로 고정해 점검
#                               (공유기 헤어핀 NAT 미지원 등으로 서버 자신이 공인 IP 에 못 붙을 때)
#  업그레이드/설정 변경 후에도 실행해 회귀가 없는지 확인하세요.
# =============================================================================
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
# 점검 스크립트는 중간에 명령이 실패해도 멈추지 않고 끝까지 [FAIL] 로 보고해야 한다.
# (common.sh 의 set -e 를 그대로 두면 조회 실패 시 아무 메시지 없이 종료됨)
set +e

LOCAL=false
for arg in "$@"; do
	case $arg in
		--local) LOCAL=true ;;
		-h | --help) sed -n '3,10p' "$0"; exit 0 ;;
		*) die "알 수 없는 옵션: $arg" ;;
	esac
done

require_docker
load_env

PASS=0 FAIL=0
pass() { ok "$*"; PASS=$((PASS + 1)); }
fail() { err "$*"; FAIL=$((FAIL + 1)); }

CURL=(curl -sS --max-time 10)
if $LOCAL; then
	CURL+=(--resolve "$MATRIX_HOST:443:127.0.0.1" --resolve "$ELEMENT_HOST:443:127.0.0.1"
		--resolve "$MATRIX_HOST:80:127.0.0.1" --resolve "$ELEMENT_HOST:80:127.0.0.1")
fi
# *.localhost 시험 설치: Caddy 가 Let's Encrypt 대신 자체 인증 기관으로 발급하므로 그 인증서로 검증
LOCAL_CA=$ROOT/data/caddy/data/caddy/pki/authorities/local/root.crt
if [[ $MATRIX_HOST == *.localhost && -r $LOCAL_CA ]]; then
	CURL+=(--cacert "$LOCAL_CA")
	info "*.localhost 시험 설치: Caddy 자체 인증서($LOCAL_CA)로 검증"
fi
# http_code [curl 옵션] <url> → HTTP 상태코드 (접속 실패 시 000)
http_code() { "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
# headers <url> → 응답 헤더
headers() { "${CURL[@]}" -o /dev/null -D - "$@" 2>/dev/null | tr -d '\r' || true; }
# expect_code <기대값(정규식)> <설명> [curl 옵션] <url>
expect_code() {
	local want=$1 what=$2 code
	shift 2
	code=$(http_code "$@")
	[[ $code =~ ^($want)$ ]] && pass "$what → $code" || fail "$what → $code (${want//|/ 또는 } 이어야 함)"
}

title "컨테이너 상태"
for svc in postgres synapse element caddy; do
	cid=$(compose ps -q "$svc" 2>/dev/null || true)
	if [[ -z $cid ]]; then fail "$svc: 컨테이너 없음"; continue; fi
	st=$(docker inspect -f '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$cid")
	[[ $st == running/healthy ]] && pass "$svc: $st" || fail "$svc: $st"
done

title "외부(HTTPS) 경로 — https://$MATRIX_HOST"
body=$("${CURL[@]}" -f "https://$MATRIX_HOST/_matrix/client/versions" 2>&1) \
	&& [[ $body == *'"versions"'* ]] && pass "/_matrix/client/versions 응답 정상" \
	|| fail "/_matrix/client/versions 실패: ${body:0:200}"

body=$("${CURL[@]}" -f "https://$MATRIX_HOST/.well-known/matrix/client" 2>&1) \
	&& [[ $body == *"\"base_url\":\"https://$MATRIX_HOST\""* ]] && pass ".well-known/matrix/client: $body" \
	|| fail ".well-known/matrix/client 이상: ${body:0:200}"

code=$(http_code "https://$MATRIX_HOST/_synapse/admin/v1/server_version")
[[ $code == 403 ]] && pass "외부 /_synapse/admin → 403 (차단됨)" || fail "외부 /_synapse/admin → $code (403 이어야 함)"

for p in /_matrix/federation/v1/version /_matrix/key/v2/server; do
	code=$(http_code "https://$MATRIX_HOST$p")
	[[ $code == 403 || $code == 404 ]] && pass "외부 $p → $code (페더레이션 차단)" || fail "외부 $p → $code (403/404 이어야 함)"
done

body=$("${CURL[@]}" -X POST -H 'Content-Type: application/json' -d '{}' "https://$MATRIX_HOST/_matrix/client/v3/register" 2>&1 || true)
[[ $body == *M_FORBIDDEN* ]] && pass "공개 가입 차단: $body" || fail "공개 가입 응답 이상: ${body:0:200}"

body=$("${CURL[@]}" -f "https://$ELEMENT_HOST/config.json" 2>&1) \
	&& [[ $body == *"https://$MATRIX_HOST"* ]] && pass "Element Web(https://$ELEMENT_HOST) 설정 정상" \
	|| fail "Element Web config.json 이상: ${body:0:200}"

if command -v openssl >/dev/null 2>&1; then
	for h in "$MATRIX_HOST" "$ELEMENT_HOST"; do
		target=$h; $LOCAL && target=127.0.0.1
		cert=$(openssl s_client -connect "$target:443" -servername "$h" </dev/null 2>/dev/null \
			| openssl x509 -noout -issuer -enddate 2>/dev/null | tr '\n' ' ')
		[[ -n $cert ]] && info "인증서($h): $cert" || fail "인증서 조회 실패: $h"
	done
fi

title "서버 내부 경로"
body=$(curl -fsS --max-time 5 http://127.0.0.1:8008/_synapse/admin/v1/server_version 2>&1) \
	&& [[ $body == *server_version* ]] && pass "http://127.0.0.1:8008/_synapse/admin/v1/server_version → $body" \
	|| fail "내부 관리자 API 실패: ${body:0:200}"

title "포트"
l=$(listen_addrs 8448 | sort -u | tr '\n' ' ')
[[ -z $l ]] && pass "8448/tcp 수신 없음 (페더레이션 포트 닫힘)" || fail "8448/tcp 수신 중: $l"
l=$(listen_addrs 8008 | sort -u | tr '\n' ' ')
[[ -n $l && $l != *0.0.0.0* && $l != *'[::]'* && $l != *'*:'* ]] && pass "8008/tcp 는 루프백에만 바인딩: $l" || fail "8008/tcp 바인딩 확인 필요: ${l:-없음}"
cfg=$(compose exec -T synapse sh -c 'grep -E "^(federation_domain_whitelist|trusted_key_servers|enable_registration|enable_3pid_lookup):" /config/homeserver.yaml' 2>/dev/null | tr -d '\r' | tr '\n' ' ')
[[ $cfg == *'federation_domain_whitelist: []'* && $cfg == *'trusted_key_servers: []'* && $cfg == *'enable_registration: false'* && $cfg == *'enable_3pid_lookup: false'* ]] \
	&& pass "Synapse 설정: $cfg" || fail "Synapse 설정 확인 필요: $cfg"
for svc in postgres element; do
	pub=$(docker port "$(compose ps -q "$svc" 2>/dev/null)" 2>/dev/null | tr '\n' ' ')
	[[ -z $pub ]] && pass "$svc: 호스트에 게시된 포트 없음" || fail "$svc: 호스트에 포트가 게시됨: $pub"
done
pub=$(docker port "$(compose ps -q synapse 2>/dev/null)" 2>/dev/null | { grep -v -- '-> 127\.0\.0\.1:' || true; } | tr '\n' ' ')
[[ -z $pub ]] && pass "synapse: 게시 포트는 127.0.0.1 뿐" || fail "synapse: 루프백이 아닌 주소에 포트가 게시됨: $pub"

title "보안 점검 — 외부(HTTPS) 경로"
expect_code '30[178]' "http://$MATRIX_HOST → HTTPS 로 넘김" "http://$MATRIX_HOST/"
for h in "$MATRIX_HOST" "$ELEMENT_HOST"; do
	[[ $(headers "https://$h/") == *[Ss]trict-[Tt]ransport-[Ss]ecurity:* ]] && pass "HSTS 헤더: $h" || fail "HSTS 헤더 없음: $h"
done
[[ $(headers "https://$ELEMENT_HOST/") == *"connect-src 'self' https://$MATRIX_HOST"* ]] \
	&& pass "Element: 제3자 서버 접속을 막는 CSP 적용됨" || fail "Element: Content-Security-Policy 의 connect-src 제한이 없음 (caddy/Caddyfile)"
# 로그인 없이 방 정보를 얻을 수 없어야 함 (존재하지 않는 방 이름으로 시험: 401 이면 Synapse 가 답하기 전에 막힌 것)
expect_code 401 "로그인 없이 방 요약 조회" "https://$MATRIX_HOST/_matrix/client/v1/room_summary/%23verify-probe:$SERVER_NAME"
expect_code 401 "로그인 없이 방 별칭 조회" "https://$MATRIX_HOST/_matrix/client/v3/directory/room/%23verify-probe:$SERVER_NAME"
expect_code 401 "로그인 없이 공개방 목록 조회" "https://$MATRIX_HOST/_matrix/client/v3/publicRooms"
# 관리자 API 차단 우회 시도
expect_code 400 "인코딩한 '..' 로 관리자 API 차단 우회 시도" --path-as-is \
	"https://$MATRIX_HOST/_synapse/admin/v1/rooms/..%2F..%2F..%2F..%2F_matrix%2Fclient%2Fx/members"
expect_code 403 "클라이언트 API 아래 관리자 경로(whois)" "https://$MATRIX_HOST/_matrix/client/v3/admin/whois/@verify-probe:$SERVER_NAME"
expect_code 404 "Synapse 내부 웹페이지(/_synapse/client)" "https://$MATRIX_HOST/_synapse/client/pick_idp"
expect_code 403 "외부 신원 서버 연동(3pid/bind)" -X POST -H 'Content-Type: application/json' -d '{}' \
	"https://$MATRIX_HOST/_matrix/client/v3/account/3pid/bind"

title "보안 점검 — 서버 내부"
for svc in postgres synapse element caddy; do
	cid=$(compose ps -q "$svc" 2>/dev/null || true)
	[[ -n $cid ]] || continue
	sec=$(docker inspect -f '{{.HostConfig.Privileged}} {{.HostConfig.SecurityOpt}}' "$cid" 2>/dev/null)
	[[ $sec == false*no-new-privileges* ]] && pass "$svc: 권한 상승 차단(no-new-privileges)" || fail "$svc: 컨테이너 권한 설정 확인 필요: $sec"
done
if [[ $EUID -eq 0 ]]; then
	loose=$(find secrets data/synapse/keys -perm /077 2>/dev/null | head -5 | tr '\n' ' ')
	[[ -d secrets && -z $loose ]] && pass "비밀값·서명키: 소유자만 접근 가능" || fail "비밀값/서명키 권한이 느슨함: ${loose:-secrets 디렉터리 없음}"
	# root 로 실행되는 파일을 일반 사용자가 고칠 수 있으면, 그 사용자 계정이 뚫렸을 때 곧바로 root 가 뚫린다
	loose=$(find . -maxdepth 2 \( -path ./data -o -path ./secrets -o -path ./backups -o -path ./.git \) -prune -o \
		\( ! -user root -o -perm /022 \) ! -type l -print 2>/dev/null | head -5 | tr '\n' ' ')
	if [[ -z $loose ]]; then
		pass "설치 파일: root 소유, 다른 사용자 쓰기 불가"
	else
		warn "root 가 아닌 사용자가 고칠 수 있는 설치 파일이 있습니다: $loose"
		warn "  → sudo chown -R --from=<그 사용자> root:root $ROOT && sudo chmod -R go-w $ROOT/*.sh $ROOT/lib $ROOT/compose.yaml $ROOT/caddy $ROOT/templates $ROOT/.env"
	fi
else
	info "root 가 아니므로 파일 권한 점검은 건너뜁니다 (sudo 로 실행하세요)"
fi

title "데이터베이스"
loc=$(compose exec -T postgres psql -U synapse -d synapse -tAc \
	"select datcollate||'/'||datctype from pg_database where datname='synapse'" 2>/dev/null | tr -d '\r[:space:]')
[[ $loc == C/C ]] && pass "DB 로케일: $loc" || fail "DB 로케일: ${loc:-조회 실패} (C/C 이어야 함)"
sb=$(compose exec -T postgres psql -U synapse -d synapse -tAc 'show shared_buffers' 2>/dev/null | tr -d '\r[:space:]')
info "shared_buffers: ${sb:-?}"

title "결과"
if ((FAIL == 0)); then
	ok "전체 ${PASS}개 항목 통과"
else
	err "통과 ${PASS} / 실패 ${FAIL}"
	exit 1
fi
