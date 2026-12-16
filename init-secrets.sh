#!/bin/sh
# init-secrets: create the purely random install secrets in SSM Parameter Store, create-only.
#
# Runs inside the one-off `<name_prefix>-init-secrets` ECS task (init-secrets.tf). Each
# secret is generated here, from /dev/urandom, and written with `aws ssm put-parameter` WITHOUT
# the overwrite flag, so a parameter that already exists is left untouched and reported as skipped,
# never as an error. Class A keys (the SDK directory key, the API key encryption key) can never
# be replaced by this script.
#
# POSTGRES_APP_PASSWORD and DATABASE_URL (which embeds it) are one pair. Create-only puts alone
# cannot keep them consistent, so before ANY write the script reads whether each exists
# (`aws ssm describe-parameters`, metadata only, never a value): both exist -> both skipped; neither
# -> the password is written, then the URL; exactly one -> refuse, exit 1, nothing written. A
# describe failure also exits 1 before any write. A put that answers "exists" after the probe
# said absent (a race) is a failure for the pair, never a skip.
#
# Input (environment, set by the task definition; none of it is secret):
#   INIT_SECRETS_PARAMETERS             lines of NAME=/parameter/name, one per secret to create
#   INIT_SECRETS_KMS_KEY_ID             KMS key for the SecureString parameters (default key if empty)
#   INIT_SECRETS_DATABASE_URL_TEMPLATE  the app-role connection string with <POSTGRES_APP_PASSWORD>
#   INIT_SECRETS_NOT_GENERATED          names (space separated) the module could not hand to this task
#
# Output: one line per name (created / skipped / failed) and a summary. A value is never printed:
# it travels to the AWS CLI through a mode-600 file, not through argv or the log.
# Exit 0 when every name is created or skipped, 1 when any write failed, a half-existing pair or a
# failed existence check stopped the run, or no usable random value could be made, 2 on a bad input
# (checked before anything is written).
set -eu
set -f
umask 077

PARAMETERS=${INIT_SECRETS_PARAMETERS:-}
KMS_KEY_ID=${INIT_SECRETS_KMS_KEY_ID:-}
URL_TEMPLATE=${INIT_SECRETS_DATABASE_URL_TEMPLATE:-}
NOT_GENERATED=${INIT_SECRETS_NOT_GENERATED:-}
PLACEHOLDER='<POSTGRES_APP_PASSWORD>'
MONITORING_PREFIX="lp_mon_"

if [ -z "$PARAMETERS" ]; then
	echo "init-secrets: INIT_SECRETS_PARAMETERS is empty, nothing to create" >&2
	exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

created=0
skipped=0
failed=0

# 64 hex characters (32 random bytes), retried until it has at least 10 distinct characters, the
# floor the API's placeholder screen applies. Hex cannot spell any of its markers.
hex32() {
	attempt=0
	while [ "$attempt" -lt 10 ]; do
		value=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
		distinct=$(printf '%s' "$value" | fold -w1 | sort -u | wc -l | tr -d ' ')
		if [ "${#value}" -eq 64 ] && [ "$distinct" -ge 10 ]; then
			printf '%s' "$value"
			return 0
		fi
		attempt=$((attempt + 1))
	done
	echo "init-secrets: /dev/urandom did not yield a usable value" >&2
	return 1
}

# Writes a file's bytes to a parameter create-only: returns 0 created, 10 already exists, 1 failed.
# POSIX sh has no local variables, so this function's names are prefixed: a plain `name` here
# overwrote the caller's loop variable and mislabelled every report line.
put_create_only() {
	pco_name=$1
	pco_file=$2
	set -- ssm put-parameter --name "$pco_name" --type SecureString --value "file://$pco_file"
	if [ -n "$KMS_KEY_ID" ]; then set -- "$@" --key-id "$KMS_KEY_ID"; fi
	if pco_err=$(aws "$@" 2>&1 >/dev/null); then
		return 0
	fi
	case "$pco_err" in
	*ParameterAlreadyExists*) return 10 ;;
	esac
	printf '%s\n' "$pco_err" | head -n 1 >&2
	return 1
}

# Sets probe_result=yes|no for whether parameter $1 exists; any failure to ask exits 1.
probe() {
	if ! probe_out=$(aws ssm describe-parameters --parameter-filters "Key=Name,Option=Equals,Values=$1" --query 'Parameters[].Name' --output text); then
		echo "init-secrets: could not check whether $1 exists, nothing was written" >&2
		exit 1
	fi
	# Only an exact name counts: the AWS docs do not define Equals as exact, so a sibling such as
	# <name>-old must never read as "exists".
	probe_result=no
	for probe_name in $probe_out; do
		[ "$probe_name" = "$1" ] && probe_result=yes
	done
	return 0
}

report() {
	case "$2" in
	created) created=$((created + 1)) ;;
	skipped) skipped=$((skipped + 1)) ;;
	*) failed=$((failed + 1)) ;;
	esac
	printf 'init-secrets: %s %s\n' "$2" "$1"
}

# Generates $1 into $work/value; the file is the only place the value exists. A failed
# command substitution does not trip set -e, so each one is checked with `|| return 1` and
# nothing is written for that name.
generate() {
	case "$1" in
	API_KEY_ENCRYPTION_KEY | SDK_DIRECTORY_HMAC_KEY | MFA_ENCRYPTION_KEY | SHEEPIT_SSO_REFRESH_TOKEN_KEY | JWT_ACCESS_SECRET | INTERNAL_SERVICE_TOKEN | POSTGRES_APP_PASSWORD)
		hex32 >"$work/value" || return 1
		;;
	MONITORING_SCRAPE_TOKEN)
		hex=$(hex32) || return 1
		printf '%s%s' "$MONITORING_PREFIX" "$hex" >"$work/value"
		;;
	SHEEPIT_ASSIGNMENT_TOKEN_KEYRING)
		hex=$(hex32) || return 1
		printf '{"active":"k1","keys":{"k1":"%s"}}' "$hex" >"$work/value"
		;;
	*)
		echo "init-secrets: $1 is not a secret this task generates" >&2
		return 2
		;;
	esac
}

lookup() {
	printf '%s\n' "$PARAMETERS" | sed -n "s|^$1=||p" | head -n 1
}

# Refuse unknown names before anything is written.
for line in $PARAMETERS; do
	case "${line%%=*}" in
	API_KEY_ENCRYPTION_KEY | SDK_DIRECTORY_HMAC_KEY | MFA_ENCRYPTION_KEY | SHEEPIT_SSO_REFRESH_TOKEN_KEY | JWT_ACCESS_SECRET | INTERNAL_SERVICE_TOKEN | POSTGRES_APP_PASSWORD | MONITORING_SCRAPE_TOKEN | SHEEPIT_ASSIGNMENT_TOKEN_KEYRING | DATABASE_URL) ;;
	*)
		echo "init-secrets: ${line%%=*} is not a secret this task generates" >&2
		exit 2
		;;
	esac
done
if [ -n "$(lookup DATABASE_URL)" ]; then
	if [ -z "$(lookup POSTGRES_APP_PASSWORD)" ]; then
		echo "init-secrets: DATABASE_URL is listed without POSTGRES_APP_PASSWORD, so it cannot be built here" >&2
		exit 2
	fi
	case "$URL_TEMPLATE" in
	*"$PLACEHOLDER"*) ;;
	*)
		echo "init-secrets: INIT_SECRETS_DATABASE_URL_TEMPLATE is empty or lacks $PLACEHOLDER" >&2
		exit 2
		;;
	esac
fi

# The pair's state, read before anything is written.
pair_targeted=no
pair_exists=no
if [ -n "$(lookup DATABASE_URL)" ]; then
	pair_targeted=yes
	probe "$(lookup POSTGRES_APP_PASSWORD)"
	password_exists=$probe_result
	probe "$(lookup DATABASE_URL)"
	url_exists=$probe_result
	if [ "$password_exists" != "$url_exists" ]; then
		if [ "$password_exists" = yes ]; then
			echo "init-secrets: POSTGRES_APP_PASSWORD exists but DATABASE_URL does not, so no password or URL can be written that is known to match. Delete POSTGRES_APP_PASSWORD, then rerun. Nothing was written." >&2
		else
			echo "init-secrets: DATABASE_URL exists but POSTGRES_APP_PASSWORD does not, so no password or URL can be written that is known to match. Delete DATABASE_URL, then rerun. Nothing was written." >&2
		fi
		exit 1
	fi
	pair_exists=$password_exists
fi

for line in $PARAMETERS; do
	name=${line%%=*}
	parameter=${line#*=}
	# The pair below is written together, below.
	if [ "$name" = "POSTGRES_APP_PASSWORD" ] || [ "$name" = "DATABASE_URL" ]; then continue; fi
	gen=0
	generate "$name" || gen=$?
	if [ "$gen" -ne 0 ]; then
		rm -f "$work/value"
		echo "init-secrets: $name was not generated, nothing written for it" >&2
		exit "$gen"
	fi
	rc=0
	put_create_only "$parameter" "$work/value" || rc=$?
	rm -f "$work/value"
	case "$rc" in
	0) report "$name" created ;;
	10) report "$name" skipped ;;
	*) report "$name" failed ;;
	esac
done

# The app database password and the connection string that embeds it: the preflight above already
# proved both exist or neither does.
password_parameter=$(lookup POSTGRES_APP_PASSWORD)
url_parameter=$(lookup DATABASE_URL)
if [ "$pair_targeted" = yes ]; then
	if [ "$pair_exists" = yes ]; then
		report DATABASE_URL skipped
		report POSTGRES_APP_PASSWORD skipped
	else
		hex32 >"$work/password" || exit 1
		# No shell variable holds the password: it goes file to file, never through argv.
		{
			printf '%s' "${URL_TEMPLATE%%"$PLACEHOLDER"*}"
			cat "$work/password"
			printf '%s' "${URL_TEMPLATE#*"$PLACEHOLDER"}"
		} >"$work/url"
		rc=0
		put_create_only "$password_parameter" "$work/password" || rc=$?
		case "$rc" in
		0)
			report POSTGRES_APP_PASSWORD created
			rc=0
			put_create_only "$url_parameter" "$work/url" || rc=$?
			case "$rc" in
			0) report DATABASE_URL created ;;
			*)
				if [ "$rc" -eq 10 ]; then
					echo "init-secrets: DATABASE_URL appeared after the existence check (a concurrent writer?), so it does not carry the password this run created. Delete BOTH the DATABASE_URL and POSTGRES_APP_PASSWORD parameters, then rerun; a rerun before that would skip both." >&2
				else
					echo "init-secrets: POSTGRES_APP_PASSWORD was created but DATABASE_URL was not; delete the POSTGRES_APP_PASSWORD parameter, then rerun." >&2
				fi
				report DATABASE_URL failed
				;;
			esac
			;;
		10)
			echo "init-secrets: POSTGRES_APP_PASSWORD appeared after the existence check (a concurrent run?), so DATABASE_URL was not written. Check both parameters, delete what this run did not intend, then rerun." >&2
			report POSTGRES_APP_PASSWORD failed
			report DATABASE_URL failed
			;;
		*)
			report POSTGRES_APP_PASSWORD failed
			report DATABASE_URL failed
			;;
		esac
		rm -f "$work/password" "$work/url"
	fi
elif [ -n "$password_parameter" ]; then
	hex32 >"$work/password" || exit 1
	rc=0
	put_create_only "$password_parameter" "$work/password" || rc=$?
	case "$rc" in
	0) report POSTGRES_APP_PASSWORD created ;;
	10) report POSTGRES_APP_PASSWORD skipped ;;
	*) report POSTGRES_APP_PASSWORD failed ;;
	esac
	rm -f "$work/password"
fi

if [ -n "$NOT_GENERATED" ]; then
	printf 'init-secrets: not generated (not a hierarchical SSM parameter): %s\n' "$NOT_GENERATED"
fi
printf 'init-secrets: created=%s skipped=%s failed=%s\n' "$created" "$skipped" "$failed"
[ "$failed" -eq 0 ]
