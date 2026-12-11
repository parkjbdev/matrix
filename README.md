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
          │ Synapse  │   │ Element Web │  (web: 외부 차단 내부망, Synapse·DB 와 분리)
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

## 빠른 시작

| 하려는 것 | 어디서 | 자세한 설명 |
|---|---|---|
| 실제 서버 설치 | 리눅스(Ubuntu) 서버 | [2. 설치](#2-설치) |
| 도메인 없이 시험 | 리눅스 PC | [도메인 없이 PC 에서 시험해 보기](#도메인-없이-pc-에서-시험해-보기-localhost) |
| 도메인 없이 시험 | Mac | [macOS 에서 시험하기](#macos-에서-시험하기-orbstack-리눅스-머신) |

- 어느 경우든 Docker 가 필요합니다: [설치 명령](#docker-설치-없을-때만-공식-저장소).
- 스크립트(`setup.sh`, `add-user.sh`, `backup.sh`, `verify.sh`)는 **리눅스 전용**입니다.
  Mac 에서 직접 실행하면 안내를 띄우고 멈추므로, Mac 에서는 리눅스 머신(OrbStack) 안에서 실행합니다.
- `docker compose up` 을 직접 실행하지 말고 `setup.sh` 를 쓰세요. 비밀값(`secrets/`)과 설정(`generated/`)을
  `setup.sh` 가 만들기 때문에, 바로 `docker compose up` 하면 `secrets/postgres_password` 가 없다는 오류가 납니다.

### 실제 서버 (리눅스)
준비: 80/443 개방, `MATRIX_HOST`·`ELEMENT_HOST` 의 DNS A 레코드 → 이 서버 공인 IP.

```bash
sudo git clone https://github.com/parkjbdev/matrix.git /opt/matrix
cd /opt/matrix
sudo cp .env.example .env && sudo nano .env    # SERVER_NAME, MATRIX_HOST, ELEMENT_HOST, ACME_EMAIL, EXPECTED_USERS
sudo ./setup.sh --check                         # 사전 점검만 (변경 없음)
sudo ./setup.sh                                 # 설치·기동
sudo ./add-user.sh admin --admin --random-password
sudo ./verify.sh                                # 서버가 자기 공인 IP 로 접속하지 못하면 --local
```

`https://ELEMENT_HOST` 로 접속합니다. 인증서는 Let's Encrypt 로 자동 발급됩니다. **`SERVER_NAME` 은 설치 후 바꿀 수 없습니다.**

### 리눅스 PC 에서 시험 (`*.localhost`)

```bash
sudo git clone https://github.com/parkjbdev/matrix.git /opt/matrix-test   # 실제 설치와 다른 폴더
cd /opt/matrix-test && sudo cp .env.local .env
sudo PUBLIC_IP=127.0.0.1 ./setup.sh --yes
sudo ./add-user.sh admin --admin --random-password
sudo ./verify.sh --local
sudo cp data/caddy/data/caddy/pki/authorities/local/root.crt ~/caddy-local-root.crt
sudo chown "$USER" ~/caddy-local-root.crt
```

`~/caddy-local-root.crt` 를 브라우저의 인증 기관에 가져온 뒤 `https://chat.localhost` 로 접속합니다.
정리: `sudo docker compose down` → `/opt/matrix-test` 삭제 → 브라우저에 등록한 인증서 삭제.

### Mac 에서 시험 (OrbStack)

```bash
# Mac 터미널
orb create ubuntu:noble matrix-test
orb -m matrix-test -u root bash        # 머신 안 root 셸로 들어감
```

```bash
# 머신 안 (root): Docker 설치 명령을 먼저 실행한 뒤 (sudo 생략 가능)
git clone https://github.com/parkjbdev/matrix.git /opt/matrix-test
cd /opt/matrix-test && cp .env.local .env
PUBLIC_IP=127.0.0.1 ./setup.sh --yes
./add-user.sh admin --admin --random-password
./verify.sh --local
exit
```

```bash
# Mac 터미널: 인증서 꺼내기
orb -m matrix-test -u root cat /opt/matrix-test/data/caddy/data/caddy/pki/authorities/local/root.crt > ~/caddy-local-root.crt
```

인증서를 Firefox(설정 → 개인 정보 및 보안 → 인증서 보기 → 인증 기관 → 가져오기)에 등록한 뒤
Mac 브라우저에서 `https://chat.localhost` 로 접속합니다. Firefox 는 자체 저장소를 써서 Mac 키체인을 건드리지 않습니다.

- 쓰지 않을 때는 `orb stop matrix-test` 로 멈추세요. 80/443 이 Mac 의 모든 네트워크 주소로 열려 같은 Wi-Fi 의 기기도 접속할 수 있습니다.
- 끝나면 `orb delete matrix-test` 로 머신째 지우고(Docker·이미지·DB·인증서 모두 삭제), `~/caddy-local-root.crt` 와 Firefox 에 등록한 인증서도 삭제합니다.

## 보안 설계 요약

| 항목 | 방법 |
|---|---|
| 페더레이션 차단 | `federation_domain_whitelist: []`, `trusted_key_servers: []`, 리스너에 federation 리소스 없음, 8448 미게시, Caddy 에서 `/_matrix/federation`·`/_matrix/key` 403 |
| 공개 가입 금지 | `enable_registration: false`. 계정은 `add-user.sh` 로 관리자만 생성 |
| 관리자 API | Caddy 에서 `/_synapse/admin` 403 (인코딩한 `..` 로 차단을 비켜 가려는 요청은 400). 서버 내부 `127.0.0.1:8008` 로만 접근 |
| 로그인 없는 조회 | 방 이름·주제·인원수, 방 별칭 조회는 로그인한 사용자만 (Matrix 기본은 로그인 없이도 응답) |
| 종단간 암호화 | 비공개 방·1:1 대화는 서버가 항상 암호화를 켬. 서버(DB·백업·관리자)에서도 내용을 읽을 수 없음 |
| 비밀값 | 최초 1회 `secrets/` 에 생성(권한 600, git 제외). Synapse 는 `--no-secrets-in-config` 로 실행되어 설정 파일에 비밀값이 들어가면 기동 거부. 비밀번호는 명령행 인자/로그에 남지 않음 |
| DB | 외부 인터넷이 차단된 내부망(`backend`)에만 연결, 포트 미게시 |
| 컨테이너 | 전부 `no-new-privileges`. Caddy 는 80/443 바인딩 권한만 보유, Element 는 별도 내부망(`web`) |
| 로그 | DB 로그에 쿼리 문장을 남기지 않고, 프록시 로그에서는 주소에 실린 토큰을 가림 |
| 외부 데이터 유출 | 웹 메신저가 이 서버 외의 서버에 접속하지 못하게 브라우저 정책(CSP)으로 제한. 통합 관리자(scalar)·ID 서버·분석 비활성, 푸시 알림에 본문 미포함. 예외: 3명 이상 그룹 통화용 외부 화상회의(meet.element.io)는 허용 |

점검 결과, 암호화가 지켜 주는 범위, 남은 위험, **운영 지침**은 [SECURITY.md](SECURITY.md) 에 정리했습니다.

## 디렉터리 구조

```
/opt/matrix
├── compose.yaml              서비스 정의 (이미지 버전 고정)
├── .env.example → .env       도메인 등 배포 설정 (git 제외)
├── .env.local                PC 에서 시험할 때 쓰는 .env 샘플 (*.localhost)
├── setup.sh                  설치/재구성 (멱등)
├── add-user.sh               계정 생성
├── backup.sh                 백업 (DB + 키/설정 + 미디어, 14일 보관)
├── verify.sh                 설치 상태·보안 설정 점검 (읽기 전용)
├── SECURITY.md               보안 점검 결과와 운영 지침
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

### 도메인 없이 PC 에서 시험해 보기 (`*.localhost`)
`.localhost` 로 끝나는 이름은 브라우저와 curl 이 DNS 없이 자기 PC(127.0.0.1)로 연결하고,
Caddy 는 이런 이름에 Let's Encrypt 대신 **자체 인증서**를 자동으로 발급합니다. 따라서 Caddyfile 을 고치지 않고
`.env` 만 바꿔서 띄울 수 있습니다. Ubuntu 등 리눅스(80/443 포트가 비어 있어야 함)에서 시험했습니다.
스크립트는 리눅스 전용이라 macOS 에서는 안내 메시지를 띄우고 바로 멈춥니다. Mac 에서는 아래
'macOS 에서 시험하기' 처럼 리눅스 머신 안에서 실행하세요.

```bash
sudo git clone https://github.com/parkjbdev/matrix.git /opt/matrix-test   # 실제 설치(/opt/matrix)와 다른 폴더
cd /opt/matrix-test && sudo cp .env.local .env     # 시험용 샘플을 그대로 사용
```

`.env.local` 의 핵심 값은 아래와 같습니다. DB 메모리는 PC 에 맞게 작게(256MB) 고정했고,
백업은 설치 폴더 아래 `backups/` 에 쌓입니다.

```ini
SERVER_NAME=matrix.localhost
MATRIX_HOST=matrix.localhost
ELEMENT_HOST=chat.localhost
ACME_EMAIL=admin@matrix.localhost      # 쓰이지 않지만 형식 검사를 통과해야 함
```

```bash
sudo PUBLIC_IP=127.0.0.1 ./setup.sh --yes     # DNS 경고에 자동 동의
sudo ./add-user.sh admin --admin --random-password
sudo ./verify.sh --local                      # 36개 항목
```

브라우저가 이 자체 인증서를 믿도록 등록해야 Element 가 서버에 접속합니다.

```bash
sudo cp data/caddy/data/caddy/pki/authorities/local/root.crt ~/caddy-local-root.crt
sudo chown "$USER" ~/caddy-local-root.crt
```

Chrome: 설정 → 개인정보 보호 및 보안 → 보안 → 인증서 관리 → 인증 기관 → 가져오기
(웹사이트 식별 신뢰에 체크). Firefox: 설정 → 개인 정보 및 보안 → 인증서 보기 → 인증 기관 → 가져오기.
그다음 `https://chat.localhost` 에 접속합니다.

주의:

- **시험용 데이터는 실제 서버로 옮길 수 없습니다.** SERVER_NAME 이 다르기 때문입니다. 실제 설치는 새 폴더에서 새로 하세요.
  같은 폴더에서 SERVER_NAME 만 바꾸면 `setup.sh` 가 중단합니다(의도된 동작).
- 휴대폰에서는 접속할 수 없습니다(`localhost` 는 각 기기 자신을 가리킴).
- 시험이 끝나면 `sudo docker compose down` 으로 멈춥니다. 그다음 `/opt/matrix-test` 폴더를 지우면 시험 데이터와 인증서가 사라집니다.
  브라우저에 등록한 인증서도 삭제하세요. 이 인증 기관의 개인키(같은 폴더의 `root.key`)를 얻은 사람은
  그 브라우저가 믿는 가짜 인증서를 아무 사이트 이름으로나 만들 수 있습니다.

#### macOS 에서 시험하기 (OrbStack 리눅스 머신)
[OrbStack](https://orbstack.dev) 으로 Ubuntu 머신을 하나 만들고 그 안에서 위 절차를 그대로 실행합니다.
Docker·이미지·DB·인증서가 모두 머신 안에만 생기므로 머신을 지우면 깨끗이 정리됩니다.
Apple Silicon(arm64) Mac 에서 시험했습니다. Mac 의 80/443 포트가 비어 있어야 합니다.

```bash
# Mac 터미널
orb create ubuntu:noble matrix-test
orb -m matrix-test -u root bash        # 머신 안의 root 셸
```

머신 안에서 '1. 사전 준비' 의 Docker 설치 명령을 실행한 뒤 이어서 진행합니다 (root 셸이므로 `sudo` 는 생략).

```bash
# 머신 안 (root)
git clone https://github.com/parkjbdev/matrix.git /opt/matrix-test
cd /opt/matrix-test && cp .env.local .env
PUBLIC_IP=127.0.0.1 ./setup.sh --yes
./add-user.sh admin --admin --random-password
./verify.sh --local
```

OrbStack 이 머신의 80/443 을 Mac 으로 넘겨 주므로 Mac 브라우저에서 바로 `https://chat.localhost` 로 접속합니다.
인증서는 Mac 터미널에서 아래처럼 꺼내 위 방법대로 브라우저에 등록합니다. Firefox 는 자체 인증서 저장소를 쓰므로
Mac 시스템 설정(키체인)을 건드리지 않아 시험용으로 알맞습니다.

```bash
orb -m matrix-test -u root cat /opt/matrix-test/data/caddy/data/caddy/pki/authorities/local/root.crt > ~/caddy-local-root.crt
```

주의:

- OrbStack 은 80/443 을 Mac 의 **모든 네트워크 주소**로 넘깁니다(8008 은 Mac 안 127.0.0.1 에만).
  같은 Wi-Fi 등 같은 네트워크의 기기가 접속할 수 있으니 쓰지 않을 때는 `orb stop matrix-test` 로 멈추세요.
- 정리: `orb delete matrix-test` 로 머신째 지웁니다. `~/caddy-local-root.crt` 와 브라우저에 등록한 인증서도 삭제하세요.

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
관리자 계정의 액세스 토큰이 필요합니다. Element 의 설정 → 도움 & 정보 → 고급 → 액세스 토큰에서 복사하거나,
서버에서 아래처럼 임시로 발급받아 쓰고 끝나면 로그아웃하세요. 토큰은 관리자 권한 그 자체이므로
파일·메신저·셸 기록에 남기지 마세요.

```bash
# 임시 토큰 발급 (비밀번호는 화면에 보이지 않게 입력)
TOKEN=$(python3 - <<'EOF'
import getpass, json, urllib.request
body = json.dumps({"type": "m.login.password",
                   "identifier": {"type": "m.id.user", "user": "admin"},
                   "password": getpass.getpass("admin 비밀번호: ")}).encode()
req = urllib.request.Request("http://127.0.0.1:8008/_matrix/client/v3/login", body,
                             {"Content-Type": "application/json"})
print(json.load(urllib.request.urlopen(req))["access_token"])
EOF
)
S=$(cat /opt/matrix/data/synapse/.server_name)
A=http://127.0.0.1:8008/_synapse/admin
api() { curl -sS -w '\n' -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "$@"; }

# 사용자 목록 (비활성 계정 포함)
api "$A/v2/users?limit=100&deactivated=true"
# 특정 사용자의 로그인 기기 / 최근 접속 IP
api "$A/v2/users/@hong.gildong:$S/devices"
api "$A/v1/whois/@hong.gildong:$S"
# 비밀번호 초기화 + 모든 기기 로그아웃 (기기 분실, 계정 도용 의심)
NEWPW=$(openssl rand -base64 18)
api -X POST "$A/v1/reset_password/@hong.gildong:$S" \
  -d "{\"new_password\":\"$NEWPW\",\"logout_devices\":true}" && echo "임시 비밀번호: $NEWPW"
# 퇴사자 계정 비활성화 (즉시 모든 기기 로그아웃, 같은 아이디 재사용 불가)
api -X POST "$A/v1/deactivate/@hong.gildong:$S" -d '{"erase":false}'

# 끝나면 임시 토큰 폐기
api -X POST http://127.0.0.1:8008/_matrix/client/v3/logout; unset TOKEN NEWPW
```
API 문서: https://element-hq.github.io/synapse/latest/usage/administration/admin_api/

---

## 4. 설정 변경

| 바꿀 것 | 수정할 곳 | 적용 |
|---|---|---|
| 도메인 외 값(업로드 크기 등) | `.env` | `sudo ./setup.sh` |
| Synapse 옵션 | `templates/homeserver.yaml` | `sudo ./setup.sh` (synapse 만 재시작) |
| Element 옵션 | `templates/element-config.json` | `sudo ./setup.sh` (element 만 재시작) |
| 프록시/헤더 | `caddy/Caddyfile` | `sudo ./setup.sh` (무중단 reload) 후 `sudo ./verify.sh` 로 차단 규칙 확인 |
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

컨테이너 로그는 Docker `local` 드라이버로 서비스당 20MB×5개까지만 보관됩니다 (접속 기록이 남는 Synapse 는 20MB×25개).
컨테이너를 새로 만들면(업그레이드, `compose.yaml` 변경) 그 컨테이너의 이전 로그는 사라집니다.
PostgreSQL 의 느린 쿼리 로그는 꺼 두었습니다 (쿼리 값이 로그에 그대로 남아 토큰·메시지 내용이 섞일 수 있음).
성능 문제를 추적할 때만 잠시 켜세요:

```bash
sudo docker compose exec -T postgres psql -U synapse -c "ALTER SYSTEM SET log_min_duration_statement = 2000" -c "SELECT pg_reload_conf()"
sudo docker compose logs -f postgres     # 2초 이상 걸린 쿼리가 보임
sudo docker compose exec -T postgres psql -U synapse -c "ALTER SYSTEM RESET log_min_duration_statement" -c "SELECT pg_reload_conf()"
```

서버 재부팅 시 컨테이너는 자동 시작됩니다 (`restart: unless-stopped`, Docker 서비스가 enable 상태여야 함).

| 증상 | 확인 |
|---|---|
| `docker compose ps` 의 synapse 에 `8448/tcp` 가 보임 | 이미지의 EXPOSE 표기일 뿐 게시된 포트가 아닙니다 (`->` 호스트 매핑 없음). `sudo ./verify.sh` 의 '포트' 항목으로 확인 |
| HTTPS 인증서 발급 실패 | DNS A 레코드, 외부에서 80/443 접근 가능 여부(포트포워딩/보안그룹), `docker compose logs caddy`. 반복 실패 시 Let's Encrypt 발급 한도에 걸릴 수 있으니 원인을 고친 뒤 재시도 |
| `verify.sh` 의 HTTPS 항목만 실패 | 공유기가 헤어핀 NAT 를 지원하지 않으면 서버 자신이 공인 IP 로 접속 못 함 → `sudo ./verify.sh --local` |
| Element 에 "서비스 워커를 로드하지 못했습니다" | 브라우저가 신뢰하는 인증서(Let's Encrypt)로 접속 중인지 확인. 사설/자체서명 인증서에서는 미디어 로드가 실패함 |
| 로그인 시 `M_LIMIT_EXCEEDED` (너무 많은 요청) | 같은 IP 에서 로그인이 몰린 경우. `templates/homeserver.yaml` 의 `rc_login.address` 를 올리고 `sudo ./setup.sh` (사무실 NAT 공유 IP 를 고려해 이미 기본값보다 완화됨). 비밀번호를 연속 3번 틀린 계정은 계정별 제한에 걸리며 몇 초 뒤 풀림. 틀린 적이 없는데 반복되면 누군가 그 계정에 비밀번호를 대입하는 중일 수 있음 → [SECURITY.md](SECURITY.md) 의 '로그 점검' |
| 동료 검색에서 "영희" 로는 "이영희" 가 안 나옴 | 사용자 검색(PostgreSQL 전문 검색)은 **단어 앞부분 일치**만 됩니다. 성으로 시작하는 이름("이영", "이영희")이나 아이디("lee")로 검색하도록 안내. 표시 이름을 "이영희 (개발팀)" 처럼 지으면 부서명도 별도 단어가 되어 "개발" 로 부서원 검색 가능 |
| element 컨테이너가 재시작 반복 | `docker compose logs element`. nginx IPv6 문제는 compose.yaml 에서 이미 회피됨 |
| 3명 이상 방에서 통화 화면(Jitsi)이 안 뜸 | 브라우저가 예전 페이지를 기억하고 있을 수 있습니다. 강력 새로고침(Ctrl+Shift+R) 후 다시 시도. 회사 방화벽·프록시가 `meet.element.io` 를 막는지도 확인 |
| 방을 만들 때 암호화를 끌 수 없음 | 의도된 동작. `templates/homeserver.yaml` 의 `encryption_enabled_by_default_for_room_type: invite` 가 비공개 방 암호화를 강제합니다. 사용자 선택에 맡기려면 `off` 로 바꾸고 `sudo ./setup.sh` (이미 만든 방은 그대로) |
| 암호화된 방에서 검색이 안 됨 | 서버가 내용을 볼 수 없어 서버 검색이 불가능합니다. 웹 브라우저판은 암호화방 검색을 지원하지 않으며, Element 데스크톱 앱은 PC 안에 색인을 만들어 검색합니다 |
| 브라우저 콘솔에 `Content Security Policy` 오류 | 웹 메신저가 이 서버 밖으로 접속하려다 막힌 것입니다. 직접 붙인 외부 서비스(자체 Jitsi 등)라면 `caddy/Caddyfile` 의 `Content-Security-Policy` 에 그 호스트를 추가 |
| 로그인 후 "복구 키" 안내 | 정상. 종단간 암호화(E2EE) 대화 복구용. **모든 기기와 복구 키를 잃으면 이전 암호화 대화는 관리자도 복구 불가** → 사용자에게 복구 키 보관을 안내 |

### 이 구성의 범위 밖 (필요 시 별도 구축)
- **음성/영상 통화**: 1:1 통화는 기기끼리 직접 연결하므로 TURN 서버(coturn) 없이는 서로 다른 네트워크 사이에서 실패할 수 있습니다.
  그룹 통화(3명 이상)는 외부 화상회의 서버(meet.element.io, Element 사 운영)를 씁니다. 음성·영상이 회사 밖 서버를 거칩니다.
  자체 Jitsi 로 바꾸려면 `templates/element-config.json` 의 `jitsi.preferred_domain` 과 `caddy/Caddyfile` CSP 의
  `https://meet.element.io` 두 곳을 같은 주소로 바꾸세요. 끄는 방법은 [SECURITY.md](SECURITY.md) 의 '설정을 바꿀 때 지킬 것'.
  휴대폰 앱(Element X)의 통화는 별도의 통화 서버(LiveKit)가 있어야 합니다.
  데스크톱·모바일 앱은 서버 설정으로 막을 수 없습니다 → [SECURITY.md](SECURITY.md) 의 '남은 위험'.
- **이메일**(비밀번호 재설정 메일, 알림 메일), **SSO/LDAP 로그인**, Matrix Authentication Service(Element X 의 OIDC 로그인).
- **링크 미리보기**: 기본 꺼짐(`url_preview_enabled: false`). 켤 경우 SSRF 방지용 IP 차단 목록을 함께 설정하세요.
