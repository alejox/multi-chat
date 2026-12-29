#!/usr/bin/env bash
# Firma un .plugin de OBS con "Developer ID Application", lo notariza con Apple y le grapa el ticket.
# No depende del plugin: sirve igual en otros repos.
#
#   .github/scripts/sign-macos.sh ruta/al/obs-multichat.plugin
#
# Variables (secretos del repositorio):
#   MACOS_CERT_P12_BASE64   certificado Developer ID Application con su clave privada (.p12), en base64
#   MACOS_CERT_PASSWORD     contraseña del .p12
#   APPLE_API_KEY_P8        contenido de la clave de equipo de App Store Connect (AuthKey_XXXX.p8)
#   APPLE_API_KEY_ID        ID de esa clave
#   APPLE_API_ISSUER_ID     Issuer ID de App Store Connect
#
# Sin ninguna de ellas avisa y deja la firma ad-hoc; si faltan solo algunas, falla.
set -euo pipefail

plugin="${1:?Uso: sign-macos.sh <paquete.plugin>}"
[ -d "$plugin" ] || { echo "::error::No existe $plugin"; exit 1; }

names=(MACOS_CERT_P12_BASE64 MACOS_CERT_PASSWORD APPLE_API_KEY_P8 APPLE_API_KEY_ID APPLE_API_ISSUER_ID)
missing=()
for name in "${names[@]}"; do
  [ -n "${!name:-}" ] || missing+=("$name")
done
if [ "${#missing[@]}" -eq "${#names[@]}" ]; then
  echo "::warning::Sin secretos de Apple: el plugin de macOS queda sin firmar (ad-hoc)."
  exit 0
elif [ "${#missing[@]}" -gt 0 ]; then
  echo "::error::Faltan secretos para firmar: ${missing[*]}"
  exit 1
fi

umask 077
work="$(mktemp -d)"
keychain="$work/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

echo "--- Certificado"
keychain_password="$(uuidgen)"
printf '%s' "$MACOS_CERT_P12_BASE64" | base64 --decode > "$work/cert.p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work/cert.p12" -k "$keychain" -f pkcs12 -P "$MACOS_CERT_PASSWORD" -T /usr/bin/codesign
# El .p12 no suele traer el certificado intermedio de Apple, y sin él no se puede firmar.
curl -fsSL --retry 3 https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer -o "$work/intermediate.cer"
security import "$work/intermediate.cer" -k "$keychain" || true # ya puede venir en el .p12
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
# codesign solo busca la cadena de certificados en los llaveros de la lista.
existing=()
while IFS= read -r line; do existing+=("$line"); done < <(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$//')
security list-keychains -d user -s "$keychain" ${existing[@]+"${existing[@]}"}

identity="$(security find-identity -v -p codesigning "$keychain" | awk '/Developer ID Application/ && !id {id=$2} END {print id}')"
if [ -z "$identity" ]; then
  security find-identity -p codesigning "$keychain"
  echo "::error::El .p12 no trae un certificado «Developer ID Application» válido con su clave privada."
  exit 1
fi

echo "--- Firma"
codesign --force --options runtime --timestamp --keychain "$keychain" --sign "$identity" "$plugin"
codesign --verify --strict --verbose=2 "$plugin"
codesign --display --verbose=2 "$plugin"

echo "--- Notarización"
printf '%s\n' "$APPLE_API_KEY_P8" > "$work/key.p8"
auth=(--key "$work/key.p8" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER_ID")
ditto -c -k --keepParent "$plugin" "$work/upload.zip"
# notarytool no siempre falla cuando Apple rechaza el envío: decide el "status" de la respuesta.
xcrun notarytool submit "$work/upload.zip" "${auth[@]}" --wait --timeout 45m --output-format json > "$work/result.json" || true
cat "$work/result.json"; echo
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$work/result.json" "$1" 2>/dev/null || true; }
if [ "$(field status)" != Accepted ]; then
  id="$(field id)"
  [ -z "$id" ] || xcrun notarytool log "$id" "${auth[@]}" || true
  echo "::error::Apple no notarizó el plugin (estado: $(field status))."
  exit 1
fi

echo "--- Ticket"
xcrun stapler staple "$plugin"
xcrun stapler validate "$plugin"
codesign --verify --strict --check-notarization -R=notarized --verbose=2 "$plugin"
echo "::notice::Plugin de macOS firmado y notarizado."
