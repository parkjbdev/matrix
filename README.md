# 사내 메신저 (Matrix Synapse + Element Web)

Docker Compose 로 운영하는 **페더레이션 없는 사내 전용** Matrix 서버입니다.

```
                 인터넷 (80/443)
                       │
                 ┌─────▼─────┐   Let's Encrypt 자동 HTTPS
                 │   Caddy   │   /_synapse/admin, /_matrix/federation → 403
                 └──┬─────┬──┘
   MATRIX_HOST      │     │      ELEMENT_HOST
          ┌─────────▼┐   ┌▼────────────┐
          │ Synapse  │   │ Element Web │
          └────┬─────┘   └─────────────┘
               │  (backend: 외부 차단 내부망)
          ┌────▼──────────┐
          │ PostgreSQL 16 │  C 로케일
          └───────────────┘
   서버 내부 전용: http://127.0.0.1:8008 (관리자 API)
```

| 구성요소 | 이미지 (고정 버전) |
|---|---|
| Synapse | `ghcr.io/element-hq/synapse:v1.167.0` |
| PostgreSQL | `postgres:16.16-alpine` |
| Element Web | `ghcr.io/element-hq/element-web:v1.12.36` |
| Caddy | `caddy:2.11.9-alpine` |

## 보안 설계 요약

| 항목 | 방법 |
|---|---|
| 페더레이션 차단 | `federation_domain_whitelist: []`, `trusted_key_servers: []`, 리스너에 federation 리소스 없음, 8448 미게시, Caddy 에서 `/_matrix/federation`·`/_matrix/key` 403 |
| 공개 가입 금지 | `enable_registration: false`. 계정은 `add-user.sh` 로 관리자만 생성 |
| 관리자 API | Caddy 에서 `/_synapse/admin` 403. 서버 내부 `127.0.0.1:8008` 로만 접근 |
| 비밀값 | 최초 1회 `secrets/` 에 생성(권한 600, git 제외). Synapse 는 `--no-secrets-in-config` 로 실행되어 설정 파일에 비밀값이 들어가면 기동 거부. 비밀번호는 명령행 인자/로그에 남지 않음 |
| DB | 외부 인터넷이 차단된 내부망(`backend`)에만 연결, 포트 미게시 |
| 외부 데이터 유출 | Element 의 통합 관리자(scalar)·ID 서버·분석 비활성, 푸시 알림에 본문 미포함 |

## 디렉터리 구조

```
/opt/matrix
├── compose.yaml              서비스 정의 (이미지 버전 고정)
├── .env.example → .env       도메인 등 배포 설정 (git 제외)
├── setup.sh                  설치/재구성 (멱등)
├── add-user.sh               계정 생성
├── backup.sh                 백업 (DB + 키/설정 + 미디어, 14일 보관)
├── verify.sh                 설치 상태 점검 (읽기 전용)
├── lib/common.sh             스크립트 공통 함수
├── templates/                ★ 설정 원본: 수정은 여기서
│   ├── homeserver.yaml       Synapse 설정
│   ├── log.config            Synapse 로그 설정
│   └── element-config.json   Element 설정
├── caddy/Caddyfile           리버스 프록시 설정
├── postgres/postgresql.conf  PostgreSQL 설정 진입점
│ ─── 아래는 자동 생성/런타임 (git 제외) ───
├── generated/                templates + .env 로 생성된 실제 설정 (직접 수정 금지, 이전본은 *.prev)
├── secrets/                  비밀값 (절대 삭제/커밋 금지)
├── data/postgres             DB
├── data/synapse              서명키(keys/), 미디어(media_store/), SERVER_NAME 고정파일
├── data/caddy                인증서
└── backups/                  백업
```

---

## 1. 사전 준비

### 서버 요건
- Ubuntu 22.04/24.04, RAM 4GB 이상 권장, 디스크 여유 20GB 이상 (미디어/백업 증가 고려)
- 공인 IP, 외부에서 **80/tcp, 443/tcp(+443/udp)** 접근 가능 (Let's Encrypt 발급에 필요)
  - 공유기/클라우드 보안그룹에서 포트포워딩·허용 필요
- DNS: `MATRIX_HOST`, `ELEMENT_HOST` 의 A 레코드 → 이 서버 공인 IP

### Docker 설치 (없을 때만, 공식 저장소)
`setup.sh` 는 패키지를 설치하지 않습니다. 필요하면 직접 실행하세요.
(참고: https://docs.docker.com/engine/install/ubuntu/)

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
```

### 방화벽(ufw) 참고
- Docker 가 게시한 포트(80/443)는 **ufw 규칙과 무관하게 열립니다** (Docker 가 iptables 를 직접 관리).
- 이 구성은 80/443 만 외부에 게시하고 8008 은 127.0.0.1 에만, DB 는 게시하지 않으므로 ufw 변경 없이도 안전합니다.
- ufw 를 쓰는 경우 SSH(22) 허용 규칙을 반드시 먼저 확인하세요. 스크립트는 ufw 를 변경하지 않습니다.

---

## 2. 설치

```bash
# 1) 파일 배치 (git clone 또는 복사)
sudo git clone https://github.com/parkjbdev/matrix.git /opt/matrix
cd /opt/matrix

# 2) 설정 작성
sudo cp .env.example .env
sudo nano .env        # SERVER_NAME, MATRIX_HOST, ELEMENT_HOST, ACME_EMAIL, EXPECTED_USERS

# 3) 사전 점검만 (변경 없음): Docker, RAM, 디스크, 80/443/8448 포트, DNS→공인IP, ufw
sudo ./setup.sh --check

# 4) 설치 (비밀값 생성 → 설정 생성/검증 → 이미지 → 기동 → healthy 대기)
sudo ./setup.sh

# 5) 관리자 계정 (임의 비밀번호를 1회 표시)
sudo ./add-user.sh admin --admin --random-password

# 6) 검증
sudo ./verify.sh
```

> **SERVER_NAME 은 설치 후 변경할 수 없습니다.** 사용자 ID(`@홍길동:SERVER_NAME`)와 모든 데이터에 박힙니다.
> `setup.sh` 는 최초 값을 `data/synapse/.server_name` 에 고정하고, 이후 `.env` 와 다르면 중단합니다.

### setup.sh 가 하는 일 / 하지 않는 일
- **함**: 사전 점검, SERVER_NAME 고정, 디렉터리·권한 설정, 비밀값 **없을 때만** 생성, RAM 기반 PostgreSQL 튜닝값 계산,
  템플릿 렌더링, Synapse 설정·Caddyfile 검증, 서명키 **없을 때만** 생성, 기동, 설정이 바뀐 서비스만 재시작(Caddy 는 무중단 reload)
- **안 함**: 기존 DB/미디어/서명키/비밀값 삭제·덮어쓰기, 패키지 설치, 방화벽 변경, 다른 컨테이너 조작
- 여러 번 실행해도 안전합니다(변경이 없으면 아무것도 재시작하지 않음).

### PostgreSQL 메모리 자동 설정
`.env` 의 `PG_*` 가 비어 있으면 RAM 기준으로 계산합니다 (`generated/postgres/tuning.conf`).

| 항목 | 계산식 | 32GB 서버 예 |
|---|---|---|
| shared_buffers | RAM/5 (128MB~8GB) | 약 6.4GB |
| effective_cache_size | RAM/2 (~32GB) | 16GB |
| work_mem | RAM/1024 (4~32MB) | 32MB |
| maintenance_work_mem | RAM/32 (64MB~1GB) | 1GB |

Synapse DB 커넥션 풀(`cp_max`)은 `EXPECTED_USERS` 로 정합니다 (≤100명: 10, ≤500명: 20, 그 이상: 30).
직접 지정하려면 `.env` 에 `PG_SHARED_BUFFERS=4GB` 처럼 넣고 `sudo ./setup.sh`.

### SERVER_NAME 이 MATRIX_HOST 와 다른 경우 (예: example.com)
Element Web 은 이미 서버 주소가 설정되어 있어 그대로 동작합니다. 모바일 앱에서 `@아이디:example.com` 만으로
서버를 자동으로 찾게 하려면, 회사 웹서버의 `https://example.com/.well-known/matrix/client` 에 아래 JSON 을
`Content-Type: application/json`, `Access-Control-Allow-Origin: *` 헤더와 함께 올리세요.
(없으면 앱의 홈서버 입력란에 `https://MATRIX_HOST` 를 직접 입력하면 됩니다.)

```json
{"m.homeserver":{"base_url":"https://matrix.example.com"}}
```

---

## 3. 계정 관리

```bash
sudo ./add-user.sh hong.gildong                    # 비밀번호 두 번 입력
sudo ./add-user.sh kim.chulsu --random-password    # 임시 비밀번호 1회 표시
sudo ./add-user.sh admin2 --admin                  # 서버 관리자
```

아이디는 영문 소문자/숫자/`._=-/+` 만 가능합니다. 비밀번호 정책: 10자 이상.
사용자는 Element 설정에서 표시 이름(한글 가능)과 비밀번호를 바꿀 수 있습니다.

### 관리자 API (서버 내부에서만)
관리자 계정의 액세스 토큰이 필요합니다 (Element → 설정 → 도움말 및 정보 → 고급 → 액세스 토큰, 또는 아래).

```bash
read -r -s -p "admin 비밀번호: " PW; echo
TOKEN=$(curl -s -X POST http://127.0.0.1:8008/_matrix/client/v3/login -H 'Content-Type: application/json' \
  -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"admin\"},\"password\":\"$PW\"}" \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["access_token"])'); unset PW
S=$(cat /opt/matrix/data/synapse/.server_name)

# 사용자 목록
curl -s -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:8008/_synapse/admin/v2/users?limit=100"
# 비밀번호 초기화 (모든 기기 로그아웃)
curl -s -X POST -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:8008/_synapse/admin/v1/reset_password/@hong.gildong:$S" \
  -d '{"new_password":"새비밀번호123!","logout_devices":true}'
# 퇴사자 계정 비활성화
curl -s -X POST -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:8008/_synapse/admin/v1/deactivate/@hong.gildong:$S" \
  -d '{"erase":false}'
```
API 문서: https://element-hq.github.io/synapse/latest/usage/administration/admin_api/

---

## 4. 설정 변경

| 바꿀 것 | 수정할 곳 | 적용 |
|---|---|---|
| 도메인 외 값(업로드 크기 등) | `.env` | `sudo ./setup.sh` |
| Synapse 옵션 | `templates/homeserver.yaml` | `sudo ./setup.sh` (synapse 만 재시작) |
| Element 옵션 | `templates/element-config.json` | `sudo ./setup.sh` (element 만 재시작) |
| 프록시/헤더 | `caddy/Caddyfile` | `sudo ./setup.sh` (무중단 reload) |
| 로컬 전용 compose 조정 | `compose.override.yaml` (새로 만들기) | `sudo ./setup.sh` |

`generated/` 의 파일은 매번 덮어써집니다 (직전 내용은 `*.prev` 로 남음). 직접 수정하지 마세요.

---

## 5. 업그레이드

이미지 태그를 올리는 방식입니다. 월 1회 정도, 보안 공지가 있으면 즉시 권장합니다.

```bash
cd /opt/matrix
# 1) 릴리스 노트 확인 (특히 Synapse 업그레이드 노트)
#    https://github.com/element-hq/synapse/releases
#    https://element-hq.github.io/synapse/latest/upgrade.html
#    https://github.com/element-hq/element-web/releases
#    https://github.com/caddyserver/caddy/releases
# 2) 백업
sudo ./backup.sh
# 3) compose.yaml 의 image 태그 수정 (예: synapse:v1.167.0 → v1.168.0), git 으로 관리 중이면 커밋
sudo nano compose.yaml
# 4) 적용: 새 이미지 다운로드 → 설정 검증 → 컨테이너 재생성 → healthy 대기
sudo ./setup.sh
# 5) 확인
sudo ./verify.sh
sudo docker compose logs --tail=50 synapse
```

- Synapse 는 여러 버전을 건너뛰어도 DB 를 자동 마이그레이션하지만, 건너뛴 버전들의 업그레이드 노트를 모두 확인하세요.
- **롤백**: DB 스키마가 바뀐 뒤에는 이전 Synapse 로 되돌릴 수 없을 수 있습니다. 문제가 생기면 2) 의 백업으로 '복구' 하세요.
- PostgreSQL **부 버전**(16.16 → 16.x)은 태그만 바꾸면 됩니다.
- 사용하지 않는 옛 이미지 정리(선택): `sudo docker image prune` (컨테이너/데이터는 지우지 않음)

### PostgreSQL 주 버전 업그레이드 (16 → 17 등)
데이터 디렉터리 형식이 달라 덤프/복원이 필요합니다. `setup.sh` 는 DB 버전과 이미지 버전이 다르면 기동을 막습니다.

```bash
cd /opt/matrix
sudo ./backup.sh                                   # 최신 백업 확보
BK=$(ls -d /opt/matrix/backups/2* | tail -1)
sudo docker compose down                            # 컨테이너만 내림 (데이터 유지)
sudo mv data/postgres data/postgres-16.old          # 기존 DB 는 지우지 말고 보관
sudo nano compose.yaml                              # image: postgres:17.x-alpine
sudo ./setup.sh --no-start
sudo docker compose up -d --wait postgres
sudo docker compose exec -T postgres pg_restore -U synapse -d synapse --no-owner --exit-on-error < "$BK/synapse.pgdump"
sudo ./setup.sh && sudo ./verify.sh
# 충분히 운영해 본 뒤 data/postgres-16.old 삭제
```
> PostgreSQL 18 공식 이미지부터는 데이터 경로가 `/var/lib/postgresql/18/docker` 로 바뀌었으므로,
> 18 이상으로 올릴 때는 compose.yaml 의 볼륨 경로와 `postgres/postgresql.conf` 의 include 경로도 함께 수정해야 합니다.
> Synapse 가 지원하는 PostgreSQL 버전도 확인하세요.

---

## 6. 백업

```bash
sudo ./backup.sh
```

`$BACKUP_DIR/YYYYMMDD-HHMMSS/` 에 생성되며 `BACKUP_RETENTION_DAYS`(기본 14일)가 지난 백업은 자동 삭제됩니다.

| 파일 | 내용 |
|---|---|
| `synapse.pgdump` | `pg_dump -Fc` (압축). 생성 직후 `pg_restore --list` 로 읽기 검증 |
| `config.tar.gz` | `.env`, `secrets/`, **서명키**, SERVER_NAME 고정파일, 템플릿·생성 설정, compose/Caddy/스크립트 |
| `media/` | 미디어 스냅샷. rsync 하드링크 증분이라 바뀌지 않은 파일은 공간을 공유 (rsync 없으면 `media.tar.gz`) |
| `manifest.txt`, `SHA256SUMS` | 버전 정보, 체크섬 (`cd 백업폴더 && sha256sum -c SHA256SUMS`) |

- 실패하면 미완성 백업(`*.partial`)을 지우고 0 이 아닌 코드로 끝납니다. 동시 실행은 잠금으로 막습니다.
- Caddy 인증서는 백업하지 않습니다 (복구 시 자동 재발급).
- ⚠️ **백업에는 비밀값과 서명키가 들어 있습니다.** 외부로 보낼 때는 암호화와 접근 통제를 하세요.

### 매일 자동 백업 (cron)

```bash
sudo tee /etc/cron.d/matrix-backup >/dev/null <<'EOF'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
30 3 * * * root /opt/matrix/backup.sh >> /var/log/matrix-backup.log 2>&1
EOF
```
(cron 은 서버 시간대 기준입니다: `timedatectl` 로 확인)

### 외부 보관 (필수)
같은 디스크에만 있는 백업은 디스크 고장 시 함께 사라집니다. 예:

```bash
# 다른 서버로 (하드링크 보존 -H)
sudo rsync -aH --delete /opt/matrix/backups/ backup-user@backup-host:/srv/matrix-backups/
```
또는 restic/borg 같은 암호화 백업 도구 사용을 권장합니다. 분기 1회 정도 **복구 리허설**을 하세요.

---

## 7. 복구

새 서버(또는 데이터를 잃은 서버)에서 백업 하나로 복구합니다. 아래 절차는 실제로 검증되었습니다
(같은 서명키, 기존 비밀번호 로그인, 메시지·미디어 복원 확인).

```bash
# 0) Docker 설치, /opt/matrix 에 파일 배치 (git clone 또는 config.tar.gz 만으로도 가능)
sudo mkdir -p /opt/matrix && cd /opt/matrix
# (git clone 한 경우 생략 가능) 스크립트가 없다면: sudo tar --numeric-owner -xzpf <백업>/config.tar.gz -C /opt/matrix

# 1) 백업 폴더를 서버로 복사해 두고 경로 지정
BK=/opt/matrix/backups/20261211-033000

# 2) 설정·비밀값·서명키·SERVER_NAME 고정파일 복원
sudo tar --numeric-owner -xzpf "$BK/config.tar.gz" -C /opt/matrix

# 3) 디렉터리/권한/설정 준비 (컨테이너는 시작하지 않음)
sudo ./setup.sh --no-start

# 4) DB 만 기동해 복원 (Synapse 가 먼저 빈 DB 를 초기화하지 않도록 순서 중요)
sudo docker compose up -d --wait postgres
sudo docker compose exec -T postgres pg_restore -U synapse -d synapse --no-owner --exit-on-error < "$BK/synapse.pgdump"

# 5) 미디어 복원
sudo rsync -a --numeric-ids "$BK/media/" data/synapse/media_store/
#    (media.tar.gz 인 경우: sudo tar --numeric-owner -xzpf "$BK/media.tar.gz" -C data/synapse)

# 6) 전체 기동 및 검증
sudo ./setup.sh
sudo ./verify.sh
```

- 서버 IP 가 바뀌었다면 DNS 를 먼저 새 IP 로 바꾸세요 (인증서 발급).
- 4) 에서 오류가 나면 `data/postgres` 를 지우기 전에 원인을 확인하세요. 처음부터 다시 하려면
  `sudo docker compose down && sudo mv data/postgres data/postgres.failed` 후 3) 부터 반복합니다.

---

## 8. 운영 / 문제 해결

```bash
cd /opt/matrix
sudo docker compose ps                         # 상태
sudo docker compose logs -f --tail=100 synapse # 로그 (caddy, postgres, element)
sudo docker compose restart synapse            # 재시작
sudo ./verify.sh                               # 전체 점검
du -sh data/* backups                          # 디스크 사용량
sudo docker compose exec -T postgres psql -U synapse -c "select pg_size_pretty(pg_database_size('synapse'))"
```

컨테이너 로그는 Docker `local` 드라이버로 서비스당 20MB×5개까지만 보관됩니다.
서버 재부팅 시 컨테이너는 자동 시작됩니다 (`restart: unless-stopped`, Docker 서비스가 enable 상태여야 함).

| 증상 | 확인 |
|---|---|
| `docker compose ps` 의 synapse 에 `8448/tcp` 가 보임 | 이미지의 EXPOSE 표기일 뿐 게시된 포트가 아닙니다 (`->` 호스트 매핑 없음). `sudo ./verify.sh` 의 '포트' 항목으로 확인 |
| HTTPS 인증서 발급 실패 | DNS A 레코드, 외부에서 80/443 접근 가능 여부(포트포워딩/보안그룹), `docker compose logs caddy`. 반복 실패 시 Let's Encrypt 발급 한도에 걸릴 수 있으니 원인을 고친 뒤 재시도 |
| `verify.sh` 의 HTTPS 항목만 실패 | 공유기가 헤어핀 NAT 를 지원하지 않으면 서버 자신이 공인 IP 로 접속 못 함 → `sudo ./verify.sh --local` |
| Element 에 "서비스 워커를 로드하지 못했습니다" | 브라우저가 신뢰하는 인증서(Let's Encrypt)로 접속 중인지 확인. 사설/자체서명 인증서에서는 미디어 로드가 실패함 |
| 로그인 시 `M_LIMIT_EXCEEDED` (너무 많은 요청) | 같은 IP 에서 로그인이 몰린 경우. `templates/homeserver.yaml` 의 `rc_login.address` 를 올리고 `sudo ./setup.sh` (사무실 NAT 공유 IP 를 고려해 이미 기본값보다 완화됨). 비밀번호를 여러 번 틀린 계정은 계정별 제한이라 몇 분 뒤 풀림 |
| 동료 검색에서 "영희" 로는 "이영희" 가 안 나옴 | 사용자 검색(PostgreSQL 전문 검색)은 **단어 앞부분 일치**만 됩니다. 성으로 시작하는 이름("이영", "이영희")이나 아이디("lee")로 검색하도록 안내. 표시 이름을 "이영희 (개발팀)" 처럼 지으면 부서명도 별도 단어가 되어 "개발" 로 부서원 검색 가능 |
| element 컨테이너가 재시작 반복 | `docker compose logs element`. nginx IPv6 문제는 compose.yaml 에서 이미 회피됨 |
| 로그인 후 "복구 키" 안내 | 정상. 종단간 암호화(E2EE) 대화 복구용. **모든 기기와 복구 키를 잃으면 이전 암호화 대화는 관리자도 복구 불가** → 사용자에게 복구 키 보관을 안내 |

### 이 구성의 범위 밖 (필요 시 별도 구축)
- **음성/영상 통화**: 1:1 통화는 TURN 서버(coturn) 없이는 NAT 너머에서 실패할 수 있습니다. 그룹 통화는 Element 기본값인
  공개 Jitsi(meet.element.io)를 사용하므로 사내 정책상 외부 서비스 사용이 불가하면 `templates/element-config.json` 에서 조정하세요.
- **이메일**(비밀번호 재설정 메일, 알림 메일), **SSO/LDAP 로그인**, Matrix Authentication Service(Element X 의 OIDC 로그인).
- **링크 미리보기**: 기본 꺼짐(`url_preview_enabled: false`). 켤 경우 SSRF 방지용 IP 차단 목록을 함께 설정하세요.
