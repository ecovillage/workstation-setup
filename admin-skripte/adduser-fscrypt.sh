#!/usr/bin/env bash
# Legt einen neuen Benutzer mit fscrypt-verschlüsseltem Home an (Linux Mint).
# Aufruf: sudo ./adduser-fscrypt.sh
set -Eeuo pipefail
export LC_ALL=C.UTF-8

die()  { echo "FEHLER: $*" >&2; exit 1; }
ask()  { local reply; read -r -p "$1" reply; printf '%s' "$reply"; }
yes_() { [[ $(ask "$1 [j/N] ") =~ ^[jJyY]$ ]]; }

[[ $EUID -eq 0 ]] || die "Bitte mit sudo starten."
[[ -t 0 ]] || die "Das Skript muss interaktiv in einem Terminal laufen."

# ---------- Voraussetzungen ----------
if ! command -v fscrypt >/dev/null || ! dpkg -s libpam-fscrypt >/dev/null 2>&1; then
    yes_ "fscrypt und libpam-fscrypt installieren?" || die "Abgebrochen."
    apt-get install -y fscrypt libpam-fscrypt
fi
grep -q pam_fscrypt /etc/pam.d/common-auth ||
    die "pam_fscrypt ist nicht aktiv. Bitte 'sudo pam-auth-update' ausführen und fscrypt anhaken."

[[ $(findmnt -no FSTYPE -T /home) == ext4 ]] || die "/home liegt nicht auf ext4."
device=$(findmnt -no SOURCE -T /home)
mountpoint=$(findmnt -no TARGET -T /home)

features=$(dumpe2fs -h "$device" 2>/dev/null | grep '^Filesystem features:') ||
    die "Konnte $device nicht lesen."
if ! grep -qw encrypt <<<"$features"; then
    yes_ "Verschlüsselungs-Funktion auf $device aktivieren (tune2fs -O encrypt)?" || die "Abgebrochen."
    tune2fs -O encrypt "$device"
fi

[[ -f /etc/fscrypt.conf && -d /.fscrypt ]] || fscrypt setup --quiet
[[ -d ${mountpoint%/}/.fscrypt ]] || fscrypt setup "$mountpoint" --quiet

# ---------- Abfragen ----------
while true; do
    user=$(ask "Benutzername: ")
    if ! [[ $user =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; then
        echo "Nur Kleinbuchstaben, Ziffern, _ und -, beginnend mit einem Buchstaben."
    elif getent passwd "$user" >/dev/null || getent group "$user" >/dev/null; then
        echo "Benutzer oder Gruppe '$user' existiert bereits."
    elif [[ -e /home/$user ]]; then
        echo "/home/$user existiert bereits."
    else
        break
    fi
done

while true; do
    read -r -s -p "Passwort: " pw; echo
    read -r -s -p "Passwort wiederholen: " pw2; echo
    if [[ $pw != "$pw2" ]]; then echo "Die Passwörter stimmen nicht überein."
    elif (( ${#pw} < 8 )); then echo "Mindestens 8 Zeichen."
    else break
    fi
done
unset pw2

# Zusatzangaben; ',' und ':' würden /etc/passwd durcheinanderbringen
field() {
    local value
    while true; do
        value=$(ask "$1 (optional): ")
        [[ $value != *[,:]* ]] && break
        echo "Kein Komma und kein Doppelpunkt erlaubt." >&2
    done
    printf '%s' "$value"
}
fullname=$(field "Vollständiger Name")
room=$(field "Zimmernummer")
workphone=$(field "Telefon (Arbeit)")
homephone=$(field "Telefon (privat)")
other=$(field "Sonstiges")

while true; do
    shell=$(ask "Login-Shell [/bin/bash]: "); shell=${shell:-/bin/bash}
    grep -qxF -- "$shell" /etc/shells && break
    echo "Nicht in /etc/shells eingetragen."
done

while true; do
    uid=$(ask "Benutzer-ID (leer = automatisch): ")
    [[ -z $uid ]] && break
    if [[ $uid =~ ^[0-9]{4,5}$ ]] && ! getent passwd "$uid" >/dev/null; then break; fi
    echo "Bitte eine freie Zahl ab 1000 angeben."
done

admin=nein
yes_ "Administrator (Gruppe sudo)?" && admin=ja

while true; do
    read -r -a groups <<<"$(ask "Weitere Gruppen, durch Leerzeichen getrennt (optional): ")"
    missing=""
    for g in "${groups[@]}"; do getent group "$g" >/dev/null || missing+=" $g"; done
    [[ -z $missing ]] && break
    echo "Unbekannte Gruppen:$missing"
done
[[ $admin == ja ]] && groups+=(sudo)

echo
echo "Benutzer: $user ($fullname)"
echo "Home:     /home/$user (verschlüsselt)"
echo "Shell:    $shell"
echo "Gruppen:  ${groups[*]:-keine zusätzlichen}"
yes_ "So anlegen?" || die "Abgebrochen, kein Benutzer angelegt."

# ---------- Anlegen ----------
created_user=0
created_home=0
cleanup() {
    local status=$?
    trap - EXIT
    if (( status != 0 && created_user )); then
        echo "Fehler aufgetreten, mache die Änderungen rückgängig ..." >&2
        (( created_home )) && rm -rf --one-file-system -- "/home/$user"
        deluser --quiet "$user" || echo "Bitte '$user' manuell löschen." >&2
        echo "Eventuelle Reste zeigt: sudo fscrypt status $mountpoint" >&2
    fi
    exit "$status"
}
trap cleanup EXIT

opts=(--disabled-password --no-create-home --home "/home/$user" --shell "$shell"
      --gecos "$fullname,$room,$workphone,$homephone,$other")
[[ -n $uid ]] && opts+=(--uid "$uid")
adduser "${opts[@]}" "$user"
created_user=1

# printf ist eine Shell-Funktion: das Passwort erscheint nicht in der Prozessliste
printf '%s:%s\n' "$user" "$pw" | chpasswd

install -d -m 700 -o "$user" -g "$user" "/home/$user"
created_home=1

printf '%s\n' "$pw" |
    fscrypt encrypt "/home/$user" --quiet --source=pam_passphrase --user="$user"
unset pw

# Erst nach dem Verschlüsseln befüllen (fscrypt verlangt ein leeres Verzeichnis)
cp -a /etc/skel/. "/home/$user/"
chown -R "$user:$user" "/home/$user"

for g in "${groups[@]}"; do adduser "$user" "$g"; done

trap - EXIT
sync
fscrypt lock "/home/$user" --user="$user" ||
    echo "Hinweis: Home ließ sich nicht sperren. Nach einem Neustart ist es gesperrt."

echo
echo "Fertig. Bitte jetzt neu starten, als '$user' anmelden und testen."
