#!/usr/bin/env bash
# =============================================================================
#  add-user.sh — Matrix 계정 생성 (공개 가입이 막혀 있으므로 관리자가 생성)
#
#  사용법:
#    sudo ./add-user.sh <아이디>                    비밀번호를 두 번 입력받음
#    sudo ./add-user.sh <아이디> --admin            서버 관리자 계정
#    sudo ./add-user.sh <아이디> --random-password  임의 비밀번호 생성 후 화면에 1회 표시
#
#  - 아이디: 영문 소문자/숫자/._=-/+ 만 가능 (예: hong.gildong) → @hong.gildong:SERVER_NAME
#  - 비밀번호는 명령행 인자가 아닌 표준입력으로 전달되어 ps/로그/셸 기록에 남지 않습니다.
# =============================================================================
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"

usage() { sed -n '3,12p' "$0"; exit "${1:-0}"; }

user='' admin_flag=--no-admin random=false
for arg in "$@"; do
	case $arg in
		--admin) admin_flag=--admin ;;
		--random-password) random=true ;;
		-h | --help) usage 0 ;;
		-*) err "알 수 없는 옵션: $arg"; usage 1 ;;
		*) [[ -z $user ]] || { err "아이디는 하나만 지정하세요"; usage 1; }; user=$arg ;;
	esac
done
[[ -n $user ]] || usage 1

require_docker
load_env

[[ $user =~ ^[a-z0-9._=/+-]+$ ]] || die "아이디 '$user' 사용 불가: 영문 소문자, 숫자, ._=-/+ 만 허용"
((${#user} + ${#SERVER_NAME} + 2 <= 255)) || die "아이디가 너무 깁니다"

state=$(docker inspect -f '{{.State.Health.Status}}' "$(compose ps -q synapse 2>/dev/null)" 2>/dev/null || true)
[[ $state == healthy ]] || die "synapse 컨테이너가 healthy 상태가 아닙니다 (현재: ${state:-없음}). 'sudo ./setup.sh' 를 먼저 실행하세요."

if $random; then
	password=$(random_secret 20)
else
	[[ -t 0 ]] || die "비밀번호 입력에는 터미널이 필요합니다 (또는 --random-password)"
	read -r -s -p "새 비밀번호 (10자 이상): " password; echo
	read -r -s -p "비밀번호 확인: " password2; echo
	[[ $password == "$password2" ]] || die "비밀번호가 일치하지 않습니다"
	unset password2
fi
((${#password} >= 10)) || die "비밀번호는 10자 이상이어야 합니다"

# 관리자 API(/_synapse/admin/v1/register)는 컨테이너 내부 localhost:8008 로 호출
if printf '%s\n' "$password" | compose exec -T synapse \
	register_new_matrix_user -c /config/homeserver.yaml \
	-u "$user" --password-file /dev/stdin "$admin_flag" http://localhost:8008; then
	ok "계정 생성 완료: @${user}:${SERVER_NAME} $([[ $admin_flag == --admin ]] && echo '(서버 관리자)')"
	echo "  로그인: https://${ELEMENT_HOST}  → 아이디 '${user}' 입력"
	if $random; then
		printf '  임시 비밀번호: %s\n' "$password"
		warn "이 비밀번호는 다시 표시되지 않습니다. 사용자에게 안전하게 전달하고 첫 로그인 후 변경하도록 안내하세요."
	fi
else
	die "계정 생성 실패 (이미 존재하는 아이디일 수 있습니다)"
fi
unset password
