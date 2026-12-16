#!/bin/sh
# bump-tfvars.sh: write a verified release into your Terraform variables file (JSON, for example
# sheepit.auto.tfvars.json) so a merge request can carry it.
#
#   bump-tfvars.sh --file sheepit.auto.tfvars.json --env release.env --mode first-install|single|step-one|step-two
#
#   first-install  the module's first apply (a fresh install, or a compose install whose database moved
#                  to RDS without --switch; follow the module's MOVING_FROM_COMPOSE.md first, because from this
#                  apply on compose must never write to the database again): image_version, image_digests, maintenance_stop = false, and
#                  maintenance_ack_version = the version when the release is not zero-downtime (a
#                  restored database is an existing one, and the migrate image refuses an ineligible
#                  release on it without the acknowledgement; a fresh database needs none). The file is
#                  created if absent and refused if it already has an image_version, image_digests or
#                  maintenance_ack_version, or maintenance_stop = true: use the modes below. It does not
#                  set optional_secret_arns (the keyring, required from 0.7.0): see the module README.
#   single    a zero-downtime release: image_version, image_digests, no acknowledgement, not stopped.
#   step-one  a release that is NOT zero-downtime, first change: maintenance_stop = true, nothing else.
#   step-two  the same release, second change: image_version, image_digests,
#             maintenance_ack_version = the version, maintenance_stop = false.
# --needs-ack             step-one and step-two for a release whose plan says zero-downtime but whose upgrade
#                         still needs the maintenance window: the migrate image's upgrade gate
#                         asks for the acknowledgement when a pending stage is a contract (0.8 -> 0.9, stage
#                         75), when the move spans more than one minor, or when a release in between is not
#                         zero-downtime. Without it `single` writes maintenance_ack_version = null and
#                         such an upgrade exits 5 on ECS (a one-hop rollback needs no ack). With `single` or
#                         `first-install` it is a usage error (exit 2). Harmless on a release
#                         whose plan is not zero-downtime (those modes already apply).
# --expect-version X.Y.Z  refuse unless the env file's SHEEPIT_VERSION is exactly X.Y.Z (pin it in CI).
# --allow-downgrade       single and step-two otherwise refuse a version BELOW the file's image_version
#                         (the same version is accepted, so a re-run is idempotent). A rollback is not a
#                         bump: see the module README. The migrate image's schema gate does not catch a
#                         downgrade that leaves schema.prisma unchanged.
# env must be one verify-release.sh just wrote IN THIS JOB. Needs all four image digests. Refuses a mode that does not fit the release's zero-downtime verdict, and a major release (it needs an
# operator action: read the release notes). Exit 0 written; 1 refused; 2 usage.
set -eu

die() {
	echo "bump-tfvars: refused: $*" >&2
	exit 1
}
usage() {
	echo "usage: bump-tfvars.sh --file F --env F --mode first-install|single|step-one|step-two [--expect-version X.Y.Z] [--allow-downgrade] [--needs-ack]" >&2
	exit 2
}
file="" env_file="" mode="" expect="" allow_down=0 expect_given=0 needs_ack=0
while [ "$#" -gt 0 ]; do
	if [ "$1" = --allow-downgrade ]; then
		allow_down=1
		shift
		continue
	fi
	if [ "$1" = --needs-ack ]; then
		needs_ack=1
		shift
		continue
	fi
	[ "$#" -ge 2 ] || usage
	case "$1" in
	--expect-version) expect=$2 expect_given=1 ;;
	--file) file=$2 ;;
	--env) env_file=$2 ;;
	--mode) mode=$2 ;;
	*) usage ;;
	esac
	shift 2
done
[ -n "$file" ] && [ -n "$env_file" ] && [ -n "$mode" ] || usage
if [ "$needs_ack" -eq 1 ] && { [ "$mode" = single ] || [ "$mode" = first-install ]; }; then
	echo "bump-tfvars: --needs-ack applies to step-one and step-two only: a release that still needs the maintenance window is a two-step change, not '$mode'." >&2
	usage
fi
command -v jq >/dev/null 2>&1 || die "jq is required"
[ -f "$file" ] || [ "$mode" = first-install ] || die "$file does not exist (first-install creates it; the other modes need an installed release)"
[ ! -e "$file" ] || jq -e 'type == "object"' "$file" >/dev/null 2>&1 || die "$file is not a JSON object"

get() { grep -E "^$1=" "$env_file" | head -n 1 | sed 's/^[^=]*=//' || true; }
version=$(get SHEEPIT_VERSION)
printf %s "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "SHEEPIT_VERSION is not X.Y.Z"
[ "$expect_given" -eq 0 ] || [ -n "$expect" ] || die "--expect-version was given an empty value (an unset CI variable?)"
[ "$expect_given" -eq 0 ] || [ "$expect" = "$version" ] || die "SHEEPIT_VERSION is $version, not the expected $expect"
[ "$(get SHEEPIT_MAJOR)" = "false" ] || die "$version needs an operator action (major); read its release notes and change the variables by hand"
zd=$(get SHEEPIT_ZERO_DOWNTIME)

# A release below the file's current image_version is a downgrade (single and step-two write it).
if [ "$allow_down" -eq 0 ] && { [ "$mode" = single ] || [ "$mode" = step-two ]; } && [ -f "$file" ]; then
	cur=$(jq -r '.image_version // empty' "$file")
	if [ -n "$cur" ]; then
		printf %s "$cur" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "$file has image_version $cur, which is not X.Y.Z, so it cannot be compared; fix it or pass --allow-downgrade"
		oldest=$(printf '%s\n%s\n' "$cur" "$version" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)
		[ "$oldest" = "$cur" ] || die "$version is below the installed $cur: that is a downgrade, not a bump (pass --allow-downgrade only after reading the rollback section of the module README)"
	fi
fi

digests='{}'
for pair in api:API web:WEB migrate:MIGRATE proxy:PROXY; do
	d=$(get "SHEEPIT_DIGEST_${pair#*:}")
	[ -n "$d" ] || die "SHEEPIT_DIGEST_${pair#*:} is missing: the module would pull that image by tag"
	printf %s "$d" | grep -Eq '^sha256:[0-9a-f]{64}$' || die "bad digest for ${pair%%:*}"
	digests=$(printf %s "$digests" | jq -c --arg k "${pair%%:*}" --arg d "$d" '. + {($k): $d}')
done

case "$mode" in
first-install)
	[ ! -e "$file" ] || ! jq -e 'has("image_version") or has("image_digests") or has("maintenance_ack_version") or (.maintenance_stop | tostring) == "true"' "$file" >/dev/null 2>&1 ||
		die "$file already holds a release (image_version, image_digests, maintenance_ack_version or maintenance_stop): this is not a first install; use single, or step-one then step-two"
	dir=$(dirname "$file")
	[ -d "$dir" ] && [ -w "$dir" ] || die "the directory of $file ($dir) does not exist or is not writable"
	# maintenance_ack_version must equal image_version or be null (the module's precondition).
	[ "$zd" = true ] || [ "$zd" = false ] || die "SHEEPIT_ZERO_DOWNTIME is neither true nor false"
	if [ "$zd" = true ]; then ack=""; else ack=$version; fi
	filter='.image_version = $v | .image_digests = $d | .maintenance_ack_version = (if $ack == "" then null else $ack end) | .maintenance_stop = false'
	;;
single)
	[ "$zd" = "true" ] || die "$version is not zero-downtime eligible: use step-one then step-two"
	filter='.image_version = $v | .image_digests = $d | .maintenance_ack_version = null | .maintenance_stop = false'
	;;
step-one)
	[ "$zd" = "false" ] || [ "$needs_ack" -eq 1 ] || die "$version is zero-downtime eligible: use single (or pass --needs-ack when the migrate gate asks for the acknowledgement)"
	filter='.maintenance_stop = true'
	;;
step-two)
	[ "$zd" = "false" ] || [ "$needs_ack" -eq 1 ] || die "$version is zero-downtime eligible: use single (or pass --needs-ack when the migrate gate asks for the acknowledgement)"
	jq -e '.maintenance_stop == true' "$file" >/dev/null 2>&1 ||
		die "step two needs step one applied first ($file does not have maintenance_stop = true). This checks the file, not the running tasks: confirm none are left"
	filter='.image_version = $v | .image_digests = $d | .maintenance_ack_version = $v | .maintenance_stop = false'
	;;
*) usage ;;
esac
tmp=$(mktemp "${file}.XXXXXX")
trap 'rm -f "$tmp"' EXIT
if [ -e "$file" ]; then
	cp -p "$file" "$tmp" # the temp file inherits the original's mode and owner, so the move keeps them
	jq --arg v "$version" --arg ack "${ack:-}" --argjson d "$digests" "$filter" "$file" >"$tmp"
else # first-install on a new file: nothing is left behind if this fails
	chmod "$(printf '%o' $((0666 & ~$(umask))))" "$tmp"
	echo '{}' | jq --arg v "$version" --arg ack "${ack:-}" --argjson d "$digests" "$filter" >"$tmp"
fi
mv "$tmp" "$file"
trap - EXIT
echo "bump-tfvars: $mode $version -> $file"
