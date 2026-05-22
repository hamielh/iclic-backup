#!/usr/bin/env bash
#
# backup-uploads.sh — Backup das imagens (uploads/) para o Cloudflare R2.
#
# Auto-suficiente: nao precisa instalar nem configurar nada a mao.
#   - se o rclone nao estiver instalado, ele e baixado automaticamente;
#   - o acesso ao R2 e montado a partir de variaveis de ambiente —
#     nenhum 'rclone config' ou arquivo de config necessario.
#
# Variaveis de ambiente (ver scripts/backup.env.example):
#   UPLOADS_DIR    pasta uploads no host (o bind volume de producao)
#   R2_ACCOUNT_ID  Account ID do Cloudflare
#   R2_BUCKET      nome do bucket R2
#   R2_TOKEN_ID    ID do token de API do R2
#   R2_TOKEN       valor do token (cfat_...)
#
# Uso:
#   set -a; . scripts/backup.env; set +a
#   ./scripts/backup-uploads.sh
#
# Cron (todo dia as 3h):
#   0 3 * * * set -a; . /caminho/scripts/backup.env; set +a; /caminho/scripts/backup-uploads.sh >> /var/log/backup-uploads.log 2>&1
#
set -euo pipefail

ts() { date -Iseconds; }
die() { echo "[$(ts)] ERRO: $*" >&2; exit 1; }

# --- validar variaveis de ambiente ---
: "${UPLOADS_DIR:?defina UPLOADS_DIR (ver scripts/backup.env.example)}"
: "${R2_ACCOUNT_ID:?defina R2_ACCOUNT_ID}"
: "${R2_BUCKET:?defina R2_BUCKET}"
: "${R2_TOKEN_ID:?defina R2_TOKEN_ID}"
: "${R2_TOKEN:?defina R2_TOKEN}"

[ -d "$UPLOADS_DIR" ] || die "pasta de uploads nao existe: $UPLOADS_DIR"

# --- garantir o rclone (baixa o binario estatico se nao houver) ---
ensure_rclone() {
  if command -v rclone >/dev/null 2>&1; then
    command -v rclone
    return
  fi
  local cache="${HOME:-/tmp}/.cache/rclone-bin"
  if [ -x "$cache/rclone" ]; then
    echo "$cache/rclone"
    return
  fi
  echo "[$(ts)] rclone nao encontrado — baixando..." >&2
  local arch
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "arquitetura nao suportada: $(uname -m)" ;;
  esac
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL "https://downloads.rclone.org/rclone-current-linux-${arch}.zip" -o "$tmp/r.zip" \
    || die "falha ao baixar o rclone"
  if command -v unzip >/dev/null 2>&1; then
    unzip -q "$tmp/r.zip" -d "$tmp"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c "import zipfile;zipfile.ZipFile('$tmp/r.zip').extractall('$tmp')"
  else
    die "preciso de 'unzip' ou 'python3' para extrair o rclone"
  fi
  mkdir -p "$cache"
  cp "$tmp"/rclone-*-linux-${arch}/rclone "$cache/rclone"
  chmod +x "$cache/rclone"
  rm -rf "$tmp"
  echo "$cache/rclone"
}

RCLONE="$(ensure_rclone)"

# --- configurar o remote 'r2' inteiramente por env (sem rclone.conf) ---
# rclone le qualquer config via RCLONE_CONFIG_<REMOTE>_<CHAVE>.
# Credenciais S3 do R2 sao derivadas do token:
#   Access Key ID = ID do token ; Secret Access Key = SHA-256 do token.
export RCLONE_CONFIG_R2_TYPE=s3
export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_TOKEN_ID"
export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$(printf %s "$R2_TOKEN" | sha256sum | cut -d' ' -f1)"
export RCLONE_CONFIG_R2_ENDPOINT="https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
# token e restrito a um bucket — nao pode criar/checar bucket
export RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true

# --- backup ---
# 'copy' (nao 'sync'): nunca apaga arquivos no destino. Os arquivos tem
# nome unico (uuid) e nunca sao sobrescritos, entao o backup so cresce.
echo "[$(ts)] iniciando backup: $UPLOADS_DIR -> r2:$R2_BUCKET"
"$RCLONE" copy "$UPLOADS_DIR" "r2:${R2_BUCKET}" \
  --transfers 8 \
  --checkers 16 \
  --fast-list \
  --log-level INFO
echo "[$(ts)] backup concluido com sucesso"
