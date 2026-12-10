#!/usr/bin/env bash
# build-pires.sh
# Pega a ISO oficial do Ubuntu 22.04 Desktop, instala o Google Chrome,
# troca o nome para "Pires" e gera o Pires.iso.
# Roda dentro do GitHub Actions (Ubuntu), nao no Windows.
set -euo pipefail

WORK=/mnt/pires-work
BASE_URL="https://releases.ubuntu.com/22.04"
OUT="$WORK/Pires.iso"

sudo mkdir -p "$WORK"
sudo chown "$USER":"$USER" "$WORK"
cd "$WORK"

# ---------------------------------------------------------
# Funcao que desmonta tudo (roda sempre, mesmo se der erro)
# ---------------------------------------------------------
cleanup_mounts() {
  for m in dev/pts dev proc sys; do
    sudo umount -lf "$WORK/root/$m" 2>/dev/null || true
  done
}
trap cleanup_mounts EXIT

# ---------------------------------------------------------
# 1. Baixar a ISO oficial e conferir se veio certinha
# ---------------------------------------------------------
echo ">> Descobrindo o nome da ISO oficial..."
curl -fsSL "$BASE_URL/SHA256SUMS" -o SHA256SUMS
ISO_NAME=$(awk '/desktop-amd64\.iso/ {gsub(/^\*/, "", $2); print $2; exit}' SHA256SUMS)
if [ -z "$ISO_NAME" ]; then
  echo "!! Nao achei a ISO desktop em $BASE_URL"
  exit 1
fi
echo ">> ISO: $ISO_NAME"

echo ">> Baixando (uns 4,7 GB)..."
curl -fL --retry 5 -o "$ISO_NAME" "$BASE_URL/$ISO_NAME"

echo ">> Conferindo a integridade..."
grep -F "$ISO_NAME" SHA256SUMS | sha256sum -c -

# ---------------------------------------------------------
# 2. Tirar o sistema de dentro da ISO e abrir
# ---------------------------------------------------------
echo ">> Extraindo o sistema (squashfs) da ISO..."
xorriso -osirrox on -indev "$ISO_NAME" \
  -extract /casper/filesystem.squashfs "$WORK/filesystem.squashfs"

echo ">> Abrindo o squashfs..."
sudo unsquashfs -f -d "$WORK/root" "$WORK/filesystem.squashfs"
rm -f "$WORK/filesystem.squashfs"

# ---------------------------------------------------------
# 3. Personalizar dentro do sistema (chroot)
# ---------------------------------------------------------
echo ">> Preparando o chroot..."
sudo mount --bind /dev "$WORK/root/dev"
sudo mount -t devpts devpts "$WORK/root/dev/pts"
sudo mount -t proc proc "$WORK/root/proc"
sudo mount -t sysfs sys "$WORK/root/sys"

RESOLV_TARGET=$(readlink "$WORK/root/etc/resolv.conf" || true)
sudo rm -f "$WORK/root/etc/resolv.conf"
echo "nameserver 8.8.8.8" | sudo tee "$WORK/root/etc/resolv.conf" >/dev/null

sudo tee "$WORK/root/tmp/customize.sh" >/dev/null <<'CHROOT_EOF'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive HOME=/root LC_ALL=C

# Impede que servicos tentem iniciar dentro do chroot
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d

apt-get update
apt-get install -y wget ca-certificates

# --- Google Chrome (versao oficial do Google) ---
wget -O /tmp/google-chrome.deb \
  https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
apt-get install -y /tmp/google-chrome.deb

# Chrome como navegador padrao
update-alternatives --set x-www-browser /usr/bin/google-chrome-stable || true
update-alternatives --set gnome-www-browser /usr/bin/google-chrome-stable || true
cat > /etc/xdg/mimeapps.list <<'EOF'
[Default Applications]
text/html=google-chrome.desktop
x-scheme-handler/http=google-chrome.desktop
x-scheme-handler/https=google-chrome.desktop
x-scheme-handler/about=google-chrome.desktop
x-scheme-handler/unknown=google-chrome.desktop
EOF

# Chrome na barra lateral (dock) no lugar do Firefox
mkdir -p /etc/dconf/profile /etc/dconf/db/local.d
printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
cat > /etc/dconf/db/local.d/00-pires <<'EOF'
[org/gnome/shell]
favorite-apps=['google-chrome.desktop', 'org.gnome.Nautilus.desktop', 'org.gnome.Terminal.desktop', 'org.gnome.Settings.desktop']
EOF
dconf update || true

# --- Nome Pires ---
sed -i 's/^NAME=.*/NAME="Pires"/; s/^PRETTY_NAME=.*/PRETTY_NAME="Pires 22.04"/' /usr/lib/os-release
echo "Pires 22.04 \\n \\l" > /etc/issue
echo "Pires 22.04" > /etc/issue.net

# --- Limpeza ---
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /root/.bash_history
rm -f /usr/sbin/policy-rc.d
CHROOT_EOF

echo ">> Rodando a personalizacao (instala o Chrome)..."
sudo chroot "$WORK/root" /bin/bash /tmp/customize.sh
sudo rm -f "$WORK/root/tmp/customize.sh"

# Restaurar o resolv.conf original
sudo rm -f "$WORK/root/etc/resolv.conf"
if [ -n "$RESOLV_TARGET" ]; then
  sudo ln -s "$RESOLV_TARGET" "$WORK/root/etc/resolv.conf"
fi

# Lista de pacotes e tamanho (o instalador usa isso)
sudo chroot "$WORK/root" dpkg-query -W --showformat='${Package}\t${Version}\n' \
  > "$WORK/filesystem.manifest"
sudo du -sx --block-size=1 "$WORK/root" | cut -f1 > "$WORK/filesystem.size"

cleanup_mounts

# ---------------------------------------------------------
# 4. Fechar o sistema de novo em squashfs
# ---------------------------------------------------------
echo ">> Compactando o novo sistema (demora)..."
sudo mksquashfs "$WORK/root" "$WORK/new.squashfs" -comp xz -b 1M -noappend
sudo chown "$USER":"$USER" "$WORK/new.squashfs"
sudo rm -rf "$WORK/root"

# ---------------------------------------------------------
# 5. Menu de boot com o nome Pires + lista de verificacao (md5)
# ---------------------------------------------------------
echo ">> Ajustando menu de boot e md5sum.txt..."
mkdir -p "$WORK/edit/boot/grub"
MAP_ARGS=()
CHANGED=()

for f in boot/grub/grub.cfg boot/grub/loopback.cfg; do
  if xorriso -osirrox on -indev "$ISO_NAME" -extract "/$f" "$WORK/edit/$f" 2>/dev/null; then
    chmod u+w "$WORK/edit/$f"
    sed -i 's/Ubuntu/Pires/g' "$WORK/edit/$f"
    MAP_ARGS+=(-map "$WORK/edit/$f" "/$f")
    CHANGED+=("$f")
  fi
done

xorriso -osirrox on -indev "$ISO_NAME" -extract /md5sum.txt "$WORK/edit/md5sum.txt"
chmod u+w "$WORK/edit/md5sum.txt"
sed -i '/\.\/casper\/filesystem\.squashfs/d; /\.\/casper\/filesystem\.manifest/d; /\.\/casper\/filesystem\.size/d' "$WORK/edit/md5sum.txt"
for f in boot/grub/grub.cfg boot/grub/loopback.cfg; do
  sed -i "\|\./$f|d" "$WORK/edit/md5sum.txt"
done
{
  echo "$(md5sum "$WORK/new.squashfs" | cut -d' ' -f1)  ./casper/filesystem.squashfs"
  echo "$(md5sum "$WORK/filesystem.manifest" | cut -d' ' -f1)  ./casper/filesystem.manifest"
  echo "$(md5sum "$WORK/filesystem.size" | cut -d' ' -f1)  ./casper/filesystem.size"
  for f in "${CHANGED[@]}"; do
    echo "$(md5sum "$WORK/edit/$f" | cut -d' ' -f1)  ./$f"
  done
} >> "$WORK/edit/md5sum.txt"

# ---------------------------------------------------------
# 6. Montar o Pires.iso (mantem o boot BIOS + UEFI da original)
# ---------------------------------------------------------
echo ">> Gerando o Pires.iso..."
xorriso -indev "$ISO_NAME" -outdev "$OUT" \
  -boot_image any replay \
  -volid "Pires" \
  -overwrite on \
  -map "$WORK/new.squashfs" /casper/filesystem.squashfs \
  -map "$WORK/filesystem.manifest" /casper/filesystem.manifest \
  -map "$WORK/filesystem.size" /casper/filesystem.size \
  -map "$WORK/edit/md5sum.txt" /md5sum.txt \
  "${MAP_ARGS[@]}" \
  -commit

rm -f "$WORK/new.squashfs" "$WORK/$ISO_NAME"

echo ""
echo "=========================================="
ls -lh "$OUT"
echo " Pronto: Pires.iso"
echo "=========================================="
