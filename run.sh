#!/usr/bin/env bash
# Fetches the ReShade shader repositories listed in sources_reshade.conf, merges
# them into build/shaders/Merged and generates build/vkBasalt.conf.

SCRIPT_DIR="$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")"
HEAD_FILE="$SCRIPT_DIR/vkBasalt.conf.default.head"
SOURCES_FILE="$SCRIPT_DIR/sources_reshade.conf"
PARSER="$SCRIPT_DIR/lib/parse_uniforms.awk"
BUILD_DIR="$SCRIPT_DIR/build"
SHADERS_DIR="$BUILD_DIR/shaders"
CONF_FILE="$BUILD_DIR/vkBasalt.conf"
SOURCES_LOG="$BUILD_DIR/sources.log"
STAGING="" # temporary directory inside BUILD_DIR, set by main

# Filled by read_sources; the three arrays share their indices.
SOURCE_URLS=()
SOURCE_REFS=()
SOURCE_DIRS=()

log() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<-EOF
		Usage: ${0##*/} [-h|--help]

		Fetches the shader repositories listed in sources_reshade.conf and generates
		build/shaders and build/vkBasalt.conf.

		Exit codes: 0 success, 1 error (an existing build is kept), 2 wrong usage,
		3 build installed, but at least one source could not be fetched.
	EOF
}

# Removes the staging directory. If the swap in install_build was interrupted
# (staged conf not moved yet), the previous shaders are put back first.
cleanup() {
	[[ -n $STAGING ]] || return 0
	if [[ -d $STAGING/old && -e $STAGING/vkBasalt.conf ]]; then
		[[ -e $STAGING/shaders ]] || rm -rf -- "$SHADERS_DIR"
		[[ ! -e $STAGING/old/shaders ]] || mv -T -- "$STAGING/old/shaders" "$SHADERS_DIR"
	fi
	rm -rf -- "$STAGING"
}

check_requirements() {
	local tool
	for tool in git awk; do
		command -v "$tool" >/dev/null || die "could not find $tool"
	done
	[[ -r $SOURCES_FILE ]] || die "cannot read $SOURCES_FILE"
	[[ -r $PARSER ]] || die "cannot read $PARSER"
	# vkBasalt.conf has no way to escape these inside a quoted value.
	[[ $SCRIPT_DIR != *[\"$'\n']* ]] || die "the path $SCRIPT_DIR must not contain quotes or newlines"
}

# Parses SOURCES_FILE. All invalid lines are reported before giving up.
read_sources() {
	local line url ref extra name dir problem n lineno=0 invalid=0
	local -A used=([Merged]=1)

	while IFS= read -r line || [[ -n $line ]]; do
		lineno=$((lineno + 1))
		line="${line%$'\r'}"
		[[ $line != '#'* ]] || continue
		read -r url ref extra <<<"${line%%[[:space:]]#*}"
		[[ -n $url ]] || continue

		name="${url%/}"
		name="${name%.git}"
		name="${name##*/}"
		name="${name//[^A-Za-z0-9_.+-]/_}"

		problem=""
		if [[ $url != https://?* ]]; then
			problem="only https:// URLs are accepted"
		elif [[ -z $name || $name == . || $name == .. ]]; then
			problem="cannot derive a repository name from the URL"
		elif [[ -n $extra ]]; then
			problem="expected: URL [REF]"
		elif [[ -n $ref ]] && { [[ $ref == -* ]] || ! git check-ref-format --allow-onelevel "$ref"; }; then
			problem="invalid ref"
		fi
		if [[ -n $problem ]]; then
			printf 'error: %s line %d: %s: %s\n' "${SOURCES_FILE##*/}" "$lineno" "$problem" "$line" >&2
			invalid=1
			continue
		fi

		# A prefix, as the name's ending matters to merge_files ("*haders/").
		dir="$name"
		for ((n = 2; ${used[$dir]:-0}; n++)); do dir="${n}_$name"; done
		used[$dir]=1

		SOURCE_URLS+=("$url")
		SOURCE_REFS+=("$ref")
		SOURCE_DIRS+=("$dir")
	done <"$SOURCES_FILE"

	((!invalid)) || die "nothing was changed"
	((${#SOURCE_URLS[@]})) || die "no sources in $SOURCES_FILE"
}

# fetch_source URL REF DIR: shallow checkout of REF (default branch if empty).
# Called in a condition, where "set -e" has no effect, hence the && chain.
fetch_source() {
	local url="$1" ref="${2:-HEAD}" dir="$3"
	git init -q -- "$dir" &&
		git -C "$dir" remote add -- origin "$url" &&
		git -C "$dir" fetch -q --depth 1 -- origin "$ref" &&
		git -C "$dir" checkout -q --detach FETCH_HEAD -- &&
		log "fetched $url${2:+ ($2)} at $(git -C "$dir" rev-parse HEAD) into ${dir##*/}"
}

# Fetches all sources and drops those that failed from SOURCE_DIRS.
fetch_sources() {
	local i dir
	for i in "${!SOURCE_URLS[@]}"; do
		dir="$STAGING/shaders/${SOURCE_DIRS[i]}"
		if ! fetch_source "${SOURCE_URLS[i]}" "${SOURCE_REFS[i]}" "$dir"; then
			warn "could not fetch ${SOURCE_URLS[i]}${SOURCE_REFS[i]:+ (${SOURCE_REFS[i]})}, skipping it"
			rm -rf -- "$dir"
			unset "SOURCE_DIRS[i]"
		fi
	done
	((${#SOURCE_DIRS[@]})) || die "no source could be fetched"
}

# merge_files PATTERN SUBDIR: links all files matching PATTERN into
# Merged/SUBDIR. The first file of a name wins, in the order of the sources.
merge_files() {
	local pattern="$1" merged="$STAGING/shaders/Merged/$2" list="$STAGING/files" dir path name
	local -A origin=()
	mkdir -p -- "$merged"
	for dir in "${SOURCE_DIRS[@]}"; do
		# Relative paths, so that PATTERN cannot match a parent of build/.
		(cd -- "$STAGING/shaders" && find "./$dir" -name .git -prune -o -type f -path "$pattern" -print0) |
			LC_ALL=C sort -z >"$list"
		while IFS= read -r -d '' path; do
			path="${path#./}"
			name="${path##*/}"
			if [[ -e $merged/$name ]]; then
				warn "duplicate file: using ${origin[$name]@Q}, ignoring ${path@Q}"
				continue
			fi
			origin[$name]="$path"
			ln -s -- "../../$path" "$merged/$name"
		done <"$list"
	done
}

# Prints the active settings of the head file, the key and the value each on a
# line of its own. Read like vkBasalt does it: "#" starts a comment and blanks
# are dropped, both only outside of quotes.
head_settings() {
	[[ -e $HEAD_FILE ]] || return 0
	awk '{
		key = value = ""; quoted = equals = 0
		for (i = 1; i <= length($0); i++) {
			c = substr($0, i, 1)
			if (c == "\"") { quoted = !quoted; continue }
			if (!quoted) {
				if (c == "#") break
				if (c == " " || c == "\t") continue
				if (c == "=") { equals = 1; continue }
			}
			if (equals) value = value c; else key = key c
		}
		if (key != "" && value != "") print key "\n" value
	}' "$HEAD_FILE"
}

is_vkbasalt_option() {
	case "$1" in
	effects | reshadeTexturePath | reshadeIncludePath | toggleKey | enableOnLaunch | depthCapture | lutFile) ;;
	cas[A-Z]* | dls[A-Z]* | fxaa[A-Z]* | smaa[A-Z]* | deband[A-Z]*) ;;
	*) return 1 ;;
	esac
}

# Prints the config for all merged effects. See the generated comment below for
# why some of the parameters are commented out.
print_conf() {
	local file name key type value reason output enabled=""
	local -a effects=() names=() missing=()
	local -A params=() is_effect=() in_head=() first=() conflict=() unlisted=() seen

	output="$(head_settings)"
	while IFS= read -r key && IFS= read -r value; do
		in_head[$key]=1
		[[ $key != effects ]] || enabled="$value" # the last one wins
	done <<<"$output"

	# First pass: collect effects and parameters to find the ambiguous names.
	for file in "$STAGING"/shaders/Merged/Shaders/*.fx; do
		name="${file##*/}"
		name="${name%.fx}"
		if [[ ! $name =~ ^[A-Za-z0-9_.+\ -]+$ ]] || is_vkbasalt_option "$name"; then
			warn "effect name ${name@Q} cannot be used in vkBasalt.conf, skipping it"
			continue
		fi
		effects+=("$name")
		is_effect[$name]=1
		output="$(awk -v all=1 -f "$PARSER" "$file")"
		while IFS=$'\t' read -r key type value; do
			[[ -n $key ]] || continue
			# Shaders are untrusted: nothing else may get into the config.
			if [[ ! $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ || ! $value =~ ^[A-Za-z0-9_.+-]*$ ]]; then
				warn "$name.fx: ignoring unusable parameter ${key@Q} = ${value@Q}"
				continue
			fi
			if [[ -z $value ]]; then # vector or other default that cannot be listed
				unlisted[$key]=1
				continue
			fi
			params[$name]+="$key $value"$'\n'
			[[ ${first[$key]:=$type $value} == "$type $value" ]] || conflict[$key]=1
		done <<<"$output"
	done

	# vkBasalt would only fail to load a missing effect when the game starts.
	[[ -z $enabled ]] || IFS=: read -ra names <<<"$enabled"
	for name in "${names[@]}"; do
		case "$name" in
		cas | dls | fxaa | smaa | deband | lut) continue ;; # built into vkBasalt
		esac
		# An empty name is no valid subscript, but vkBasalt looks it up as well.
		[[ -n $name && -n ${is_effect[$name]:-}${in_head[$name]:-} ]] || missing+=("${name@Q}")
	done
	((!${#missing[@]})) || die "\"effects\" in ${HEAD_FILE##*/} contains unknown effects: ${missing[*]}"

	[[ ! -e $HEAD_FILE ]] || cat -- "$HEAD_FILE"
	cat <<-'EOF'


		# ---------------------------------------------------------------------------
		# Generated by run.sh: all effects found, each with the default values of its
		# parameters. Changes are lost on the next run.
		#
		# To use an effect, add its name to "effects" at the top (separated by ":").
		#
		# vkBasalt keeps all keys in one global list in which the last value wins. A
		# parameter therefore applies to every effect that has one of this name. It is
		# commented out below if setting it would do harm, that is if its name
		#   - is also the name of an effect (it would replace the path of the effect),
		#   - has different defaults in different shaders, or is a vector or
		#     has a computed default in one of them, or
		#   - is an option of vkBasalt itself or is set above.
		# The effects then use their own defaults. You can uncomment such a parameter
		# (except the name of an effect), but only once, as it applies to all of them.
		# ---------------------------------------------------------------------------
	EOF

	for name in "${effects[@]}"; do
		key="$name"
		[[ $key != *' '* ]] || key="\"$key\""
		printf '\n#%s.fx\n\n%s = "%s"\n\n' "$name" "$key" "$SHADERS_DIR/Merged/Shaders/$name.fx"
		seen=()
		while read -r key value; do
			[[ -n $key && -z ${seen["$key $value"]:-} ]] || continue
			seen["$key $value"]=1
			reason=""
			if [[ -n ${is_effect[$key]:-} ]]; then
				reason="name of an effect"
			elif is_vkbasalt_option "$key"; then
				reason="option of vkBasalt"
			elif [[ -n ${in_head[$key]:-} ]]; then
				reason="already set above"
			elif [[ -n ${conflict[$key]:-} ]]; then
				reason="default differs between shaders"
			elif [[ -n ${unlisted[$key]:-} ]]; then
				reason="vector or computed default in another shader"
			fi
			printf '%s%s = %s%s\n' "${reason:+#}" "$key" "$value" "${reason:+ # $reason}"
		done <<<"${params[$name]:-}"
	done

	printf '\nreshadeTexturePath = "%s"\n' "$SHADERS_DIR/Merged/Textures"
	printf 'reshadeIncludePath = "%s"\n' "$SHADERS_DIR/Merged/Shaders"
}

# Swaps the finished build in. Only renames inside BUILD_DIR, the conf comes
# last; cleanup rolls back if this does not get to the end.
install_build() {
	mkdir -- "$STAGING/old"
	[[ ! -e $SHADERS_DIR ]] || mv -T -- "$SHADERS_DIR" "$STAGING/old/shaders"
	mv -T -- "$STAGING/shaders" "$SHADERS_DIR"
	mv -fT -- "$STAGING/vkBasalt.conf" "$CONF_FILE"
}

# Appends the commits of the installed build to SOURCES_LOG, in the format of
# SOURCES_FILE. Never overwrites: the last good state may be an older one.
# Called in a condition like fetch_source. Written at once, to not leave half a
# block behind if a commit cannot be read.
log_sources() {
	local i sha block
	block="# $(date -u '+%Y-%m-%d %H:%M:%S') UTC" || return
	((${#SOURCE_DIRS[@]} == ${#SOURCE_URLS[@]})) || block+=", incomplete: some sources could not be fetched"
	for i in "${!SOURCE_DIRS[@]}"; do
		sha="$(git -C "$SHADERS_DIR/${SOURCE_DIRS[i]}" rev-parse HEAD)" || return
		block+=$'\n'"${SOURCE_URLS[i]} $sha"
	done
	printf '%s\n' "$block" >>"$SOURCES_LOG"
}

main() {
	set -euo pipefail
	export LC_ALL=C # deterministic order and ASCII-only character ranges

	case "$#:${1:-}" in
	0:) ;;
	1:-h | 1:--help)
		usage
		return 0
		;;
	*)
		usage >&2
		return 2
		;;
	esac

	# Applies to redirects, too. Can be overridden, e.g. by users whose git config
	# rewrites https:// URLs to ssh (GIT_ALLOW_PROTOCOL=https:ssh).
	export GIT_ALLOW_PROTOCOL="${GIT_ALLOW_PROTOCOL:-https}"
	# Never ask for credentials, neither in the terminal nor in a dialog.
	export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true
	# Give up on a transfer that is stalled (below 1 byte/s) for 60 seconds. A slow
	# one goes on. Does not cover a hang while the TLS connection is being set up.
	export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}"
	export GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-60}"

	check_requirements
	read_sources

	trap cleanup EXIT
	mkdir -p -- "$BUILD_DIR"
	STAGING="$(mktemp -d -- "$BUILD_DIR/.staging.XXXXXX")"
	mkdir -- "$STAGING/shaders"

	fetch_sources
	merge_files '*/*haders/*.fx*' Shaders
	merge_files '*/*extures/*.*' Textures
	[[ -n $(find "$STAGING/shaders/Merged/Shaders" -name '*.fx' -print -quit) ]] || die "the sources contain no effects"
	print_conf >"$STAGING/vkBasalt.conf"
	install_build

	log "created $CONF_FILE"
	# The new build is in place and usable, so this is not an error.
	log_sources || warn "could not record the commits of this build in $SOURCES_LOG"
	if ((${#SOURCE_DIRS[@]} < ${#SOURCE_URLS[@]})); then
		warn "the build is incomplete, some sources could not be fetched"
		return 3
	fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	main "$@"
fi
