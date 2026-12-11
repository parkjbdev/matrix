# shellcheck shell=bash
# =============================================================================
#  공통 함수 — setup.sh / add-user.sh / backup.sh / verify.sh 에서 source
# =============================================================================

# 리눅스 서버 전용 (/proc, root 그룹, bash 4 이상 등을 전제로 함).
# macOS 등에서는 사전 점검 도중 아무 메시지 없이 종료되므로, 시작하자마자 안내하고 멈춘다.
if [[ $(uname -s) != Linux ]]; then
	printf '[FAIL] 이 스크립트는 리눅스 서버 전용입니다 (현재 OS: %s).\n' "$(uname -s)" >&2
	printf '       macOS 등에서 시험하려면 리눅스 VM 안에서 실행하세요 (README "도메인 없이 PC 에서 시험해 보기").\n' >&2
	exit 1
fi

set -Eeuo pipefail
# 생성 설정 파일은 컨테이너 사용자(synapse 991, nginx 101, postgres 70)가 읽어야 하므로 022.
# 비밀값은 생성 시 별도로 077/600 을 적용한다.
umask 022
# bash 5.2+: ${var//pat/rep} 의 rep 에서 & 를 특수문자로 쓰지 않도록
shopt -u patsub_replacement 2>/dev/null || true

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT
# 모든 스크립트는 설치 디렉터리에서 동작 (docker compose 가 compose.yaml / .env 를 찾도록)
cd "$ROOT"

# Synapse 컨테이너의 실행 UID/GID (공식 이미지 기본값)
readonly SYNAPSE_UID=991
readonly SYNAPSE_GID=991

if [[ -t 1 ]]; then
	C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_GRN=$'\e[32m'; C_BLU=$'\e[34m'; C_BLD=$'\e[1m'; C_RST=$'\e[0m'
else
	C_RED=''; C_YEL=''; C_GRN=''; C_BLU=''; C_BLD=''; C_RST=''
fi

info()  { printf '%s[INFO]%s %s\n' "$C_BLU" "$C_RST" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
err()   { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
die()   { err "$*"; exit 1; }
title() { printf '\n%s== %s ==%s\n' "$C_BLD" "$*" "$C_RST"; }

require_root() {
	[[ $EUID -eq 0 ]] || die "root 권한이 필요합니다. 'sudo $0' 로 실행하세요."
}

require_docker() {
	command -v docker >/dev/null 2>&1 || die "docker 가 설치되어 있지 않습니다 (README '사전 준비' 참고)."
	docker info >/dev/null 2>&1 || die "Docker 데몬에 접근할 수 없습니다 (데몬 미실행 또는 권한 없음)."
	docker compose version >/dev/null 2>&1 || die "docker compose 플러그인이 없습니다 (docker-compose-plugin 패키지)."
}

# docker compose 래퍼 (ROOT 에서 실행되므로 compose.yaml + 있으면 compose.override.yaml 사용)
compose() {
	docker compose "$@"
}

# confirm "질문"  → y 이면 0. ASSUME_YES=1 이면 묻지 않고 0. 비대화형이면 1
confirm() {
	[[ ${ASSUME_YES:-0} == 1 ]] && return 0
	[[ -t 0 ]] || return 1
	local a
	read -r -p "$1 [y/N] " a
	[[ $a =~ ^[Yy]([Ee][Ss])?$ ]]
}

# 스크립트가 .env 에서 읽는 키. 그 밖의 키는 docker compose 만 사용하며 셸 변수로 올리지 않는다
# (PATH, LD_PRELOAD, 스크립트 내부 변수 같은 이름이 .env 를 통해 root 셸에 들어오지 못하게)
readonly ENV_KEYS=' SERVER_NAME MATRIX_HOST ELEMENT_HOST ACME_EMAIL EXPECTED_USERS MAX_UPLOAD_SIZE
 ELEMENT_BRAND TZ BACKUP_DIR BACKUP_RETENTION_DAYS
 PG_SHARED_BUFFERS PG_EFFECTIVE_CACHE_SIZE PG_WORK_MEM PG_MAINTENANCE_WORK_MEM '

# .env 를 안전하게 읽는다 (source 하지 않음 → 임의 코드 실행 방지)
load_env() {
	local f="$ROOT/.env" line key val
	[[ -f $f ]] || die ".env 가 없습니다. 'cp .env.example .env' 후 값을 수정하세요."
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		[[ $line =~ ^[[:space:]]*(#|$) ]] && continue
		[[ $line =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]] \
			|| die ".env 형식 오류: $line"
		key=${BASH_REMATCH[1]}
		val=${BASH_REMATCH[2]}
		[[ $ENV_KEYS == *[[:space:]]"$key"[[:space:]]* ]] || continue
		if [[ $val =~ ^[[:space:]]*\"(.*)\"[[:space:]]*$ || $val =~ ^[[:space:]]*\'(.*)\'[[:space:]]*$ ]]; then
			val=${BASH_REMATCH[1]}
		else
			val=$(sed -E 's/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$val")
		fi
		printf -v "$key" '%s' "$val"
		export "${key?}"
	done <"$f"

	: "${EXPECTED_USERS:=50}" "${MAX_UPLOAD_SIZE:=100M}" "${ELEMENT_BRAND:=Element}"
	: "${TZ:=Asia/Seoul}" "${BACKUP_DIR:=$ROOT/backups}" "${BACKUP_RETENTION_DAYS:=14}"
	: "${PG_SHARED_BUFFERS:=}" "${PG_EFFECTIVE_CACHE_SIZE:=}" "${PG_WORK_MEM:=}" "${PG_MAINTENANCE_WORK_MEM:=}"
	export EXPECTED_USERS MAX_UPLOAD_SIZE ELEMENT_BRAND TZ BACKUP_DIR BACKUP_RETENTION_DAYS
}

# .env 값 검증. 실패 항목을 모두 출력한 뒤 종료
validate_env() {
	local domain_re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
	local size_re='^[0-9]+[KMG]?$' pg_re='^[0-9]+(kB|MB|GB)$'
	local v errors=0
	for v in SERVER_NAME MATRIX_HOST ELEMENT_HOST; do
		if [[ -z ${!v:-} ]]; then err ".env: $v 가 비어 있습니다"; errors=1; continue; fi
		[[ ${!v} =~ $domain_re ]] || { err ".env: $v='${!v}' 는 올바른 소문자 도메인이 아닙니다"; errors=1; }
		[[ ${!v} == *example.com ]] && { err ".env: $v 가 예시 값(example.com) 그대로입니다"; errors=1; }
	done
	[[ ${MATRIX_HOST:-} != "${ELEMENT_HOST:-}" ]] || { err ".env: MATRIX_HOST 와 ELEMENT_HOST 는 달라야 합니다"; errors=1; }
	[[ ${ACME_EMAIL:-} =~ ^[^@[:space:]\"\']+@[^@[:space:]\"\']+\.[^@[:space:]\"\']+$ ]] \
		|| { err ".env: ACME_EMAIL='${ACME_EMAIL:-}' 형식 오류"; errors=1; }
	[[ ${ACME_EMAIL:-} == *example.com ]] && { err ".env: ACME_EMAIL 이 예시 값 그대로입니다"; errors=1; }
	[[ $EXPECTED_USERS =~ ^[0-9]+$ ]] || { err ".env: EXPECTED_USERS 는 숫자여야 합니다"; errors=1; }
	[[ $MAX_UPLOAD_SIZE =~ $size_re ]] || { err ".env: MAX_UPLOAD_SIZE 형식 오류 (예: 100M)"; errors=1; }
	local bad_re='["\\[:cntrl:]]'
	[[ $ELEMENT_BRAND =~ $bad_re ]] && { err ".env: ELEMENT_BRAND 에 큰따옴표/역슬래시/제어문자 사용 불가"; errors=1; }
	[[ $TZ =~ ^[A-Za-z0-9_+/-]+$ ]] || { err ".env: TZ 형식 오류"; errors=1; }
	[[ $BACKUP_RETENTION_DAYS =~ ^[1-9][0-9]*$ ]] || { err ".env: BACKUP_RETENTION_DAYS 는 1 이상 정수"; errors=1; }
	[[ $BACKUP_DIR == /* && $BACKUP_DIR != / ]] || { err ".env: BACKUP_DIR 은 / 이외의 절대경로여야 합니다"; errors=1; }
	for v in PG_SHARED_BUFFERS PG_EFFECTIVE_CACHE_SIZE PG_WORK_MEM PG_MAINTENANCE_WORK_MEM; do
		[[ -z ${!v} || ${!v} =~ $pg_re ]] || { err ".env: $v='${!v}' 형식 오류 (예: 512MB, 4GB)"; errors=1; }
	done
	((errors == 0)) || die ".env 를 수정한 뒤 다시 실행하세요."
}

# write_if_changed <파일> <내용>
#   내용이 같으면 아무것도 안 함(1 반환). 다르면 이전 파일을 <파일>.prev 로 보관 후
#   같은 inode 에 덮어씀(바인드 마운트된 파일도 즉시 반영) → 0 반환
write_if_changed() {
	local dest=$1 content=$2
	if [[ -f $dest ]] && [[ "$(<"$dest")" == "$content" ]]; then
		return 1
	fi
	if [[ -s $dest ]]; then
		cp -p -- "$dest" "$dest.prev"
	fi
	printf '%s\n' "$content" >"$dest"
	return 0
}

# render <템플릿> <대상> <변수명...>
#   템플릿의 {{변수명}} 을 같은 이름의 셸 변수 값으로 치환해 <대상>에 기록
render() {
	local tpl=$1 dest=$2 content var
	shift 2
	[[ -r $tpl ]] || die "템플릿 없음: $tpl"
	content=$(<"$tpl")
	for var in "$@"; do
		content=${content//"{{$var}}"/"${!var}"}
	done
	if [[ $content =~ \{\{[A-Z_]+\}\} ]]; then
		die "$tpl: 치환되지 않은 변수 ${BASH_REMATCH[0]}"
	fi
	printf '%s\n' "$content" >"$dest"
}

# 난수 비밀값 (영숫자만: YAML/pgpass 이스케이프 문제 없음)
random_secret() {
	local len=${1:-48} s=''
	while ((${#s} < len)); do
		s+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
	done
	printf '%s' "${s:0:len}"
}

# listen_addrs <포트>: 해당 TCP 포트에서 LISTEN 중인 로컬 주소 (없으면 빈 출력)
#   ss(iproute2) 우선, 없으면 /proc/net/tcp{,6} 직접 해석
listen_addrs() {
	local port=$1 hexport f local_addr st addr
	if command -v ss >/dev/null 2>&1; then
		ss -H -ltn "sport = :$port" 2>/dev/null | awk '{print $4}'
		return 0
	fi
	hexport=$(printf '%04X' "$port")
	for f in /proc/net/tcp /proc/net/tcp6; do
		[[ -r $f ]] || continue
		while read -r _ local_addr _ st _; do
			[[ $st == 0A && ${local_addr##*:} == "$hexport" ]] || continue
			addr=${local_addr%:*}
			if ((${#addr} == 8)); then
				printf '%d.%d.%d.%d:%d\n' "0x${addr:6:2}" "0x${addr:4:2}" "0x${addr:2:2}" "0x${addr:0:2}" "$port"
			elif [[ $addr == 00000000000000000000000000000000 ]]; then
				echo "[::]:$port"
			elif [[ $addr == 0000000000000000FFFF0000* ]]; then
				printf '[::ffff:%d.%d.%d.%d]:%d\n' "0x${addr:30:2}" "0x${addr:28:2}" "0x${addr:26:2}" "0x${addr:24:2}" "$port"
			else
				echo "[$addr]:$port"
			fi
		done < <(tail -n +2 "$f")
	done
	return 0
}

# listen_proc <포트>: 포트를 점유한 프로세스 이름 (ss -p 필요, root 권장)
listen_proc() {
	command -v ss >/dev/null 2>&1 || return 0
	ss -H -ltnp "sport = :$1" 2>/dev/null | sed -nE 's/.*users:\(\((.*)\)\).*/\1/p' | head -1
}
