#!/bin/sh
# copy-images.sh: copy a verified Sheepit release from the source registry into YOUR registry by
# digest with crane, then prove every image landed byte-for-byte and is the signed image.
#
#   copy-images.sh --env release.env --from <src-registry/org> --to <your-registry/path>
#
# --env  the file verify-release.sh wrote. It is read, never sourced, and every value is re-checked.
# env must be one verify-release.sh just wrote IN THIS JOB: never one carried in from an earlier job.
# Each image is copied as <from>/<repo>@<digest> -> <to>/<repo>:<version>. A digest is content, so the
# copy keeps it; the script refuses if the destination does not report the same digest, or if the
# digest is neither the signed image id nor an image manifest whose config is that id.
# CRANE=/path overrides the binary. Exit 0 copied and verified; 1 refused; 2 usage.
set -eu

CRANE=${CRANE:-crane}
die() {
	echo "copy-images: refused: $*" >&2
	exit 1
}
env_file="" from="" to=""
while [ "$#" -gt 0 ]; do
	[ "$#" -ge 2 ] || { echo "usage: copy-images.sh --env F --from REG --to REG" >&2; exit 2; }
	case "$1" in
	--env) env_file=$2 ;;
	--from) from=$2 ;;
	--to) to=$2 ;;
	*) echo "usage: copy-images.sh --env F --from REG --to REG" >&2; exit 2 ;;
	esac
	shift 2
done
[ -n "$env_file" ] && [ -n "$from" ] && [ -n "$to" ] || { echo "usage: copy-images.sh --env F --from REG --to REG" >&2; exit 2; }
REG='^[a-z0-9][a-z0-9.-]*(:[0-9]+)?(/[a-z0-9._-]+)+$'
printf %s "$from" | grep -Eq "$REG" || die "--from must be host[:port]/path, lower case"
printf %s "$to" | grep -Eq "$REG" || die "--to must be host[:port]/path, lower case"
command -v jq >/dev/null 2>&1 || die "jq is required"

# Value of KEY in the env file, or empty when the line is absent. Never sourced.
get() { grep -E "^$1=" "$env_file" | head -n 1 | sed 's/^[^=]*=//' || true; }
is_digest() { printf %s "$1" | grep -Eq '^sha256:[0-9a-f]{64}$'; }

version=$(get SHEEPIT_VERSION)
printf %s "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "no valid SHEEPIT_VERSION in $env_file"
copied=0
for pair in API:sheepit-api WEB:sheepit-web-byoc MIGRATE:sheepit-migrate PROXY:sheepit-proxy; do
	key=${pair%%:*}
	repo=${pair#*:}
	digest=$(get "SHEEPIT_DIGEST_$key")
	# All four, always: a missing digest would leave the module pulling that image by tag.
	[ -n "$digest" ] || die "SHEEPIT_DIGEST_$key is missing: the release does not pin $repo by digest"
	id=$(get "SHEEPIT_ID_$key")
	is_digest "$digest" || die "SHEEPIT_DIGEST_$key is not a digest"
	is_digest "$id" || die "SHEEPIT_ID_$key is missing or not a digest for $repo"
	"$CRANE" copy "$from/$repo@$digest" "$to/$repo:$version" || die "crane copy of $repo failed"
	got=$("$CRANE" digest "$to/$repo:$version") || die "cannot read $to/$repo:$version back"
	[ "$got" = "$digest" ] || die "$to/$repo:$version is $got, not the signed $digest"
	if [ "$digest" != "$id" ]; then
		m=$("$CRANE" manifest "$to/$repo@$digest") || die "cannot read the manifest of $repo@$digest"
		printf %s "$m" | jq -e --arg id "$id" '
			(.mediaType | IN("application/vnd.oci.image.manifest.v1+json","application/vnd.docker.distribution.manifest.v2+json"))
			and .config.digest == $id' >/dev/null 2>&1 ||
			die "$repo@$digest is neither the signed image id nor an image manifest whose config is it"
	fi
	echo "copied $repo $digest"
	copied=$((copied + 1))
done
[ "$copied" -eq 4 ] || die "expected four images, copied $copied"
