#!/usr/bin/env bash
# =============================================================================
#  setup.sh — Matrix 사내 메신저 설치/재구성 (멱등: 여러 번 실행해도 안전)
#
#  사용법:
#    sudo ./setup.sh             사전 점검 → 비밀값/설정 생성 → 컨테이너 기동
#    sudo ./setup.sh --check     사전 점검만 수행 (아무것도 변경하지 않음)
#    sudo ./setup.sh --no-start  디렉터리/비밀값/설정만 준비, 컨테이너 기동 안 함 (복구 시)
#    옵션 --yes                  DNS 불일치 등 경고의 확인 질문에 자동 동의
#
#  이 스크립트가 절대 하지 않는 일:
#    - 기존 DB/미디어/서명키/비밀값 삭제·덮어쓰기
#    - 패키지 설치, 방화벽(ufw) 변경, 다른 프로젝트 컨테이너 조작
# =============================================================================
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"

MODE=setup
for arg in "$@"; do
	case $arg in
		--check) MODE=check ;;
		--no-start) MODE=nostart ;;
		--yes | -y) ASSUME_YES=1 ;;
		-h | --help) sed -n '3,15p' "$0"; exit 0 ;;
		*) die "알 수 없는 옵션: $arg (--help 참고)" ;;
	esac
done

FATAL=0
DNS_BAD=0
DOCKER_OK=false
ENV_OK=false
MEM_MB=0
fatal() { err "$*"; FATAL=1; }

# -----------------------------------------------------------------------------
# 사전 점검
# -----------------------------------------------------------------------------
resolve_a() {
	if command -v dig >/dev/null 2>&1; then
		dig +short +time=3 +tries=2 A "$1" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' || true
	else
		getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u || true
	fi
}

# 이 서버의 공인 IPv4 (외부 조회 서비스 사용. PUBLIC_IP 환경변수로 지정 가능)
public_ip() {
	local ip=${PUBLIC_IP:-}
	[[ -n $ip ]] || ip=$(curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null) || true
	[[ -n $ip ]] || ip=$(curl -4 -fsS --max-time 5 https://ifconfig.me/ip 2>/dev/null) || true
	if [[ -z $ip ]] && command -v dig >/dev/null 2>&1; then
		ip=$(dig +short +time=3 myip.opendns.com @resolver1.opendns.com 2>/dev/null) || true
	fi
	[[ $ip =~ ^[0-9]+(\.[0-9]+){3}$ ]] && printf '%s' "$ip"
	return 0
}

check_system() {
	local os cpu avail_gb
	os=$( (. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}") || echo unknown)
	info "OS: $os"
	[[ $os == Ubuntu* ]] || warn "Ubuntu 가 아닙니다 (동작할 수 있으나 검증되지 않음)"
	# ARM(aarch64) 의 /proc/cpuinfo 에는 'model name' 줄이 없다 → grep 실패가 set -e 로 번지지 않게 || true
	cpu=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ *//') || true
	info "CPU: ${cpu:-$(uname -m)} ($(nproc) 스레드)"

	MEM_MB=$(($(awk '/^MemTotal:/{print $2}' /proc/meminfo) / 1024))
	info "RAM: ${MEM_MB} MiB"
	((MEM_MB >= 2048)) || warn "RAM 2GiB 미만: 권장(4GiB 이상) 미달"

	avail_gb=$(df -Pk "$ROOT" | awk 'NR==2{print int($4/1024/1024)}')
	info "디스크 여유 ($ROOT): ${avail_gb} GiB"
	((avail_gb >= 20)) || warn "여유 공간 20GiB 미만: 미디어/백업 증가에 유의"
}

check_docker() {
	if ! command -v docker >/dev/null 2>&1; then
		fatal "Docker 미설치. README '사전 준비'의 설치 명령을 참고하세요 (이 스크립트는 패키지를 설치하지 않음)"
		return
	fi
	if ! docker info >/dev/null 2>&1; then
		fatal "Docker 데몬 접근 불가 (sudo 로 실행했는지, 'systemctl status docker' 확인)"
		return
	fi
	ok "Docker Engine $(docker version --format '{{.Server.Version}}' 2>/dev/null)"
	if docker compose version >/dev/null 2>&1; then
		ok "Docker Compose $(docker compose version --short 2>/dev/null)"
		DOCKER_OK=true
	else
		fatal "docker compose 플러그인 없음 (docker-compose-plugin 패키지)"
	fi
}

check_ports() {
	local ours='' p line who
	if $DOCKER_OK; then
		ours=$(docker ps --filter label=com.docker.compose.project=matrix --format '{{.Ports}}' 2>/dev/null || true)
	fi
	for p in 80 443 8008; do
		line=$(listen_addrs "$p" | sort -u | tr '\n' ' ')
		if [[ -z $line ]]; then
			ok "포트 $p/tcp: 사용 가능"
		elif [[ $ours == *":$p->"* ]]; then
			ok "포트 $p/tcp: 이 프로젝트 컨테이너가 사용 중"
		else
			who=$(listen_proc "$p")
			if [[ $MODE == nostart ]]; then
				warn "포트 $p/tcp 를 다른 프로세스가 사용 중: ${who:-$line}"
			else
				fatal "포트 $p/tcp 를 다른 프로세스가 사용 중: ${who:-$line} → 중지/이전 필요"
			fi
		fi
	done
	line=$(listen_addrs 8448 | sort -u | tr '\n' ' ')
	if [[ -z $line ]]; then
		ok "포트 8448/tcp(페더레이션): 열려 있지 않음"
	else
		warn "포트 8448/tcp 에서 무언가 수신 중 (이 구성과 무관): $line"
	fi
}

check_dns() {
	local pub host ips
	pub=$(public_ip)
	if [[ -n $pub ]]; then
		info "이 서버의 공인 IPv4: $pub"
	else
		warn "공인 IP 확인 실패 → DNS 비교를 건너뜀 (sudo PUBLIC_IP=x.x.x.x ./setup.sh 로 지정 가능)"
	fi
	command -v dig >/dev/null 2>&1 || info "dig 없음 → getent 로 조회 (bind9-dnsutils 설치 시 더 정확)"
	for host in $(printf '%s\n' "$MATRIX_HOST" "$ELEMENT_HOST" "$SERVER_NAME" | awk '!seen[$0]++'); do
		ips=$(resolve_a "$host" | tr '\n' ' ' | sed 's/ $//')
		if [[ $host == "$SERVER_NAME" && $host != "$MATRIX_HOST" && $host != "$ELEMENT_HOST" ]]; then
			info "SERVER_NAME $host → ${ips:-A 레코드 없음} (이 서버를 가리킬 필요 없음)"
		elif [[ -z $ips ]]; then
			DNS_BAD=1; warn "$host: A 레코드가 없습니다"
		elif [[ -z $pub ]]; then
			info "$host → $ips"
		elif [[ " $ips " == *" $pub "* ]]; then
			ok "$host → $ips (이 서버)"
		else
			DNS_BAD=1; warn "$host → $ips (이 서버 공인 IP $pub 와 다름)"
		fi
	done
}

check_ufw() {
	if ! command -v ufw >/dev/null 2>&1; then info "ufw: 미설치"; return; fi
	if [[ $EUID -ne 0 ]]; then info "ufw: 상태 확인에 root 필요 (건너뜀)"; return; fi
	local st
	st=$(ufw status 2>/dev/null || true)
	if [[ $st == *"Status: active"* ]]; then
		info "ufw: 활성. 관련 규칙:"
		grep -E '^(22|80|443|8448|OpenSSH)' <<<"$st" | sed 's/^/        /' || echo "        (80/443 관련 규칙 없음)"
	else
		info "ufw: 비활성"
	fi
	info "참고: Docker 가 게시한 포트(80/443)는 ufw 규칙과 무관하게 열립니다. 이 스크립트는 ufw 를 변경하지 않습니다."
}

check_existing() {
	local others key
	if [[ -f data/postgres/PG_VERSION ]]; then
		local data_major image_major
		data_major=$(<data/postgres/PG_VERSION)
		image_major=$(sed -nE 's/^[[:space:]]*image:[[:space:]]*postgres:([0-9]+).*/\1/p' compose.yaml | head -1)
		info "기존 DB 데이터 발견: data/postgres (PostgreSQL $data_major) → 그대로 사용"
		[[ -z $image_major || $data_major == "$image_major" ]] \
			|| fatal "기존 DB 는 PostgreSQL $data_major 인데 compose.yaml 이미지는 $image_major 입니다. README 'PostgreSQL 주 버전 업그레이드' 참고"
	fi
	for key in data/synapse/keys/*.signing.key; do
		[[ -e $key ]] && info "기존 서명키 발견: $key → 그대로 사용"
	done
	[[ -f data/synapse/.server_name ]] && info "고정된 SERVER_NAME: $(<data/synapse/.server_name)"
	if $DOCKER_OK; then
		others=$(docker ps -a --format '{{.Names}}\t{{.Label "com.docker.compose.project"}}' 2>/dev/null | awk -F'\t' '$2!="matrix"' | wc -l)
		((others == 0)) || info "다른 컨테이너 ${others}개 존재 → 건드리지 않음"
	fi
}

preflight() {
	title "사전 점검"
	check_system
	check_docker
	check_ports
	check_existing
	if $ENV_OK; then check_dns; else warn ".env 가 없거나 올바르지 않아 DNS 점검을 건너뜁니다"; fi
	check_ufw
}

# -----------------------------------------------------------------------------
# 설치 단계
# -----------------------------------------------------------------------------
lock_server_name() {
	local lock=data/synapse/.server_name locked
	if [[ -f $lock ]]; then
		locked=$(<"$lock")
		[[ $locked == "$SERVER_NAME" ]] || die "SERVER_NAME 변경 감지: 설치 값 '$locked' ≠ .env '$SERVER_NAME'.
       SERVER_NAME 은 설치 후 변경할 수 없습니다. .env 를 '$locked' 로 되돌리세요."
		ok "SERVER_NAME 일치: $locked"
		return
	fi
	if [[ -f data/postgres/PG_VERSION && ! -f data/synapse/keys/$SERVER_NAME.signing.key ]]; then
		die "기존 DB 가 있지만 SERVER_NAME($SERVER_NAME) 의 서명키가 없습니다.
       다른 SERVER_NAME 으로 설치된 데이터이거나 복구가 덜 된 상태입니다. 확인 후 진행하세요."
	fi
	mkdir -p data/synapse
	printf '%s\n' "$SERVER_NAME" >"$lock"
	chmod 644 "$lock"
	ok "SERVER_NAME 고정: $SERVER_NAME (data/synapse/.server_name)"
}

prepare_dirs() {
	local d
	mkdir -p generated/synapse generated/element generated/postgres data/caddy/data data/caddy/config
	chmod 755 generated generated/synapse generated/element generated/postgres
	chmod 700 data/caddy/data data/caddy/config
	# PostgreSQL 데이터: 최초 생성만. 소유권/권한은 postgres 컨테이너가 직접 관리
	[[ -d data/postgres ]] || install -d -m 700 data/postgres
	# Synapse 데이터: 컨테이너 사용자 991 소유 (하위 미디어 파일은 건드리지 않음)
	for d in data/synapse data/synapse/keys data/synapse/media_store; do
		mkdir -p "$d"
		chown "$SYNAPSE_UID:$SYNAPSE_GID" "$d"
	done
	chmod 750 data/synapse data/synapse/media_store
	chmod 700 data/synapse/keys
	# 비밀값 디렉터리
	mkdir -p secrets/synapse
	chown root:root secrets
	chmod 700 secrets
	chown "$SYNAPSE_UID:$SYNAPSE_GID" secrets/synapse
	chmod 700 secrets/synapse
	ok "디렉터리/권한 준비 완료"
}

# gen_secret <파일> <소유자>: 없을 때만 생성. 있으면 절대 덮어쓰지 않음
gen_secret() {
	local f=$1 owner=$2
	if [[ -s $f ]]; then
		ok "비밀값 유지: $f"
	else
		[[ -e $f ]] && die "$f 가 비어 있습니다. 백업에서 복원하거나, 의도한 것이라면 직접 삭제 후 다시 실행하세요."
		(umask 077 && random_secret 48 >"$f.tmp" && mv -n "$f.tmp" "$f")
		ok "비밀값 생성: $f"
	fi
	chown "$owner" "$f"
	chmod 600 "$f"
}

generate_secrets() {
	if [[ -f data/postgres/PG_VERSION && ! -s secrets/postgres_password ]]; then
		die "기존 DB 가 있는데 secrets/postgres_password 가 없습니다.
       백업의 config.tar.gz 에서 secrets/ 를 복원하세요 (새로 만들면 DB 접속 불가)."
	fi
	gen_secret secrets/postgres_password root:root
	gen_secret secrets/synapse/registration_shared_secret "$SYNAPSE_UID:$SYNAPSE_GID"
	gen_secret secrets/synapse/macaroon_secret_key "$SYNAPSE_UID:$SYNAPSE_GID"
	gen_secret secrets/synapse/form_secret "$SYNAPSE_UID:$SYNAPSE_GID"
	# Synapse 용 libpq passfile (postgres_password 에서 파생, 매번 동기화)
	(umask 077 && printf 'postgres:5432:synapse:synapse:%s\n' "$(<secrets/postgres_password)" >secrets/synapse/pgpass)
	chown "$SYNAPSE_UID:$SYNAPSE_GID" secrets/synapse/pgpass
	chmod 600 secrets/synapse/pgpass
}

clamp() { local v=$1; ((v < $2)) && v=$2; ((v > $3)) && v=$3; printf '%s' "$v"; }

compute_tuning() {
	PG_SB=${PG_SHARED_BUFFERS:-$(clamp $((MEM_MB / 5)) 128 8192)MB}
	PG_ECS=${PG_EFFECTIVE_CACHE_SIZE:-$(clamp $((MEM_MB / 2)) 256 32768)MB}
	PG_WM=${PG_WORK_MEM:-$(clamp $((MEM_MB / 1024)) 4 32)MB}
	PG_MWM=${PG_MAINTENANCE_WORK_MEM:-$(clamp $((MEM_MB / 32)) 64 1024)MB}
	if ((EXPECTED_USERS <= 100)); then DB_CP_MAX=10
	elif ((EXPECTED_USERS <= 500)); then DB_CP_MAX=20
	else DB_CP_MAX=30; fi
	if ((MEM_MB < 4096)); then CACHE_FACTOR=0.5; else CACHE_FACTOR=1.0; fi
	info "PostgreSQL: shared_buffers=$PG_SB effective_cache_size=$PG_ECS work_mem=$PG_WM maintenance_work_mem=$PG_MWM"
	info "Synapse: DB 풀 cp_max=$DB_CP_MAX (예상 ${EXPECTED_USERS}명), caches.global_factor=$CACHE_FACTOR"
}

CHANGED=()
STAGE=generated/.next

# 1) templates + .env → 스테이징 디렉터리에 렌더 (실제 설정은 아직 그대로)
stage_configs() {
	local tuning
	rm -rf -- "$STAGE"
	mkdir -p "$STAGE/synapse" "$STAGE/element" "$STAGE/postgres"
	render templates/homeserver.yaml "$STAGE/synapse/homeserver.yaml" \
		SERVER_NAME MATRIX_HOST ELEMENT_HOST MAX_UPLOAD_SIZE DB_CP_MAX CACHE_FACTOR
	render templates/log.config "$STAGE/synapse/log.config"
	render templates/element-config.json "$STAGE/element/config.json" \
		SERVER_NAME MATRIX_HOST ELEMENT_HOST ELEMENT_BRAND

	tuning="# 자동 생성 파일 (setup.sh) — 직접 수정하지 말고 .env 의 PG_* 값을 사용하세요
# 기준: RAM ${MEM_MB} MiB, 예상 사용자 ${EXPECTED_USERS}명
shared_buffers = ${PG_SB}
effective_cache_size = ${PG_ECS}
work_mem = ${PG_WM}
maintenance_work_mem = ${PG_MWM}
wal_buffers = 16MB
min_wal_size = 1GB
max_wal_size = 4GB
checkpoint_completion_target = 0.9
# SSD 기준
random_page_cost = 1.1
effective_io_concurrency = 200
max_connections = 100
# 쿼리 문장을 로그에 남기지 않는다. 문장에는 값이 그대로 들어 있어서
# 액세스 토큰이나 암호화되지 않은 메시지 내용이 로그에 섞일 수 있다.
#  - 느린 쿼리 로그: 끔. 성능 문제를 볼 때만 잠시 켜는 방법은 README '운영 / 문제 해결'
#  - 오류가 난 쿼리: 오류 메시지만 남기고 문장(STATEMENT)은 남기지 않음
log_min_duration_statement = -1
log_min_error_statement = panic
timezone = '${TZ}'
log_timezone = '${TZ}'"
	printf '%s\n' "$tuning" >"$STAGE/postgres/tuning.conf"
	chmod -R a+rX "$STAGE"
}

pull_images() {
	info "이미지 확인/다운로드 (고정 버전)..."
	compose pull --quiet --policy missing 2>/dev/null || compose pull --quiet
	ok "이미지 준비 완료"
}

# 2) 스테이징 설정 검증. 실패하면 실제 설정·실행 중인 서비스는 건드리지 않고 중단
validate_staged() {
	local key="data/synapse/keys/$SERVER_NAME.signing.key"
	local stage_cfg=(-v "$ROOT/$STAGE/synapse:/config:ro")

	# 서명키: 없을 때만 생성 (컨테이너 사용자 991 로 생성됨)
	if [[ -s $key ]]; then
		ok "서명키 유지: $key"
	else
		compose --progress quiet run --rm --no-deps -T "${stage_cfg[@]}" synapse run \
			--config-path=/config/homeserver.yaml --generate-keys >/dev/null \
			|| die "서명키 생성 실패"
		[[ -s $key ]] || die "서명키가 생성되지 않았습니다: $key"
		ok "서명키 생성: $key"
	fi
	chown "$SYNAPSE_UID:$SYNAPSE_GID" "$key"
	chmod 600 "$key"

	# Synapse 설정 전체 파싱 (실제 기동과 같은 --no-secrets-in-config, DB 접속 없음)
	compose --progress quiet run --rm --no-deps -T "${stage_cfg[@]}" --entrypoint python synapse \
		-m synapse.config --config-path=/config/homeserver.yaml --no-secrets-in-config >/dev/null \
		|| die "Synapse 설정 오류(위 메시지 참고). templates/homeserver.yaml 을 고친 뒤 다시 실행하세요. 실행 중인 서비스와 기존 설정은 변경하지 않았습니다."
	ok "Synapse 설정 검증 통과"

	compose --progress quiet run --rm --no-deps -T -v "$ROOT/$STAGE/element:/check:ro" --entrypoint python synapse \
		-m json.tool /check/config.json >/dev/null \
		|| die "Element 설정이 올바른 JSON 이 아닙니다 (templates/element-config.json 확인). 기존 설정은 변경하지 않았습니다."
	ok "Element 설정 검증 통과"

	compose --progress quiet run --rm --no-deps -T caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 \
		|| die "Caddyfile 검증 실패. 'sudo docker compose run --rm --no-deps caddy caddy validate --config /etc/caddy/Caddyfile' 로 확인하세요."
	ok "Caddyfile 검증 통과"
}

# 3) 검증된 설정을 실제 위치에 적용 (바뀐 파일만, 직전 내용은 *.prev 로 보관)
apply_configs() {
	local rel h
	for rel in synapse/homeserver.yaml synapse/log.config element/config.json postgres/tuning.conf; do
		if write_if_changed "generated/$rel" "$(<"$STAGE/$rel")"; then
			CHANGED+=("${rel%%/*}")
		fi
	done
	rm -rf -- "$STAGE"
	# Caddyfile 은 템플릿이 아니므로 해시로 변경 여부만 추적
	h=$(sha256sum caddy/Caddyfile | cut -d' ' -f1)
	if write_if_changed generated/.caddyfile.sha256 "$h"; then
		CHANGED+=(caddy)
	fi
	if ((${#CHANGED[@]})); then
		ok "설정 적용: $(printf '%s\n' "${CHANGED[@]}" | sort -u | tr '\n' ' ')"
	else
		ok "설정 변경 없음"
	fi
}

start_stack() {
	local svc before after
	declare -A ids_before=()
	for svc in $(printf '%s\n' "${CHANGED[@]}" | sort -u); do
		ids_before[$svc]=$(compose ps -q "$svc" 2>/dev/null || true)
	done

	info "컨테이너 기동 (healthy 대기, 최대 5분)..."
	compose up -d --wait --wait-timeout 300 \
		|| { compose ps; die "일부 서비스가 healthy 상태가 되지 못했습니다. 'sudo docker compose logs --tail=100 <서비스>' 로 확인하세요."; }

	# 설정만 바뀌어 재생성되지 않은 컨테이너는 재시작해 새 설정 반영
	for svc in "${!ids_before[@]}"; do
		before=${ids_before[$svc]}
		after=$(compose ps -q "$svc" 2>/dev/null || true)
		[[ -n $before && $before == "$after" ]] || continue
		if [[ $svc == caddy ]]; then
			info "Caddy 설정 다시 읽기 (무중단 reload)"
			compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
		else
			info "$svc 재시작 (설정 변경 반영)"
			compose restart "$svc"
		fi
	done
	compose up -d --wait --wait-timeout 300 >/dev/null 2>&1 \
		|| { compose ps; die "재시작 후 healthy 상태가 되지 못했습니다."; }
	ok "모든 서비스 기동 완료"
}

summary() {
	title "상태"
	compose ps --format 'table {{.Service}}\t{{.Image}}\t{{.Status}}'
	cat <<EOF

${C_BLD}접속 주소${C_RST}
  웹 메신저 : https://${ELEMENT_HOST}
  서버 주소 : https://${MATRIX_HOST}   (모바일 앱의 '홈서버' 에 입력)
  사용자 ID : @아이디:${SERVER_NAME}

${C_BLD}다음 단계${C_RST}
  1) 관리자 계정 생성 : sudo ./add-user.sh admin --admin
  2) 설치 검증        : sudo ./verify.sh
  3) 백업 cron 등록   : README '백업' 참고
EOF
}

# -----------------------------------------------------------------------------
# main
# -----------------------------------------------------------------------------
if [[ $MODE == check ]]; then
	if [[ -f .env ]]; then
		load_env
		if (validate_env); then ENV_OK=true; fi
	fi
	[[ $EUID -eq 0 ]] || warn "root 가 아니므로 일부 점검(포트 소유 프로세스, ufw)이 제한됩니다"
	preflight
	title "결과"
	$ENV_OK || err ".env 를 준비/수정하세요 (cp .env.example .env)"
	((DNS_BAD)) && warn "DNS 가 이 서버를 가리키지 않으면 Let's Encrypt 인증서 발급이 실패합니다"
	if ((FATAL)) || ! $ENV_OK; then err "해결이 필요한 항목이 있습니다"; exit 1; fi
	ok "설치 가능 상태입니다: sudo ./setup.sh"
	exit 0
fi

require_root
[[ -f .env ]] || { cp -n .env.example .env; chmod 644 .env; die ".env 를 만들었습니다. 도메인 등 값을 수정한 뒤 다시 실행하세요: $ROOT/.env"; }
load_env
validate_env
ENV_OK=true

preflight
((FATAL == 0)) || die "사전 점검 실패 — 위 [FAIL] 항목을 해결한 뒤 다시 실행하세요."
if ((DNS_BAD)) && [[ $MODE == setup ]]; then
	warn "DNS 가 이 서버를 가리키지 않으면 Let's Encrypt 인증서 발급이 실패합니다."
	confirm "그래도 계속할까요?" || die "중단했습니다. DNS 를 확인한 뒤 다시 실행하세요 (또는 --yes)."
fi

title "설치/구성"
lock_server_name
prepare_dirs
generate_secrets
compute_tuning
pull_images
stage_configs
validate_staged
apply_configs

if [[ $MODE == nostart ]]; then
	ok "준비 완료 (--no-start: 컨테이너는 시작하지 않았습니다)"
	exit 0
fi

start_stack
summary
