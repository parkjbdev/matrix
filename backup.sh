#!/usr/bin/env bash
# =============================================================================
#  backup.sh — Matrix 백업 (DB + 서명키/비밀값/설정 + 미디어), 보관기간 지난 백업 정리
#
#  사용법: sudo ./backup.sh
#  cron  : /etc/cron.d/matrix-backup 예시는 README '백업' 참고
#
#  결과: $BACKUP_DIR/YYYYMMDD-HHMMSS/
#    synapse.pgdump   PostgreSQL 덤프 (pg_dump -Fc, 압축)
#    config.tar.gz    .env, secrets/, 서명키, SERVER_NAME 고정파일, 생성 설정, 템플릿, 스크립트
#    media/           미디어 스냅샷 (rsync 하드링크 증분: 변경 없는 파일은 디스크 공간 공유)
#    manifest.txt     버전/크기 정보,  SHA256SUMS  덤프/설정 체크섬
#
#  !!! 백업에는 비밀값과 서명키가 들어 있습니다. 외부로 복사할 때 암호화/접근통제 필수 !!!
# =============================================================================
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"

require_root
require_docker
load_env
validate_env
umask 077

# 백업 디렉터리는 없을 때만 만든다(700). 이미 있는 디렉터리의 권한은 바꾸지 않는다
# (NAS 마운트 등 다른 용도와 함께 쓰는 곳일 수 있음). 개별 백업은 umask 077 로 만들어져
# 상위 디렉터리 권한과 무관하게 root 만 읽을 수 있다.
[[ -d $BACKUP_DIR ]] || mkdir -p -m 700 -- "$BACKUP_DIR"
if [[ -n $(find "$BACKUP_DIR" -maxdepth 0 \( ! -user root -o -perm /022 \) 2>/dev/null) ]]; then
	warn "백업 디렉터리를 root 외의 사용자가 쓸 수 있습니다: $BACKUP_DIR (백업 바꿔치기·삭제 위험)"
fi

# 동시 실행 방지
exec 9>"$ROOT/.backup.lock"
flock -n 9 || die "다른 백업이 실행 중입니다"

ts=$(date +%Y%m%d-%H%M%S)
dest="$BACKUP_DIR/$ts"
work="$dest.partial"
[[ ! -e $dest && ! -e $work ]] || die "이미 존재: $dest"

cleanup() {
	local rc=$?
	if ((rc != 0)) && [[ -d $work ]]; then
		rm -rf -- "$work"
		err "백업 실패 — 미완성 백업($work)을 정리했습니다"
	fi
}
trap cleanup EXIT

state=$(docker inspect -f '{{.State.Health.Status}}' "$(compose ps -q postgres 2>/dev/null)" 2>/dev/null || true)
[[ $state == healthy ]] || die "postgres 컨테이너가 healthy 상태가 아닙니다 (현재: ${state:-없음})"

mkdir -p "$work"
title "Matrix 백업 → $dest"

# 1) 데이터베이스 -------------------------------------------------------------
info "PostgreSQL 덤프 중..."
compose exec -T postgres pg_dump -U synapse -d synapse -Fc -Z 6 >"$work/synapse.pgdump"
compose exec -T postgres pg_restore --list <"$work/synapse.pgdump" >/dev/null \
	|| die "덤프 검증 실패 (pg_restore --list)"
ok "DB 덤프: $(du -h "$work/synapse.pgdump" | cut -f1)"

# 2) 서명키 / 비밀값 / 설정 ---------------------------------------------------
info "설정/키 보관 중..."
# 복구에 반드시 필요한 것 (없으면 실패 처리)
cfg=(.env secrets data/synapse/keys data/synapse/.server_name)
for f in "${cfg[@]}"; do
	[[ -e $f ]] || die "백업 대상 없음: $f"
done
# 구성 파일/스크립트 (git 에도 있지만, 백업만으로 복구 가능하도록 함께 보관)
for f in compose.yaml compose.override.yaml caddy postgres templates generated lib \
	setup.sh add-user.sh backup.sh verify.sh .env.example README.md SECURITY.md; do
	[[ -e $f ]] && cfg+=("$f")
done
tar --numeric-owner -czf "$work/config.tar.gz" "${cfg[@]}"
ok "설정/키: $(du -h "$work/config.tar.gz" | cut -f1)"

# 3) 미디어 -------------------------------------------------------------------
info "미디어 백업 중..."
prev=$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
	-regex '.*/[0-9]{8}-[0-9]{6}' -exec test -d '{}/media' ';' -print 2>/dev/null | sort | tail -1)
if command -v rsync >/dev/null 2>&1; then
	link=()
	[[ -n $prev ]] && link=(--link-dest="$prev/media")
	rsync -a --numeric-ids --delete "${link[@]}" data/synapse/media_store/ "$work/media/"
	ok "미디어: 파일 $(find "$work/media" -type f | wc -l)개 (rsync 증분${prev:+, 기준 $(basename "$prev")})"
else
	warn "rsync 없음 → tar 로 전체 보관 (공간 사용량 큼)"
	tar --numeric-owner -czf "$work/media.tar.gz" -C data/synapse media_store
	ok "미디어: $(du -h "$work/media.tar.gz" | cut -f1)"
fi

# 4) 메타데이터 -----------------------------------------------------------------
synapse_ver=$(curl -fsS --max-time 5 http://127.0.0.1:8008/_synapse/admin/v1/server_version 2>/dev/null || echo '?')
{
	echo "created_at: $(date -Iseconds)"
	echo "host: $(hostname)"
	echo "server_name: $SERVER_NAME"
	echo "synapse_server_version: $synapse_ver"
	echo "postgres: $(compose exec -T postgres postgres --version 2>/dev/null | tr -d '\r')"
	echo "images:"
	compose config --images 2>/dev/null | sed 's/^/  - /'
	echo "restore: README.md '복구' 절차 참고"
} >"$work/manifest.txt"
(cd "$work" && sha256sum synapse.pgdump config.tar.gz >SHA256SUMS)
[[ -f $work/media.tar.gz ]] && (cd "$work" && sha256sum media.tar.gz >>SHA256SUMS)

mv -- "$work" "$dest"
ok "백업 완료: $dest ($(du -sh "$dest" | cut -f1))"

# 5) 보관 기간 정리 -------------------------------------------------------------
cutoff=$(date -d "-${BACKUP_RETENTION_DAYS} days" +%Y%m%d-%H%M%S)
removed=0
while IFS= read -r d; do
	name=$(basename "$d")
	[[ $name < $cutoff ]] || continue
	[[ -f $d/manifest.txt ]] || { warn "manifest 없음 → 건너뜀: $d"; continue; }
	rm -rf -- "$d"
	removed=$((removed + 1))
	info "보관기간(${BACKUP_RETENTION_DAYS}일) 경과 삭제: $name"
done < <(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
	-regex '.*/[0-9]{8}-[0-9]{6}' | sort)
# 실패로 남은 미완성 백업 (이 스크립트가 만든 이름 형식이고 하루 이상 지난 것만)
find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
	-regex '.*/[0-9]{8}-[0-9]{6}\.partial' -mtime +0 -exec rm -rf -- '{}' + 2>/dev/null || true

count=$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9]{8}-[0-9]{6}' | wc -l)
ok "보관 중인 백업 ${count}개 (삭제 ${removed}개), 전체 사용량 $(du -sh "$BACKUP_DIR" | cut -f1)"
