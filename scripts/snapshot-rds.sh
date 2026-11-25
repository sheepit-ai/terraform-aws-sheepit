#!/bin/sh
# snapshot-rds.sh: take an RDS snapshot before a release that is NOT zero-downtime is applied, and
# wait until it is `available`. The reference pipeline makes the proposal jobs need this job, so the
# migrate step cannot start before the snapshot exists.
#
#   snapshot-rds.sh --env release.env --identifier DB_ID --kind instance|cluster
#                   [--out snapshot.env] [--poll-seconds 30] [--max-polls 120] [--always]
#
# env must be one verify-release.sh wrote IN THIS JOB. A zero-downtime release is a no-op (exit 0,
# nothing created) unless --always is given, which takes the snapshot whatever the release says
# (the compose -> ECS cutover, MOVING_FROM_COMPOSE.md step 5: the module's first apply migrates a
# database that holds the moved data, and the release file may well be zero-downtime eligible). Refuses (exit 1) on anything unclear: no aws CLI, a malformed identifier, an
# existing snapshot of that name, a failed create, a status that is not `available` in time.
# Usage error is exit 2. Needs the aws CLI with rds:CreateDBSnapshot (or CreateDBClusterSnapshot),
# rds:DescribeDBSnapshots (or DescribeDBClusterSnapshots).
set -eu

die() {
	echo "snapshot-rds: refused: $*" >&2
	exit 1
}
usage() {
	echo "usage: snapshot-rds.sh --env F --identifier ID --kind instance|cluster [--out F] [--poll-seconds N] [--max-polls N] [--always]" >&2
	exit 2
}
env_file="" ident="" kind="" out="" poll=30 max_polls=120 always=0
while [ "$#" -gt 0 ]; do
	if [ "$1" = --always ]; then
		always=1
		shift
		continue
	fi
	[ "$#" -ge 2 ] || usage
	case "$1" in
	--env) env_file=$2 ;;
	--identifier) ident=$2 ;;
	--kind) kind=$2 ;;
	--out) out=$2 ;;
	--poll-seconds) poll=$2 ;;
	--max-polls) max_polls=$2 ;;
	*) usage ;;
	esac
	shift 2
done
[ -n "$env_file" ] && [ -n "$ident" ] && [ -n "$kind" ] || usage
case "$kind" in instance | cluster) ;; *) usage ;; esac
case "$poll" in *[!0-9]* | "") usage ;; esac
case "$max_polls" in *[!0-9]* | "") usage ;; esac
[ "$max_polls" -ge 1 ] || usage
[ -f "$env_file" ] || die "$env_file does not exist"

get() { grep -E "^$1=" "$env_file" | head -n 1 | sed 's/^[^=]*=//' || true; }
version=$(get SHEEPIT_VERSION)
zd=$(get SHEEPIT_ZERO_DOWNTIME)
printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "SHEEPIT_VERSION in $env_file is not a plain x.y.z version"
case "$zd" in
true)
	if [ "$always" -eq 0 ]; then
		echo "snapshot-rds: $version is zero-downtime eligible; no snapshot taken"
		exit 0
	fi
	;;
false) ;;
*) die "SHEEPIT_ZERO_DOWNTIME in $env_file is neither true nor false" ;;
esac

# RDS identifiers: a letter first, then letters, digits and single hyphens, at most 63 characters.
# A case pattern, not grep: grep anchors per line, so an embedded newline would pass.
case "$ident" in
"" | [!A-Za-z]* | *[!A-Za-z0-9-]* | *- | *--*) die "--identifier is not a valid RDS identifier" ;;
esac
[ "${#ident}" -le 63 ] || die "--identifier is longer than 63 characters"
command -v aws >/dev/null 2>&1 || die "the aws CLI is required"

name="sheepit-pre-$ident-$(printf '%s' "$version" | tr . -)-$(date -u +%Y%m%d%H%M%S)"
# Every aws call passes its arguments quoted and separately; nothing is word-split from a string.
if [ "$kind" = instance ]; then
	missing="DBSnapshotNotFound"
	describe() { aws rds describe-db-snapshots --db-snapshot-identifier "$name" "$@"; }
	create() { aws rds create-db-snapshot --db-instance-identifier "$ident" --db-snapshot-identifier "$name" --output text; }
	status_of() { describe --query "DBSnapshots[0].Status" --output text; }
else
	missing="DBClusterSnapshotNotFound"
	describe() { aws rds describe-db-cluster-snapshots --db-cluster-snapshot-identifier "$name" "$@"; }
	create() { aws rds create-db-cluster-snapshot --db-cluster-identifier "$ident" --db-cluster-snapshot-identifier "$name" --output text; }
	status_of() { describe --query "DBClusterSnapshots[0].Status" --output text; }
fi

# A name that already exists is refused; only the service's own "not found" counts as absent.
if err=$(describe --output text 2>&1 >/dev/null); then
	die "a snapshot named $name already exists"
fi
case "$err" in *"$missing"*) ;; *) die "cannot tell whether $name exists: $(printf '%s' "$err" | head -n 1)" ;; esac

create >/dev/null || die "creating the snapshot of $ident failed"

i=0
status=""
while [ "$i" -lt "$max_polls" ]; do
	status=$(status_of 2>/dev/null) || status="unknown"
	case "$status" in
	available) break ;;
	failed | deleted | deleting | incompatible-restore) die "snapshot $name is $status" ;;
	esac
	i=$((i + 1))
	[ "$i" -ge "$max_polls" ] || sleep "$poll"
done
[ "$status" = available ] || die "snapshot $name was not available after $max_polls checks (last status: $status)"

echo "snapshot-rds: $name is available"
if [ -n "$out" ]; then
	printf 'SHEEPIT_SNAPSHOT_ID=%s\n' "$name" >"$out"
fi
