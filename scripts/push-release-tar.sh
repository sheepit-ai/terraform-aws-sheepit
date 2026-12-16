#!/bin/sh
# push-release-tar.sh: put a Sheepit release you received as files into YOUR registry, after proving
# the files are the signed release. Needs POSIX sh, OpenSSL 3 (Ed25519), jq and Docker.
#
#   push-release-tar.sh --manifest 0.7.1.jws --keys release-keys.txt --tar sheepit-images-0.7.1.tar \
#     --to <your-registry/path> --out release.env (--installed-version 0.7.0 | --no-installed-version)
#
# What it checks, in order, and refuses (exit 1, reason on stderr, --out untouched) on any failure:
#   1. the signed manifest verifies under a key YOU pinned in --keys (same logic as verify-release.sh,
#      including the optional third column "<kid> <x> restricted": a restricted kid may not sign a major
#      release or operator actions, and an OLD copy of this script never selects a 3-column line, so it
#      fails closed on a restricted kid; that is intentional);
#   2. with --installed-version: the release is strictly newer and lists it in fromSupported (one of the
#      two flags is required; --no-installed-version is for a first install, nothing to compare to);
#   3. the sha256 of --tar equals the signed asset of that name;
#   4. after `docker load`, each of the four images is the signed image. The signed id is the image's
#      manifest digest. A containerd image store (Docker 29 default) reports that as the image id; a
#      classic store reports the config digest, which the verified tar maps from the manifest digest.
#      A signed image missing from the tar is a refusal;
#   5. no <to>/<repo>:<version> holds a different image: an existing tag is skipped only when it is the
#      signed manifest digest, or has the config AND the layer digests (count and order) that the
#      verified tar proves for the signed image, so a partly finished run can be repeated;
#   6. each other image is tagged from its verified local image id (never from the sheepit.local tag),
#      pushed, and its registry digest read back from RepoDigests (exactly one) and bound to the signed
#      image: the digest is the signed id (containerd store), or the registry's manifest has the config
#      the tar maps from the signed id (classic store). The four digests must be distinct.
# Only then --out is written, in the format verify-release.sh writes (read it, never source it), with
# SHEEPIT_DIGEST_* the registry digests: feed it to bump-tfvars.sh --env, which owns the Terraform
# variables file and the maintenance keys.
#
# Exit 0 pushed and written; 1 refused; 2 usage; 3 verified but not newer than --installed-version (nothing
# is pushed or written, and an existing --out is left as it is).
# DOCKER=/path and OPENSSL=/path override the binaries (LibreSSL, the macOS default, cannot verify
# Ed25519). The overwrite check uses `docker manifest inspect`, which needs a TLS registry: against a
# plain-HTTP one it fails (a TLS handshake error, measured on Docker 29.8.1) and the script refuses
# rather than treat the tag as absent.
set -eu

OPENSSL=${OPENSSL:-openssl}
DOCKER=${DOCKER:-docker}
die() {
	echo "push-release-tar: refused: $*" >&2
	exit 1
}
usage() {
	echo "usage: push-release-tar.sh --manifest F --keys F --tar F --to REG --out F (--installed-version X.Y.Z | --no-installed-version)" >&2
	exit 2
}

manifest="" keys="" tar="" to="" out="" installed="" noinst=""
while [ "$#" -gt 0 ]; do
	if [ "$1" = --no-installed-version ]; then
		noinst=1
		shift
		continue
	fi
	[ "$#" -ge 2 ] || usage
	case "$1" in
	--manifest) manifest=$2 ;;
	--keys) keys=$2 ;;
	--tar) tar=$2 ;;
	--to) to=$2 ;;
	--out) out=$2 ;;
	--installed-version) [ -n "$2" ] || die "--installed-version is empty (an unset CI variable?); a gate that sees nothing must not pass"; installed=$2 ;;
	*) usage ;;
	esac
	shift 2
done
[ -n "$manifest" ] && [ -n "$keys" ] && [ -n "$tar" ] && [ -n "$to" ] && [ -n "$out" ] || usage
# Exactly one: a forgotten flag must not silently skip the replay and fromSupported gate.
{ [ -n "$installed" ] && [ -z "$noinst" ]; } || { [ -z "$installed" ] && [ -n "$noinst" ]; } || usage
# grep is line-based, so a value with a newline could pass a gate on one of its lines: refuse it first.
nl='
'
case "$to$installed" in *"$nl"*) die "--to and --installed-version must be one line" ;; esac
[ -f "$keys" ] && [ -r "$keys" ] || die "$keys is not a readable keys file"
[ -f "$tar" ] && [ -r "$tar" ] || die "$tar is not a readable file"
REG='^[a-z0-9][a-z0-9.-]*(:[0-9]+)?(/[a-z0-9._-]+)+$'
printf %s "$to" | grep -Eq "$REG" || die "--to must be host[:port]/path, lower case"

command -v jq >/dev/null 2>&1 || die "jq is required"
"$OPENSSL" version 2>/dev/null | grep -q '^OpenSSL 3' || die "OpenSSL 3 is required to verify Ed25519 (set OPENSSL=)"
command -v "$DOCKER" >/dev/null 2>&1 || die "docker is required (set DOCKER=)"

work=$(mktemp -d)
tmp=""
trap 'rm -rf "$work"; [ -z "$tmp" ] || rm -f "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A bad --out is found now, before anything is pushed.
outdir=$(dirname "$out")
[ -d "$outdir" ] && [ -w "$outdir" ] || die "the directory of --out ($outdir) does not exist or is not writable"
[ ! -e "$out" ] || { [ -f "$out" ] && [ ! -L "$out" ]; } || die "$out exists and is not a regular file"

SEMVER='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?\z'
DIGEST='^sha256:[0-9a-f]{64}\z'
DIGEST_ERE='^sha256:[0-9a-f]{64}$'

# The next two functions are a copy of the same two in verify-release.sh, byte for byte (that script
# also checks a companion token; this one checks a single manifest). The test
# push-release-tar-sh.test.ts fails if the copies drift: change both, or neither.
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

# Shape: the same strict check as verify-release.sh, plus all four images (this script needs them all).
jq -e --arg semver "$SEMVER" --arg digest "$DIGEST" '
	(keys | sort) == (["assets","channel","fromSupported","images","iat","major","notesUrl","operatorActions","schema","schemaChange","severity","version","zeroDowntime"] | sort)
	and .schema == 1 and .channel == "stable" and (.major | type == "boolean")
	and (.version | type == "string" and test($semver))
	and (.iat | type == "number" and . == floor and . > 0)
	and (.fromSupported | type == "array" and length >= 1 and all(type == "string" and test($semver)))
	and (.zeroDowntime | (type == "object") and ((.eligible == true and keys == ["eligible"])
		or (.eligible == false and (keys | sort) == ["eligible","expectedDowntime"]
			and (.expectedDowntime | type == "string" and test("^[A-Za-z0-9._ :/@+-]{1,100}\\z")))))
	and (.images | type == "array" and length == 4
		and all((keys | sort) == (["id","name"] | sort) and (.name | IN("sheepit-api","sheepit-web-byoc","sheepit-migrate","sheepit-proxy")) and (.id | test($digest)))
		and (map(.name) | unique | length) == length)' "$work/payload.json" >/dev/null 2>&1 ||
	die "the manifest payload is not a valid stable release manifest with all four images"
cp "$work/payload.json" "$work/manifest.json"
version=$(jq -r .version "$work/manifest.json")

# The version gate, same checks and wording as verify-release.sh: a validly signed old manifest replayed
# at you is only caught here.
if [ -n "$installed" ]; then
	printf %s "$installed" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "--installed-version must be X.Y.Z"
	case "$version" in *-*) die "$version is a pre-release; the stable channel carries none" ;; esac
	newest=$(printf '%s\n%s\n' "$installed" "$version" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
	if ! { [ "$newest" = "$version" ] && [ "$version" != "$installed" ]; }; then
		echo "push-release-tar: $version is not newer than the installed $installed (equal, replay or downgrade); nothing to do" >&2
		# Deletes nothing: a release.env at --out was not written by this run (it may be the good one a
		# --no-installed-version run just produced).
		exit 3
	fi
	jq -e --arg i "$installed" '.fromSupported | index($i) != null' "$work/manifest.json" >/dev/null ||
		die "$version cannot be upgraded to from $installed (fromSupported does not list it)"
fi

# The tar must be the signed asset of its own name.
tarname=$(basename "$tar")
[ "$tarname" = "sheepit-images-$version.tar" ] || die "--tar must be named sheepit-images-$version.tar, not $tarname"
want=$(jq -r --arg n "$tarname" '[.assets[] | select(type == "object" and .name == $n) | .sha256] | if length == 1 then .[0] else "" end' "$work/manifest.json")
printf %s "$want" | grep -Eq '^[0-9a-f]{64}$' || die "the signed manifest has no single sha256 for $tarname"
got=$("$OPENSSL" dgst -sha256 -r "$tar" | cut -d' ' -f1)
[ "$got" = "$want" ] || die "$tarname is $got, not the signed $want"

# The tar's image manifests, proven rather than named: index.json lists manifest digests; a digest counts
# only when its blob in this tar hashes to that digest and is an image manifest, and then it maps to that
# manifest's config digest and layer digests (comma-joined, in order; `-` for none; a manifest with a
# malformed layer entry, or one without a digest, is not mapped). A blob that is an OCI index (an attested build) is noted, never
# mapped. Lines of $work/tar/map: `sha256:<config> sha256:<manifest> <layers>`. Read only after the tar's sha256 was
# checked, and the tar is hashed again afterwards so a file swapped in between is refused.
mkdir -p "$work/tar"
: >"$work/tar/map"
: >"$work/tar/indexes"
tar -xf "$tar" -C "$work/tar" index.json 2>/dev/null || true
if [ -f "$work/tar/index.json" ] && [ ! -L "$work/tar/index.json" ]; then
	mdigests=$(head -c 1048576 "$work/tar/index.json" | jq -r --arg digest "$DIGEST" '
		[.manifests[]? | .digest? | strings | select(test($digest))] | unique | .[:32][]' 2>/dev/null) || mdigests=""
	for md in $mdigests; do
		hex=${md#sha256:}
		tar -xf "$tar" -C "$work/tar" "blobs/sha256/$hex" 2>/dev/null || continue
		blob="$work/tar/blobs/sha256/$hex"
		[ -f "$blob" ] && [ ! -L "$blob" ] || continue
		[ "$("$OPENSSL" dgst -sha256 -r "$blob" | cut -d' ' -f1)" = "$hex" ] || continue
		head -c 1048576 "$blob" | jq -r --arg digest "$DIGEST" --arg md "$md" '
			select(type == "object" and (.mediaType | IN("application/vnd.oci.image.manifest.v1+json","application/vnd.docker.distribution.manifest.v2+json")))
			| (.layers // []) as $l
			| select(($l | type) == "array" and ($l | all(.[]; (.digest? // "") | test($digest))))
			| .config.digest? | strings | select(test($digest))
			| . + " " + $md + " " + (if ($l | length) == 0 then "-" else ($l | map(.digest) | join(",")) end)' >>"$work/tar/map" 2>/dev/null || true
		head -c 1048576 "$blob" | jq -r --arg md "$md" '
			select(type == "object" and (.mediaType | IN("application/vnd.oci.image.index.v1+json","application/vnd.docker.distribution.manifest.list.v2+json"))) | $md' >>"$work/tar/indexes" 2>/dev/null || true
	done
fi
[ "$("$OPENSSL" dgst -sha256 -r "$tar" | cut -d' ' -f1)" = "$want" ] || die "$tarname changed while it was being read"

"$DOCKER" load -i "$tar" </dev/null >/dev/null || die "docker load of $tarname failed"

# key:repo, key = the name in the module's image_digests.
PAIRS="api:sheepit-api web:sheepit-web-byoc migrate:sheepit-migrate proxy:sheepit-proxy"
signed_id() { jq -r --arg n "$1" '.images[] | select(.name == $n) | .id' "$work/manifest.json"; }
# The one config digest the tar proves for a signed manifest digest; empty when none or more than one.
tar_config_of() { awk -v m="$1" '$2 == m { n++; c = $1 } END { if (n == 1) print c }' "$work/tar/map"; }
layer_count() { if [ "$1" = - ]; then echo 0; else printf '%s\n' "$1" | tr ',' '\n' | wc -l | tr -d ' '; fi; }
tar_layers_of() { awk -v m="$1" '$2 == m { n++; c = $3 } END { if (n == 1) print c }' "$work/tar/map"; }

: >"$work/verified-ids"
for pair in $PAIRS; do
	repo=${pair#*:}
	want_id=$(signed_id "$repo")
	id=$("$DOCKER" image inspect -f '{{.Id}}' "sheepit.local/$repo:$version" 2>/dev/null </dev/null) ||
		die "$repo is not in $tarname (no sheepit.local/$repo:$version after docker load)"
	echo "$repo $id" >>"$work/verified-ids"
	[ "$id" = "$want_id" ] && continue
	cfg=$(tar_config_of "$want_id")
	if [ -z "$cfg" ]; then
		if grep -qx "$want_id" "$work/tar/indexes"; then
			die "$repo in $tarname is $id, not the signed $want_id, and $tarname holds that image as an OCI index (an attested build), so its config digest cannot be proven"
		fi
		die "$repo in $tarname is $id, not the signed $want_id, and $tarname names no single OCI image manifest for that image, so this host's image id cannot be proven"
	fi
	[ "$id" = "$cfg" ] || die "$repo in $tarname is $id, not the signed $want_id nor the config digest $cfg that $tarname maps to it"
done

# Reads the single image manifest at $1 through `docker manifest inspect -v`, which prints the registry's
# manifest bytes (Raw), so the digest is hashed from what the registry holds, never from a reported one.
# Returns 1 when the inspect itself fails (reason in $work/inspect.err); refuses anything that is not one
# image manifest. Sets $edigest, $ecfg and $elayers (comma-joined, `-` for none).
fetch_manifest() {
	existing=$("$DOCKER" manifest inspect -v "$1" 2>"$work/inspect.err" </dev/null) || return 1
	printf %s "$existing" | jq -e 'type == "object" and (.Raw | type == "string")' >/dev/null 2>&1 ||
		die "$1 holds something other than one image manifest (an image index, for example); it is not overwritten"
	printf %s "$existing" | jq -r .Raw | "$OPENSSL" base64 -d -A >"$work/existing.json" 2>/dev/null || die "cannot decode the manifest of $1"
	jq -e 'type == "object" and (.mediaType | IN("application/vnd.oci.image.manifest.v1+json","application/vnd.docker.distribution.manifest.v2+json"))' "$work/existing.json" >/dev/null 2>&1 ||
		die "$1 holds an image index or another media type, not one image manifest; it is not overwritten"
	edigest="sha256:$("$OPENSSL" dgst -sha256 -r "$work/existing.json" | cut -d' ' -f1)"
	printf %s "$edigest" | grep -Eq "$DIGEST_ERE" || die "cannot compute the digest of the manifest of $1"
	ecfg=$(jq -r '.config.digest // ""' "$work/existing.json")
	elayers=$(jq -r --arg digest "$DIGEST" '[.layers[]? | .digest // ""] | if all(.[]; type == "string" and test($digest)) then (if length == 0 then "-" else join(",") end) else "invalid" end' "$work/existing.json") || die "$1 has a layers entry that is not a list of layers; it is not trusted"
	[ "$elayers" != invalid ] || die "$1 has a layer entry without a sha256 digest; it is not trusted"
}

# Never overwrite. An existing tag holds the signed image, and is not pushed again, only when its
# manifest digest is the signed one, or its config AND its layers (count and order) are the ones the
# verified tar proves for the signed image. A failure is "absent" only when the registry says so in
# words; any other failure (auth, proxy, network) is a refusal. IMMUTABLE repositories are the real
# backstop; see the module README.
: >"$work/skip"
for pair in $PAIRS; do
	repo=${pair#*:}
	ref="$to/$repo:$version"
	want_id=$(signed_id "$repo")
	if fetch_manifest "$ref"; then
		cfg=$(tar_config_of "$want_id")
		lay=$(tar_layers_of "$want_id")
		if [ "$edigest" = "$want_id" ] || { [ -n "$cfg" ] && [ "$ecfg" = "$cfg" ] && [ -n "$lay" ] && [ "$elayers" = "$lay" ]; }; then
			echo "$repo $edigest" >>"$work/skip"
		else
			die "$ref already exists and is not the signed image (it must match the signed manifest digest, or the config and layers the tar proves); it is not overwritten"
		fi
	else
		grep -Eq 'no such manifest|manifest unknown|MANIFEST_UNKNOWN' "$work/inspect.err" ||
			die "cannot tell whether $ref exists: $(head -c 200 "$work/inspect.err")"
	fi
done

: >"$work/digests.env"
for pair in $PAIRS; do
	key=${pair%%:*}
	repo=${pair#*:}
	ref="$to/$repo:$version"
	d=$(awk -v r="$repo" '$1 == r { print $2 }' "$work/skip")
	if [ -n "$d" ]; then
		echo "already in $to: $repo $d"
	else
		# Tag the verified local image id, not sheepit.local/<repo>:<version>, which could have been
		# re-pointed since the check above.
		vid=$(awk -v r="$repo" '$1 == r { print $2 }' "$work/verified-ids")
		[ -n "$vid" ] || die "no verified image id for $repo"
		"$DOCKER" tag "$vid" "$ref" || die "docker tag of $repo failed"
		"$DOCKER" push "$ref" >/dev/null || die "docker push of $ref failed"
		rd=$("$DOCKER" image inspect -f '{{json .RepoDigests}}' "$ref" </dev/null) || die "cannot read RepoDigests of $ref"
		d=$(printf %s "$rd" | jq -r --arg p "$to/$repo@" '
			if type == "array" then [.[] | select(type == "string" and startswith($p)) | .[($p | length):]] else [] end
			| if length == 1 then .[0] else "" end') || die "RepoDigests of $ref is not JSON"
		printf %s "$d" | grep -Eq "$DIGEST_ERE" || die "$ref has no single registry digest under $to/$repo@ after push"
		# Bind that digest to the signed image. It is the signed id (a containerd store pushes the image
		# manifest it holds), or, on a classic store that re-created the manifest, the registry's manifest
		# read back BY DIGEST (hashed here, not trusted) has the config the tar maps from the signed id.
		want_id=$(signed_id "$repo")
		if [ "$d" != "$want_id" ]; then
			cfg=$(tar_config_of "$want_id")
			[ -n "$cfg" ] || die "$to/$repo@$d is not the signed $want_id, and the tar proves no config for that image to compare with"
			fetch_manifest "$to/$repo@$d" || die "cannot read back $to/$repo@$d after push: $(head -c 200 "$work/inspect.err")"
			[ "$edigest" = "$d" ] || die "$to/$repo@$d: the registry's manifest hashes to $edigest"
			[ "$ecfg" = "$cfg" ] || die "$to/$repo@$d is not the signed image: its config is $ecfg, not the $cfg the tar maps to $want_id"
			# Layer COUNT only: a classic push recompresses layers, so their digests legitimately differ from
			# the tar's; the content is bound by the config (its diff_ids are checked when the image unpacks).
			[ "$(layer_count "$elayers")" = "$(layer_count "$(tar_layers_of "$want_id")")" ] ||
				die "$to/$repo@$d has $(layer_count "$elayers") layers, the signed image $(layer_count "$(tar_layers_of "$want_id")")"
		fi
		echo "pushed $repo $d"
	fi
	echo "SHEEPIT_DIGEST_$(printf %s "$key" | tr a-z A-Z)=$d" >>"$work/digests.env"
done
[ "$(sed 's/^[^=]*=//' "$work/digests.env" | sort -u | wc -l | tr -d ' ')" = 4 ] || die "the four registry digests are not distinct"

# All four in the registry and verified: only now is --out written, atomically, in verify-release.sh's format.
tmp=$(mktemp "$out.XXXXXX") || die "cannot create a temporary file next to $out"
# mktemp makes 0600: keep an existing file's mode, else the mode a plain redirect would give.
# A read-only existing file keeps its group/other bits but the temp file stays owner-writable.
if [ -f "$out" ]; then cp -p "$out" "$tmp" && chmod u+w "$tmp" || die "cannot copy the mode of $out"; else chmod "$(printf '%o' $((0666 & ~$(umask))))" "$tmp"; fi
{
	echo "SHEEPIT_VERSION=$version"
	echo "SHEEPIT_IAT=$(jq -r .iat "$work/manifest.json")"
	echo "SHEEPIT_MAJOR=$(jq -r .major "$work/manifest.json")"
	echo "SHEEPIT_ZERO_DOWNTIME=$(jq -r '.zeroDowntime.eligible' "$work/manifest.json")"
	# Empty on this path: the floor lives in the registry-digests companion, which a release delivered as
	# files never carries.
	echo "SHEEPIT_MIN_ROLLBACK_VERSION="
	echo "SHEEPIT_EXPECTED_DOWNTIME='$(jq -r '.zeroDowntime.expectedDowntime // ""' "$work/manifest.json")'"
	jq -r '.images[] | "SHEEPIT_ID_" + (.name | sub("^sheepit-"; "") | sub("-byoc$"; "") | ascii_upcase) + "=" + .id' "$work/manifest.json"
	cat "$work/digests.env"
} >"$tmp" || die "cannot write $out"
[ "$(grep -c '^SHEEPIT_DIGEST_' "$tmp")" = 4 ] && [ "$(grep -c '^SHEEPIT_ID_' "$tmp")" = 4 ] || die "the release file is incomplete; $out is not written"
mv "$tmp" "$out"
tmp=""
echo "push-release-tar: ok $version (kid $kid), wrote $out"

if [ "$(jq -r .zeroDowntime.eligible "$work/manifest.json")" = true ]; then
	echo "zero-downtime: eligible. Next: bump-tfvars.sh --mode single --env $out --file <your variables file>"
	echo "(the module's first install: --mode first-install instead)."
else
	echo "zero-downtime: NOT eligible ($(jq -r .zeroDowntime.expectedDowntime "$work/manifest.json"))."
	echo "Next: bump-tfvars.sh --mode step-one, then the two-step flow in the module README (section Upgrading), then --mode step-two, each with --env $out."
	echo "(the module's first install: --mode first-install instead; keep $out until the last step)."
fi
