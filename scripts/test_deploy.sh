#!/usr/bin/env bash
# Self-check for deploy.sh with docker, aws and curl stubbed out.
set -euo pipefail

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/bin"

cat > "$dir/bin/docker" <<'EOF'
#!/usr/bin/env bash
case $1 in
  inspect) cat "$STATE" 2>/dev/null || exit 1 ;;
  run) echo "${@: -1}" > "$STATE" ;;
esac
EOF
# Healthy unless the running image is tagged "bad".
cat > "$dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
! grep -q ':bad$' "$STATE"
EOF
printf '#!/usr/bin/env bash\n' > "$dir/bin/aws"
chmod +x "$dir/bin/"*

printf 'REGION=r\nREPOSITORY=reg/app\nLOG_GROUP=g\nAPP_ENV=test\n' > "$dir/env"
export PATH="$dir/bin:$PATH" ENV_FILE="$dir/env" STATE="$dir/state" HEALTH_ATTEMPTS=1
deploy="$(dirname "$0")/deploy.sh"

bash "$deploy" good
[[ $(cat "$STATE") == reg/app:good ]]

if bash "$deploy" bad; then
  echo "FAIL: a bad release must exit non-zero" >&2
  exit 1
fi
[[ $(cat "$STATE") == reg/app:good ]]

echo "deploy.sh: ok"
