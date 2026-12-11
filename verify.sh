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
	CURL+=(--resolve "$MATRIX_HOST:443:127.0.0.1" --resolve "$ELEMENT_HOST:443:127.0.0.1")
fi
# http_code <url> → HTTP 상태코드 (접속 실패 시 000)
http_code() { "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }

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
cfg=$(compose exec -T synapse sh -c 'grep -E "^(federation_domain_whitelist|trusted_key_servers|enable_registration):" /config/homeserver.yaml' 2>/dev/null | tr -d '\r' | tr '\n' ' ')
[[ $cfg == *'federation_domain_whitelist: []'* && $cfg == *'trusted_key_servers: []'* && $cfg == *'enable_registration: false'* ]] \
	&& pass "Synapse 설정: $cfg" || fail "Synapse 설정 확인 필요: $cfg"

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
