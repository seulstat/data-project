#!/usr/bin/env bash

# ==================================================================
# SKALA 개발환경 - PostgreSQL 단독 설치 스크립트 (Apple Silicon / macOS)
#
# skala-config-setup.sh 에서 PostgreSQL 관련 부분만 분리했습니다.
# - 에러가 나도 중단하지 않고 끝까지 진행한다(-e 미사용).
# - 여러 번 실행해도 안전(idempotent): 이미 설치/설정된 항목은 건너뛴다.
#
# 실행 방법:
#   chmod +x skala-postgresql-setup.sh
#   ./skala-postgresql-setup.sh
# ==================================================================

set -uo pipefail

ZSHRC="$HOME/.zshrc"

# --------------------------------------------------
# 실패 추적
# --------------------------------------------------
FAILED_ITEMS=()

record_fail() {
  FAILED_ITEMS+=("$1")
}

# 임의 명령 실행: 실패해도 중단하지 않고 기록 후 계속
# 사용법: try "표시이름" 명령 [인자...]
try() {
  local label="$1"; shift
  if "$@"; then
    return 0
  else
    echo "❌ 실패: $label (건너뛰고 계속)"
    record_fail "$label"
    return 0
  fi
}

# --------------------------------------------------
# 공통 헬퍼: .zshrc 에 한 번만 추가(중복 방지)
# --------------------------------------------------
append_block_once() {
  local file="$1"
  local marker="$2"
  local content="$3"
  local marker_line="# === SKALA: $marker ==="

  if [[ -f "$file" ]] && grep -qF "$marker_line" "$file" 2>/dev/null; then
    return 0
  fi
  {
    echo ""
    echo "$marker_line"
    echo "$content"
  } >> "$file"
}

# Homebrew formula 설치 (이미 있으면 skip)
brew_install_formula() {
  local pkg
  for pkg in "$@"; do
    if brew list --formula "$pkg" >/dev/null 2>&1; then
      echo "⏭️  이미 설치됨(skip): $pkg"
    else
      echo "⬇️  설치: $pkg"
      if brew install "$pkg"; then
        echo "✅ 설치 완료: $pkg"
      else
        echo "❌ 설치 실패: $pkg (건너뛰고 계속)"
        record_fail "formula: $pkg"
      fi
    fi
  done
}

echo "=================================================="
echo " SKALA PostgreSQL 단독 설치"
echo "=================================================="

# --------------------------------------------------
# 사전 확인: Homebrew 존재 여부
# --------------------------------------------------
if ! command -v brew >/dev/null 2>&1; then
  echo "❌ Homebrew가 설치되어 있지 않습니다."
  echo "   먼저 Homebrew를 설치한 뒤 이 스크립트를 다시 실행해 주세요."
  echo "   설치 안내: https://brew.sh"
  exit 1
fi

# --------------------------------------------------
# PostgreSQL 설치 및 서비스 시작
# --------------------------------------------------
echo ""
echo "[1/1] PostgreSQL 설치 및 서비스 시작"

brew_install_formula postgresql@17

PG_PREFIX="$(brew --prefix postgresql@17 2>/dev/null || true)"

if [[ -n "$PG_PREFIX" ]]; then
  append_block_once "$ZSHRC" "postgresql17" \
"export PATH=\"$PG_PREFIX/bin:\$PATH\""
  export PATH="$PG_PREFIX/bin:$PATH"
  echo "✅ PATH 설정 완료: $PG_PREFIX/bin"
else
  echo "⚠️  postgresql@17 경로를 찾지 못했습니다. 설치 로그를 확인하세요."
  record_fail "postgresql@17 경로"
fi

# 이미 started 상태면 재시작하지 않음
if brew services list | grep -E '^postgresql@17[[:space:]]+started' >/dev/null 2>&1; then
  echo "⏭️  PostgreSQL 서비스가 이미 실행 중입니다(skip)."
else
  try "PostgreSQL 서비스 시작" brew services start postgresql@17
fi

DB_USER="$(whoami)"

if createdb "$DB_USER" >/dev/null 2>&1; then
  echo "✅ 기본 DB 생성 완료: $DB_USER"
else
  echo "ℹ️  기본 DB가 이미 있거나 생성이 필요하지 않습니다: $DB_USER"
fi

# --------------------------------------------------
# 애플리케이션용 DB 계정 생성 (사용자 입력: 계정명 + 비밀번호)
# --------------------------------------------------
echo ""
echo "=================================================="
echo " 애플리케이션용 PostgreSQL 계정 생성"
echo "=================================================="
echo "이 계정은 앱/서비스에서 DB 접속용으로 사용할 계정입니다."
echo "건너뛰려면 계정명 입력 없이 Enter를 누르세요."
echo ""

read -r -p "생성할 DB 계정명 (Enter=건너뛰기): " APP_DB_USER

if [[ -z "$APP_DB_USER" ]]; then
  echo "⏭️  DB 계정 생성을 건너뜁니다."
else
  # 비밀번호 입력 (화면에 표시되지 않음), 확인을 위해 2회 입력받아 일치 여부 검증
  while true; do
    read -r -s -p "  '$APP_DB_USER' 계정의 비밀번호 입력: " APP_DB_PASSWORD
    echo ""
    read -r -s -p "  비밀번호 확인(재입력): " APP_DB_PASSWORD_CONFIRM
    echo ""

    if [[ -z "$APP_DB_PASSWORD" ]]; then
      echo "  ⚠️  비밀번호는 비워둘 수 없습니다. 다시 입력해 주세요."
      continue
    fi

    if [[ "$APP_DB_PASSWORD" != "$APP_DB_PASSWORD_CONFIRM" ]]; then
      echo "  ⚠️  두 비밀번호가 일치하지 않습니다. 다시 입력해 주세요."
      continue
    fi

    break
  done

  # 이미 존재하는 role인지 확인 (idempotent)
  ROLE_EXISTS="$(psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='${APP_DB_USER}'" 2>/dev/null || true)"

  if [[ "$ROLE_EXISTS" == "1" ]]; then
    echo "⏭️  '$APP_DB_USER' 계정이 이미 존재합니다. 비밀번호만 갱신합니다."
    # SQL 인젝션/특수문자 문제를 피하기 위해 psql 변수 바인딩(-v) 사용
    if psql -v ON_ERROR_STOP=1 -v pw="$APP_DB_PASSWORD" \
      -c "ALTER ROLE \"$APP_DB_USER\" WITH LOGIN PASSWORD :'pw';" >/dev/null 2>&1; then
      echo "✅ '$APP_DB_USER' 비밀번호 갱신 완료"
    else
      echo "❌ '$APP_DB_USER' 비밀번호 갱신 실패"
      record_fail "DB 계정 비밀번호 갱신: $APP_DB_USER"
    fi
  else
    if psql -v ON_ERROR_STOP=1 -v pw="$APP_DB_PASSWORD" \
      -c "CREATE ROLE \"$APP_DB_USER\" WITH LOGIN PASSWORD :'pw';" >/dev/null 2>&1; then
      echo "✅ '$APP_DB_USER' 계정 생성 완료"
    else
      echo "❌ '$APP_DB_USER' 계정 생성 실패"
      record_fail "DB 계정 생성: $APP_DB_USER"
    fi
  fi

  # 계정명과 동일한 이름의 DB를 만들고 소유자로 지정할지 물어봄
  read -r -p "  '$APP_DB_USER' 소유의 동일한 이름 DB도 생성할까요? (y/N): " CREATE_APP_DB
  if [[ "$CREATE_APP_DB" =~ ^[Yy]$ ]]; then
    if createdb -O "$APP_DB_USER" "$APP_DB_USER" >/dev/null 2>&1; then
      echo "✅ DB 생성 완료 (소유자: $APP_DB_USER): $APP_DB_USER"
    else
      echo "ℹ️  DB가 이미 있거나 생성할 수 없습니다: $APP_DB_USER"
    fi
  fi

  # 비밀번호 변수는 더 이상 필요 없으므로 즉시 비움
  APP_DB_PASSWORD=""
  APP_DB_PASSWORD_CONFIRM=""

  echo ""
  echo "ℹ️  접속 예시:"
  echo "   psql -U $APP_DB_USER -d $APP_DB_USER -h localhost -W"
fi

# --------------------------------------------------
# 설치 결과 확인
# --------------------------------------------------
echo ""
echo "=================================================="
echo " 설치 결과 확인"
echo "=================================================="

echo ""
echo "[PostgreSQL]"
psql --version || true
brew services list | grep postgresql || true

# --------------------------------------------------
# 종합 결과
# --------------------------------------------------
echo ""
echo "=================================================="
echo " 종합 결과"
echo "=================================================="
if [[ ${#FAILED_ITEMS[@]} -eq 0 ]]; then
  echo "🎉 모든 항목이 정상 처리되었습니다. 실패 없음."
else
  echo "⚠️  아래 ${#FAILED_ITEMS[@]}개 항목에서 문제가 발생했습니다:"
  for item in "${FAILED_ITEMS[@]}"; do
    echo "   ❌ $item"
  done
  echo ""
  echo "👉 조치: 네트워크 상태를 확인한 뒤 스크립트를 다시 실행하세요."
fi
echo "=================================================="

echo ""
echo "=================================================="
echo " 설치 완료 — 마무리 안내"
echo "=================================================="
echo "1) 터미널을 완전히 종료 후 다시 열거나 아래 명령을 실행하세요."
echo "   source ~/.zshrc"
echo ""
echo "2) PostgreSQL 서비스 관리 명령"
echo "   brew services start postgresql@17   # 시작"
echo "   brew services stop postgresql@17    # 중지"
echo "   brew services restart postgresql@17 # 재시작"
echo "=================================================="

if [[ ${#FAILED_ITEMS[@]} -gt 0 ]]; then
  exit 1
fi
