#!/bin/sh
# verify-release.sh: verify a signed Sheepit release manifest (stable.jws) and its registry-digests
# companion (stable.registry.jws) with nothing but POSIX sh, OpenSSL 3 and jq, and print the facts
# an upgrade pipeline needs. It trusts only the public keys YOU pin in --keys, never a key that
# arrives with the download.
#
#   verify-release.sh --manifest stable.jws --companion stable.registry.jws \
#     --keys sheepit-release-keys.txt --out release.env [--installed-version 0.6.0] [--seal stable.seal]
#
# --keys     one "<kid> <base64url raw Ed25519 public key>" per line; the published keys are listed in
#            the module README. A kid that is not in the file is refused. An optional third column
#            "<kid> <x> restricted" marks a non-root signing key: once its signature verifies, a manifest
#            with major true or any operatorActions is refused. Any other shape for a kid refuses. An OLD
#            vendored copy of this script never selects a 3-column line, so it fails closed on a restricted
#            kid (kid not found); that is intentional.
# --out      written only when every check passed, as KEY=value lines safe to `. ./release.env`:
#            SHEEPIT_VERSION, SHEEPIT_IAT, SHEEPIT_MAJOR (true = the release needs an operator action: read
#            its notes, never auto-apply), SHEEPIT_ZERO_DOWNTIME (true|false), SHEEPIT_EXPECTED_DOWNTIME,
#            and, for each image, SHEEPIT_ID_<API|WEB|MIGRATE|PROXY>=sha256:<signed image id> and
#            SHEEPIT_DIGEST_<same>=sha256:<registry digest>.
# --installed-version  the release you run now (or --installed-file F: read image_version from that
#            environment's variables JSON; each environment is gated against its OWN version). The new release must be strictly newer and list it in
#            fromSupported, or when --seal is given, the installed version must be at or above the floor
#            and no required stop between installed and target. (the manifest has no expiry, so replaying an old, validly signed manifest
#            is only caught here).
# --seal     (optional) a separately-signed upgrade plan sidecar (upgrade-plan-sidecar+jws typ) carrying
#            fromSupported (its minimum is the support floor) and requiredStops for version-skip gates.
#            When present, replaces the flat fromSupported membership check for ECS skip eligibility.
#
# Exit 0 verified; 1 refused (the reason is on stderr, nothing is written); 2 usage; 3 verified but
# not newer than --installed-version (nothing to do: a scheduled pipeline ends green on it).
# OPENSSL=/path/to/openssl overrides the binary (LibreSSL, the macOS default, cannot verify Ed25519).
set -eu

OPENSSL=${OPENSSL:-openssl}
die() {
	echo "verify-release: refused: $*" >&2
	exit 1
}
usage() {
	echo "usage: verify-release.sh --manifest F --companion F --keys F --out F [--installed-version X.Y.Z]" >&2
	exit 2
}

manifest="" companion="" keys="" out="" installed="" installed_file="" seal=""
while [ "$#" -gt 0 ]; do
	[ "$#" -ge 2 ] || usage
	case "$1" in
	--manifest) manifest=$2 ;;
	--companion) companion=$2 ;;
	--keys) keys=$2 ;;
	--out) out=$2 ;;
	--installed-version) [ -n "$2" ] || die "--installed-version is empty (an unset CI variable?); a gate that sees nothing must not pass"; installed=$2 ;;
	--installed-file) [ -n "$2" ] || die "--installed-file is empty (an unset CI variable?); a gate that sees nothing must not pass"; installed_file=$2 ;;
	--seal) seal=$2 ;;
	*) usage ;;
	esac
	shift 2
done
[ -n "$manifest" ] && [ -n "$companion" ] && [ -n "$keys" ] && [ -n "$out" ] || usage
[ -z "$installed" ] || [ -z "$installed_file" ] || usage
[ -f "$keys" ] && [ -r "$keys" ] || die "$keys is not a readable keys file"
[ -z "$seal" ] || { [ -f "$seal" ] && [ -r "$seal" ]; } || die "$seal is not a readable seal file"

command -v jq >/dev/null 2>&1 || die "jq is required"
"$OPENSSL" version 2>/dev/null | grep -q '^OpenSSL 3' || die "OpenSSL 3 is required to verify Ed25519 (set OPENSSL=)"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

SEMVER='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?\z'
DIGEST='^sha256:[0-9a-f]{64}\z'

# base64url -> bytes on stdout; refuses anything outside the alphabet or an impossible length.
b64url_decode() {
	case "$1" in *[!A-Za-z0-9_-]* | "") return 1 ;; esac
	s=$(printf %s "$1" | tr '_-' '/+')
	case $(( ${#s} % 4 )) in
	0) ;;
	2) s="$s==" ;;
	3) s="$s=" ;;
	*) return 1 ;;
	esac
	printf %s "$s" | "$OPENSSL" base64 -d -A
}

# verify_jws <file> <expected typ> -> sets $payload_file, $signing_input_file, $kid
verify_jws() {
	token=$(tr -d '\r\n ' <"$1")
	case "$token" in *[!A-Za-z0-9_.-]*) die "$1 is not a compact token" ;; esac
	h=${token%%.*}
	rest=${token#*.}
	p=${rest%%.*}
	sig=${rest#*.}
	[ "$h.$p.$sig" = "$token" ] && [ -n "$h" ] && [ -n "$p" ] && [ -n "$sig" ] || die "$1 is not three token segments"
	case "$sig" in *.*) die "$1 has more than three segments" ;; esac
	b64url_decode "$h" >"$work/header.json" || die "$1 header is not base64url"
	jq -e --arg typ "$2" '
		type == "object" and .alg == "EdDSA" and .typ == $typ
		and (.kid | type == "string" and test("^[A-Za-z0-9._-]{1,64}\\z"))
		and ((keys | sort) == (["alg","kid","typ"] | sort))' "$work/header.json" >/dev/null 2>&1 ||
		die "$1 header is not an EdDSA $2 header"
	kid=$(jq -r .kid "$work/header.json")
	# "<kid> <x>" is unrestricted; "<kid> <x> restricted" may not sign a major release or operator
	# actions. Any other shape for this kid refuses, and a duplicate line can only add a restriction.
	sel=$(awk -v k="$kid" '$1 == k { if (NF == 2) t = "u"; else if (NF == 3 && $3 == "restricted") t = "r"; else { bad = 1; next }
		if (!n++) x = $2; if (t == "r") r = 1 }
		END { if (bad) print "bad"; else if (n) print (r ? "r " : "u ") x }' "$keys")
	[ "$sel" != bad ] || die "$keys has a malformed line for kid $kid (expected \"<kid> <x>\" or \"<kid> <x> restricted\")"
	[ -n "$sel" ] || die "$1 is signed under kid $kid, which is not in $keys"
	restricted=${sel%% *}
	x=${sel#* }
	b64url_decode "$x" >"$work/key.raw" || die "the pinned key for $kid is not base64url"
	[ "$(wc -c <"$work/key.raw" | tr -d ' ')" = 32 ] || die "the pinned key for $kid is not 32 bytes"
	{
		printf '\060\052\060\005\006\003\053\145\160\003\041\000'
		cat "$work/key.raw"
	} >"$work/key.der"
	"$OPENSSL" pkey -pubin -inform DER -in "$work/key.der" -out "$work/key.pem" 2>/dev/null || die "cannot load the pinned key for $kid"
	b64url_decode "$sig" >"$work/sig.bin" || die "$1 signature is not base64url"
	[ "$(wc -c <"$work/sig.bin" | tr -d ' ')" = 64 ] || die "$1 signature is not 64 bytes"
	printf %s "$h.$p" >"$work/input"
	"$OPENSSL" pkeyutl -verify -pubin -inkey "$work/key.pem" -rawin -in "$work/input" -sigfile "$work/sig.bin" >/dev/null 2>&1 ||
		die "$1 signature does not verify under $kid"
	b64url_decode "$p" >"$work/payload.json" || die "$1 payload is not base64url"
	jq -e 'type == "object"' "$work/payload.json" >/dev/null 2>&1 || die "$1 payload is not a JSON object"
	if [ "$restricted" = r ] && [ "$2" = "sheepit-release-manifest+jws" ]; then
		jq -e '(.major == false) and (.operatorActions == [])' "$work/payload.json" >/dev/null 2>&1 ||
			die "$1 is signed under restricted kid $kid, which may not sign a major release or operator actions"
	fi
	signing_input_hash=$("$OPENSSL" dgst -sha256 -r "$work/input" | cut -d' ' -f1)
}

verify_jws "$manifest" "sheepit-release-manifest+jws"
mkid=$kid
mhash=$signing_input_hash
cp "$work/payload.json" "$work/manifest.json"
verify_jws "$companion" "sheepit-release-registry-digests+jws"
[ "$kid" = "$mkid" ] || die "the manifest (kid $mkid) and the registry digests (kid $kid) are signed under different keys"
cp "$work/payload.json" "$work/companion.json"

# Shape. The manifest is STRICT (exact key sets, every unknown key refused). The companion is lenient:
# the fields this pipeline reads are checked, unknown keys are ignored. `\z`, not `$`: jq (Oniguruma)
# lets `$` match before a trailing newline. Defence in depth: `$(...)` strips trailing newlines on the way
# into release.env, but a value accepted here should be byte-exact.
jq -e --arg semver "$SEMVER" --arg digest "$DIGEST" '
	(keys | sort) == (["assets","channel","fromSupported","images","iat","major","notesUrl","operatorActions","schema","schemaChange","severity","version","zeroDowntime"] | sort)
	and .schema == 1 and .channel == "stable" and (.major | type == "boolean")
	and (.version | type == "string" and test($semver))
	and (.iat | type == "number" and . == floor and . > 0)
	and (.fromSupported | type == "array" and length >= 1 and all(type == "string" and test($semver)))
	and (.zeroDowntime | (type == "object") and ((.eligible == true and keys == ["eligible"])
		or (.eligible == false and (keys | sort) == ["eligible","expectedDowntime"]
			and (.expectedDowntime | type == "string" and test("^[A-Za-z0-9._ :/@+-]{1,100}\\z")))))
	and (.images | type == "array" and length >= 1 and length <= 4
		and all((keys | sort) == (["id","name"] | sort) and (.name | IN("sheepit-api","sheepit-web-byoc","sheepit-migrate","sheepit-proxy")) and (.id | test($digest)))
		and (map(.name) | unique | length) == length)' "$work/manifest.json" >/dev/null 2>&1 ||
	die "the manifest payload is not a valid stable release manifest"
jq -e --arg semver "$SEMVER" --arg digest "$DIGEST" '. as $root |
	(["iat","images","manifestSha256","schema","version"] | all(. as $k | $root | has($k)))
	and .schema == 1 and (.version | type == "string" and test($semver))
	and (($root | has("minRollbackVersion") | not) or ($root.minRollbackVersion | type == "string" and length <= 64 and test($semver)
		and ((split("-")[0] | split(".") | map(tonumber)) <= ($root.version | split("-")[0] | split(".") | map(tonumber)))))
	and (.iat | type == "number" and . == floor and . > 0)
	and (.manifestSha256 | type == "string" and test("^[0-9a-f]{64}\\z"))
	and (.images | type == "array" and length >= 1 and length <= 4
		and all(has("id") and has("name") and has("repoDigest") and (.name | IN("sheepit-api","sheepit-web-byoc","sheepit-migrate","sheepit-proxy")) and (.id | test($digest)) and (.repoDigest | test($digest)))
		and (map(.name) | unique | length) == length
		and (map(.repoDigest) | unique | length) == length)' "$work/companion.json" >/dev/null 2>&1 ||
	die "the registry digests payload is not valid"

# (The companion check above accepts and ignores unknown keys, like the TS schema; the floor check
# compares the x.y.z core only, the signer and the TS verifier apply full semver precedence.)
# The companion belongs to exactly this manifest: hash of its signing input, version, and image ids.
[ "$(jq -r .manifestSha256 "$work/companion.json")" = "$mhash" ] || die "the registry digests do not accompany this manifest (hash)"
[ "$(jq -r .version "$work/companion.json")" = "$(jq -r .version "$work/manifest.json")" ] || die "the registry digests are for another version"
[ "$(jq -c '.images | map({name, id}) | sort_by(.name)' "$work/manifest.json")" = "$(jq -c '.images | map({name, id}) | sort_by(.name)' "$work/companion.json")" ] ||
	die "the registry digests do not accompany this manifest (images)"

# Optionally verify and load the upgrade-plan sidecar (floor and required stops).
support_floor=""
required_stops_json=""
if [ -n "$seal" ]; then
	verify_jws "$seal" "sheepit-release-upgrade-plan-sidecar+jws"
	cp "$work/payload.json" "$work/seal.json"
	# Validate sidecar payload structure: schema, version, fromSupported, upgradePath, requiredStops.
	jq -e --arg target "$(jq -r .version "$work/manifest.json")" '
		.schema == 1
		and (.version | type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
		and .version == $target
		and (.fromSupported | type == "array" and length >= 1 and all(type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$")))
		and (.upgradePath | type == "array" and length >= 1 and all(type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$")))
		and (.requiredStops | type == "array" and all(type == "object" and (.version | type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) and (.reason | type == "string" and length > 0)))
		' "$work/seal.json" >/dev/null 2>&1 ||
		die "the upgrade-plan sidecar payload is not valid"
	# Support floor = minimum semver in fromSupported
	support_floor=$(jq -r 'def semver_min: sort_by([split(".")[] | tonumber]) | .[0]; .fromSupported | semver_min' "$work/seal.json")
	required_stops_json=$(jq -c .requiredStops "$work/seal.json")
fi

version=$(jq -r .version "$work/manifest.json")
if [ -n "$installed_file" ]; then
	# The environment's own variables file is the record of what it runs. Absent means unknown, and
	# unknown refuses: a gate that cannot see the installed version must not pass.
	installed=$(jq -er '.image_version | strings' "$installed_file" 2>/dev/null) ||
		die "$installed_file has no image_version; set it to the release that environment runs"
fi
if [ -n "$installed" ]; then
	printf %s "$installed" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "--installed-version must be X.Y.Z"
	case "$version" in *-*) die "$version is a pre-release; the stable channel carries none" ;; esac
	newest=$(printf '%s\n%s\n' "$installed" "$version" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
	if ! { [ "$newest" = "$version" ] && [ "$version" != "$installed" ]; }; then
		echo "verify-release: $version is not newer than the installed $installed (equal, replay or downgrade); nothing to do" >&2
		exit 3
	fi

	# Check upgrade eligibility: use floor/stops from sidecar if present, else fall back to flat fromSupported.
	if [ -n "$seal" ]; then
		# Floor/stop model (PR7+): installed must be >= floor, and no required stop between installed and target.
		# Check if installed >= support_floor (both are X.Y.Z, semver comparison)
		is_at_or_above_floor=$(printf '%s\n%s\n' "$installed" "$support_floor" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
		if [ "$is_at_or_above_floor" != "$installed" ]; then
			# installed < floor: refuse with a named message telling operator which intermediate release to install first.
			# First choice: nearest requiredStop above installed; fallback: the floor itself.
			first_intermediate=$(printf '%s' "$required_stops_json" | jq -r --arg i "$installed" '
				def semver_lt($a; $b):
					($a | split(".") | map(tonumber)) as $ap |
					($b | split(".") | map(tonumber)) as $bp |
					if $ap[0] != $bp[0] then $ap[0] < $bp[0]
					elif $ap[1] != $bp[1] then $ap[1] < $bp[1]
					else $ap[2] < $bp[2]
					end;
				map(select(semver_lt($i; .version))) | sort_by(.version | split(".") | map(tonumber))[0].version // empty')
			if [ -z "$first_intermediate" ]; then
				first_intermediate="$support_floor"
			fi
			die "$installed is below the minimum supported version $support_floor; upgrade to at least $first_intermediate first"
		fi
		# Check no required stop is between installed and target. The refusal names the nearest stop
		# (numeric order) and its signed reason, so the operator knows which release to install first.
		# Printed with jq's @json, so a reason is one quoted line whatever it holds.
		crossed=$(printf '%s' "$required_stops_json" | jq -r --arg i "$installed" --arg t "$version" '
			def semver_lt($a; $b):
				($a | split(".") | map(tonumber)) as $ap |
				($b | split(".") | map(tonumber)) as $bp |
				if $ap[0] != $bp[0] then $ap[0] < $bp[0]
				elif $ap[1] != $bp[1] then $ap[1] < $bp[1]
				else $ap[2] < $bp[2]
				end;
			map(select(semver_lt($i; .version) and semver_lt(.version; $t)))
			| sort_by(.version | split(".") | map(tonumber))
			| if length == 0 then "" else .[0] | "\(.version) \(.reason | @json)" end') ||
			die "cannot read the required stops from the upgrade-plan sidecar"
		if [ -n "$crossed" ]; then
			stop=${crossed%% *}
			die "the upgrade path from $installed to $version crosses the required stop $stop (${crossed#* }); install $stop first, then $version"
		fi
	else
		# Legacy model: flat fromSupported check.
		jq -e --arg i "$installed" '.fromSupported | index($i) != null' "$work/manifest.json" >/dev/null ||
			die "$version cannot be upgraded to from $installed (fromSupported does not list it)"
	fi
fi

{
	echo "SHEEPIT_VERSION=$version"
	echo "SHEEPIT_IAT=$(jq -r .iat "$work/manifest.json")"
	echo "SHEEPIT_MAJOR=$(jq -r .major "$work/manifest.json")"
	echo "SHEEPIT_ZERO_DOWNTIME=$(jq -r '.zeroDowntime.eligible' "$work/manifest.json")"
	echo "SHEEPIT_MIN_ROLLBACK_VERSION=$(jq -r '.minRollbackVersion // ""' "$work/companion.json")"
	echo "SHEEPIT_EXPECTED_DOWNTIME='$(jq -r '.zeroDowntime.expectedDowntime // ""' "$work/manifest.json")'"
	jq -r '.images[] | "SHEEPIT_ID_" + (.name | sub("^sheepit-"; "") | sub("-byoc$"; "") | ascii_upcase) + "=" + .id' "$work/manifest.json"
	jq -r '.images[] | "SHEEPIT_DIGEST_" + (.name | sub("^sheepit-"; "") | sub("-byoc$"; "") | ascii_upcase) + "=" + .repoDigest' "$work/companion.json"
} >"$work/out.env"
mv "$work/out.env" "$out"
echo "verify-release: ok $version (kid $kid)"
