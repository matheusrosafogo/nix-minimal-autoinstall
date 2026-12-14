#!/usr/bin/env bash
#
# install-nixos-minimal.sh
# Instalação automática do NixOS (perfil minimal) em /dev/vda (VirtIO).
# Execute a partir da ISO NixOS Minimal, como root.
#
set -Eeuo pipefail

# ----------------------------- Configurações ---------------------------------
DISK="${DISK:-/dev/vda}"
TARGET_HOSTNAME="${TARGET_HOSTNAME:-nixos-vm}"
TIMEZONE="${TIMEZONE:-UTC}"
LOCALE="${LOCALE:-en_US.UTF-8}"
ROOT_PASSWORD="${ROOT_PASSWORD:-nixos}"
ENABLE_SSH="${ENABLE_SSH:-1}"
SSH_ROOT_LOGIN="${SSH_ROOT_LOGIN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
REBOOT="${REBOOT:-0}"
FORCE="${FORCE:-0}"

# ----------------------------- Utilidades ------------------------------------
log()  { printf '\n\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33mAVISO:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERRO:\033[0m %s\n' "$*" >&2; exit 1; }

SCRIPT_MOUNTED_MNT=0

cleanup() {
  local rc=$?
  if (( rc != 0 )) && [[ "${SCRIPT_MOUNTED_MNT:-0}" == "1" ]]; then
    umount -R /mnt 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'rc=$?; printf "\n\033[1;31mERRO (código %s) na linha %s: %s\033[0m\n" "$rc" "$LINENO" "$BASH_COMMAND" >&2; exit "$rc"' ERR

usage() {
  cat <<'EOF'
Uso: sudo bash install-nixos-minimal.sh [--yes] [--reboot] [--force]

  -y, --yes     Não pede confirmação (modo não interativo)
      --reboot  Reinicia a VM ao final da instalação
      --force   Desmonta/desativa partições e swap do disco antes de apagar
  -h, --help    Mostra esta ajuda

Variáveis de ambiente:
  DISK=/dev/vda               Disco de destino (padrão: /dev/vda)
  TARGET_HOSTNAME=nixos-vm    Hostname da máquina
  TIMEZONE=UTC                Fuso horário (ex.: America/Sao_Paulo)
  LOCALE=en_US.UTF-8          Locale padrão (ex.: pt_BR.UTF-8)
  ROOT_PASSWORD=nixos         Senha inicial de root e do usuário nixos
  ENABLE_SSH=1                Habilita OpenSSH (1/0)
  SSH_ROOT_LOGIN=0            Permite login root via SSH com senha (1/0)
  ASSUME_YES=1                Equivale a --yes
  REBOOT=1                    Equivale a --reboot
  FORCE=1                     Equivale a --force

Exemplo:
  sudo ROOT_PASSWORD='senhaForte' TIMEZONE=America/Sao_Paulo \
       LOCALE=pt_BR.UTF-8 bash install-nixos-minimal.sh --yes --reboot
EOF
}

while (($# > 0)); do
  case "$1" in
    -y|--yes)   ASSUME_YES=1 ;;
    --reboot)   REBOOT=1 ;;
    --force)    FORCE=1 ;;
    -h|--help)  usage; exit 0 ;;
    *)          die "Argumento desconhecido: $1 (use --help)" ;;
  esac
  shift
done

# ----------------------------- Validações ------------------------------------
[[ ${EUID} -eq 0 ]] || die "Execute como root (ex.: sudo bash $0 --yes)."

for cmd in parted partprobe wipefs mkfs.fat mkfs.ext4 mount umount mountpoint \
           lsblk readlink udevadm nixos-generate-config nixos-install nixos-enter; do
  command -v "$cmd" >/dev/null 2>&1 || die "Comando não encontrado: $cmd. Use a ISO NixOS Minimal."
done

[[ -n "$ROOT_PASSWORD" ]] || die "ROOT_PASSWORD não pode ser vazio."
[[ "$ROOT_PASSWORD" != *$'\n'* ]] || die "ROOT_PASSWORD não pode conter quebra de linha."
[[ "$ENABLE_SSH" =~ ^[01]$ ]] || die "ENABLE_SSH deve ser 0 ou 1."
[[ "$SSH_ROOT_LOGIN" =~ ^[01]$ ]] || die "SSH_ROOT_LOGIN deve ser 0 ou 1."
[[ "$ASSUME_YES" =~ ^[01]$ ]] || die "ASSUME_YES deve ser 0 ou 1."
[[ "$REBOOT" =~ ^[01]$ ]] || die "REBOOT deve ser 0 ou 1."
[[ "$FORCE" =~ ^[01]$ ]] || die "FORCE deve ser 0 ou 1."
[[ "$TARGET_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die "TARGET_HOSTNAME inválido: $TARGET_HOSTNAME"
[[ "$TIMEZONE" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ ]] || die "TIMEZONE inválido: $TIMEZONE"
[[ "$LOCALE" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "LOCALE inválido: $LOCALE"

[[ -b "$DISK" ]] || die "$DISK não é um dispositivo de bloco. Verifique se a VM usa disco VirtIO."
DISK="$(readlink -f "$DISK")"
[[ -b "$DISK" ]] || die "Não foi possível resolver o dispositivo de bloco: $DISK"

if [[ -d /sys/firmware/efi ]]; then
  BOOT_MODE="uefi"
else
  BOOT_MODE="bios"
fi

log "Disco de destino: $DISK (modo de boot: $BOOT_MODE)"
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL "$DISK" || true

# Desmonta partições do disco se solicitado com --force
mapfile -t mounted_mountpoints < <(lsblk -nrpo MOUNTPOINT "$DISK" | awk 'NF {print $0}' | sort -r)
if ((${#mounted_mountpoints[@]} > 0)); then
  if [[ "$FORCE" != "1" ]]; then
    printf 'Partições montadas:\n' >&2
    lsblk -nrpo NAME,MOUNTPOINT "$DISK" | awk 'NF >= 2 {print "  " $1 " -> " $2}' >&2
    die "$DISK possui partições montadas. Desmonte-as ou use --force."
  fi
  for mp in "${mounted_mountpoints[@]}"; do
    warn "Desmontando $mp..."
    umount "$mp" || die "Não foi possível desmontar $mp."
  done
fi

# Desativa swap do disco se solicitado com --force
mapfile -t swap_devs < <(lsblk -nrpo NAME,FSTYPE "$DISK" | awk '$2 == "swap" {print $1}')
if ((${#swap_devs[@]} > 0)); then
  if [[ "$FORCE" != "1" ]]; then
    die "Há swap ativo em ${swap_devs[*]}. Desative com swapoff ou use --force."
  fi
  for dev in "${swap_devs[@]}"; do
    warn "Desativando swap em $dev..."
    swapoff "$dev" || die "Não foi possível desativar swap em $dev."
  done
fi

if mountpoint -q /mnt; then
  if [[ "$FORCE" == "1" ]]; then
    warn "/mnt está montado; desmontando (--force)..."
    umount -R /mnt || die "Não foi possível desmontar /mnt."
  else
    die "/mnt já está montado. Desmonte com 'umount -R /mnt' ou use --force."
  fi
fi

if [[ "$ASSUME_YES" != "1" ]]; then
  if [[ ! -t 0 ]]; then
    die "Modo não interativo: execute com --yes para confirmar a destruição de $DISK."
  fi
  printf '\n\033[1;31mATENÇÃO: TODOS OS DADOS EM %s SERÃO APAGADOS!\033[0m\n\n' "$DISK"
  read -r -p "Digite SIM (em maiúsculas) para continuar: " answer
  [[ "$answer" == "SIM" ]] || die "Instalação cancelada."
fi

# ----------------------------- Particionamento -------------------------------
log "Limpando assinaturas e criando tabela GPT em $DISK"
wipefs -af "$DISK" >/dev/null

parted -s "$DISK" mklabel gpt
if [[ "$BOOT_MODE" == "uefi" ]]; then
  parted -s -a optimal "$DISK" mkpart primary fat32 1MiB 513MiB
  parted -s "$DISK" set 1 esp on
  parted -s -a optimal "$DISK" mkpart primary ext4 513MiB 100%
else
  parted -s -a optimal "$DISK" mkpart primary 1MiB 2MiB
  parted -s "$DISK" set 1 bios_grub on
  parted -s -a optimal "$DISK" mkpart primary ext4 2MiB 514MiB
  parted -s -a optimal "$DISK" mkpart primary ext4 514MiB 100%
fi

partprobe "$DISK" 2>/dev/null || true
udevadm settle 2>/dev/null || true

part_path() {
  local disk="$1" num="$2"
  if [[ "$disk" =~ [0-9]$ ]]; then
    printf '%sp%s\n' "$disk" "$num"
  else
    printf '%s%s\n' "$disk" "$num"
  fi
}

wait_for_part() {
  local dev="$1" i
  for i in {1..80}; do
    [[ -b "$dev" ]] && return 0
    sleep 0.25
  done
  return 1
}

if [[ "$BOOT_MODE" == "uefi" ]]; then
  P_BOOT="$(part_path "$DISK" 1)"
  P_ROOT="$(part_path "$DISK" 2)"
  wait_for_part "$P_BOOT" && wait_for_part "$P_ROOT" || die "As partições não apareceram em $DISK."
  wipefs -af "$P_BOOT" >/dev/null 2>&1 || true
  wipefs -af "$P_ROOT" >/dev/null 2>&1 || true
  log "Formatando ESP ($P_BOOT) como FAT32 e raiz ($P_ROOT) como ext4"
  mkfs.fat -F 32 -n BOOT "$P_BOOT"
  mkfs.ext4 -F -L nixos "$P_ROOT"
else
  P_BIOS="$(part_path "$DISK" 1)"
  P_BOOT="$(part_path "$DISK" 2)"
  P_ROOT="$(part_path "$DISK" 3)"
  wait_for_part "$P_BIOS" && wait_for_part "$P_BOOT" && wait_for_part "$P_ROOT" \
    || die "As partições não apareceram em $DISK."
  wipefs -af "$P_BOOT" >/dev/null 2>&1 || true
  wipefs -af "$P_ROOT" >/dev/null 2>&1 || true
  log "Formatando /boot ($P_BOOT) e raiz ($P_ROOT) como ext4"
  if ! mkfs.ext4 -F -L boot -O ^metadata_csum_seed,^orphan_file "$P_BOOT"; then
    warn "Não foi possível desativar recursos extras do ext4 em /boot; usando opções padrão."
    mkfs.ext4 -F -L boot "$P_BOOT"
  fi
  mkfs.ext4 -F -L nixos "$P_ROOT"
fi

# O libmount desta versão consulta o banco do udev para descobrir o tipo de
# filesystem. Como as partições acabaram de ser formatadas, precisamos forçar
# o udev a reprocessá-las; caso contrário ele ainda não terá UUID/TYPE e o
# `mount` sem `-t` tentará outros filesystems (inclusive vfat).
log "Reprocessando as novas partições no udev"
for dev in "$P_ROOT" "$P_BOOT"; do
  udevadm trigger --action=change --sysname-match="$(basename "$dev")" 2>/dev/null || true
done
udevadm settle 2>/dev/null || true

# ----------------------------- Montagem --------------------------------------
log "Montando sistemas de arquivos em /mnt"
mkdir -p /mnt
mount -t ext4 "$P_ROOT" /mnt
SCRIPT_MOUNTED_MNT=1
mkdir -p /mnt/boot
if [[ "$BOOT_MODE" == "uefi" ]]; then
  mount -t vfat "$P_BOOT" /mnt/boot
else
  mount -t ext4 "$P_BOOT" /mnt/boot
fi

# ----------------------------- Configuração NixOS ----------------------------
log "Gerando hardware-configuration.nix"
nixos-generate-config --root /mnt

[[ -f /mnt/etc/nixos/hardware-configuration.nix ]] || die "hardware-configuration.nix não foi gerado."

STATE_VERSION=""
if [[ -f /mnt/etc/nixos/configuration.nix ]]; then
  STATE_VERSION="$(sed -nE 's/.*system\.stateVersion[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' /mnt/etc/nixos/configuration.nix | head -n1 || true)"
fi
if [[ ! "$STATE_VERSION" =~ ^[0-9]{2}\.[0-9]{2}$ ]]; then
  if command -v nixos-version >/dev/null 2>&1; then
    STATE_VERSION="$(nixos-version 2>/dev/null | grep -oE '^[0-9]{2}\.[0-9]{2}' || true)"
  fi
fi
if [[ ! "$STATE_VERSION" =~ ^[0-9]{2}\.[0-9]{2}$ ]]; then
  if command -v nix-instantiate >/dev/null 2>&1; then
    STATE_VERSION="$(nix-instantiate --eval --strict -E 'with import <nixpkgs> {}; lib.trivial.release' 2>/dev/null | tr -d '"' | grep -oE '^[0-9]{2}\.[0-9]{2}' || true)"
  fi
fi
if [[ ! "$STATE_VERSION" =~ ^[0-9]{2}\.[0-9]{2}$ ]]; then
  die "Não foi possível determinar system.stateVersion a partir da ISO."
fi
log "Versão de estado detectada: system.stateVersion = \"$STATE_VERSION\""

if [[ "$BOOT_MODE" == "uefi" ]]; then
  BOOTLOADER_CONF="$(cat <<'NIX'
  # UEFI: systemd-boot na ESP montada em /boot
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
NIX
)"
else
  BOOTLOADER_CONF="$(cat <<NIX
  # BIOS legado: GRUB instalado no MBR com partição bios_grub
  boot.loader.grub.enable = true;
  boot.loader.grub.device = "${DISK}";
NIX
)"
fi

SSH_CONF=""
if [[ "$ENABLE_SSH" == "1" ]]; then
  PERMIT_ROOT="no"
  if [[ "$SSH_ROOT_LOGIN" == "1" ]]; then
    PERMIT_ROOT="yes"
  fi
  SSH_CONF="$(cat <<NIX
  # Acesso remoto via SSH
  services.openssh = {
    enable = true;
    openFirewall = true;
    settings = {
      PasswordAuthentication = true;
      PermitRootLogin = "${PERMIT_ROOT}";
    };
  };
NIX
)"
fi

log "Escrevendo /mnt/etc/nixos/configuration.nix"
cat > /mnt/etc/nixos/configuration.nix <<EOF
# Gerado automaticamente por install-nixos-minimal.sh
{ config, pkgs, lib, ... }:

{
  imports = [ ./hardware-configuration.nix ];

${BOOTLOADER_CONF}

  networking.hostName = "${TARGET_HOSTNAME}";
  networking.useDHCP = true;

  time.timeZone = "${TIMEZONE}";
  i18n.defaultLocale = "${LOCALE}";

  # As senhas são definidas após o nixos-install, via chpasswd.
  users.mutableUsers = true;
  users.users.nixos = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
  };

${SSH_CONF}

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  system.stateVersion = "${STATE_VERSION}";
}
EOF

# ----------------------------- Instalação ------------------------------------
if command -v ip >/dev/null 2>&1 && ! ip route show default 2>/dev/null | grep -q .; then
  log "Sem rota padrão; tentando iniciar a rede..."
  if command -v systemctl >/dev/null 2>&1; then
    systemctl start NetworkManager 2>/dev/null || true
  fi
  for _ in {1..30}; do
    if ip route show default 2>/dev/null | grep -q .; then
      break
    fi
    sleep 1
  done
  if ! ip route show default 2>/dev/null | grep -q .; then
    warn "Nenhuma rota padrão detectada. O nixos-install pode falhar se precisar baixar pacotes."
  fi
fi

log "Executando nixos-install (pode demorar vários minutos)..."
nixos-install --root /mnt --no-root-password

log "Definindo senhas de root e do usuário nixos"
printf 'root:%s\nnixos:%s\n' "$ROOT_PASSWORD" "$ROOT_PASSWORD" \
  | nixos-enter --root /mnt --command "chpasswd"

log "Sincronizando discos e desmontando /mnt"
sync
if umount -R /mnt; then
  SCRIPT_MOUNTED_MNT=0
else
  warn "Não foi possível desmontar /mnt; verifique antes de reiniciar."
fi

# ----------------------------- Finalização -----------------------------------
if [[ "$ROOT_PASSWORD" == "nixos" ]]; then
  warn "A senha inicial é a padrão 'nixos'. Troque-a no primeiro login com: passwd"
fi

if [[ "$ENABLE_SSH" == "1" ]]; then
  SSH_STATUS="habilitado"
else
  SSH_STATUS="desabilitado"
fi

cat <<EOF

============================================================
 NixOS instalado com sucesso em $DISK
============================================================
 Hostname:      $TARGET_HOSTNAME
 Contas:        root e nixos (mesma senha; nixos tem sudo)
 SSH:           $SSH_STATUS
 Modo de boot:  $BOOT_MODE
============================================================
EOF

if [[ "$REBOOT" == "1" ]]; then
  log "Reiniciando a VM. Remova a ISO para dar boot pelo disco."
  reboot
else
  log "Instalação concluída. Remova a ISO e reinicie a VM."
fi
